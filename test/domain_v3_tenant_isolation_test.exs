defmodule Selecto.DomainV3TenantIsolationTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Decode, Write}
  alias SelectoDBSQLite.Adapter

  @fixture Path.expand("fixtures/domain-v3/tenant-isolation.cases.json", __DIR__)
           |> File.read!()
           |> Decode.decode!()
  @rows @fixture["rows"]
  @insert @fixture["insert"]
  @columns ~w(id org_id site_no note)

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    :ok =
      Exqlite.Sqlite3.execute(
        db,
        "CREATE TABLE items(id INTEGER PRIMARY KEY, org_id INTEGER, site_no INTEGER, note INTEGER)"
      )

    for row <- @rows do
      {:ok, _} = Adapter.execute(db, "INSERT INTO items VALUES (?,?,?,?)", values(row), [])
    end

    {:ok, engine} = Selecto.configure(@fixture["domain"], db, adapter: Adapter)
    %{engine: engine, db: db}
  end

  for {name, caller} <- @fixture["callers"],
      op <- ~w(update delete insert),
      row <- if(op == "insert", do: [@insert], else: @rows) do
    @caller caller
    @op op
    @row row
    test "#{name} #{op} #{row["id"]}", %{engine: engine, db: db} do
      tenant = @caller["tenant"]
      site = @caller["site"]
      row = @row
      op = @op
      key = Map.take(row, ["id"])

      request =
        case op do
          "insert" -> %{"insert" => row}
          "update" -> %{"update" => key, "values" => %{"note" => 1}}
          "delete" -> %{"delete" => key}
        end

      result =
        Write.execute(engine, request, tenant: tenant, scopes: Map.delete(@caller, "tenant"))

      expected =
        cond do
          is_nil(tenant) or is_nil(site) ->
            assert {:error, %{code: "no_tenant"}} = result
            @rows

          op == "insert" ->
            assert {:ok, _} = result
            @rows ++ [Map.merge(row, %{"org_id" => tenant, "site_no" => site})]

          row["org_id"] != tenant or row["site_no"] != site ->
            assert {:error, %{code: "no_row"}} = result
            @rows

          op == "delete" ->
            assert {:ok, _} = result
            List.delete(@rows, row)

          true ->
            assert {:ok, _} = result

            Enum.map(@rows, fn
              ^row -> %{row | "note" => 1}
              other -> other
            end)
        end

      {:ok, %{rows: stored}} =
        Adapter.execute(db, "SELECT id, org_id, site_no, note FROM items ORDER BY id", [], [])

      assert stored == Enum.map(expected, &values/1)
    end
  end

  defp values(row), do: Enum.map(@columns, &Map.fetch!(row, &1))
end
