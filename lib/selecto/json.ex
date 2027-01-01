defmodule Selecto.Json do
  @moduledoc """
  Portable structured-JSON field paths and query intent.

  Core parses domain paths and schema evidence. The configured adapter dialect
  owns native extraction, containment, existence, and array-membership SQL.
  """

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Dialect.Json.{ArrayContains, ArrayContainsAll, Contains, Extraction, KeyExists}

  @json_types [:json, :jsonb]

  @doc """
  Parses a dot path into a `:json` or `:jsonb` column, or returns a regular field
  reference. A path that starts with the name of a join is one of the join's fields,
  also where a JSON column has the same name.
  """
  def parse_field_reference(field, %{has_json_columns?: false}) when is_binary(field),
    do: {:regular, field}

  def parse_field_reference(field, domain) when is_binary(field) do
    case :binary.split(field, ".") do
      [first, rest] ->
        columns = Map.get(domain, :columns, %{})

        case Map.get(columns, first) || Map.get(columns, safe_existing_atom(first)) do
          %{type: type} when type in @json_types ->
            if join?(domain, first),
              do: {:regular, field},
              else: {:json_path, first, :binary.split(rest, ".", [:global])}

          _ ->
            {:regular, field}
        end

      _ ->
        {:regular, field}
    end
  end

  def parse_field_reference(field, _domain), do: {:regular, field}

  defp join?(domain, name) do
    joins = Map.get(domain, :joins) || %{}
    is_map_key(joins, name) or is_map_key(joins, safe_existing_atom(name))
  end

  @doc "Returns nested schema evidence for a JSON path."
  def get_path_schema(domain, column, path) when is_list(path) do
    columns = Map.get(domain, :columns, %{})

    case Map.get(columns, column) || Map.get(columns, safe_existing_atom(column)) do
      %{type: type, schema: schema} when type in @json_types -> traverse_schema(schema, path)
      _ -> nil
    end
  end

  @leaf_types ~w(integer decimal float boolean date datetime naive_datetime utc_datetime)a
  @leaf_names Map.new(@leaf_types, &{Atom.to_string(&1), &1})

  @doc false
  # The declared type of the scalar at a path, when it is compared as that type
  # and not as text. A `:datetime` may have an offset, as a `:utc_datetime` does.
  @spec path_type(map(), term(), [term()]) :: atom() | nil
  def path_type(domain, column, path) do
    type =
      case get_path_schema(domain, column, path) do
        schema when is_map(schema) -> key(schema, :type)
        _unknown -> nil
      end

    case Map.get(@leaf_names, type, type) do
      :datetime -> :utc_datetime
      type when type in @leaf_types -> type
      _other -> nil
    end
  end

  @doc "Renders a JSON path extraction through the configured adapter dialect."
  def build_extraction(column, path, opts \\ []) do
    fragment = %Extraction{
      column: to_string(column),
      path: normalize_path_segments(path),
      as_text: Keyword.get(opts, :as_text, true),
      cast: Keyword.get(opts, :cast),
      table_alias: normalize_alias(Keyword.get(opts, :table_alias))
    }

    render!(:render_json_extraction, fragment, opts)
  end

  @doc "Renders JSON containment through the configured adapter dialect."
  def build_contains(column, value, opts \\ []) do
    render!(
      :render_json_contains,
      %Contains{
        column: to_string(column),
        value: value,
        table_alias: normalize_alias(Keyword.get(opts, :table_alias))
      },
      opts
    )
  end

  @doc "Renders JSON key/path existence through the configured adapter dialect."
  def build_key_exists(column, key_or_path, opts \\ []) do
    render!(
      :render_json_key_exists,
      %KeyExists{
        column: to_string(column),
        path: normalize_path_segments(key_or_path),
        table_alias: normalize_alias(Keyword.get(opts, :table_alias))
      },
      opts
    )
  end

  @doc "Renders JSON-array membership through the configured adapter dialect."
  def build_array_contains(column, path, value, opts \\ []) do
    render!(
      :render_json_array_contains,
      %ArrayContains{
        column: to_string(column),
        path: normalize_path_segments(path),
        value: value,
        table_alias: normalize_alias(Keyword.get(opts, :table_alias))
      },
      opts
    )
  end

  @doc "Renders all-values JSON-array membership through the configured adapter dialect."
  def build_array_contains_all(column, path, values, opts \\ []) when is_list(values) do
    render!(
      :render_json_array_contains_all,
      %ArrayContainsAll{
        column: to_string(column),
        path: normalize_path_segments(path),
        values: values,
        table_alias: normalize_alias(Keyword.get(opts, :table_alias))
      },
      opts
    )
  end

  @doc "Maps a portable JSON schema leaf type to a portable cast intent."
  def cast_for_type(type)
      when type in [
             :integer,
             :decimal,
             :float,
             :boolean,
             :date,
             :datetime,
             :utc_datetime
           ],
      do: type

  def cast_for_type(:naive_datetime), do: :datetime
  def cast_for_type(_type), do: nil

  @doc false
  def column?(%{type: type}), do: type in @json_types
  def column?(_other), do: false

  @doc "Returns whether a domain column is declared as portable JSON."
  def json_column?(domain, column) do
    columns = Map.get(domain, :columns, %{})

    case Map.get(columns, column) || Map.get(columns, safe_existing_atom(column)) do
      %{type: type} when type in @json_types -> true
      _ -> false
    end
  end

  defp render!(callback, fragment, opts) do
    adapter = Keyword.get(opts, :adapter)

    case Selecto.DialectSupport.render_json(adapter, callback, fragment, %{adapter: adapter}) do
      {:ok, sql} ->
        # Keep bound value markers intact until the complete query is finalized.
        # Existing marker-free convenience results remain binary-compatible.
        if contains_params?(sql), do: sql, else: IO.iodata_to_binary(sql)

      {:error, %Selecto.Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        raise ArgumentError, "adapter JSON rendering failed: #{inspect(reason)}"
    end
  end

  defp contains_params?({:param, _value}), do: true

  defp contains_params?(fragments) when is_list(fragments),
    do: Enum.any?(fragments, &contains_params?/1)

  defp contains_params?(_fragment), do: false

  defp traverse_schema(schema, []) when is_map(schema), do: schema

  defp traverse_schema(schema, [key | rest]) when is_map(schema) do
    field = Map.get(schema, key) || Map.get(schema, safe_existing_atom(key))

    case {key(field, :type), rest} do
      {type, _rest} when type in [:object, "object"] ->
        traverse_schema(key(field, :schema), rest)

      {type, [_ | _]} when type in [:array, "array"] ->
        items = key(field, :items)

        if key(items, :type) in [:object, "object"],
          do: traverse_schema(key(items, :schema), rest)

      {_type, []} ->
        field

      _ ->
        nil
    end
  end

  defp traverse_schema(_schema, _path), do: nil

  # A domain written in Elixir names these by atom, one read from JSON by text.
  defp key(map, name) when is_map(map), do: Map.get(map, name) || Map.get(map, to_string(name))
  defp key(_other, _name), do: nil

  defp normalize_path_segments(path) when is_binary(path) do
    path
    |> String.replace_prefix("$.", "")
    |> String.split(~r/[\.\[\]]/, trim: true)
  end

  defp normalize_path_segments(path) when is_list(path), do: Enum.map(path, &to_string/1)
  defp normalize_path_segments(path), do: [to_string(path)]

  defp normalize_alias(nil), do: nil
  defp normalize_alias(value), do: to_string(value)

  defp safe_existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  defp safe_existing_atom(_value), do: nil
end
