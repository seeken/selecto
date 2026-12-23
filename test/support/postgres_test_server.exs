defmodule Selecto.PostgresTestServer do
  @moduledoc """
  The PostgreSQL server of the `:requires_db` tests. The environment names it: there is no
  default, so that a test never reaches a server that nobody meant.
  """

  @spec options(keyword()) :: keyword()
  def options(more \\ []) do
    [
      hostname: named!("SELECTO_POSTGRES_HOST"),
      port: String.to_integer(named!("SELECTO_POSTGRES_PORT")),
      username: System.get_env("SELECTO_POSTGRES_USER", "postgres"),
      password: System.get_env("SELECTO_POSTGRES_PASSWORD", "password"),
      database: System.get_env("SELECTO_POSTGRES_DATABASE", "selecto_test")
    ] ++ more
  end

  defp named!(name) do
    case System.get_env(name, "") do
      "" ->
        raise ArgumentError,
              "no PostgreSQL server for the :requires_db tests: set SELECTO_POSTGRES_HOST and " <>
                "SELECTO_POSTGRES_PORT, or run `mise run test:db`"

      value ->
        value
    end
  end
end
