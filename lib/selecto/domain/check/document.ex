defmodule Selecto.Domain.Check.Document do
  @moduledoc false
  # What the walk over the tenant paths reads of a domain, with the string keys of a JSON
  # document, also for a domain written in Elixir. One that is a document stays as it is.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.SchemaV2

  @doc false
  @spec build(term()) :: map()
  def build(domain) when is_map(domain) and not is_struct(domain) do
    domain = SelectoUpdato.DomainInput.canonical_domain(domain)
    plain = plain(domain)

    plain
    # In Elixir, `schema_version: 2` does not say that it is a version 2 document.
    |> then(&if(SchemaV2.document?(domain), do: &1, else: Map.delete(&1, "schema_version")))
    |> Map.merge(%{
      "source" => relation(plain["source"]),
      "schemas" => registry(plain["schemas"], &relation/1),
      "writes" => writes(plain["writes"]),
      "tenant" => plain(plain["tenant"]),
      "query_members" => registry(plain["query_members"], &registry(&1, fn m -> plain(m) end))
    })
    |> with_custom_joins(:source, plain["joins"], ["joins"])
  end

  def build(_domain), do: %{}

  @doc false
  # A JSON document with the tables of its joins that are no associations.
  @spec with_joins(map()) :: map()
  def with_joins(document) do
    if custom?(document["joins"]),
      do: with_custom_joins(relations(document), :source, document["joins"], ["joins"]),
      else: document
  end

  defp custom?(joins) do
    Enum.any?(object(joins), fn {_name, join} ->
      object(join)["non_assoc"] == true or custom?(object(join)["joins"])
    end)
  end

  defp relations(document) do
    Map.merge(document, %{
      "source" => associations(document["source"]),
      "schemas" => registry(document["schemas"], &associations/1)
    })
  end

  defp associations(relation) do
    relation = object(relation)
    Map.put(relation, "associations", registry(relation["associations"], &object/1))
  end

  defp relation(relation) do
    relation = plain(relation)
    tenant = name(relation["tenant_field"])

    columns =
      for {name, column} <- object(relation["columns"]),
          do: {to_string(name), column(column)}

    columns = if tenant, do: [{tenant, %{}} | columns], else: columns

    Map.merge(relation, %{
      "source_table" => relation["source_table"] || relation["table"],
      "columns" => Map.new(columns),
      "associations" => registry(relation["associations"], &association/1)
    })
  end

  defp column(column) do
    column = Map.take(plain(column), ["type", "write"])
    if column["write"], do: Map.update!(column, "write", &plain/1), else: column
  end

  defp association(association) do
    bridge = Core.map_value(association, :join_through)
    association = plain(association)
    through = plain(association["through"])

    association =
      if association["write"],
        do: Map.update!(association, "write", &relationship/1),
        else: association

    cond do
      through != %{} -> Map.put(association, "through", through)
      bridge -> many_to_many(association, bridge)
      # A list names associations of the tables on the way, each judged at its own place.
      true -> Map.delete(association, "through")
    end
  end

  # `Selecto.Schema.Join.through_association!/2` reads the same declaration.
  defp many_to_many(association, bridge) do
    bridge =
      if is_atom(bridge) and function_exported?(bridge, :__schema__, 1),
        do: bridge.__schema__(:source),
        else: scalar(bridge)

    {owner_fk, owner_key} =
      case association["join_keys"] do
        [{owner_fk, owner_key} | _rest] -> {scalar(owner_fk), scalar(owner_key)}
        _none -> {nil, nil}
      end

    through =
      association
      |> Map.take(["source_scope_key", "through_scope_key"])
      |> Map.merge(%{"table" => bridge, "owner_key" => owner_fk})

    Map.merge(association, %{"owner_key" => owner_key, "through" => through})
  end

  # A join with `non_assoc: true` leads to a table without an association. It is judged as
  # one, at its own place, if a schema describes the table.
  defp with_custom_joins(document, id, joins, place) do
    parent = if id == :source, do: ["source"], else: ["schemas", id]
    associations = parent ++ ["associations"]

    for {name, join} <- plain(joins), join = plain(join), reduce: document do
      document ->
        custom? = join["non_assoc"] == true
        path = place ++ [name]

        target =
          if custom?,
            do: join["target_schema"] || described(document, join["source"] || name),
            else: get_in(document, associations ++ [name, "queryable"])

        document =
          if custom?,
            do: put_in(document, associations ++ [path], %{"queryable" => target, at: path}),
            else: document

        if is_map(document["schemas"][target]),
          do: with_custom_joins(document, target, join["joins"], path ++ ["joins"]),
          else: document
    end
  end

  defp described(document, table) do
    Enum.find_value(document["schemas"], fn {id, schema} ->
      if schema["source_table"] == table, do: id
    end)
  end

  defp relationship(relationship) do
    relationship = plain(relationship)

    relationship =
      if is_map(relationship["write"]),
        do: Map.update!(relationship, "write", &plain/1),
        else: relationship

    if is_map(relationship["domain"]),
      do: Map.update!(relationship, "domain", &build/1),
      else: relationship
  end

  defp writes(writes) do
    writes = plain(writes)
    constraints = plain(writes["constraints"])

    foreign_keys =
      registry(constraints["foreign_keys"], fn key ->
        key |> plain() |> then(&Map.put(&1, "references", plain(&1["references"])))
      end)

    scopes =
      for key <- ["scope", "scopes"], writes[key] != nil, into: %{} do
        scope = plain(writes[key])
        {key, Map.put(scope, "tenant", plain(scope["tenant"]))}
      end

    writes
    |> Map.merge(scopes)
    |> Map.merge(%{
      "constraints" => Map.put(constraints, "foreign_keys", foreign_keys),
      "fields" => registry(writes["fields"], &plain/1),
      "operations" => registry(writes["operations"], &plain/1),
      "relationships" => registry(writes["relationships"], &relationship/1)
    })
  end

  defp registry(registry, convert),
    do: registry |> plain() |> Map.new(fn {name, entry} -> {name, convert.(entry)} end)

  # With string keys, and names in place of atoms. An atom key wins, as everywhere.
  defp plain(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.sort_by(fn {key, _value} -> is_atom(key) end)
    |> Map.new(fn {key, value} ->
      {if(is_binary(key) or is_atom(key), do: to_string(key), else: inspect(key)), scalar(value)}
    end)
  end

  defp plain(_other), do: %{}

  defp scalar(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp scalar(value) when is_list(value), do: Enum.map(value, &scalar/1)
  defp scalar(value), do: value

  # `false` as a tenant field says that there is none.
  defp name(name) when is_binary(name) and name != "", do: name
  defp name(_name), do: nil

  defp object(value) when is_map(value) and not is_struct(value), do: value
  defp object(_value), do: %{}
end
