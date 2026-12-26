defmodule Selecto.Domain.SharedTables do
  @moduledoc false
  # A table that one part of a domain marks as shared by all tenants
  # (`writes.scope.shared`) has no tenant column in another part: where the marked part
  # writes it, no tenant limits the write. Tables are compared by name, each with the
  # database schema that its relation declares, or else the root relation above it. A name
  # without one is that of the table in any schema.

  alias Selecto.Builder.ExactCompare
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.SqlName
  alias SelectoUpdato.WriteContract

  @type conflict :: %{
          code: :invalid_domain,
          message: String.t(),
          relation: String.t(),
          path: [term()],
          tenant_path: [term()]
        }

  @doc false
  # Every tenant column that the domain, or a domain nested in it, declares for a table
  # that a part of it marks. A domain without a mark costs one look at its nested ones.
  @spec conflicts(term()) :: [conflict()]
  def conflicts(domain) do
    domains = nested(domain, [])

    marks =
      for {domain, path} <- domains,
          {section, scope} <- scopes(domain),
          Core.map_value(scope, :shared) == true,
          source = Core.map_value(domain, :source),
          is_map(source),
          table = name(WriteContract.relation_name(source)),
          not is_nil(table),
          reduce: %{} do
        marks -> Map.put_new(marks, table, path ++ [:writes, section, :shared])
      end

    if marks == %{} do
      []
    else
      for {domain, path} <- domains,
          {table, field, place} <- tenant_columns(domain),
          not is_nil(name(field)) and not is_nil(table),
          mark = mark(marks, table),
          not is_nil(mark),
          do: conflict(table, mark, path ++ place)
    end
  end

  @doc false
  # Whether all tenants share every table that the domain, or one nested in it, names. A
  # tenant or a scope key declared anywhere, a table that nothing describes, and a field
  # called as one of `tenant_fields` each say that it may not be so.
  @spec only?(term(), [String.t()]) :: boolean()
  def only?(domain, tenant_fields) do
    tenant_fields = Enum.map(tenant_fields, &String.downcase/1)

    is_map(domain) and
      Enum.all?(nested(domain, []), fn {domain, _path} ->
        is_nil(declared_tenant(domain)) and all_known?(domain) and
          Enum.all?(relations(domain), &(not named_as?(&1, tenant_fields)))
      end)
  end

  @doc false
  # Whether the domain describes every table that it names: the ones of its associations,
  # with their join tables, and the ones of its joins. A scope key limits a table by a
  # column that nothing declares to be its tenant, so its table counts as not described.
  @spec described?(term()) :: boolean()
  def described?(domain) do
    is_map(domain) and
      Enum.all?(nested(domain, []), fn {domain, _path} -> all_known?(domain) end)
  end

  @doc false
  # Whether `table`, as a query writes it, is one that the domain describes. The join of an
  # association takes the database schema from its relation; any other name is read in the
  # one of the root (`own_name?`).
  @spec describes?(term(), term(), boolean()) :: boolean()
  def describes?(domain, table, own_name? \\ true) do
    source = map(Core.map_value(domain, :source))
    table = name(table)

    not is_nil(table) and
      Enum.any?(relations(domain), fn relation ->
        table(relation, source) == table(%{source_table: table}, source) or
          (not own_name? and name(bare(relation)) == table)
      end)
  end

  @doc false
  # Whether a relation that the domain has for `table` withholds `column`.
  @spec withholds?(term(), term(), String.t()) :: boolean()
  def withholds?(domain, table, column) do
    source = map(Core.map_value(domain, :source))
    table = name(table)

    not is_nil(table) and
      Enum.any?(relations(domain), fn relation ->
        own = table(relation, source)

        not is_nil(own) and SqlName.same_table?(own, table) and
          Enum.any?(
            Selecto.Domain.redacted_fields(relation),
            &(String.downcase(to_string(&1)) == column)
          )
      end)
  end

  @doc false
  # The domain without `tenant_field: false`, and the places of the schemas that say it, in
  # the domains nested for writes too. All tenants share their table, which is what a schema
  # without the key means to every query. A write reads those schemas in `:shared_schemas`,
  # where a reference does not say whose rows it names.
  @spec take_word(term()) :: {term(), [[term()]]}
  def take_word(domain) when is_map(domain) and not is_struct(domain) do
    case said(domain, []) do
      [] ->
        {domain, []}

      places ->
        schemas = Enum.map(places, &{Enum.at(&1, -2), get_in(domain, Enum.drop(&1, -1))})

        {Enum.reduce(places, Map.put(domain, :shared_schemas, schemas), fn place, domain ->
           {_word, domain} = pop_in(domain, place)
           domain
         end), places}
    end
  end

  def take_word(domain), do: {domain, []}

  @doc false
  # The domain with the word at these places again.
  @spec put_word(map(), [[term()]]) :: map()
  def put_word(domain, places), do: Enum.reduce(places, domain, &put_in(&2, &1, false))

  defp said(domain, path) do
    here =
      for {schemas, at} <- member(domain, :schemas),
          {name, %{} = schema} <- schemas,
          key <- [:tenant_field, "tenant_field"],
          Map.get(schema, key) == false,
          do: path ++ [at, name, key]

    nested =
      for {writes, writes_key} <- member(domain, :writes),
          {relationships, key} <- member(writes, :relationships),
          {name, %{} = spec} <- relationships,
          {child, child_key} <- member(spec, :domain),
          place <- said(child, path ++ [writes_key, key, name, child_key]),
          do: place

    here ++ nested
  end

  # A section of the domain that is a map, with the key it stands under.
  defp member(map, name) do
    for key <- [name, to_string(name)],
        value = Map.get(map, key),
        is_map(value) and not is_struct(value),
        do: {value, key}
  end

  @doc false
  # Whether the domain describes `table`, names no tenant column of it anywhere, and gives it
  # no field called like one.
  @spec shared?(term(), term()) :: boolean()
  def shared?(domain, table) do
    domain = SelectoUpdato.DomainInput.canonical_domain(domain)
    table = name(table)

    owned =
      for {owner, field, _place} <- tenant_columns(domain),
          field = name(field),
          not is_nil(owner),
          do: {owner, field}

    fields = ["tenant_id" | Enum.map(owned, fn {_owner, field} -> String.downcase(field) end)]

    describes?(domain, table, false) and
      not Enum.any?(owned, fn {owner, _field} -> SqlName.same_table?(owner, table) end) and
      not Enum.any?(ExactCompare.bridge_relations(domain, table), &named_as?(&1, fields))
  end

  @doc false
  # Whether it is known of each table that `association` reads, its `target` and a join
  # table, whose rows it has: a tenant's, or everyone's.
  @spec known_owner?(term(), map(), map(), [String.t()]) :: boolean()
  def known_owner?(domain, association, target, tenant_fields) do
    source = map(Core.map_value(domain, :source))
    through = Core.map_value(association, :through)
    tenant_fields = Enum.map(tenant_fields, &String.downcase/1)

    bridges =
      if is_map(through) do
        bridge = table(%{source_table: Core.map_value(through, :table)}, source)
        Enum.filter(relations(domain), &(not is_nil(bridge) and table(&1, source) == bridge))
      end

    owned? = &(not is_nil(name(Core.map_value(&1, :tenant_field))))

    bridges != [] and
      Enum.all?([target | bridges || []], &(owned?.(&1) or not named_as?(&1, tenant_fields))) and
      (owned?.(target) or not scope_key?(association))
  end

  defp declared_tenant(domain) do
    asked = fn key -> Core.map_value(domain, key) not in [nil, false, 0] end

    cond do
      Enum.any?([:tenant_required, :require_tenant], asked) ->
        :required

      Enum.any?(scopes(domain), fn {_section, scope} ->
        Core.map_value(scope, :tenant) not in [nil, false]
      end) ->
        :writes

      true ->
        Enum.find_value(tenant_columns(domain), fn {_table, field, _place} -> name(field) end)
    end
  end

  defp relations(domain) do
    [
      map(Core.map_value(domain, :source))
      | for({_id, schema} <- entries(domain, :schemas), do: map(schema))
    ]
  end

  defp named_as?(relation, tenant_fields) do
    columns = for {column, _spec} <- entries(relation, :columns), do: column

    Enum.any?(
      List.wrap(Core.map_value(relation, :fields)) ++ columns,
      &(String.downcase(to_string(&1)) in tenant_fields)
    )
  end

  defp all_known?(domain) do
    schemas = for {id, _schema} <- entries(domain, :schemas), do: to_string(id)
    relations = relations(domain)

    Enum.all?(relations, &(not is_nil(name(WriteContract.relation_name(&1))))) and
      Enum.all?(relations, fn relation ->
        relation
        |> entries(:associations)
        |> Enum.all?(fn {_name, association} -> known?(association, domain, schemas) end)
      end) and joins_known?(domain, domain)
  end

  defp known?(association, domain, schemas) when is_map(association) do
    through = Core.map_value(association, :through)

    tables =
      [
        Core.map_value(association, :join_through),
        Core.map_value(association, :table),
        if(is_map(through), do: Core.map_value(through, :table) || :none)
      ]

    not scope_key?(association) and
      (is_list(through) or to_string(Core.map_value(association, :queryable)) in schemas) and
      Enum.all?(tables, &(is_nil(&1) or describes?(domain, ecto_table(&1))))
  end

  defp known?(_association, _domain, _schemas), do: false

  defp scope_key?(association) do
    through = map(Core.map_value(association, :through))

    Enum.any?(
      [:source_scope_key, :through_scope_key, :target_scope_key],
      &(not is_nil(Core.map_value(association, &1)) or not is_nil(Core.map_value(through, &1)))
    )
  end

  # An Ecto association may name its join table by the schema module.
  defp ecto_table(table) do
    if is_atom(table) and Code.ensure_loaded?(table) and
         function_exported?(table, :__schema__, 1),
       do: table.__schema__(:source),
       else: table
  end

  # A join without an association names its table itself, at any depth.
  defp joins_known?(joined, domain) do
    joined
    |> entries(:joins)
    |> Enum.all?(fn {id, join} ->
      not is_map(join) or
        ((Core.map_value(join, :non_assoc) != true or
            describes?(domain, Core.map_value(join, :source) || id)) and
           joins_known?(join, domain))
    end)
  end

  defp mark(marks, table) do
    marks[table] ||
      Enum.find_value(marks, fn {marked, mark} ->
        if SqlName.same_table?(marked, table), do: mark
      end)
  end

  defp conflict(table, mark, column) do
    %{
      code: :invalid_domain,
      message:
        "#{place(mark)} says that all tenants share the table #{table}, and " <>
          "#{place(column)} declares its tenant column: remove one of them",
      relation: table,
      path: mark,
      tenant_path: column
    }
  end

  defp place(path), do: Enum.map_join(path, ".", &to_string/1)

  # The domain and those of the rows below it, each with its path.
  defp nested(domain, path) when is_map(domain) and not is_struct(domain) do
    domain = SelectoUpdato.DomainInput.canonical_domain(domain)

    declared =
      for {name, spec} <- entries(domain |> Core.map_value(:writes), :relationships),
          do: {spec, [:writes, :relationships, name, :domain]}

    colocated =
      for {name, association} <- entries(Core.map_value(domain, :source), :associations),
          do:
            {Core.map_value(association, :write), [:source, :associations, name, :write, :domain]}

    [
      {domain, path}
      | Enum.flat_map(declared ++ colocated, fn {spec, place} ->
          spec |> Core.map_value(:domain) |> nested(path ++ place)
        end)
    ]
  end

  defp nested(_domain, _path), do: []

  # `{table, field, place}` for each tenant column that the domain itself declares.
  defp tenant_columns(domain) do
    source = map(Core.map_value(domain, :source))
    schemas = entries(domain, :schemas)

    relations =
      [{nil, source, [:source]}] ++
        for {id, schema} <- schemas, is_map(schema), do: {id, schema, [:schemas, id]}

    scoped =
      for {section, scope} <- scopes(domain),
          tenant = map(Core.map_value(scope, :tenant)),
          do:
            {Core.map_value(tenant, :field) || Core.map_value(tenant, :tenant_field),
             [:writes, section, :tenant]}

    write_scope =
      for {field, place} <- scoped, do: {table(source, source), field, place}

    own =
      for {_id, relation, place} <- relations,
          do:
            {table(relation, source), Core.map_value(relation, :tenant_field),
             place ++ [:tenant_field]}

    keys =
      for {field, spec} <- foreign_keys(domain),
          references = map(Core.map_value(spec, :references)),
          tenant = Core.map_value(references, :tenant_field),
          table <- named(Core.map_value(references, :relation), relations, source),
          do:
            {table, tenant,
             [:writes, :constraints, :foreign_keys, field, :references, :tenant_field]}

    pairs =
      for {id, relation, place} <- relations,
          {name, association} <- entries(relation, :associations),
          is_map(association),
          fields =
            [Core.map_value(relation, :tenant_field)] ++
              if(is_nil(id), do: Enum.map(scoped, &elem(&1, 0)), else: []),
          child = if(is_nil(id), do: child_source(domain, name), else: %{}),
          pair <-
            scope_keys(
              association,
              {relation, fields, child},
              place ++ [:associations, name],
              relations
            ),
          do: pair

    write_scope ++ own ++ keys ++ pairs
  end

  # Scope keys pair any two columns. They are tenant columns where the relation on
  # either side declares its key as one.
  defp scope_keys(association, {relation, tenant_fields, child}, place, relations) do
    source = elem(hd(relations), 1)
    through = map(Core.map_value(association, :through))

    [owner, bridge, target] =
      for key <- [:source_scope_key, :through_scope_key, :target_scope_key] do
        case Core.map_value(association, key) do
          nil -> {Core.map_value(through, key), place ++ [:through, key]}
          field -> {field, place ++ [key]}
        end
      end

    {related, above} =
      case related(Core.map_value(association, :queryable), relations) do
        nil -> {map(child), map(child)}
        schema -> {schema, source}
      end

    if tenant_key?(owner, tenant_fields) or
         tenant_key?(target, [Core.map_value(related, :tenant_field)]) do
      bridge_table = Core.map_value(association, :join_through) || Core.map_value(through, :table)

      [with_table(table(relation, source), owner), with_table(table(related, above), target)] ++
        for(table <- named(bridge_table, relations, source), do: with_table(table, bridge))
    else
      []
    end
  end

  defp tenant_key?({field, _place}, tenant_fields),
    do: not is_nil(name(field)) and name(field) in Enum.map(tenant_fields, &name/1)

  defp with_table(table, {field, place}), do: {table, field, place}

  defp related(queryable, relations) do
    Enum.find_value(relations, fn {id, relation, _place} ->
      if not is_nil(id) and name(id) == name(queryable), do: relation
    end)
  end

  # An association that only a nested write uses may name no schema.
  defp child_source(domain, association) do
    domain
    |> Core.map_value(:writes)
    |> entries(:relationships)
    |> Enum.find_value(%{}, fn {name, spec} ->
      if name(name) == name(association),
        do: spec |> Core.map_value(:domain) |> Core.map_value(:source)
    end)
  end

  # The tables that a bare name stands for: those of the domain's relations that have
  # it, else the name as it is written, in the root's schema if that has one.
  defp named(relation, relations, source) do
    case name(relation) do
      nil ->
        []

      name ->
        known =
          for {_id, declared, _place} <- relations,
              table = table(declared, source),
              not is_nil(table),
              name in [table, name(bare(declared))],
              uniq: true,
              do: table

        if known == [], do: [table(%{source_table: name}, source)], else: known
    end
  end

  defp bare(relation), do: Core.map_value(relation, :source_table) || relation[:table]

  defp table(relation, source), do: name(WriteContract.relation_under(relation, source))

  defp foreign_keys(domain),
    do:
      domain |> Core.map_value(:writes) |> Core.map_value(:constraints) |> entries(:foreign_keys)

  defp scopes(domain) do
    writes = Core.map_value(domain, :writes)

    for section <- [:scopes, :scope],
        scope = Core.map_value(writes, section),
        is_map(scope),
        do: {section, scope}
  end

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
