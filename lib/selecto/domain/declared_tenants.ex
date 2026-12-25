defmodule Selecto.Domain.DeclaredTenants do
  @moduledoc false
  # A domain may name the tenant column of a table where it writes the table: in
  # `writes.scope.tenant`, as `tenant_field` of a relationship, or in the child's own
  # domain there. Reads go by the `tenant_field` of the table's definition alone, so each
  # definition of the table, in the domain and in those nested in it, has to name the same
  # column. A name without a database schema is that
  # of the table in any, and a schema that a domain's source has holds for its schemas.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.SharedTables
  alias Selecto.SqlName
  alias SelectoUpdato.WriteContract

  @doc false
  # `path` is the write setting that names a column, `tenant_path` the definition that
  # does not.
  # A table that is marked as shared as well is reported for that alone: a column may not
  # be added there.
  @spec errors(term()) :: [map()]
  def errors(domain) do
    domains = nested(domain, [], nil)

    case SharedTables.conflicts(domain) do
      [] -> errors(domains, Enum.flat_map(domains, &named/1))
      conflicts -> conflicts
    end
  end

  @doc false
  def requirement_errors(domain) do
    for %{domain: child, path: path} <- nested(domain, [], nil),
        {:error, message} <- [
          Selecto.Domain.WriteScope.validate_requirements(Core.map_value(child, :writes))
        ] do
      Core.error(:invalid_domain, path ++ [:writes, :scope, :tenant, :required], message)
    end
  end

  defp errors(_domains, []), do: []

  defp errors(domains, named) do
    definitions = Enum.flat_map(domains, &definitions/1)

    Enum.flat_map(named, fn setting ->
      case Enum.filter(definitions, &defines?(&1, setting)) do
        [] ->
          [undescribed(setting)]

        found ->
          for definition <- found,
              {problem, column} <- [problem(definition, setting)],
              uniq: true,
              do: error(definition, column, setting, problem)
      end
    end)
  end

  defp defines?(definition, setting),
    do:
      definition.path == setting.source or
        (definition.table != nil and
           Enum.any?(setting.tables, &SqlName.same_table?(&1, definition.table)))

  # Nothing says which table is meant, so nothing can show that its reads are limited.
  defp undescribed(setting) do
    %{
      code: :invalid_tenant_field,
      message:
        "#{place(setting.path)} names the tenant column #{inspect(setting.column)} of a table " <>
          "that nothing in the domain describes: add an association of the relationship's name, " <>
          "whose schema has \"tenant_field\": #{inspect(setting.column)}, or remove the setting",
      relation: List.first(setting.tables),
      path: setting.path,
      tenant_path: nil
    }
  end

  # A source may declare its tenant and limit its own writes on a second column that it
  # lists as well, such as a site. Reads go by the first, so that is what the other
  # definitions of the table declare.
  defp problem(%{relation: relation} = definition, %{column: column} = setting) do
    declared = name(Core.map_value(relation, :tenant_field))

    cond do
      setting.beside in [nil, column] ->
        problem(relation, declared, column)

      definition.path == setting.source and not listed?(relation, column) ->
        {:unlisted, column}

      true ->
        problem(relation, declared, setting.beside)
    end
  end

  defp problem(relation, declared, column) do
    cond do
      declared != column -> {:undeclared, column}
      not listed?(relation, column) -> {:unlisted, column}
      true -> nil
    end
  end

  defp error(definition, column, setting, problem) do
    names =
      if column == setting.column,
        do: "names the tenant column #{inspect(column)}",
        else: "names a second column beside the tenant column #{inspect(column)}"

    {lacks, message} =
      case problem do
        :undeclared -> {"declare", "add \"tenant_field\": #{inspect(column)} to"}
        :unlisted -> {"list", "add the column #{inspect(column)} to the fields and columns of"}
      end

    %{
      code: :invalid_tenant_field,
      message:
        "#{place(setting.path)} #{names}, which #{definition.label} does not #{lacks}: " <>
          "#{message} #{definition.label}",
      relation: definition.table,
      path: setting.path,
      tenant_path: definition.path ++ [:tenant_field]
    }
  end

  defp place(path), do: Enum.map_join(path, ".", &to_string/1)

  defp listed?(relation, column) do
    in_fields? = Enum.any?(List.wrap(Core.map_value(relation, :fields)), &(name(&1) == column))
    in_fields? and Enum.any?(entries(relation, :columns), fn {id, _} -> name(id) == column end)
  end

  # The domain and those of the rows below it, each with its path and what leads there:
  # the domain above and the name and spec of the relationship.
  defp nested(domain, path, above) when is_map(domain) and not is_struct(domain) do
    domain = SelectoUpdato.DomainInput.canonical_domain(domain)

    [
      %{domain: domain, path: path, above: above}
      | Enum.flat_map(relationships(domain, path), fn {name, spec, place} ->
          spec |> Core.map_value(:domain) |> nested(place ++ [:domain], {domain, name})
        end)
    ]
  end

  defp nested(_domain, _path, _above), do: []

  # `{name, spec, path}` of each relationship, also of those beside the associations and
  # below another relationship.
  defp relationships(domain, path) do
    declared =
      for {name, spec} <- entries(Core.map_value(domain, :writes), :relationships),
          do: {name, spec, path ++ [:writes, :relationships, name]}

    relations =
      [{Core.map_value(domain, :source), [:source]}] ++
        for {id, schema} <- entries(domain, :schemas), do: {schema, [:schemas, id]}

    colocated =
      for {relation, place} <- relations,
          {name, association} <- entries(relation, :associations),
          do:
            {name, Core.map_value(association, :write),
             path ++ place ++ [:associations, name, :write]}

    Enum.flat_map(declared ++ colocated, &with_below/1)
  end

  defp with_below({_name, spec, place} = relationship) do
    if is_map(spec) do
      below =
        for {name, spec} <- entries(spec, :relationships),
            do: {name, spec, place ++ [:relationships, name]}

      [relationship | Enum.flat_map(below, &with_below/1)]
    else
      []
    end
  end

  # Each tenant column that the write settings name, with the place and the names that its
  # table has. `beside` is what the source of a write scope declares itself.
  defp named(%{domain: domain, path: path, above: above}) do
    source = map(Core.map_value(domain, :source))
    writes = Core.map_value(domain, :writes)
    own = Enum.uniq([table(source, source) | read(above)])

    scope =
      for section <- [:scopes, :scope],
          tenant = map(writes |> Core.map_value(section) |> Core.map_value(:tenant)),
          key <- [:field, :tenant_field],
          do: {own, Core.map_value(tenant, key), path ++ [:writes, section, :tenant, key]}

    child =
      if above,
        do: [{own, Core.map_value(source, :tenant_field), path ++ [:source, :tenant_field]}],
        else: []

    written =
      for {name, spec, place} <- relationships(domain, path) do
        child = map(spec |> Core.map_value(:domain) |> Core.map_value(:source))
        tables = [name(Core.map_value(spec, :table)), table(child, child) | read({domain, name})]
        {tables, Core.map_value(spec, :tenant_field), place ++ [:tenant_field]}
      end

    beside = name(Core.map_value(source, :tenant_field))

    for {settings, beside} <- [{scope, beside}, {child ++ written, nil}],
        {tables, column, place} <- settings,
        column = name(column),
        not is_nil(column) do
      %{
        tables: Enum.reject(tables, &is_nil/1),
        column: column,
        path: place,
        beside: beside,
        source: if(settings == scope, do: path ++ [:source])
      }
    end
  end

  # The tables that the associations of this name lead to, from any relation of the domain:
  # a relationship below another one belongs to a schema.
  defp read(nil), do: []

  defp read({domain, name}) do
    source = map(Core.map_value(domain, :source))

    schemas =
      for {id, schema} <- entries(domain, :schemas), is_map(schema), do: {name(id), schema}

    for relation <- [source | Enum.map(schemas, &elem(&1, 1))],
        {id, association} <- entries(relation, :associations),
        name(id) == name(name),
        queryable = name(Core.map_value(association, :queryable)),
        {^queryable, schema} <- schemas,
        uniq: true,
        do: table(schema, source)
  end

  defp definitions(%{domain: domain, path: path}) do
    source = map(Core.map_value(domain, :source))

    own = if source == %{}, do: [], else: [{source, path ++ [:source], "source"}]

    own
    |> Enum.concat(
      for {id, schema} <- entries(domain, :schemas), is_map(schema) do
        {schema, path ++ [:schemas, id], "schema #{inspect(to_string(id))}"}
      end
    )
    |> Enum.map(fn {relation, place, label} ->
      label = if path == [], do: label, else: "#{label} of #{place(path)}"
      %{relation: relation, path: place, label: label, table: table(relation, source)}
    end)
  end

  defp table(relation, source), do: name(WriteContract.relation_under(relation, source))

  defp entries(section, key) do
    case Core.map_value(section, key) do
      %{} = registry when not is_struct(registry) -> Map.to_list(registry)
      _registry -> []
    end
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  # `false` as a tenant field says that there is none.
  defp name(name) when is_binary(name) and name != "", do: name

  defp name(name) when is_atom(name) and name not in [nil, true, false],
    do: Atom.to_string(name)

  defp name(_name), do: nil
end
