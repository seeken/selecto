defmodule Selecto.Domain.Contract.Shared.Core do
  @moduledoc false

  alias Selecto.Domain.Shared.JoinAliases

  use Selecto.Domain.Constants
  def relation_field_ref(:source, field), do: field
  def relation_field_ref(relation_id, field), do: "#{field_id(relation_id)}.#{field_id(field)}"

  def field_index(source, schemas, projection, joins \\ %{}) do
    aliases =
      JoinAliases.index(%{source: source, schemas: schemas, joins: joins})

    source_fields =
      source
      |> relation_fields()
      |> MapSet.new()

    schema_fields =
      if is_map(schemas) do
        Enum.flat_map(schemas, fn {schema_id, schema} ->
          schema
          |> relation_fields()
          |> Enum.map(&"#{field_id(schema_id)}.#{&1}")
          |> Enum.reject(&JoinAliases.claimed_field?(aliases, &1))
        end)
      else
        []
      end

    custom_fields =
      projection
      |> map_value(:custom_columns)
      |> case do
        custom_columns when is_map(custom_columns) ->
          custom_columns
          |> Enum.map(fn {field, _} -> field_id(field) end)
          |> Enum.reject(&JoinAliases.claimed_field?(aliases, &1))

        _ ->
          []
      end

    source_fields
    |> MapSet.union(MapSet.new(schema_fields))
    |> MapSet.union(MapSet.new(join_alias_fields(aliases)))
    |> MapSet.union(MapSet.new(custom_fields))
  end

  defp join_alias_fields(aliases) do
    fields = Enum.map(JoinAliases.field_columns(aliases), & &1.field)

    joins = aliases |> JoinAliases.namespaces() |> Map.values() |> List.flatten()
    ids = Enum.frequencies_by(joins, &field_id(&1.id))

    # A dimension's display column is named after the id of its join.
    display =
      for %{join_path: path} = join <- joins,
          map_value(join.config, :type) in [:star_dimension, "star_dimension"],
          non_empty_atom_or_string?(map_value(join.config, :display_field)),
          id = field_id(join.id),
          name <- [Enum.join(path, ".") | if(ids[id] == 1, do: [id], else: [])],
          uniq: true,
          do: name <> "_display"

    fields ++ display
  end

  def relation_fields(relation) when is_map(relation) do
    fields =
      case map_value(relation, :fields) do
        fields when is_list(fields) -> fields
        _ -> []
      end

    columns =
      case map_value(relation, :columns) do
        columns when is_map(columns) -> Map.keys(columns)
        _ -> []
      end

    Enum.map(fields ++ columns, &field_id/1)
  end

  def relation_fields(_relation), do: []

  # `field in relation_fields(relation)` for one field id. A declared column is
  # found by its key, without building the list.
  def relation_field?(relation, field) when is_binary(field) do
    match?({:ok, _column}, fetch_key(map_value(relation, :columns), field)) or
      field in relation_fields(relation)
  end

  # Query-library paths may follow declared associations without a join entry.
  # Resolve only submitted paths, so cyclic schema graphs never need expansion.
  def library_field_index(fields, source, schemas),
    do: %{library_fields: fields, source: source, schemas: schemas}

  def known_field?(%{library_fields: fields, source: source, schemas: schemas}, field)
      when is_atom(field) or is_binary(field) do
    field = field_id(field)

    MapSet.member?(fields, field) or
      library_path?(source, source, schemas, String.split(field, "."))
  end

  def known_field?(_field_index, field) when not (is_atom(field) or is_binary(field)), do: true
  def known_field?(field_index, field), do: MapSet.member?(field_index, field_id(field))

  defp library_path?(relation, _source, _schemas, [field]),
    do: field in relation_fields(relation)

  defp library_path?(relation, source, schemas, [association | rest]) when is_map(relation) do
    spec = named_value(map_value(relation, :associations), association)
    target = if is_map(spec), do: map_value(spec, :queryable)
    next = if target in [:source, "source"], do: source, else: named_value(schemas, target)
    is_map(next) and library_path?(next, source, schemas, rest)
  end

  defp library_path?(_relation, _source, _schemas, _path), do: false

  defp named_value(map, name) when is_map(map) and (is_binary(name) or is_atom(name)) do
    Enum.find_value(map, fn {key, value} -> if field_id(key) == field_id(name), do: value end)
  end

  defp named_value(_map, _name), do: nil

  def field_in_list?(fields, field) do
    field_id = field_id(field)
    Enum.any?(fields, &(field_id(&1) == field_id))
  end

  def field_ref?(field), do: is_atom(field) or is_binary(field)

  def valid_choice_source_path?(path), do: valid_static_source_path?(path)

  def valid_static_source_path?(path) when is_atom(path), do: not is_nil(path)

  def valid_static_source_path?(path) when is_binary(path) do
    trimmed_path = String.trim(path)

    trimmed_path != "" and not String.starts_with?(trimmed_path, ".") and
      not String.ends_with?(trimmed_path, ".") and not String.contains?(trimmed_path, "..")
  end

  def valid_static_source_path?(_path), do: false

  def enum_value?(value, allowed) when is_atom(value), do: value in allowed

  def enum_value?(value, allowed) when is_binary(value) do
    Enum.any?(allowed, &(Atom.to_string(&1) == value))
  end

  def enum_value?(_value, _allowed), do: false

  def non_empty_atom_or_string?(value) when is_atom(value), do: not is_nil(value)

  def non_empty_atom_or_string?(value) when is_binary(value), do: String.trim(value) != ""

  def non_empty_atom_or_string?(_value), do: false

  def non_empty_string?(value) when is_binary(value), do: String.trim(value) != ""

  def non_empty_string?(_value), do: false

  def valid_arity?(fun, arities) when is_function(fun) do
    Enum.any?(arities, &is_function(fun, &1))
  end

  def valid_arity?(_value, _arities), do: false

  def fetch_map_value(map, key) when is_map(map) and is_atom(key) do
    cond do
      Map.has_key?(map, key) ->
        Map.get(map, key)

      Map.has_key?(map, Atom.to_string(key)) ->
        Map.get(map, Atom.to_string(key))

      true ->
        :__missing__
    end
  end

  def fetch_map_value(map, key) when is_map(map) do
    Map.get(map, key, :__missing__)
  end

  def fetch_map_value(_map, _key), do: :__missing__

  def map_value(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  def map_value(_map, _key), do: nil

  def has_key?(map, key) when is_map(map) and is_atom(key) do
    Map.has_key?(map, key) or Map.has_key?(map, Atom.to_string(key))
  end

  def has_key?(map, key) when is_map(map), do: Map.has_key?(map, key)
  def has_key?(_map, _key), do: false

  def fetch_key(map, key) when is_map(map) do
    cond do
      Map.has_key?(map, key) ->
        {:ok, Map.fetch!(map, key)}

      is_atom(key) and Map.has_key?(map, Atom.to_string(key)) ->
        {:ok, Map.fetch!(map, Atom.to_string(key))}

      is_binary(key) ->
        atom_key = safe_existing_atom(key)

        if not is_nil(atom_key) and Map.has_key?(map, atom_key) do
          {:ok, Map.fetch!(map, atom_key)}
        else
          :error
        end

      true ->
        :error
    end
  end

  def fetch_key(_map, _key), do: :error

  def safe_existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  # Document values may be containers. Never invoke String.Chars on those:
  # validators must reject the declaration through their ordinary error path.
  def scalar_string(value) when is_binary(value), do: value
  def scalar_string(value) when is_atom(value) or is_number(value), do: to_string(value)
  def scalar_string(_value), do: nil

  def field_id(field) when is_atom(field), do: Atom.to_string(field)
  def field_id(field) when is_binary(field), do: field
  def field_id(field), do: inspect(field)

  def error(code, path, message, attrs \\ []) do
    attrs
    |> Enum.into(%{})
    |> Map.merge(%{
      code: code,
      path: path,
      message: message
    })
  end

  def value_type(value) when is_map(value), do: :map
  def value_type(value) when is_list(value), do: :list
  def value_type(value) when is_binary(value), do: :string
  def value_type(value) when is_atom(value), do: :atom
  def value_type(value) when is_integer(value), do: :integer
  def value_type(value) when is_float(value), do: :float
  def value_type(value) when is_tuple(value), do: :tuple
  def value_type(value) when is_function(value), do: :function
  def value_type(_value), do: :term
end
