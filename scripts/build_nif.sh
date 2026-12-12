#!/usr/bin/env sh
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
crate_dir="$repo_dir/native/selecto_analytics_nif"
out_dir="$repo_dir/priv/native"
out_so="$out_dir/selecto_analytics_nif.so"

mkdir -p "$out_dir"

erl_include=$(erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), halt().')
if [ ! -f "$erl_include/erl_nif.h" ]; then
  erl_include=$(erl -noshell -eval 'io:format("~s/usr/include", [code:root_dir()]), halt().')
fi

cargo build --release --manifest-path "$crate_dir/Cargo.toml"
static_lib="$crate_dir/target/release/libselecto_analytics_nif.a"

uname_s=$(uname -s)
if [ "$uname_s" = "Darwin" ]; then
  cc -O3 -fPIC -dynamiclib -undefined dynamic_lookup \
    -I"$erl_include" \
    "$crate_dir/c_src/nif_entry.c" \
    "$static_lib" \
    -lm -o "$out_so"
else
  cc -O3 -fPIC -shared \
    -I"$erl_include" \
    "$crate_dir/c_src/nif_entry.c" \
    "$static_lib" \
    -lpthread -ldl -lm -o "$out_so"
fi

# Clean up Cargo target artifacts to keep disk usage minimal.
rm -rf "$crate_dir/target"
echo "Built $out_so"
