defmodule Selecto.Subselect do
  @moduledoc """
  Subselect functionality for array-based data aggregation from related tables.

  The Subselect feature enables returning related data as arrays or JSON objects,
  preventing result set denormalization while maintaining relational context.

  ## Examples

      # Basic subselect - get orders as JSON array for each attendee
      selecto
      |> Selecto.select(["attendee.name"])
      |> Selecto.subselect([
           "order.product_name", 
           "order.quantity"
         ])
      |> Selecto.filter([{"event_id", 123}])

      # This generates SQL like:
      # SELECT 
      #   a.name,
      #   (SELECT json_agg(json_build_object(
      #     'product_name', o.product_name,
      #     'quantity', o.quantity
      #   )) FROM orders o WHERE o.attendee_id = a.attendee_id) as orders
      # FROM attendees a
      # WHERE a.event_id = 123

  ## Aggregation Formats

  - `:json_agg` - Returns JSON array of objects (default)
  - `:array_agg` - Returns a collection value when supported by the adapter
  - `:string_agg` - Returns delimited string
  - `:count` - Returns count of related records
  - `:sum` - Returns a zero-filled sum of one related numeric field
  """

  alias Selecto.Types

  # Longer than any real field list; a name reaches SQL and error messages.
  @max_field_bytes 4096

  @order_directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  @doc """
  Add subselect fields to return related data as aggregated arrays.

  ## Parameters

  - `selecto` - The Selecto struct
  - `field_specs` - List of field specifications with optional configuration
  - `opts` - Global options for subselects

  ## Field Specification Formats

      # Simple field list (uses defaults)
      ["order.product_name", "order.quantity"]

      # With custom configuration
      [
        %{
          fields: ["product_name", "quantity"],
          target_schema: :order,
          format: :json_agg,
          alias: "order_items"
        }
      ]

  A `:json_agg` configuration can also list fields that to-one associations reach
  from the target, one value for each of its rows, under a key with the full path:

      joined: [%{path: [:product], field: :name, key: "product.name"}]

  The domain must declare these joins below the join of the target, as left or
  inner joins. An inner join leaves out a row without a match, as it does in a query.

  ## Options

  - `:format` - Default aggregation format (`:json_agg`, `:array_agg`, `:string_agg`, `:count`)
  - `:alias_prefix` - Prefix for generated field aliases
  - `:order_by` - Default ordering for aggregated results
  - `:limit` - Per-parent JSON collection limit; requires explicit ordering and
    the PostgreSQL adapter
  - `:guard` - Optional positive `:max_rows`, `:max_scalar_bytes` and
    `:max_projected_bytes` limits for PostgreSQL/SQLite JSON collections.
    Requires `limit: max_rows + 1`, no nested children or cursor. SQL NULL
    signals overflow and MUST be refused by the caller; empty success is `[]`.
  - `:text_fields` - Fields projected as JSON strings in guarded collections.
  - `:after` - Optional parent-bound keyset position, `%{parent_key: value,
    values: [...]}`. The values contain the complete ordering tuple, including
    the target primary-key tie breaker. The caller must reauthorize the parent
    and bind the cursor to its source/filter/release context.

  ## Returns

  Updated Selecto struct with subselect configuration applied.
  """
  @spec subselect(Types.t(), [String.t() | Types.subselect_selector()], keyword()) :: Types.t()
  def subselect(selecto, field_specs, opts \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :subselect)

    subselect_configs =
      field_specs
      |> normalize_field_specs(opts)
      |> Enum.map(&canonical_target_schema(selecto.domain.schemas, &1))

    # Validate all subselect configurations
    Enum.each(subselect_configs, &validate_subselect_config(selecto, &1))

    # Add to selecto state
    current_subselects = Map.get(selecto.set, :subselected, [])
    updated_subselects = current_subselects ++ subselect_configs

    put_in(selecto.set[:subselected], updated_subselects)
  end

  @doc """
  Validate that a subselect configuration is valid for the given domain.
  """
  @spec validate_subselect_config(Types.t(), Types.subselect_selector()) :: :ok
  def validate_subselect_config(selecto, subselect_config),
    do: validate_subselect_config(selecto, subselect_config, [])

  # `parent` is the path of the collection this one is nested in.
  defp validate_subselect_config(selecto, subselect_config, parent) do
    path = collection_path(selecto, subselect_config, parent)

    with :ok <- validate_target_schema(selecto, subselect_config.target_schema),
         :ok <- validate_fields_exist(selecto, subselect_config, path),
         :ok <- validate_filters_exist(selecto, subselect_config, path),
         :ok <- validate_order_fields(selecto, subselect_config, path),
         :ok <- validate_sum_config(selecto, subselect_config),
         :ok <- validate_collection_limit(subselect_config),
         :ok <- validate_collection_guard(subselect_config),
         :ok <- validate_collection_cursor(selecto, subselect_config),
         :ok <- validate_relationship_path(selecto, subselect_config),
         :ok <- validate_joined(selecto, subselect_config, path, parent) do
      Enum.each(Map.get(subselect_config, :nested, []), fn nested ->
        validate_subselect_config(selecto, normalize_config_map(nested, :json_agg, "", []), path)
      end)

      :ok
    else
      {:error, reason} -> raise ArgumentError, "Invalid subselect configuration: #{reason}"
    end
  end

  defp validate_joined(selecto, config, path, []),
    do: Selecto.Builder.CollectionJoins.validate(selecto, config, path)

  defp validate_joined(_selecto, config, _path, _parent) do
    if Selecto.Builder.CollectionJoins.joined(config) == [],
      do: :ok,
      else: {:error, "a nested collection cannot have joined fields"}
  end

  @doc """
  Group subselects by their target table for efficient SQL generation.
  """
  @spec group_subselects_by_table(Types.t()) :: %{atom() => [Types.subselect_selector()]}
  def group_subselects_by_table(selecto) do
    subselects = Map.get(selecto.set, :subselected, [])

    Enum.group_by(subselects, fn config ->
      config.target_schema
    end)
  end

  @doc """
  Check if a Selecto query has subselect configuration applied.
  """
  @spec has_subselects?(Types.t()) :: boolean()
  def has_subselects?(selecto) do
    subselects = Map.get(selecto.set, :subselected, [])
    subselects != []
  end

  @doc """
  Get all subselect configurations from a Selecto query.
  """
  @spec get_subselect_configs(Types.t()) :: [Types.subselect_selector()]
  def get_subselect_configs(selecto) do
    Map.get(selecto.set, :subselected, [])
  end

  @doc """
  Clear all subselect configurations from a Selecto query.
  """
  @spec clear_subselects(Types.t()) :: Types.t()
  def clear_subselects(selecto) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :clear_subselects)
    updated_set = Map.delete(selecto.set, :subselected)
    %{selecto | set: updated_set}
  end

  @doc """
  Resolve the join path needed to reach a target schema from the query root.

  A retargeted query is rooted at its target, so the path starts there.
  """
  @spec resolve_join_path(Types.t(), atom()) :: {:ok, [atom()]} | {:error, String.t()}
  def resolve_join_path(selecto, target_schema) do
    Selecto.Retarget.calculate_join_path(selecto, target_schema)
  end

  # Private helper functions

  defp normalize_field_specs(field_specs, opts) do
    default_format = Keyword.get(opts, :format, :json_agg)
    alias_prefix = Keyword.get(opts, :alias_prefix, "")
    default_order_by = Keyword.get(opts, :order_by, [])

    Enum.map(field_specs, fn spec ->
      case spec do
        field when is_binary(field) ->
          parse_field_string(field, default_format, alias_prefix, default_order_by)

        %{} = config ->
          normalize_config_map(config, default_format, alias_prefix, default_order_by)

        _ ->
          raise ArgumentError, "Invalid field specification: #{inspect(spec)}"
      end
    end)
  end

  defp parse_field_string(field_string, default_format, alias_prefix, default_order_by) do
    # Parse dot notation: "table.field" or "table.field1,field2". A comma ends
    # each name, so there is one way to match a string and no backtracking.
    if match =
         byte_size(field_string) <= @max_field_bytes and
           Regex.run(~r/\A([^.]+)\.([^.,]+(?:,[^.,]+)*)\z/, field_string) do
      [_, table_part, field_part] = match
      target_schema = normalize_schema_reference(table_part)
      fields = String.split(field_part, ",") |> Enum.map(&String.trim/1)

      %{
        fields: fields,
        target_schema: target_schema,
        format: default_format,
        alias: generate_alias(target_schema, alias_prefix),
        order_by: default_order_by,
        filters: []
      }
    else
      raise ArgumentError,
            "Invalid field format: #{String.slice(field_string, 0, 200)}. Expected 'table.field' or 'table.field1,field2' format."
    end
  end

  defp normalize_config_map(config, default_format, alias_prefix, default_order_by) do
    %{
      fields: Map.fetch!(config, :fields),
      target_schema: Map.fetch!(config, :target_schema),
      format: Map.get(config, :format, default_format),
      alias: Map.get(config, :alias, generate_alias(config.target_schema, alias_prefix)),
      join_path: Map.get(config, :join_path),
      nested: Map.get(config, :nested, []),
      joined: Map.get(config, :joined, []),
      separator: Map.get(config, :separator, ","),
      order_by: Map.get(config, :order_by, default_order_by),
      limit: Map.get(config, :limit),
      after: Map.get(config, :after),
      guard: Map.get(config, :guard),
      text_fields: Map.get(config, :text_fields, []),
      filters: Map.get(config, :filters, [])
    }
  end

  # Trusted bounded-collection policy. A NULL aggregate is an overflow sentinel;
  # callers must refuse it, never interpret it as an empty collection.
  defp validate_collection_guard(config) when not is_map_key(config, :guard), do: :ok
  defp validate_collection_guard(%{guard: nil}), do: :ok

  defp validate_collection_guard(%{guard: guard} = config) do
    valid =
      is_map(guard) and
        Map.keys(guard) |> Enum.sort() ==
          Enum.sort([:max_rows, :max_scalar_bytes, :max_projected_bytes])

    if valid and Enum.all?(Map.values(guard), &(is_integer(&1) and &1 > 0)) and
         config.format == :json_agg and config.limit == guard.max_rows + 1 and
         config.nested == [] and config.after == nil and
         is_list(config.text_fields) and Enum.all?(config.text_fields, &(&1 in config.fields)),
       do: :ok,
       else: {:error, "invalid guarded collection policy"}
  end

  defp validate_collection_limit(config) do
    case Map.get(config, :limit) do
      nil ->
        :ok

      limit
      when is_integer(limit) and limit > 0 and
             config.format in [:json_agg, :array_agg] ->
        if Map.get(config, :order_by, []) != [] do
          :ok
        else
          {:error, "per-parent collection limit requires explicit ordering"}
        end

      _ ->
        {:error,
         "per-parent collection limit requires a positive limit on a json_agg or array_agg collection"}
    end
  end

  defp validate_collection_cursor(selecto, config) do
    case Map.get(config, :after) do
      nil ->
        :ok

      %{parent_key: parent_key, values: values} = cursor
      when map_size(cursor) == 2 and not is_nil(parent_key) and is_list(values) ->
        orders = Map.get(config, :order_by, [])
        schema = fetch_schema_config(selecto.domain.schemas, config.target_schema)
        primary_key = Map.get(schema, :primary_key)

        cond do
          is_nil(Map.get(config, :limit)) ->
            {:error, "per-parent collection cursor requires a positive limit"}

          not (is_integer(parent_key) or is_binary(parent_key)) ->
            {:error, "per-parent collection cursor requires a scalar parent key"}

          not valid_cursor_order?(orders, schema.fields) or is_nil(primary_key) ->
            {:error, "per-parent collection cursor requires valid ordering"}

          length(values) != stable_cursor_order_size(orders, primary_key) ->
            {:error, "per-parent collection cursor has the wrong ordering tuple size"}

          not Enum.all?(values, &cursor_value?/1) ->
            {:error, "per-parent collection cursor has an invalid ordering value"}

          true ->
            :ok
        end

      _ ->
        {:error, "per-parent collection cursor requires a parent key and ordering values"}
    end
  end

  defp valid_cursor_order?(orders, fields) when is_list(orders) and orders != [] do
    Enum.all?(orders, fn
      {direction, field}
      when direction in @order_directions and (is_atom(field) or is_binary(field)) ->
        Enum.any?(fields, &(to_string(&1) == to_string(field)))

      field when is_atom(field) or is_binary(field) ->
        Enum.any?(fields, &(to_string(&1) == to_string(field)))

      _ ->
        false
    end)
  end

  defp valid_cursor_order?(_orders, _fields), do: false

  defp stable_cursor_order_size(orders, primary_key) do
    length(orders) +
      if Enum.any?(orders, fn
           {_direction, field} -> to_string(field) == to_string(primary_key)
           field -> to_string(field) == to_string(primary_key)
         end) do
        0
      else
        1
      end
  end

  defp cursor_value?(value),
    do:
      is_nil(value) or is_number(value) or is_binary(value) or is_boolean(value) or
        is_struct(value)

  defp validate_sum_config(selecto, %{format: :sum, fields: fields} = config) do
    if length(fields) != 1 or Map.get(config, :nested, []) != [] do
      {:error, "related sum requires exactly one field and no nested collections"}
    else
      [field] = fields
      schema = fetch_schema_config(selecto.domain.schemas, config.target_schema)

      column =
        Enum.find_value(Map.get(schema, :columns, %{}), fn {name, metadata} ->
          if to_string(name) == to_string(field), do: metadata
        end)

      type = column && (Map.get(column, :type) || Map.get(column, "type"))

      if type in [
           :integer,
           :decimal,
           :float,
           :number,
           :numeric,
           "integer",
           "decimal",
           "float",
           "number",
           "numeric"
         ] do
        :ok
      else
        {:error, "related sum requires a numeric field"}
      end
    end
  end

  defp validate_sum_config(_selecto, _config), do: :ok

  defp generate_alias(target_schema, prefix) do
    base_name = to_string(target_schema)
    if prefix != "", do: "#{prefix}_#{base_name}", else: base_name
  end

  defp validate_target_schema(selecto, target_schema) do
    case fetch_schema_config(selecto.domain.schemas, target_schema) do
      nil -> {:error, "Target schema #{target_schema} not found in domain"}
      _ -> :ok
    end
  end

  defp validate_fields_exist(selecto, subselect_config, path) do
    target_schema_config =
      fetch_schema_config(selecto.domain.schemas, subselect_config.target_schema)

    exposed = exposed_fields(selecto.domain, path, target_schema_config)

    invalid_fields =
      Enum.filter(subselect_config.fields, fn field_name ->
        field_name_string = to_string(field_name)

        case Selecto.Json.parse_field_reference(field_name_string, target_schema_config) do
          {:json_path, column, _path} -> not MapSet.member?(exposed, to_string(column))
          {:regular, _} -> not MapSet.member?(exposed, field_name_string)
        end
      end)

    case invalid_fields do
      [] ->
        :ok

      fields ->
        {:error,
         "Fields #{inspect(fields)} not found in schema #{subselect_config.target_schema}"}
    end
  end

  defp validate_filters_exist(selecto, subselect_config, path) do
    target_schema_config =
      fetch_schema_config(selecto.domain.schemas, subselect_config.target_schema)

    filters = Map.get(subselect_config, :filters, [])
    exposed = exposed_fields(selecto.domain, path, target_schema_config)

    invalid? =
      not is_list(filters) or
        Enum.any?(filters, fn
          {field, _value} when is_binary(field) or is_atom(field) ->
            not MapSet.member?(exposed, to_string(field))

          _ ->
            true
        end)

    if invalid?, do: {:error, "Subselect filters are invalid"}, else: :ok
  end

  # A collection may be ordered by a field it could select, or by the target's
  # primary key, which a limited collection orders by anyway, withheld or not.
  defp validate_order_fields(selecto, subselect_config, path) do
    target_schema_config =
      fetch_schema_config(selecto.domain.schemas, subselect_config.target_schema)

    exposed = exposed_fields(selecto.domain, path, target_schema_config)
    primary_key = Map.get(target_schema_config, :primary_key)

    orderable? = fn field ->
      name = to_string(field)

      MapSet.member?(exposed, name) or
        (not is_nil(primary_key) and name == to_string(primary_key))
    end

    valid? =
      case Map.get(subselect_config, :order_by, []) do
        orders when is_list(orders) ->
          Enum.all?(orders, fn
            {_direction, field} when is_atom(field) or is_binary(field) ->
              orderable?.(field)

            field when is_atom(field) or is_binary(field) ->
              orderable?.(field)

            _ ->
              false
          end)

        _ ->
          false
      end

    if valid?, do: :ok, else: {:error, "Subselect order is invalid"}
  end

  # The associations from the root to the rows a collection reads, as the
  # builder follows them: a nested path of one association starts at its parent.
  defp collection_path(selecto, config, parent) do
    path =
      case Map.get(config, :join_path) do
        path when is_list(path) and path != [] ->
          path

        _ ->
          case resolve_join_path(selecto, config.target_schema) do
            {:ok, path} -> path
            {:error, _reason} -> []
          end
      end
      |> Enum.map(&to_string/1)

    if parent != [] and length(path) == 1, do: parent ++ path, else: path
  end

  # The target's declared fields less the ones its domain withholds on `path`:
  # what a query of the target could select.
  defp exposed_fields(domain, path, schema_config) do
    withheld = withheld_fields(schema_config) ++ Selecto.Domain.Redaction.names_at(domain, path)

    schema_config
    |> Map.get(:fields, [])
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 in withheld))
    |> MapSet.new()
  end

  defp withheld_fields(schema_config),
    do: schema_config |> Selecto.Domain.redacted_fields() |> Enum.map(&to_string/1)

  defp validate_relationship_path(selecto, subselect_config) do
    case Map.get(subselect_config, :join_path) do
      join_path when is_list(join_path) and join_path != [] ->
        with :ok <- Selecto.Retarget.validate_retarget_path(selecto, join_path),
             do: open_path(selecto.domain, join_path)

      _ ->
        case resolve_join_path(selecto, subselect_config.target_schema) do
          {:ok, path} -> open_path(selecto.domain, path)
          {:error, reason} -> {:error, "Cannot reach target schema: #{reason}"}
        end
    end
  end

  # The rows of a hidden association are not shown, nor how many there are.
  defp open_path(domain, path) do
    path
    |> Enum.reduce_while(domain.source, fn step, relation ->
      association = named(relation[:associations], step)

      if association[:hidden] == true,
        do: {:halt, {:error, "Association #{step} is hidden"}},
        else: {:cont, named(domain.schemas, association[:queryable] || step)}
    end)
    |> case do
      {:error, _reason} = error -> error
      _relation -> :ok
    end
  end

  defp named(map, name) do
    Enum.find_value(map || %{}, %{}, fn {key, value} ->
      if to_string(key) == to_string(name) and is_map(value), do: value
    end)
  end

  defp normalize_schema_reference(schema) when is_binary(schema) do
    String.to_existing_atom(schema)
  rescue
    ArgumentError -> schema
  end

  defp fetch_schema_config(schemas, schema_key) when is_map(schemas) do
    case schema_key_in(schemas, schema_key) do
      nil -> nil
      key -> Map.fetch!(schemas, key)
    end
  end

  # Domains written in Elixir key schemas by atom; JSON-loaded domains key them
  # by string. A target named either way resolves to the key the domain uses,
  # so the SQL builder and join resolution see the same key as the domain.
  defp canonical_target_schema(schemas, %{target_schema: target} = config) when is_map(schemas) do
    config =
      case schema_key_in(schemas, target) do
        nil -> config
        key -> %{config | target_schema: key}
      end

    case Map.get(config, :nested) do
      nested when is_list(nested) and nested != [] ->
        %{config | nested: Enum.map(nested, &canonical_target_schema(schemas, &1))}

      _ ->
        config
    end
  end

  defp canonical_target_schema(_schemas, config), do: config

  defp schema_key_in(schemas, schema_key) when is_atom(schema_key) or is_binary(schema_key) do
    if Map.has_key?(schemas, schema_key) do
      schema_key
    else
      name = to_string(schema_key)
      Enum.find(Map.keys(schemas), &(to_string(&1) == name))
    end
  end

  defp schema_key_in(_schemas, _schema_key), do: nil
end
