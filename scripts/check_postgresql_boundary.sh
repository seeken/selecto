#!/usr/bin/env bash
set -euo pipefail

boundary_pattern='Postgrex|SelectoDBPostgreSQL|Selecto\.DB\.PostgreSQL|postgrex_opts|pg_catalog|pg_proc|pg_stat|pg_trgm|to_regprocedure|to_tsquery|generate_series'
native_type_pattern='(^|[^[:alnum:]_])(tsvector|tsquery|jsonb|int2|int4|int8|float4|float8|bpchar|timestamptz|timetz|bytea|regclass|hstore|macaddr|bigserial|smallserial)([^[:alnum:]_]|$)'
sql_literal_pattern='(^|[^[:alnum:]_])OPERATOR[[:space:]]*[(][[:space:]]*[[:alnum:]_"]+[.]|[!]?~~[*]?|[$][0-9]+|[$][#][{]|ARRAY\[|(^|[^[:alnum:]_])(ILIKE|TO_CHAR|TO_TIMESTAMP|SPLIT_PART|BTRIM|REGEXP_REPLACE)([^[:alnum:]_]|$)|AT[[:space:]]+TIME[[:space:]]+ZONE|::(int|integer|text|numeric|bigint)([^[:alnum:]_]|$)'

# These exact lines recognize historical input type aliases; they do not render
# SQL or enable a backend capability. Keep every other match in these files,
# including any altered version of an approved line, subject to the gate.
filter_input_aliases() {
  while IFS= read -r match; do
    path="${match%%:*}"
    numbered_body="${match#*:}"
    line_number="${numbered_body%%:*}"
    body="${numbered_body#*:}"

    if [[ "$line_number" =~ ^[0-9]+$ ]]; then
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
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    explain extract fail false fetch filter first first_value float float4 float8 following') continue ;;
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    indexed infile initially inner inout insensitive insert instead int int1 int2 int3 int4') continue ;;
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    int8 integer intersect interval into io_after_gtids io_before_gtids is isnull iterate') continue ;;
        # Cross-dialect integer input recognition selects a portable type family.
        lib/selecto/builder/exact_compare.ex:'  @integer_type ~r/\A(u?(tiny|small|medium|big|huge)?int(eger)?\d*|int\d+|serial|bigserial)( unsigned)?\z/') continue ;;
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    hour_second if ignore ignore_domain_ids ignore_server_ids ilike immediate in index') continue ;;
        # Cross-dialect reserved identifier lists control quoting only.
        lib/selecto/builder/sql/helpers.ex:'    false fetch for foreign freeze from full grant group having ilike in initially inner') continue ;;
      esac
    fi

    printf '%s\n' "$match"
  done
}

if command -v rg >/dev/null 2>&1; then
  operator_matches="$(rg -n 'OPERATOR[[:space:]]*[(]' lib || true)"
  production_matches="$(rg -n -i "$boundary_pattern|$native_type_pattern" lib || true)"
  sql_literal_matches="$(rg -n -i "$sql_literal_pattern" lib/selecto/builder lib/selecto/sql/functions.ex lib/selecto/sql/formatter.ex || true)"
  dependency_matches="$(rg -n -i 'SelectoDB(PostgreSQL|SQLite|MySQL|MariaDB|MSSQL|DuckDB)|selecto_db_(postgresql|sqlite|mysql|mariadb|mssql|duckdb)|Postgrex|postgrex|Exqlite|exqlite|MyXQL|myxql|Tds|DuckDB' mix.exs | rg -v 'only: :test' || true)"
else
  operator_matches="$(grep -RnE 'OPERATOR[[:space:]]*[(]' lib || true)"
  production_matches="$(grep -RniE "$boundary_pattern|$native_type_pattern" lib || true)"
  sql_literal_matches="$(grep -RniE "$sql_literal_pattern" lib/selecto/builder lib/selecto/sql/functions.ex lib/selecto/sql/formatter.ex || true)"
  dependency_matches="$(grep -niE 'SelectoDB(PostgreSQL|SQLite|MySQL|MariaDB|MSSQL|DuckDB)|selecto_db_(postgresql|sqlite|mysql|mariadb|mssql|duckdb)|Postgrex|postgrex|Exqlite|exqlite|MyXQL|myxql|Tds|DuckDB' mix.exs | grep -v 'only: :test' || true)"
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
