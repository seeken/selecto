#!/usr/bin/env bash
set -euo pipefail

boundary_pattern='Postgrex|SelectoDBPostgreSQL|Selecto\.DB\.PostgreSQL|postgrex_opts|pg_catalog|pg_proc|pg_stat|pg_trgm|to_regprocedure|to_tsquery|generate_series'
native_type_pattern='(^|[^[:alnum:]_])(tsvector|tsquery|jsonb|int2|int4|int8|float4|float8|bpchar|timestamptz|timetz|bytea|regclass|hstore|macaddr|bigserial|smallserial)([^[:alnum:]_]|$)'
sql_literal_pattern='(^|[^[:alnum:]_])OPERATOR[[:space:]]*[(][[:space:]]*[[:alnum:]_"]+[.]|[!]?~~[*]?|[$][0-9]+|[$][#][{]|ARRAY\[|(^|[^[:alnum:]_])(ILIKE|TO_CHAR|TO_TIMESTAMP|SPLIT_PART|BTRIM|REGEXP_REPLACE)([^[:alnum:]_]|$)|AT[[:space:]]+TIME[[:space:]]+ZONE|::(int|integer|text|numeric|bigint)([^[:alnum:]_]|$)'

# These exact lines recognize historical input type aliases, document a driver, or
# are approved for the reason beside them. Keep every other match in these files,
# including any altered version of an approved line, subject to the gate.
filter_input_aliases() {
  while IFS= read -r match; do
    path="${match%%:*}"
    numbered_body="${match#*:}"
    line_number="${numbered_body%%:*}"
    body="${numbered_body#*:}"

    if [[ "$line_number" =~ ^[0-9]+$ ]]; then
      # A comment renders nothing. `#{` opens an interpolation, not a comment.
      [[ "$body" =~ ^[[:space:]]*#([^{]|$) ]] && continue
      case "$path:$body" in
        lib/selecto/json.ex:'      %{type: type} when type in [:json, :jsonb] -> true' | \
        lib/selecto/domain/contract/computed_values.ex:'      t when t in ~w(utc_datetime datetime naive_datetime timestamp timestamptz epoch_datetime) ->' | \
        lib/selecto/domain/contract/computed_values.ex:'      t when t in ~w(jsonb json) ->' | \
        lib/selecto/date_trunc.ex:'  @instant_types ~w(utc_datetime utc_datetime_usec timestamptz)a' | \
        lib/selecto/dialect/instant.ex:'          source_type: :utc_datetime | :timestamptz | :epoch_datetime,' | \
        lib/selecto/builder/sql/where.ex:'    unless type in ~w(utc_datetime timestamptz epoch_datetime) and' | \
        lib/selecto/builder/exact_compare.ex:'                 nchar_varying citext clob enum set bpchar)' | \
        lib/selecto/builder/exact_compare.ex:'  @non_text_types ~w(id integer bigint smallint tinyint mediumint serial bigserial int' | \
        lib/selecto/builder/exact_compare.ex:'                     utc_datetime_usec timestamp timestamptz epoch_datetime json jsonb map' | \
        lib/selecto/builder/exact_compare.ex:'                     utc_datetime_usec timestamp timestamptz epoch_datetime)' | \
        lib/selecto/builder/exact_compare.ex:'                     binary bytes blob bytea varbinary)') continue ;;
        # Only the type names accepted in a domain owner-key declaration.
        # None of these lines emits a SQL fragment.
        lib/selecto/domain/check/owner_key.ex:'  @integers ~w(id integer int int2 int4 int8 bigint smallint tinyint mediumint serial bigserial smallserial)' | \
        lib/selecto/domain/check/owner_key.ex:'  @plain ("decimal,numeric,number,float,float4,float8,double,double precision,real,money,boolean,bool,bit," <>' | \
        lib/selecto/domain/check/owner_key.ex:'            "date,time,timetz,time_usec,datetime,timestamp,timestamptz,timestamp with time zone,timestamp without time zone," <>' | \
        lib/selecto/domain/check/owner_key.ex:'            "utc_datetime_usec,epoch_datetime,json,jsonb,map,object,array,binary,varbinary,bytes,bytea,blob,tinyblob," <>') continue ;;
        # A physical-schema manifest reads this historical alias for json.
        lib/selecto/physical_schema/type.ex:'    "jsonb" => "json"') continue ;;
        # The declarative-schema DDL renderer's portable-to-native type names.
        lib/selecto/physical_schema/renderer/postgresql.ex:'    "json" => "jsonb",' | \
        lib/selecto/physical_schema/renderer/postgresql.ex:'    "binary" => "bytea"') continue ;;
        # JSON domain decoding recognizes cross-dialect input type identifiers.
        lib/selecto/domain/json_runtime.ex:'    real double date time utc_datetime naive_datetime datetime timestamp timestamptz binary') continue ;;
        # JSON domain decoding recognizes cross-dialect input type identifiers.
        lib/selecto/domain/json_runtime.ex:'    uuid json jsonb array geometry geography point linestring polygon multipoint') continue ;;
        # Portable temporal validation recognizes historical timestamp aliases.
        lib/selecto/temporal_period.ex:'    unless type in ~w(date datetime timestamp utc_datetime utc_datetime_usec naive_datetime timestamptz epoch_datetime) or') continue ;;
        # Portable temporal validation recognizes historical timestamp aliases.
        lib/selecto/temporal_period.ex:'      type in ~w(utc_datetime utc_datetime_usec timestamptz epoch_datetime) or') continue ;;
        # Portable temporal validation recognizes historical timestamp aliases.
        lib/selecto/temporal_period.ex:'             type in ~w(date datetime timestamp utc_datetime utc_datetime_usec naive_datetime timestamptz epoch_datetime),') continue ;;
        # Portable temporal validation recognizes historical timestamp aliases.
        lib/selecto/temporal_period.ex:'        type in ~w(utc_datetime utc_datetime_usec timestamptz) ->') continue ;;
        # Portable temporal validation recognizes historical timestamp aliases.
        lib/selecto/temporal_period.ex:'          type in ~w(utc_datetime utc_datetime_usec timestamptz) and') continue ;;
        # Cross-dialect key validation recognizes existing integer aliases.
        lib/selecto_updato/query_enforcement/scalar.ex:'  @integer_key_spellings ~w(integer int int2 int4 int8 int64 smallint bigint tinyint mediumint') continue ;;
        # Cross-dialect key validation recognizes existing integer aliases.
        lib/selecto_updato/query_enforcement/scalar.ex:'                            serial serial2 serial4 serial8 smallserial bigserial id hugeint') continue ;;
        # Cross-dialect type names that a scalar column can be declared with.
        lib/selecto_updato/assignment_shape.ex:'              serial bigserial decimal numeric float double real boolean bool date time timetz' | \
        lib/selecto_updato/assignment_shape.ex:'              naive_datetime utc_datetime datetime timestamp timestamptz uuid binary_id' | \
        lib/selecto_updato/assignment_shape.ex:'              binary bytea blob)' | \
        lib/selecto_updato/assignment_shape.ex:'  @numbers ~w(integer int bigint smallint tinyint serial bigserial decimal numeric float' | \
        lib/selecto_updato/declared_flags.ex:'  @moments ~w(datetime naive_datetime utc_datetime timestamp timestamptz)' | \
        lib/selecto/sql/scalar_types.ex:'  @datetimes ~w(datetime naive_datetime utc_datetime timestamp timestamptz)') continue ;;
        # A column that is declared to hold JSON.
        lib/selecto/json.ex:'  @json_types [:json, :jsonb]' | \
        lib/selecto/json.ex:'  Parses a dot path into a `:json` or `:jsonb` column, or returns a regular field' | \
        lib/selecto/schema/column.ex:'      if is_map(json_schema) and base_col.type in [:json, :jsonb],' | \
        lib/selecto/builder/sql/select.ex:'          %{type: type} when type in [:json, :jsonb] -> false') continue ;;
        # Cross-dialect type names of a column that holds JSON, and of one that holds an instant.
        lib/selecto/builder/json_operations.ex:'  def json_type?(type), do: type in [:json, :jsonb, :array, "json", "jsonb", "array"]') continue ;;
        lib/selecto/builder/time_text.ex:'  @instants ~w(utc_datetime utc_datetime_usec timestamptz)') continue ;;
        # Cross-dialect integer input recognition selects a portable type family.
        lib/selecto/builder/exact_compare.ex:'  @integer_type ~r/\A(u?(tiny|small|medium|big|huge)?int(eger)?\d*|int\d+|serial|bigserial)( unsigned)?\z/') continue ;;
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    hour_second if ignore ignore_domain_ids ignore_server_ids ilike immediate in index') continue ;;
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    false fetch for foreign freeze from full grant group having ilike in initially inner') continue ;;
        # Documentation of how an adapter reads its batches.
        lib/selecto.ex:'  batches over whole (PostgreSQL: one `Postgrex.stream/4` portal fetch per') continue ;;
        # The catalog check for continuous integration knows the storage names of each
        # database. Its documented reader takes the caller's connection and driver.
        lib/selecto/domain/catalog_drift.ex:'  `integer`/`int4` column is drift. A type the table does not know, and any' | \
        lib/selecto/domain/catalog_drift.ex:'  @integer ~w(smallint integer bigint int int2 int4 int8 tinyint mediumint)' | \
        lib/selecto/domain/catalog_drift.ex:'  @float ["real", "double", "double precision", "float", "float4", "float8"]' | \
        lib/selecto/domain/catalog_drift.ex:'  @utc_timestamp @timestamp ++ ["timestamp with time zone", "timestamptz"]' | \
        lib/selecto/domain/catalog_drift.ex:'  @binary ["blob", "bytea", "binary", "varbinary"]' | \
        lib/selecto/domain/catalog_drift.ex:'    "bigint" => ["bigint", "int8", "int64"],' | \
        lib/selecto/domain/catalog_drift.ex:'    "timestamptz" => @utc_timestamp,' | \
        lib/selecto/domain/catalog_drift.ex:'    "jsonb" => ["jsonb", "json", "text"],' | \
        lib/selecto/domain/catalog_drift.ex:'    "json" => ["json", "jsonb", "text"],' | \
        lib/selecto/domain/catalog_drift.ex:'    "map" => ["json", "jsonb", "text"],' | \
        lib/selecto/domain/catalog_drift.ex:'  Reads `pg_catalog` directly, so ordinary and partitioned tables, views,' | \
        lib/selecto/domain/catalog_drift.ex:'  inject a driver. Otherwise uses `Postgrex.query/3` when Postgrex is loaded.' | \
        lib/selecto/domain/catalog_drift.ex:'  Driver errors are returned unchanged. Postgrex is not a compile dependency.' | \
        lib/selecto/domain/catalog_drift.ex:'           pg_catalog.format_type(a.atttypid, a.atttypmod)' | \
        lib/selecto/domain/catalog_drift.ex:'    FROM pg_catalog.pg_attribute a' | \
        lib/selecto/domain/catalog_drift.ex:'    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid' | \
        lib/selecto/domain/catalog_drift.ex:'    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace' | \
        lib/selecto/domain/catalog_drift.ex:'    if Code.ensure_loaded?(Postgrex) and function_exported?(Postgrex, :query, 3),' | \
        lib/selecto/domain/catalog_drift.ex:'      do: apply(Postgrex, :query, [connection, sql, params]),' | \
        lib/selecto/domain/catalog_drift.ex:'      else: {:error, :postgrex_unavailable}') continue ;;
        # Documentation of the values that a driver returns.
        lib/selecto/output/type_coercion.ex:'  PostgreSQL `float8`/`float4` and `numeric` columns can hold `NaN`,' | \
        lib/selecto/output/type_coercion.ex:'  `"-Infinity"`; Postgrex decodes floats as `:NaN`, `:inf` and `:"-inf"`).' | \
        lib/selecto/output/type_coercion.ex:'    representation Postgrex encodes back as a float parameter), and a' | \
        lib/selecto/output/type_coercion.ex:'  abbreviations and an optional `+`), Postgrex'\''s float atoms (`:NaN`, `:inf`,') continue ;;
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    float4 float8 following for force foreign freeze from full fulltext function general' | \
        lib/selecto/builder/sql/helpers.ex:'    instead int int1 int2 int3 int4 int8 integer intersect interval into io_after_gtids' | \
        lib/selecto/builder/sql/helpers.ex:'    ilike immediate in index indexed infile initially inner inout insensitive insert') continue ;;
        # Typed arrays, for the databases that have them.
        lib/selecto/builder/statistics.ex:'      {:width_bucket, "x", [0, 10, 50, 100]}  # WIDTH_BUCKET(x, ARRAY[0, 10, 50, 100])' | \
        lib/selecto/builder/statistics.ex:'        array = ["ARRAY[", Enum.map_intersperse(thresholds, ", ", &number_sql/1), "]"]' | \
        lib/selecto/builder/statistics.ex:'      else: ["CAST(ARRAY[", items, "] AS DOUBLE PRECISION[])"]') continue ;;
      esac
    fi

    printf '%s\n' "$match"
  done
}

# A test dependency, or the path of a page in the lists of documentation.
not_a_dependency='only: :test|^[0-9]+:[[:space:]]+"docs/[a-z_/]+[.]md",$'

if command -v rg >/dev/null 2>&1; then
  operator_matches="$(rg -n 'OPERATOR[[:space:]]*[(]' lib || true)"
  production_matches="$(rg -n -i "$boundary_pattern|$native_type_pattern" lib || true)"
  sql_literal_matches="$(rg -n -i "$sql_literal_pattern" lib/selecto/builder lib/selecto/sql/functions.ex lib/selecto/sql/formatter.ex || true)"
  dependency_matches="$(rg -n -i 'SelectoDB(PostgreSQL|SQLite|MySQL|MariaDB|MSSQL|DuckDB)|selecto_db_(postgresql|sqlite|mysql|mariadb|mssql|duckdb)|Postgrex|postgrex|Exqlite|exqlite|MyXQL|myxql|Tds|DuckDB' mix.exs | rg -v "$not_a_dependency" || true)"
else
  operator_matches="$(grep -RnE 'OPERATOR[[:space:]]*[(]' lib || true)"
  production_matches="$(grep -RniE "$boundary_pattern|$native_type_pattern" lib || true)"
  sql_literal_matches="$(grep -RniE "$sql_literal_pattern" lib/selecto/builder lib/selecto/sql/functions.ex lib/selecto/sql/formatter.ex || true)"
  dependency_matches="$(grep -niE 'SelectoDB(PostgreSQL|SQLite|MySQL|MariaDB|MSSQL|DuckDB)|selecto_db_(postgresql|sqlite|mysql|mariadb|mssql|duckdb)|Postgrex|postgrex|Exqlite|exqlite|MyXQL|myxql|Tds|DuckDB' mix.exs | grep -vE "$not_a_dependency" || true)"
fi

sql_literal_matches="$(printf '%s\n' "$sql_literal_matches" | filter_input_aliases)"
production_matches="$(printf '%s\n' "$production_matches" | filter_input_aliases)"
matches="${operator_matches}${production_matches:+$'\n'}${production_matches}${sql_literal_matches:+$'\n'}${sql_literal_matches}${dependency_matches:+$'\n'}${dependency_matches}"

if [[ -n "$matches" ]]; then
  echo "selecto PostgreSQL production-boundary violation:" >&2
  echo "$matches" >&2
  exit 1
fi

echo "selecto PostgreSQL production boundary: clean"
