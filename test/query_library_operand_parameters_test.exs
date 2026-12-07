defmodule Selecto.QueryLibraryOperandParametersTest do
  use ExUnit.Case, async: true

  @fixture Path.expand("fixtures/query_library_operand_parameters.json", __DIR__)
  @cases @fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")

  test "portable operands execute with Perl's rows on SQLite" do
    {:ok, conn} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    on_exit(fn -> SelectoDBSQLite.Adapter.disconnect(conn) end)
    check_rows(conn, SelectoDBSQLite.Adapter)
  end

  @tag :requires_db
  test "portable operands execute with Perl's rows on PostgreSQL" do
    {:ok, conn} =
      Postgrex.start_link(
        hostname: System.get_env("SELECTO_POSTGRES_HOST", "localhost"),
        port: String.to_integer(System.fetch_env!("SELECTO_POSTGRES_PORT")),
        username: System.get_env("SELECTO_POSTGRES_USER", "postgres"),
        database: System.get_env("SELECTO_POSTGRES_DATABASE", "selecto_test")
      )

    check_rows(conn, SelectoDBPostgreSQL.Adapter)
  end

  defp check_rows(conn, adapter) do
    assert {:ok, _} =
             adapter.execute(
               conn,
               "CREATE TEMP TABLE items(id INTEGER PRIMARY KEY, name TEXT)",
               [],
               []
             )

    assert {:ok, _} =
             adapter.execute(
               conn,
               "INSERT INTO items VALUES(1,'apple'),(2,'fig'),(3,'a%b'),(4,'pear'),(5,'apricot')",
               [],
               []
             )

    assert {:ok, _} =
             adapter.execute(
               conn,
               "CREATE TEMP TABLE parents(id INTEGER PRIMARY KEY, name TEXT)",
               [],
               []
             )

    assert {:ok, _} = adapter.execute(conn, "INSERT INTO parents SELECT * FROM items", [], [])

    for probe <- @cases do
      assert {:ok, domain} = Selecto.Domain.load_json(Jason.encode!(probe["document"]))

      configured =
        Selecto.configure!(domain, conn, adapter: adapter)
        |> Selecto.select(["id"])
        |> Selecto.order_by(["id"])

      assert Selecto.QueryLibrary.parameterized_fields(configured, ["s"]) != [], probe["id"]
      query = Selecto.apply_segment(configured, "s", probe["params"])
      {sql, params} = Selecto.to_sql(query)
      assert {:ok, %{rows: rows}} = adapter.execute(conn, sql, params, [])
      assert rows == probe["rows"], probe["id"]

      # Every operand position uses the same required/type validation as eq.
      for key <- Map.keys(probe["params"]) do
        assert_raise ArgumentError, fn ->
          Selecto.apply_segment(configured, "s", Map.delete(probe["params"], key))
        end

        assert_raise ArgumentError, fn ->
          Selecto.apply_segment(configured, "s", Map.put(probe["params"], key, %{}))
        end
      end
    end
  end
end
