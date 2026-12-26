# Fail every suite (and inherited CLI child) on unexpected validator rescues.
System.put_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE", "1")

Code.require_file("support/selecto_db_postgresql_adapter.exs", __DIR__)
Code.require_file("support/selecto_json_dialect_stubs.exs", __DIR__)
Code.require_file("support/selecto_db_dialect_stubs.exs", __DIR__)

Application.put_env(:selecto, :default_adapter, SelectoDBPostgreSQL.Adapter)

Code.require_file("support/selecto_db_sqlite_adapter.exs", __DIR__)

Code.require_file("support/selecto_db_adapter_stubs.exs", __DIR__)
Code.require_file("support/selecto_sql_params.exs", __DIR__)
Code.require_file("support/postgres_test_server.exs", __DIR__)
Code.require_file("support/governed_write_stand_in.exs", __DIR__)
Code.require_file("support/refused_domains.exs", __DIR__)

run_db_tests? =
  System.get_env("SELECTO_RUN_DB_TESTS", "0")
  |> String.downcase()
  |> then(&(&1 in ["1", "true", "yes"]))

exclude_tags =
  if run_db_tests? do
    []
  else
    [requires_db: true]
  end

ExUnit.start(exclude: exclude_tags)
