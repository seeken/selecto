defmodule Selecto.PhysicalSchema.DomainReader do
  @moduledoc false

  # Reads what a domain says about tables. A "relation" is a domain's `source`
  # or one of its `schemas`; both have the same shape. Domains may use atom keys
  # (authored) or string keys (decoded JSON).

  import Selecto.PhysicalSchema.Error, only: [error: 2, error: 3]

  @doc "Reads an atom key, or the string of the same name."
  def get(map, key) do
    case map do
      %{^key => value} -> value
      _ -> Map.get(map, Atom.to_string(key))
    end
  end

  @doc """
  Pairs each domain with its id, in order. `fallback` is called with the domain
  and its position when a listed domain carries no id.
  """
  def index(domains, _fallback) when is_map(domains) do
    domains
    |> Enum.map(fn {id, domain} -> {to_string(id), domain} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> check()
  end

  def index(domains, fallback) when is_list(domains) do
    domains
    |> Enum.with_index()
    |> Enum.map(fn
      {{id, domain}, _index} -> {to_string(id), domain}
      {domain, index} -> {id(domain) || fallback.(domain, index), domain}
    end)
    |> check()
  end

  def index(_domains, _fallback), do: error(:invalid_domain, "domains must be a map or a list")

  defp id(domain) when is_map(domain) do
    case get(domain, :id) do
      nil -> nil
      id -> to_string(id)
    end
  end

  defp id(_domain), do: nil

  defp check(pairs) do
    ids = Enum.map(pairs, &elem(&1, 0))
    invalid = Enum.find(pairs, fn {id, domain} -> is_nil(id) or not valid?(domain) end)

    cond do
      invalid ->
        error(:invalid_domain, "a domain needs an id and a source with fields and columns", %{
          domain: elem(invalid, 0)
        })

      ids != Enum.uniq(ids) ->
        error(:duplicate_domain, "domain ids must be unique", %{domains: ids -- Enum.uniq(ids)})

      true ->
        {:ok, pairs}
    end
  end

  defp valid?(domain) when is_map(domain) do
    case get(domain, :source) do
      source when is_map(source) ->
        is_list(get(source, :fields)) and is_map(get(source, :columns)) and
          not is_nil(source_table(source))

      _other ->
        false
    end
  end

  defp valid?(_domain), do: false

  @doc "The joined schemas that name a table, as `{key, relation}` sorted by key."
  def schemas(domain) do
    for {key, relation} <- entries(get(domain, :schemas)),
        is_map(relation),
        source_table(relation),
        do: {key, relation}
  end

  @doc "A relation's associations, sorted by name."
  def associations(relation) do
    for {_name, association} <- entries(get(relation, :associations)),
        is_map(association),
        do: association
  end

  defp entries(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), value} end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp entries(_other), do: []

  def source_table(relation), do: name(get(relation, :source_table))
  def source_schema(relation), do: name(get(relation, :source_schema))

  @doc "A scalar name as a string; `nil` for anything else."
  def name(value) when value in [nil, "", true, false], do: nil
  def name(value) when is_atom(value), do: Atom.to_string(value)
  def name(value) when is_binary(value), do: value
  def name(_value), do: nil

  @doc "Every field a relation declares. Without a `fields` list, its columns."
  def declared_fields(relation) do
    case get(relation, :fields) do
      fields when is_list(fields) -> fields |> Enum.map(&to_string/1) |> Enum.uniq()
      _none -> relation |> get(:columns) |> entries() |> Enum.map(&elem(&1, 0))
    end
  end

  @doc "The fields a relation reads from its table: all but the computed ones."
  def fields(relation) do
    computed =
      for {name, column} <- entries(get(relation, :columns)),
          is_map(column),
          not is_nil(get(column, :computed)),
          do: name

    declared_fields(relation) -- computed
  end

  @doc "The column metadata of a field, or an empty map."
  def column(relation, field) do
    case List.keyfind(entries(get(relation, :columns)), field, 0) do
      {_name, column} when is_map(column) -> column
      _other -> %{}
    end
  end

  @doc "The declared type of a declared field, or `nil`."
  def type(relation, field) do
    if field in declared_fields(relation), do: relation |> column(field) |> get(:type)
  end

  def tenant_field(relation), do: name(get(relation, :tenant_field))

  @doc "The tenant field of a domain's root, declared on its source or its writes."
  def root_tenant_field(domain) do
    tenant_field(get(domain, :source)) ||
      [:writes, :scope, :tenant, :field]
      |> Enum.reduce_while(domain, fn key, value ->
        if is_map(value), do: {:cont, get(value, key)}, else: {:halt, nil}
      end)
      |> name()
  end
end
