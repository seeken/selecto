`cases.v1.json` is vendored byte for byte from `seeken/selecto-protocol`
commit `a81adcd1e9babb56fcdb0d74812665304fe3c242`,
`spec/fixtures/telemetry/cases.v1.json`.

SHA-256: `2c7e8af5ad7da7d386313d6ac2f79b8894ede9cef1cae29beee773084c372c11`.

The runtime corpus runs from a standalone Core checkout. When a protocol checkout
is available, `data_rules_fixture_sync_test.exs` also checks the vendored bytes.
