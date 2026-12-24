#!/usr/bin/env bash
set -euo pipefail

boundary_pattern='Postgrex|SelectoDBPostgreSQL|Selecto\.DB\.PostgreSQL|postgrex_opts|postgres|pg_catalog|pg_trgm|to_tsquery'
native_type_pattern='(^|[^[:alnum:]_])(tsvector|tsquery|jsonb|int2|int4|int8|float4|float8|bpchar|timestamptz|timetz|bytea|regclass|hstore|macaddr|bigserial|smallserial)([^[:alnum:]_]|$)'

if command -v rg >/dev/null 2>&1; then
  matches="$(rg -n -i "$boundary_pattern|$native_type_pattern" lib/selecto_updato lib/selecto_updato.ex || true)"
else
  matches="$(grep -RniE "$boundary_pattern|$native_type_pattern" lib/selecto_updato lib/selecto_updato.ex || true)"
fi

# Exact input aliases from the portable integer-key contract, not SQL rendering.
# Any changed line (or another match in the same file) still fails this gate.
filter_input_aliases() {
  while IFS= read -r match; do
    path="${match%%:*}"
    numbered_body="${match#*:}"
    line_number="${numbered_body%%:*}"
    body="${numbered_body#*:}"
    if [[ "$line_number" =~ ^[0-9]+$ ]]; then
      case "$path:$body" in
        lib/selecto_updato/query_enforcement/scalar.ex:'  @integer_key_spellings ~w(integer int int2 int4 int8 int64 smallint bigint tinyint mediumint' | \
        lib/selecto_updato/query_enforcement/scalar.ex:'                            serial serial2 serial4 serial8 smallserial bigserial id hugeint') continue ;;
        # Cross-dialect type names that a scalar column can be declared with.
        lib/selecto_updato/assignment_shape.ex:'              serial bigserial decimal numeric float double real boolean bool date time timetz' | \
        lib/selecto_updato/assignment_shape.ex:'              naive_datetime utc_datetime datetime timestamp timestamptz uuid binary_id' | \
        lib/selecto_updato/assignment_shape.ex:'              binary bytea blob)' | \
        lib/selecto_updato/assignment_shape.ex:'  @numbers ~w(integer int bigint smallint tinyint serial bigserial decimal numeric float' | \
        lib/selecto_updato/declared_flags.ex:'  @moments ~w(datetime naive_datetime utc_datetime timestamp timestamptz)') continue ;;
        # The databases whose session has a time zone, by name as elsewhere in the writer.
        lib/selecto_updato/filter_times.ex:'  @zoned_backends [:postgresql, :duckdb]') continue ;;
      esac
    fi
    printf '%s\n' "$match"
  done
}
matches="$(printf '%s\n' "$matches" | filter_input_aliases)"

if [[ -n "$matches" ]]; then
  echo "SelectoUpdato portable boundary violation:" >&2
  echo "$matches" >&2
  exit 1
fi

echo "SelectoUpdato portable boundary: clean"
