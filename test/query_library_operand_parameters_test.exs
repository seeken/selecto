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

  describe "a parameter in place of a whole in list" do
    setup do
      {:ok, conn} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
      on_exit(fn -> SelectoDBSQLite.Adapter.disconnect(conn) end)

      for sql <- [
            "CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT)",
            "INSERT INTO items VALUES(1,'apple'),(2,'fig'),(3,'param'),(4,'p')"
          ],
          do: assert({:ok, _} = SelectoDBSQLite.Adapter.execute(conn, sql, [], []))

      %{conn: conn}
    end

    @membership ["in", "name", ["param", "p"]]

    test "supplies the list wherever the filter appears", %{conn: conn} do
      names = %{"p" => ["apple", "fig"]}

      for {filter, rows} <- [
            {@membership, [[1], [2]]},
            {["not", @membership], [[3], [4]]},
            {["and", [@membership, ["gt", "id", 1]]], [[2]]},
            {["or", @membership, ["eq", "id", 4]], [[1], [2], [4]]},
            {["not", ["and", [@membership, ["gt", "id", 1]]]], [[1], [3], [4]]}
          ] do
        query = segment_query(conn, filter, "name_list")
        assert Selecto.QueryLibrary.parameterized_fields(query, ["s"]) |> Enum.member?("name")
        assert rows(conn, Selecto.apply_segment(query, "s", names)) == rows, inspect(filter)
      end
    end

    test "supplies the list through a segment group", %{conn: conn} do
      segments = %{
        "members" => segment(@membership, "name_list"),
        "s" => %{"segment_groups" => [%{"operator" => "not", "segments" => ["members"]}]}
      }

      query = library_query(conn, segments)
      assert rows(conn, Selecto.apply_segment(query, "s", %{"p" => ["apple"]})) == [[2], [3], [4]]
    end

    # selecto_api decides which fields a caller may filter from these.
    test "is visible as a parameter in segment_filters/2", %{conn: conn} do
      for {filter, expected} <- [
            {@membership, {"name", {:in, {:param, "p"}}}},
            {["not", @membership], {:not, {"name", {:in, {:param, "p"}}}}}
          ] do
        assert conn
               |> segment_query(filter, "name_list")
               |> Selecto.QueryLibrary.segment_filters(["s"])
               |> Enum.map(&Selecto.Expr.normalize_filter/1) == [expected]
      end
    end

    test "leaves scalar equality on a field named in alone", %{conn: conn} do
      for sql <- [
            ~s|CREATE TABLE words(id INTEGER PRIMARY KEY, "in" TEXT)|,
            "INSERT INTO words VALUES(1,'apple'),(2,'fig')"
          ],
          do: assert({:ok, _} = SelectoDBSQLite.Adapter.execute(conn, sql, [], []))

      for {filter, rows} <- [
            {{:eq, :in, {:param, :p}}, [[1]]},
            {{:not, {:eq, :in, {:param, :p}}}, [[2]]}
          ] do
        domain = %{
          name: "Words",
          source: %{
            source_table: "words",
            primary_key: :id,
            fields: [:id, :in],
            redact_fields: [],
            columns: %{id: %{type: :integer}, in: %{type: :string}},
            associations: %{}
          },
          schemas: %{},
          joins: %{},
          query_library: %{
            segments: %{s: %{filters: [filter], parameters: %{p: %{type: :string}}}}
          }
        }

        query =
          Selecto.configure!(domain, conn, adapter: SelectoDBSQLite.Adapter)
          |> Selecto.select(["id"])
          |> Selecto.order_by(["id"])
          |> Selecto.apply_segment(:s, %{p: "apple"})

        assert rows(conn, query) == rows
      end
    end

    test "refuses a scalar parameter and a field reference", %{conn: conn} do
      for filter <- [@membership, ["not", @membership], ["and", [@membership, ["gt", "id", 1]]]] do
        assert_raise ArgumentError, ~r/must supply a list for in/, fn ->
          conn |> segment_query(filter, "string") |> Selecto.apply_segment("s", %{"p" => "apple"})
        end
      end

      assert_raise ArgumentError, ~r/requires a list/, fn ->
        conn
        |> segment_query(["in", "name", ["field", "name"]], "string")
        |> Selecto.apply_segment("s", %{"p" => "apple"})
      end
    end

    defp segment(filter, type),
      do: %{
        "filters" => [filter],
        "parameters" => %{"p" => %{"type" => type, "required" => true}}
      }

    defp segment_query(conn, filter, type),
      do: library_query(conn, %{"s" => segment(filter, type)})

    defp library_query(conn, segments) do
      document =
        @cases
        |> hd()
        |> Map.fetch!("document")
        |> put_in(["query_library", "segments"], segments)

      assert {:ok, domain} = Selecto.Domain.load_json(Jason.encode!(document))

      Selecto.configure!(domain, conn, adapter: SelectoDBSQLite.Adapter)
      |> Selecto.select(["id"])
      |> Selecto.order_by(["id"])
    end

    defp rows(conn, query) do
      {sql, params} = Selecto.to_sql(query)
      assert {:ok, %{rows: rows}} = SelectoDBSQLite.Adapter.execute(conn, sql, params, [])
      rows
    end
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
