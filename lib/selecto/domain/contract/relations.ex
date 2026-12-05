defmodule Selecto.Domain.Contract.Relations do
  @moduledoc false

  use Selecto.Domain.Constants
  alias Selecto.Analytics.Unit
  alias Selecto.Domain.Contract.ComputedPredicates
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Description

  @relation_required_keys [:primary_key, :fields, :columns]
  @instant_storage_types [:utc_datetime, :utc_datetime_usec]

  @doc false
  # These declarations do not require a constructed domain. The JSON loader
  # evaluates them even when schema-v2 shape prevents execution conversion.
  def raw_json_errors(document) do
    schemas = Selecto.Domain.JsonAdmission.object(document["schemas"])

    Enum.flat_map(Selecto.Domain.JsonAdmission.relations(document), fn {path, relation} ->
      if is_map(relation) do
        column_errors = validate_relation_columns([], :source, relation, path)
        computed = ComputedPredicates.validate([], relation, schemas)

        computed =
          Enum.map(computed, fn error ->
            Map.update!(error, :path, fn
              [:source | tail] -> path ++ tail
              location -> location
            end)
          end)

        column_errors ++ computed
      else
        []
      end
    end)
  end

  def validate(errors, source, schemas) do
    errors
    |> validate_relation(:source, source, [:source])
    |> ComputedPredicates.validate(source, schemas)
    |> validate_schemas(schemas)
  end

  def validate_relation(errors, relation_id, relation, path) when is_map(relation) do
    errors
    |> validate_required_relation_keys(relation_id, relation, path)
    |> validate_relation_source_table(relation_id, relation, path)
    |> validate_relation_values(relation_id, relation, path)
    |> validate_relation_fields(relation_id, relation, path)
    |> validate_relation_columns(relation_id, relation, path)
    |> validate_relation_primary_key(relation_id, relation, path)
    |> validate_relation_field_columns(relation_id, relation, path)
    |> validate_relation_source_kind(relation_id, relation, path)
    |> validate_relation_readonly(relation_id, relation, path)
    |> validate_fts5_index(relation_id, relation, path)
    |> validate_join_strategies(relation, path)
  end

  def validate_relation(errors, relation_id, relation, path) do
    [
      Core.error(
        :invalid_section_shape,
        path,
        "domain relation #{inspect(relation_id)} must be a map",
        expected: :map,
        actual: Core.value_type(relation)
      )
      | errors
    ]
  end

  # An association's `join_strategy` is a plan hint other runtimes act on
  # (`lateral_lookup`: a PostgreSQL lateral lookup of a direct table
  # association). It never changes results, so this runtime validates it and
  # plans the ordinary join.
  defp validate_join_strategies(errors, relation, path) do
    case Core.map_value(relation, :associations) do
      associations when is_map(associations) ->
        Enum.reduce(associations, errors, fn {name, association}, errors ->
          validate_join_strategy(errors, association, path ++ [:associations, name])
        end)

      _ ->
        errors
    end
  end

  defp validate_join_strategy(errors, association, path) when is_map(association) do
    if Core.has_key?(association, :join_strategy) do
      strategy = Core.map_value(association, :join_strategy)

      cond do
        not ((is_binary(strategy) or (is_atom(strategy) and not is_nil(strategy))) and
                 String.downcase(to_string(strategy)) == "lateral_lookup") ->
          [
            Core.error(
              :invalid_association_join_strategy,
              path ++ [:join_strategy],
              "unsupported association join strategy; expected lateral_lookup"
            )
            | errors
          ]

        Core.has_key?(association, :through) or
            not is_nil(Core.map_value(association, :values)) ->
          [
            Core.error(
              :invalid_association_join_strategy,
              path ++ [:join_strategy],
              "lateral lookup requires a direct table association"
            )
            | errors
          ]

        true ->
          errors
      end
    else
      errors
    end
  end

  defp validate_join_strategy(errors, _association, _path), do: errors

  # fts5_index names the root relation's external FTS5 index; a schemas
  # relation never takes one, whether or not an association names it.
  defp validate_fts5_index(errors, relation_id, relation, path)
       when relation_id != :source do
    if Core.has_key?(relation, :fts5_index) do
      [
        Core.error(
          :invalid_domain,
          path ++ [:fts5_index],
          "fts5_index is allowed only on the root source",
          reason: :fts5_index_not_root
        )
        | errors
      ]
    else
      errors
    end
  end

  defp validate_fts5_index(errors, relation_id, relation, path) do
    if Core.has_key?(relation, :fts5_index) do
      index = Core.map_value(relation, :fts5_index)
      key = if is_map(index), do: Core.map_value(index, :key)
      table = if is_map(index), do: Core.map_value(index, :table)
      columns = Core.map_value(relation, :columns) || %{}

      column =
        case Core.fetch_key(columns, key) do
          {:ok, definition} when is_map(definition) -> definition
          _ -> %{}
        end

      valid? =
        relation_id == :source and is_map(index) and map_size(index) == 2 and
          Enum.sort(Enum.map(Map.keys(index), &to_string/1)) == ["key", "table"] and
          fts_identifier?(table) and fts_identifier?(key) and
          Core.field_ref?(Core.map_value(relation, :primary_key)) and
          to_string(key) == to_string(Core.map_value(relation, :primary_key)) and
          Core.enum_value?(Core.map_value(column, :type), [:integer]) and
          not Core.has_key?(column, :computed) and
          not Selecto.Domain.flag?(Core.map_value(column, :internal))

      if valid?,
        do: errors,
        else: [
          Core.error(
            :invalid_fts5_index,
            path ++ [:fts5_index],
            "root fts5_index requires only table and key identifiers, with the stored integer primary key"
          )
          | errors
        ]
    else
      errors
    end
  end

  defp fts_identifier?(value) when is_atom(value) or is_binary(value),
    do: Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, to_string(value))

  defp fts_identifier?(_value), do: false

  def validate_required_relation_keys(errors, relation_id, relation, path) do
    required =
      if relation_id == :source,
        do: [:source_table | @relation_required_keys],
        else: @relation_required_keys

    missing_keys = Enum.reject(required, &Core.has_key?(relation, &1))

    case missing_keys do
      [] ->
        errors

      _ ->
        [
          Core.error(
            :missing_required_keys,
            path,
            "domain relation #{inspect(relation_id)} is missing required keys #{inspect(missing_keys)}",
            relation: relation_id,
            keys: missing_keys
          )
          | errors
        ]
    end
  end

  defp validate_relation_values(errors, :source, relation, path) do
    if Core.has_key?(relation, :values),
      do: [
        Core.error(:invalid_root_values, path ++ [:values], "root source must use source_table")
        | errors
      ],
      else: errors
  end

  defp validate_relation_values(errors, relation_id, relation, path) do
    has_table = Core.has_key?(relation, :source_table)
    has_values = Core.has_key?(relation, :values)

    errors =
      if has_table != has_values do
        errors
      else
        [
          Core.error(
            :invalid_relation_source,
            path,
            "schema must declare exactly one of source_table or values",
            relation: relation_id
          )
          | errors
        ]
      end

    if has_values do
      fields = Core.map_value(relation, :fields)
      rows = Core.map_value(relation, :values)

      if is_list(fields) and fields != [] and Enum.all?(fields, &Core.field_ref?/1) and
           is_list(rows) and rows != [] do
        expected = MapSet.new(Enum.map(fields, &to_string/1))

        validate_relation_value_rows(rows, errors, expected, path)
      else
        [
          Core.error(
            :invalid_relation_values,
            path ++ [:values],
            "values must be a non-empty list of rows"
          )
          | errors
        ]
      end
    else
      errors
    end
  end

  defp scalar_value?(value),
    do:
      is_nil(value) or is_binary(value) or is_integer(value) or is_float(value) or
        is_boolean(value)

  def validate_relation_source_table(errors, relation_id, relation, path) do
    case Core.fetch_map_value(relation, :source_table) do
      :__missing__ ->
        errors

      source_table
      when is_binary(source_table) or (is_atom(source_table) and not is_nil(source_table)) ->
        errors

      source_table ->
        [
          Core.error(
            :invalid_source_table,
            path ++ [:source_table],
            "domain relation #{inspect(relation_id)} has an invalid source_table",
            relation: relation_id,
            expected: "atom or string",
            actual: Core.value_type(source_table)
          )
          | errors
        ]
    end
  end

  def validate_relation_fields(errors, relation_id, relation, path) do
    case Core.fetch_map_value(relation, :fields) do
      :__missing__ ->
        errors

      fields when is_list(fields) ->
        errors

      fields ->
        [
          Core.error(
            :invalid_fields,
            path ++ [:fields],
            "domain relation #{inspect(relation_id)} fields must be a list",
            relation: relation_id,
            expected: :list,
            actual: Core.value_type(fields)
          )
          | errors
        ]
    end
  end

  def validate_relation_columns(errors, relation_id, relation, path) do
    case Core.fetch_map_value(relation, :columns) do
      :__missing__ ->
        errors

      columns when is_map(columns) ->
        Enum.reduce(columns, errors, fn {field, definition}, acc ->
          validate_relation_column_definition(definition, acc, relation_id, field, path)
        end)

      columns ->
        [
          Core.error(
            :invalid_columns,
            path ++ [:columns],
            "domain relation #{inspect(relation_id)} columns must be a map",
            relation: relation_id,
            expected: :map,
            actual: Core.value_type(columns)
          )
          | errors
        ]
    end
  end

  defp validate_column_items(errors, field, column, path) do
    if Core.has_key?(column, :items) and
         not (Core.enum_value?(Core.map_value(column, :type), [:array]) and
                Core.enum_value?(Core.map_value(column, :items), [
                  :string,
                  :integer,
                  :decimal,
                  :boolean,
                  :date,
                  :uuid
                ])) do
      [
        Core.error(
          :invalid_domain,
          path ++ [:columns, field, :items],
          "invalid array element declaration"
        )
        | errors
      ]
    else
      errors
    end
  end

  # An optional description, for people choosing or reading the field
  # (Selecto.Domain.Description).
  defp validate_column_description(errors, relation_id, field, column, path) do
    case Core.fetch_map_value(column, :description) do
      :__missing__ ->
        errors

      description ->
        if Description.valid?(description),
          do: errors,
          else: [
            Core.error(
              :invalid_column_description,
              path ++ [:columns, field, :description],
              "domain relation #{inspect(relation_id)} column #{inspect(field)} description " <>
                "must be a non-blank string of at most #{Description.max_length()} " <>
                "characters without control characters other than a line feed",
              relation: relation_id
            )
            | errors
          ]
    end
  end

  # A utc_datetime column may declare how the instant is stored. The default is
  # a zone-aware column; naive_utc is a zone-less
  # column holding UTC wall time, such as an Ecto or Rails timestamp column.
  defp validate_column_storage(errors, relation_id, field, column, path) do
    case Core.fetch_map_value(column, :storage) do
      :__missing__ ->
        errors

      storage ->
        message =
          cond do
            not Core.enum_value?(Core.map_value(column, :type), @instant_storage_types) ->
              "declares storage but is not a utc_datetime column"

            Core.has_key?(column, :computed) ->
              "declares storage but is computed"

            not Core.enum_value?(storage, [:naive_utc]) ->
              "storage must be naive_utc"

            true ->
              nil
          end

        if message do
          [
            Core.error(
              :invalid_column_storage,
              path ++ [:columns, field, :storage],
              "domain relation #{inspect(relation_id)} column #{inspect(field)} #{message}",
              relation: relation_id,
              field: field
            )
            | errors
          ]
        else
          errors
        end
    end
  end

  def validate_relation_primary_key(errors, relation_id, relation, path) do
    fields = Core.map_value(relation, :fields)
    primary_key = Core.map_value(relation, :primary_key)

    cond do
      not Core.has_key?(relation, :primary_key) ->
        errors

      is_list(primary_key) and primary_key != [] and
        Enum.all?(primary_key, &Core.field_ref?/1) and
          length(Enum.uniq(Enum.map(primary_key, &to_string/1))) == length(primary_key) ->
        Enum.reduce(primary_key, errors, fn field, acc ->
          validate_relation_primary_key(
            acc,
            relation_id,
            Map.put(relation, :primary_key, field),
            path
          )
        end)

      not is_nil(primary_key) and Core.field_ref?(primary_key) and not is_list(fields) ->
        errors

      not is_nil(primary_key) and Core.field_ref?(primary_key) and
          Core.field_in_list?(fields, primary_key) ->
        errors

      not is_nil(primary_key) and Core.field_ref?(primary_key) ->
        [
          Core.error(
            :primary_key_not_found,
            path ++ [:primary_key],
            "domain relation #{inspect(relation_id)} primary_key #{inspect(primary_key)} is not listed in fields",
            relation: relation_id,
            field: primary_key
          )
          | errors
        ]

      true ->
        [
          Core.error(
            :invalid_primary_key,
            path ++ [:primary_key],
            "domain relation #{inspect(relation_id)} primary_key must be an atom, string, or non-empty list of distinct fields",
            relation: relation_id,
            expected: "atom, string, or non-empty list of distinct fields",
            actual: Core.value_type(primary_key)
          )
          | errors
        ]
    end
  end

  def validate_relation_field_columns(errors, relation_id, relation, path) do
    fields = Core.map_value(relation, :fields)
    columns = Core.map_value(relation, :columns)

    if is_list(fields) and is_map(columns) do
      fields
      |> Enum.reject(&Core.has_key?(columns, &1))
      |> Enum.reduce(errors, fn field, acc ->
        [
          Core.error(
            field_missing_column_code(relation_id),
            path ++ [:columns, field],
            "domain relation #{inspect(relation_id)} field #{inspect(field)} is missing a column definition",
            relation: relation_id,
            field: field
          )
          | acc
        ]
      end)
    else
      errors
    end
  end

  def field_missing_column_code(:source), do: :source_field_missing_column
  def field_missing_column_code(_relation_id), do: :schema_field_missing_column

  defp validate_relation_source_kind(errors, relation_id, relation, path) do
    case Core.fetch_map_value(relation, :source_kind) do
      :__missing__ ->
        errors

      kind ->
        if Core.enum_value?(kind, [:table, :view, :materialized_view]) do
          errors
        else
          [
            Core.error(
              :invalid_source_kind,
              path ++ [:source_kind],
              "domain relation #{inspect(relation_id)} source_kind must be table, view, or materialized_view",
              relation: relation_id
            )
            | errors
          ]
        end
    end
  end

  defp validate_relation_readonly(errors, relation_id, relation, path) do
    case Core.fetch_map_value(relation, :readonly) do
      :__missing__ ->
        errors

      readonly when is_boolean(readonly) ->
        errors

      _ ->
        [
          Core.error(
            :invalid_readonly,
            path ++ [:readonly],
            "domain relation #{inspect(relation_id)} readonly must be boolean",
            relation: relation_id
          )
          | errors
        ]
    end
  end

  def validate_schemas(errors, schemas) when is_map(schemas) do
    Enum.reduce(schemas, errors, fn {schema_id, schema}, acc ->
      validate_relation(acc, schema_id, schema, [:schemas, schema_id])
    end)
  end

  def validate_schemas(errors, schemas) do
    [
      Core.error(
        :invalid_section_shape,
        [:schemas],
        "domain section :schemas must be a map",
        expected: :map,
        actual: Core.value_type(schemas)
      )
      | errors
    ]
  end

  defp validate_relation_value_rows(rows, errors, expected, path) do
    rows
    |> Enum.with_index()
    |> Enum.reduce(errors, fn {row, index}, acc ->
      row_fields =
        if is_map(row) and Enum.all?(Map.keys(row), &Core.field_ref?/1),
          do: MapSet.new(Enum.map(Map.keys(row), &to_string/1))

      literals? = is_map(row) and Enum.all?(Map.values(row), &scalar_value?/1)

      if row_fields == expected and literals? do
        acc
      else
        [
          Core.error(
            :invalid_relation_values_row,
            path ++ [:values, index],
            "values row must contain exactly the declared scalar fields"
          )
          | acc
        ]
      end
    end)
  end

  defp validate_relation_column_definition(definition, acc, relation_id, field, path) do
    if is_map(definition) do
      acc =
        acc
        |> validate_column_items(field, definition, path)
        |> validate_column_storage(relation_id, field, definition, path)
        |> validate_column_description(relation_id, field, definition, path)

      case Unit.normalize_column(definition) do
        {:ok, _normalized} ->
          acc

        {:error, message} ->
          [
            Core.error(:invalid_quantitative_column, path ++ [:columns, field], message,
              relation: relation_id
            )
            | acc
          ]
      end
    else
      [
        Core.error(
          :invalid_column_definition,
          path ++ [:columns, field],
          "domain relation #{inspect(relation_id)} column #{inspect(field)} must be a map",
          relation: relation_id,
          expected: :map,
          actual: Core.value_type(definition)
        )
        | acc
      ]
    end
  end
end
