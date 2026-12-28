defmodule Selecto.Domain.ContractExport do
  @moduledoc false

  # `Selecto.Domain.contract_json/1` and `Selecto.Domain.contract_keys/0`
  # (certification profile domain_contract_export, specification 4.1.0).
  # Additive: parsing, validation and fingerprints are unchanged.

  alias Selecto.Domain
  alias Selecto.Domain.Diagnostics
  alias Selecto.Domain.SharedTables
  alias Selecto.Domain.V3.JSONSchema

  @column_flags ~w(hidden internal redacted nullable selectable filterable sortable groupable
                   detail_selectable query_filterable aggregatable)
  @tenant_aliases ~w(tenant_required require_tenant)
  @write_operation_flags ~w(enabled bulk require_filter)
  @write_field_flags ~w(insertable updatable required write_once)
  @write_relationship_flags ~w(writable delete_missing required cascade_delete cascade_update)
  @editor_field_flags ~w(required nullable readonly)

  @spec contract_keys() :: %{atom() => [String.t()]}
  def contract_keys do
    schema = JSONSchema.schema("domain.v3.schema.json") || %{}
    defs = Map.get(schema, "$defs", %{})
    top = schema |> Map.get("properties", %{}) |> Map.keys() |> Enum.sort()
    table = defs |> get_in(["table", "properties"]) |> sorted_keys()
    assoc = defs |> get_in(["association", "properties"]) |> sorted_keys()
    through = defs |> get_in(["through", "properties"]) |> sorted_keys()

    join_types =
      defs |> get_in(["association", "properties", "join", "enum"]) || ~w(left inner right full)

    %{
      top_level: top,
      source: table,
      relation: table,
      association: assoc,
      join: assoc,
      through: through,
      join_types: join_types
    }
  end

  defp sorted_keys(map) when is_map(map), do: map |> Map.keys() |> Enum.sort()
  defp sorted_keys(_), do: []

  @spec contract_json(map()) :: {:ok, map()} | {:error, Diagnostics.t()}
  def contract_json(%Selecto{domain: %{v3_document: v3}}) when is_map(v3),
    do: contract_json(v3)

  def contract_json(%Selecto{domain: domain, config: config}) when is_map(domain),
    do: domain |> SharedTables.put_word(config[:shared_words] || []) |> contract_json()

  def contract_json(%{v3_document: v3}) when is_map(v3),
    do: contract_json(v3)

  def contract_json(domain) when is_map(domain) and not is_struct(domain) do
    domain = Map.delete(domain, :shared_schemas)

    with :ok <- unambiguous(domain, []),
         {:ok, authored} <- json(domain),
         {:ok, normalized, _diagnostics} <- Domain.validate(authored),
         {:ok, canonical} <- json(normalized.domain) do
      {:ok, canonical}
    end
  end

  def contract_json(_domain),
    do: refuse(:invalid_domain, [], "Selecto domains must be maps or a configured Selecto")

  # ------------------------------------------------------------------ JSON form

  # An object naming a key both as an atom and as a string has no single JSON
  # form; it is refused rather than resolved.
  defp unambiguous(value, path) when is_map(value) and not is_struct(value) do
    names = Enum.map(Map.keys(value), &name_of/1)

    if length(names) == length(Enum.uniq(names)) do
      Enum.reduce_while(value, :ok, fn {key, member}, :ok ->
        continue_unambiguous(unambiguous(member, [name_of(key) | path]))
      end)
    else
      refuse(:ambiguous_domain_keys, Enum.reverse(path), "an object names a key twice")
    end
  end

  defp unambiguous(value, path) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {item, index}, :ok ->
      case unambiguous(item, [index | path]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp unambiguous(_value, _path), do: :ok

  defp continue_unambiguous(:ok), do: {:cont, :ok}
  defp continue_unambiguous(error), do: {:halt, error}

  defp name_of(key) when is_atom(key), do: Atom.to_string(key)
  defp name_of(key), do: key

  # String keys; atoms (other than nil and booleans) become strings, tuples
  # arrays. Numbers, strings, booleans and null keep their JSON types.
  defp json(value) do
    {:ok, to_json(value, [])}
  catch
    {:contract_json, code, path, message} -> refuse(code, Enum.reverse(path), message)
  end

  defp to_json(value, _path) when is_nil(value) or is_boolean(value), do: value
  defp to_json(value, _path) when is_binary(value) or is_number(value), do: value
  defp to_json(value, _path) when is_atom(value), do: Atom.to_string(value)
  defp to_json(%Date{} = value, _path), do: Date.to_iso8601(value)
  defp to_json(%Time{} = value, _path), do: Time.to_iso8601(value)
  defp to_json(%NaiveDateTime{} = value, _path), do: NaiveDateTime.to_iso8601(value)
  defp to_json(%DateTime{} = value, _path), do: DateTime.to_iso8601(value)

  defp to_json(value, path) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.map(fn {item, index} -> to_json(item, [index | path]) end)
  end

  defp to_json(value, path) when is_tuple(value), do: to_json(Tuple.to_list(value), path)

  defp to_json(value, path) when is_map(value) and not is_struct(value) do
    value
    # The normalizer writes atom keys (schema_version) into string-keyed
    # documents; its value is the canonical one, so atom keys convert last.
    |> Enum.sort_by(fn {key, _member} -> is_atom(key) end)
    |> Enum.reduce(%{}, fn {key, member}, acc ->
      name = key_name(key, path)
      Map.put(acc, name, to_json(member, [name | path]))
    end)
  end

  defp to_json(value, path) do
    throw(
      {:contract_json, :invalid_contract_value, path,
       "contract value #{inspect(value)} is not JSON data"}
    )
  end

  defp key_name(key, _path) when is_binary(key), do: key
  defp key_name(key, _path) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)

  defp key_name(key, path) do
    throw(
      {:contract_json, :invalid_contract_value, path,
       "contract object key #{inspect(key)} is not a string"}
    )
  end

  defp refuse(code, path, message) do
    {:error, Diagnostics.new(errors: [%{code: code, path: path, message: message}])}
  end

  # ------------------------------------------------------------------ flags

  # JSON booleans at the flag positions of docs/domain_contract_export.md;
  # everything else is data and keeps its JSON type.
  @doc false
  @spec flags(term()) :: term()
  def flags(contract) when is_map(contract) do
    contract
    |> tenant_aliases()
    |> booleans(@tenant_aliases)
    |> update("source", &relation_flags/1)
    |> update("schemas", &each_value(&1, fn relation -> relation_flags(relation) end))
    |> update("columns", &each_value(&1, fn column -> booleans(column, @column_flags) end))
    |> update("components", &component_flags/1)
    |> update(
      "co_domains",
      &each_value(&1, fn co -> update(co, "search", fn s -> booleans(s, ["rank"]) end) end)
    )
    |> update("actions", &each_value(&1, fn action -> action_flags(action) end))
    |> update("detail_actions", &each_value(&1, fn action -> detail_action_flags(action) end))
    |> update("editors", &each_value(&1, fn editor -> editor_flags(editor) end))
    |> update("writes", &write_flags/1)
  end

  def flags(contract), do: contract

  # The engine coalesces the tenant aliases before its truth test; an absent
  # (null) alias beside a present one takes that one's value, so the export
  # never manufactures a conflict.
  defp tenant_aliases(contract) do
    value =
      case {contract["tenant_required"], contract["require_tenant"]} do
        {nil, nil} -> false
        {nil, other} -> other
        {value, _other} -> value
      end

    Enum.reduce(@tenant_aliases, contract, fn key, acc ->
      if Map.has_key?(acc, key) and is_nil(acc[key]), do: Map.put(acc, key, value), else: acc
    end)
  end

  defp relation_flags(relation) do
    relation
    |> update("columns", &each_value(&1, fn column -> booleans(column, @column_flags) end))
    |> update(
      "associations",
      &each_value(&1, fn association -> association_flags(association) end)
    )
  end

  # Each `conditions[]` entry's `open` (domain_contract_export 1.5.0).
  defp association_flags(association) do
    update(association, "conditions", fn
      conditions when is_list(conditions) -> Enum.map(conditions, &booleans(&1, ["open"]))
      conditions -> conditions
    end)
  end

  defp component_flags(components) do
    components
    |> booleans(["query_params"])
    |> update(
      "filter_choices",
      &each_value(&1, fn choice -> booleans(choice, ["picker_hidden"]) end)
    )
  end

  defp action_flags(action) do
    action
    |> booleans(["prerequisite_column"])
    |> update("inputs", fn
      inputs when is_list(inputs) -> Enum.map(inputs, &booleans(&1, ["required"]))
      inputs -> each_value(inputs, &booleans(&1, ["required"]))
    end)
  end

  defp detail_action_flags(action),
    do: update(action, "payload", &booleans(&1, ["navigation_enabled"]))

  defp editor_flags(editor) do
    update(editor, "fields", fn
      fields when is_list(fields) -> Enum.map(fields, &booleans(&1, @editor_field_flags))
      fields -> fields
    end)
  end

  defp write_flags(writes) do
    writes
    |> update("operations", &each_value(&1, fn op -> booleans(op, @write_operation_flags) end))
    |> update("fields", &each_value(&1, fn field -> booleans(field, @write_field_flags) end))
    |> update("relationships", &each_value(&1, fn rel -> relationship_flags(rel) end))
  end

  defp relationship_flags(relationship) do
    relationship
    |> booleans(@write_relationship_flags)
    |> update("domain", &flags/1)
  end

  defp booleans(object, keys) when is_map(object) do
    Enum.reduce(keys, object, fn key, acc ->
      case Map.fetch(acc, key) do
        {:ok, value} -> Map.put(acc, key, truthy?(value))
        :error -> acc
      end
    end)
  end

  defp booleans(value, _keys), do: value

  @doc false
  # The portable truth test of a flag written as JSON: false, null, 0, "" and
  # "0" are false; every other value is true.
  @spec truthy?(term()) :: boolean()
  def truthy?(value) when value in [nil, false, ""], do: false
  def truthy?(value) when is_number(value), do: value != 0
  def truthy?("0"), do: false
  def truthy?(_value), do: true

  @doc false
  @spec flag(term(), atom(), boolean()) :: boolean()
  def flag(map, key, default) when is_map(map) and is_atom(key) do
    case Map.get(map, key, Map.get(map, Atom.to_string(key))) do
      nil -> default
      value -> truthy?(value)
    end
  end

  def flag(_map, _key, default), do: default

  @doc false
  def redacted_fields(relation) when is_map(relation) do
    fields = List.wrap(field(relation, :fields) || [])
    columns = field(relation, :columns)
    names = fields ++ if(is_map(columns), do: Map.keys(columns), else: [])

    # A name listed as a string beside atom fields (or the reverse) is that field.
    listed =
      for name <- List.wrap(field(relation, :redact_fields) || []) do
        Enum.find(names, name, &same_name?(&1, name))
      end

    flagged =
      if is_map(columns) do
        for {name, column} <- columns, is_map(column), withheld?(column) do
          Enum.find(fields, name, &(to_string(&1) == to_string(name)))
        end
        |> Enum.sort_by(&to_string/1)
      else
        []
      end

    Enum.uniq(listed ++ flagged)
  end

  def redacted_fields(_relation), do: []

  # `internal` closes a computed column to the callers of an interface only: its author
  # wrote what it tells, and the host reads it, as for the rows that an action may take.
  defp withheld?(column) do
    if is_nil(field(column, :computed)),
      do: withheld_mark?(column),
      else: withheld_mark?(Map.drop(column, [:internal, "internal"]))
  end

  @doc false
  # Whether a column has a mark that withholds it.
  @spec withheld_mark?(term()) :: boolean()
  def withheld_mark?(column),
    do: Enum.any?([:hidden, :internal, :redacted], &flag(column, &1, false))

  defp same_name?(left, right)
       when (is_atom(left) or is_binary(left)) and (is_atom(right) or is_binary(right)),
       do: to_string(left) == to_string(right)

  defp same_name?(left, right), do: left == right

  @doc false
  # The fields a relation lists without those it withholds, in either spelling.
  @spec public_fields(map()) :: [atom() | String.t()]
  def public_fields(relation) do
    withheld = redacted_fields(relation)

    relation
    |> field(:fields)
    |> List.wrap()
    |> Enum.reject(fn name -> Enum.any?(withheld, &same_name?(&1, name)) end)
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp update(object, key, fun) when is_map(object) do
    case Map.fetch(object, key) do
      {:ok, value} -> Map.put(object, key, fun.(value))
      :error -> object
    end
  end

  defp update(object, _key, _fun), do: object

  defp each_value(object, fun) when is_map(object),
    do: Map.new(object, fn {key, value} -> {key, fun.(value)} end)

  defp each_value(object, _fun), do: object
end
