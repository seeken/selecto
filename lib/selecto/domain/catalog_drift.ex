defmodule Selecto.Domain.CatalogDrift do
  @moduledoc """
  Checks declared physical columns against a reusable database catalog snapshot.

  `check/2` accepts a domain map (including the result of
  `Selecto.Domain.load_json/1`) and a catalog shaped as
  `%{"orders" => %{"id" => "bigint", "total" => "numeric"}}`.
  Extra catalog tables and columns are allowed. Fields without type metadata
  are checked for existence only; unknown types must match by name.
  Computed columns (a column with a `:computed` definition) are not stored and
  are skipped.

  A relation that declares `source_schema` is looked up under the qualified
  catalog key `"schema.table"` first, then under the bare table name, and is
  reported under its qualified name.

  Reports contain `:tables_checked`, `:columns_checked`, and a deterministic
  `:drift` list. Every drift entry has `:kind`, `:table`, `:column`,
  `:domain_type` and `:catalog_type`; unavailable values are `nil`. Atom and
  string types are reported as declared. Any other declared type (for example
  `{:array, :integer}` or `{:parameterized, ...}`) is reported as its inspected
  string, so a report always encodes as JSON.

  Compatibility describes storage families, not constraints, precision,
  nullability, time zone conversion, or SQLite runtime value validation.
  SQLite TEXT storage is accepted for dates, timestamps, UUIDs and JSON, and
  INTEGER storage for booleans. A `bigint` needs 64-bit storage: a 32-bit
  `integer`/`int4` column is drift. A type the table does not know, and any
  composite type other than `{:array, type}`, fails closed as
  `:incompatible_type`. No database connection is used by `check/2`.
  """

  @integer ~w(smallint integer bigint int int2 int4 int8 tinyint mediumint)
  @numeric ~w(numeric decimal number)
  @float ["real", "double", "double precision", "float", "float4", "float8"]
  @text ["text", "varchar", "character varying", "character", "char", "nvarchar", "nchar", "clob"]
  @timestamp ["timestamp", "timestamp without time zone", "datetime", "text"]
  @utc_timestamp @timestamp ++ ["timestamp with time zone", "timestamptz"]
  @binary ["blob", "bytea", "binary", "varbinary"]
  @uuid ["uuid", "text", "varchar", "character varying"]
  @compatibility %{
    "id" => @integer,
    "integer" => @integer,
    "smallint" => @integer,
    "bigint" => ["bigint", "int8", "int64"],
    "decimal" => @numeric,
    "numeric" => @numeric,
    "float" => @float,
    "real" => @float,
    "double" => @float,
    "string" => @text,
    "text" => @text,
    "boolean" => ["boolean", "bool", "integer"],
    "date" => ["date", "text"],
    "time" => ["time", "time without time zone", "text"],
    "time_usec" => ["time", "time without time zone", "text"],
    "utc_datetime" => @utc_timestamp,
    "utc_datetime_usec" => @utc_timestamp,
    "naive_datetime" => @timestamp,
    "naive_datetime_usec" => @timestamp,
    "datetime" => @timestamp,
    "timestamp" => @timestamp,
    "timestamptz" => @utc_timestamp,
    "uuid" => @uuid,
    "binary_id" => @uuid ++ @binary,
    "binary" => @binary,
    "jsonb" => ["jsonb", "json", "text"],
    "json" => ["json", "jsonb", "text"],
    "map" => ["json", "jsonb", "text"],
    "array" => ["array"]
  }

  @doc "Returns the accepted catalog storage names for each Selecto type."
  def type_compatibility, do: @compatibility

  @doc "Compares all declared source and schema tables and columns with a catalog map."
  @spec check(map(), map()) :: {:ok | :error, map()}
  def check(domain, catalog) when is_map(domain) and is_map(catalog) do
    catalog =
      Map.new(catalog, fn {table, columns} ->
        {to_string(table), Map.new(columns, fn {column, type} -> {to_string(column), type} end)}
      end)

    relations = [get(domain, :source, %{}) | Map.values(get(domain, :schemas, %{}))]

    tables =
      Enum.reduce(relations, %{}, fn relation, tables ->
        table = get(relation, :source_table)

        unless is_binary(table) or (is_atom(table) and not is_nil(table)) do
          raise ArgumentError, "catalog drift requires a source_table for every relation"
        end

        columns = Map.new(get(relation, :columns, %{}), fn {k, v} -> {to_string(k), v} end)

        # A computed column is an expression over stored columns, not a
        # physical column of the table.
        computed =
          for {name, column} <- columns,
              is_map(column) and not is_nil(get(column, :computed)),
              do: name

        fields =
          Enum.uniq(Enum.map(get(relation, :fields, []), &to_string/1) ++ Map.keys(columns)) --
            computed

        declarations =
          Map.new(fields, fn field -> {field, [column_type(Map.get(columns, field))]} end)

        # Multiple schemas may describe the same physical table. Keep each
        # distinct type declaration so one alias cannot hide another's drift.
        key = {schema_name(relation), to_string(table)}

        Map.update(tables, key, declarations, fn previous ->
          Map.merge(previous, declarations, fn _, left, right -> Enum.uniq(left ++ right) end)
        end)
      end)

    drift =
      tables
      |> Enum.sort_by(fn {relation, _fields} -> qualified(relation) end)
      |> Enum.flat_map(fn {relation, fields} -> check_table(relation, fields, catalog) end)

    report = %{
      tables_checked: map_size(tables),
      columns_checked: Enum.sum(Enum.map(tables, fn {_, fields} -> map_size(fields) end)),
      drift: drift
    }

    {if(drift == [], do: :ok, else: :error), report}
  end

  defp column_type(column) when is_map(column), do: get(column, :type)
  defp column_type(_column), do: nil

  defp schema_name(relation) do
    case get(relation, :source_schema) do
      schema when is_binary(schema) and schema != "" -> schema
      schema when is_atom(schema) and not is_nil(schema) -> Atom.to_string(schema)
      _ -> nil
    end
  end

  defp qualified({nil, table}), do: table
  defp qualified({schema, table}), do: schema <> "." <> table

  # A schema-qualified snapshot key wins; a snapshot of one schema has bare keys.
  defp fetch_table(catalog, {_schema, table} = relation) do
    with :error <- Map.fetch(catalog, qualified(relation)), do: Map.fetch(catalog, table)
  end

  defp check_table(relation, fields, catalog) do
    table = qualified(relation)

    case fetch_table(catalog, relation) do
      :error ->
        [entry(:missing_table, table, nil, nil, nil)]

      {:ok, columns} ->
        fields
        |> Enum.sort()
        |> Enum.flat_map(fn {column, domain_types} ->
          domain_types
          |> Enum.sort()
          |> Enum.flat_map(fn domain_type ->
            case Map.fetch(columns, column) do
              :error ->
                [entry(:missing_column, table, column, domain_type, nil)]

              {:ok, catalog_type} ->
                if compatible?(domain_type, catalog_type),
                  do: [],
                  else: [entry(:incompatible_type, table, column, domain_type, catalog_type)]
            end
          end)
        end)
    end
  end

  defp entry(kind, table, column, domain_type, catalog_type),
    do: %{
      kind: kind,
      table: table,
      column: column,
      domain_type: reported(domain_type),
      catalog_type: reported(catalog_type)
    }

  # Report values stay JSON-encodable: a tuple or struct type becomes text.
  defp reported(type) when is_atom(type) or is_binary(type), do: type
  defp reported(type), do: inspect(type)

  defp name?(type), do: is_binary(type) or (is_atom(type) and not is_nil(type))

  defp compatible?(nil, _catalog_type), do: true

  defp compatible?({:array, type}, catalog_type) do
    if name?(catalog_type) do
      catalog_type = normalize_type(catalog_type)

      catalog_type == "array" or
        (String.ends_with?(catalog_type, "[]") and
           compatible?(type, String.trim_trailing(catalog_type, "[]")))
    else
      false
    end
  end

  defp compatible?(domain_type, catalog_type) do
    # Parameterized, composite and other non-name types have no storage
    # family here: they fail closed instead of being guessed.
    if name?(domain_type) and name?(catalog_type) do
      domain_type = normalize_type(domain_type)
      catalog_type = normalize_type(catalog_type)

      if domain_type == "array" do
        catalog_type == "array" or String.ends_with?(catalog_type, "[]") or
          String.starts_with?(catalog_type, "_")
      else
        catalog_type in Map.get(@compatibility, domain_type, [domain_type])
      end
    else
      false
    end
  end

  defp normalize_type(type) do
    type
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/\([^)]*\)/, "")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  @doc """
  Fetches a PostgreSQL catalog in one query, scoped to `:schema` (default `"public"`).

  Reads `pg_catalog` directly, so ordinary and partitioned tables, views,
  materialized views and foreign tables are all listed. (`information_schema.columns`
  omits materialized views.) Types are the server's `format_type` names, such as
  `bigint`, `character varying(255)` or `integer[]`. Keys are bare table names.

  Pass `query: fn connection, sql, params -> {:ok, %{rows: rows}} end` to
  inject a driver. Otherwise uses `Postgrex.query/3` when Postgrex is loaded.
  Driver errors are returned unchanged. Postgrex is not a compile dependency.
  """
  @spec fetch_postgres_catalog(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch_postgres_catalog(connection, opts \\ []) do
    query = Keyword.get(opts, :query, &postgres_query/3)
    schema = Keyword.get(opts, :schema, "public")

    sql = """
    SELECT c.relname::text, a.attname::text,
           pg_catalog.format_type(a.atttypid, a.atttypmod)
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = $1
      AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
      AND a.attnum > 0 AND NOT a.attisdropped
    ORDER BY c.relname, a.attnum
    """

    with {:ok, %{rows: rows}} <- query.(connection, sql, [schema]) do
      {:ok,
       Enum.reduce(rows, %{}, fn [table, column, type], catalog ->
         Map.update(catalog, table, %{column => type}, &Map.put(&1, column, type))
       end)}
    end
  end

  defp postgres_query(connection, sql, params) do
    if Code.ensure_loaded?(Postgrex) and function_exported?(Postgrex, :query, 3),
      do: apply(Postgrex, :query, [connection, sql, params]),
      else: {:error, :postgrex_unavailable}
  end

  defp get(map, key, default \\ nil), do: Map.get(map, key, Map.get(map, to_string(key), default))
end
