defmodule Selecto.Domain.LookupVisibility do
  @moduledoc false

  # A named query that selects a field which its relation withholds would show it. And a
  # choice source, a column's `reference` or a co-domain hands back the values
  # of the fields it names, or tells which row has them. One that names a field
  # the domain withholds is refused when the domain is configured. A host that
  # withholds more fields for one reader drops such lookups first.
  #
  # Fields of another domain are checked where this one describes it: as itself,
  # by its name, or as a schema with that key or table. `Selecto.CoDomain` checks
  # the target's own domain when a lookup runs.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.{ContractExport, Redaction}
  alias Selecto.QueryMembers.Data

  @own_fields [:value_source, :caption_source, :description_source]
  @target_fields [:value_field, :label_field, :description_field]
  @reference_fields [:value_source, :caption_source, :caption_field]

  @doc "Raises where a lookup names a withheld field. Takes a normalized domain."
  @spec check!(map()) :: :ok
  def check!(domain) do
    case exposed(domain) do
      [] ->
        :ok

      errors ->
        raise Selecto.DomainValidator.ValidationError,
          message: Enum.map_join(errors, "; ", & &1.message),
          errors: errors
    end
  end

  @doc "The same errors as data. Wrong `redact_fields` are for `Redaction.errors/1`."
  @spec errors(term()) :: [map()]
  def errors(domain) when is_map(domain) do
    case Redaction.normalize(domain) do
      {:ok, domain} ->
        for %{code: code, path: path, message: message} <- exposed(domain),
            do: Core.error(code, path, message)

      {:error, _errors} ->
        []
    end
  end

  def errors(_domain), do: []

  @doc "The domain without the lookups that name a withheld field, and what uses them."
  @spec drop(map()) :: map()
  def drop(domain) do
    exposed = exposed(Redaction.normalize!(domain))
    sources = for %{choice_source: id} <- exposed, do: to_string(id)
    references = for %{reference: at} <- exposed, do: at
    co_domains = for %{co_domain: id} <- exposed, do: to_string(id)
    members = for %{member: {group, id}} <- exposed, do: {group, to_string(id)}

    if exposed == [] do
      domain
    else
      domain
      |> update(:choice_sources, &without(&1, sources))
      |> update(:co_domains, &without(&1, co_domains))
      |> update(:actions, &without_lookups(&1, co_domains))
      |> update(:query_members, &without_members(&1, members))
      |> update(:source, &unbind(&1, "source", sources, references))
      |> update(:schemas, fn schemas ->
        Map.new(schemas, fn {id, schema} ->
          {id, unbind(schema, "schemas.#{id}", sources, references)}
        end)
      end)
    end
  end

  defp exposed(domain) do
    choice_sources(domain) ++ references(domain) ++ co_domains(domain) ++ query_members(domain)
  end

  defp choice_sources(domain) do
    for {id, source} <- entries(domain, :choice_sources),
        {key, field} <-
          named(source, @own_fields, [""]) ++
            named(source, @target_fields, targets(domain, Core.map_value(source, :domain))),
        withheld?(domain, field) do
      %{
        code: :choice_source_redacted_field,
        choice_source: id,
        path: [:choice_sources, id, key],
        message:
          "choice source #{inspect(id)} reads a field in #{key} that the domain withholds: " <>
            "name a field that readers may see, or remove the choice source"
      }
    end
  end

  defp references(domain) do
    relations = [
      {"source", Core.map_value(domain, :source)}
      | for({id, schema} <- entries(domain, :schemas), do: {"schemas.#{id}", schema})
    ]

    for {at, relation} <- relations,
        {name, column} <- entries(relation, :columns),
        reference = Core.map_value(column, :reference),
        {key, field} <- named(reference, @reference_fields, [""]),
        withheld?(domain, field) do
      %{
        code: :choice_source_redacted_field,
        reference: "#{at}.#{name}",
        path: [at, :columns, name, :reference, key],
        message:
          "the reference of #{at}.#{name} reads a field in #{key} that the domain withholds: " <>
            "name a field that readers may see, or remove the reference"
      }
    end
  end

  defp co_domains(domain) do
    for {id, definition} <- entries(domain, :co_domains),
        result = Core.map_value(definition, :result),
        search = Core.map_value(definition, :search),
        fields =
          Enum.map([:value_field, :label_field], &Core.map_value(result, &1)) ++
            List.wrap(Core.map_value(result, :description_fields)) ++
            List.wrap(Core.map_value(search, :fields)),
        prefixes = targets(domain, Core.map_value(definition, :domain)),
        Enum.any?(prefixes, fn prefix ->
          Enum.any?(fields, &(name?(&1) and withheld?(domain, "#{prefix}#{&1}")))
        end) do
      %{
        code: :co_domain_redacted_field,
        co_domain: id,
        path: [:co_domains, id],
        message:
          "co-domain #{inspect(id)} returns or searches a field that the domain withholds: " <>
            "name fields that readers may see, or remove the co-domain"
      }
    end
  end

  # A member reads a schema by its id, on no path. So a field that the domain withholds on
  # any path to that schema counts, beside those that the relation itself withholds.
  defp query_members(domain) do
    members = Core.map_value(domain, :query_members)

    selected =
      for group <- [:ctes, :laterals],
          {id, spec} <- entries(members, group),
          Data.data?(group, spec),
          withheld = withheld_somewhere(domain, Core.map_value(spec, :source)),
          field <- Data.shown_fields(spec),
          field in withheld,
          do: withheld_member(group, id, "selects", field)

    # An array of the root or of a joined row, named by its path.
    taken_apart =
      for {id, spec} <- entries(members, :unnests),
          field = Core.map_value(spec, :array_field) || Core.map_value(spec, :field),
          name?(field),
          field = to_string(field),
          withheld?(domain, field),
          do: withheld_member(:unnests, id, "takes apart", field)

    selected ++ taken_apart
  end

  defp withheld_member(group, id, verb, field) do
    %{
      code: :invalid_query_member_spec,
      member: {group, id},
      path: [:query_members, group, id],
      message:
        "query member #{inspect(id)} in #{group} #{verb} #{inspect(field)}, which the domain " <>
          "withholds: declare a computed column that uses it, or read it through a domain " <>
          "that does not withhold it"
    }
  end

  # The fields of a schema that the domain withholds, in the schema or on a path to it.
  defp withheld_somewhere(domain, id) do
    case name?(id) && entry(Core.map_value(domain, :schemas), to_string(id)) do
      %{} = relation ->
        by_path =
          for %{hops: hops, field: field} <- Redaction.path_entries(domain),
              {_association, schema} = List.last(hops),
              to_string(schema) == to_string(id),
              do: field

        Enum.map(ContractExport.redacted_fields(relation), &to_string/1) ++ by_path

      _missing ->
        []
    end
  end

  defp without_members(groups, members) do
    Enum.reduce([:ctes, :laterals, :unnests], groups, fn group, groups ->
      update(groups, group, &without(&1, for({^group, id} <- members, do: id)))
    end)
  end

  defp named(map, keys, prefixes) when is_map(map) do
    for key <- keys, field = Core.map_value(map, key), name?(field), prefix <- prefixes do
      {key, "#{prefix}#{field}"}
    end
  end

  defp named(_map, _keys, _prefixes), do: []

  # The prefixes under which this domain describes the one called `name`.
  defp targets(domain, name) do
    cond do
      not name?(name) ->
        []

      to_string(name) == to_string(Core.map_value(domain, :name)) ->
        [""]

      true ->
        for {id, schema} <- entries(domain, :schemas),
            to_string(name) in [to_string(id), to_string(Core.map_value(schema, :source_table))],
            do: "#{id}."
    end
  end

  @doc false
  # Whether no reader sees the field at `path`.
  @spec withheld_path?(map(), String.t()) :: boolean()
  def withheld_path?(domain, path), do: withheld?(domain, path)

  # `path` goes by associations or, as lookups also allow, is `schema.field`. A
  # schema id tells no path, so the domain's own list does not count for it.
  defp withheld?(domain, path) do
    {hops, [field]} = path |> String.split(".") |> Enum.split(-1)

    by_path? =
      case Redaction.relation(domain, hops) do
        {:ok, relation} -> marked?(relation, field) or Redaction.withheld?(domain, path)
        :error -> false
      end

    by_path? or
      case hops do
        [id] -> marked?(entry(Core.map_value(domain, :schemas), id), field)
        _path -> false
      end
  end

  @doc false
  # Whether a relation hides its own field, from readers or from an interface.
  def marked?(relation, field) when is_map(relation) do
    column = entry(Core.map_value(relation, :columns), field)

    names =
      ContractExport.redacted_fields(relation) ++
        List.wrap(Core.map_value(relation, :hidden_fields))

    Enum.any?(names, &(to_string(&1) == field)) or
      Enum.any?([:hidden, :internal], &ContractExport.flag(column, &1, false))
  end

  def marked?(_relation, _field), do: false

  defp without(map, []), do: map
  defp without(map, ids), do: Map.reject(map, fn {id, _value} -> to_string(id) in ids end)

  # An action whose input looks up a dropped co-domain has nothing to offer.
  defp without_lookups(actions, []), do: actions

  defp without_lookups(actions, co_domains) do
    Map.reject(actions, fn {_id, action} ->
      inputs = Core.map_value(action, :inputs)
      inputs = if is_map(inputs), do: Map.values(inputs), else: List.wrap(inputs)
      Enum.any?(inputs, &(to_string(Core.map_value(&1, :co_domain)) in co_domains))
    end)
  end

  defp unbind(relation, at, sources, references) when is_map(relation) do
    update(relation, :columns, fn columns ->
      Map.new(columns, fn {name, column} ->
        {name, unbind_column(column, "#{at}.#{name}" in references, sources)}
      end)
    end)
  end

  defp unbind(relation, _at, _sources, _references), do: relation

  defp unbind_column(column, reference?, sources) when is_map(column) do
    dropped? = &(to_string(Core.map_value(&1, :choice_source)) in sources)
    reference = Core.map_value(column, :reference)

    column =
      if reference? or (is_map(reference) and dropped?.(reference)),
        do: Map.drop(column, [:reference, "reference"]),
        else: column

    if dropped?.(column), do: Map.drop(column, [:choice_source, "choice_source"]), else: column
  end

  defp unbind_column(column, _reference?, _sources), do: column

  defp update(map, key, fun) do
    key = if is_map_key(map, key), do: key, else: Atom.to_string(key)

    case map do
      %{^key => value} when is_map(value) -> Map.put(map, key, fun.(value))
      _missing -> map
    end
  end

  defp entries(map, key) do
    case Core.map_value(map, key) do
      entries when is_map(entries) -> Enum.sort_by(entries, fn {id, _value} -> to_string(id) end)
      _missing -> []
    end
  end

  defp entry(map, name) when is_map(map),
    do: Enum.find_value(map, fn {key, value} -> if to_string(key) == name, do: value end)

  defp entry(_map, _name), do: nil

  defp name?(name), do: is_binary(name) or (is_atom(name) and name not in [nil, true, false])
end
