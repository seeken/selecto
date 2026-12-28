defmodule Selecto.DomainV3LookupConformanceTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.JSONSchema
  alias Selecto.Domain.V3.Lookup

  @cases_path Path.expand("fixtures/domain-v3/lookup.cases.json", __DIR__)
  @cases_doc @cases_path |> File.read!() |> Decode.decode!()

  setup_all do
    assert Check.check(@cases_doc["domain"]) == []

    for other <- @cases_doc["others"] || [] do
      assert Check.check(other) == []
    end

    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA temp_store=MEMORY")

    table_cols = collect_table_columns(@cases_doc)

    for {tname, cols_map} <- Enum.sort_by(table_cols, &elem(&1, 0)) do
      ddl =
        cols_map
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map_join(", ", fn {col, type} ->
          sqlt = if type in ["integer", "bigint", "boolean"], do: "INTEGER", else: "TEXT"
          "\"#{col}\" #{sqlt}"
        end)

      :ok = Exqlite.Sqlite3.execute(db, "CREATE TABLE \"#{tname}\" (#{ddl})")
    end

    populate_rows(db, @cases_doc, table_cols)

    {:ok, selecto} = Selecto.configure(@cases_doc["domain"], db, adapter: SelectoDBSQLite.Adapter)

    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    %{
      selecto: selecto,
      others: @cases_doc["others"] || [],
      callers: @cases_doc["callers"]
    }
  end

  defp collect_table_columns(cases_doc) do
    tables =
      [cases_doc["domain"]["source"]] ++
        Map.values(cases_doc["domain"]["schemas"] || %{}) ++
        Enum.map(cases_doc["others"] || [], & &1["source"])

    Enum.reduce(tables, %{}, fn tbl, acc ->
      case tbl do
        %{"source_table" => tname, "columns" => cols} when is_binary(tname) and is_map(cols) ->
          existing = Map.get(acc, tname, %{})

          updated =
            Enum.reduce(cols, existing, fn {col, spec}, m ->
              if is_map(Map.get(spec, "computed")) do
                m
              else
                Map.put_new(m, col, Map.get(spec, "type", "string"))
              end
            end)

          Map.put(acc, tname, updated)

        _ ->
          acc
      end
    end)
  end

  defp populate_rows(db, cases_doc, table_cols) do
    schemas = cases_doc["domain"]["schemas"] || %{}
    source = cases_doc["domain"]["source"]

    cases_doc
    |> Map.get("rows", %{})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(MapSet.new(), fn {sname, rows}, populated ->
      tbl =
        Map.get(schemas, sname) ||
          if(sname == "source" or source["source_table"] == sname, do: source, else: nil)

      case tbl do
        %{"source_table" => tname} ->
          if MapSet.member?(populated, tname) do
            populated
          else
            cols = table_cols |> Map.fetch!(tname) |> Map.keys() |> Enum.sort()
            col_list = Enum.map_join(cols, ", ", &"\"#{&1}\"")
            phs = Enum.map_join(cols, ", ", fn _ -> "?" end)
            sql = "INSERT INTO \"#{tname}\" (#{col_list}) VALUES (#{phs})"

            for row <- rows || [] do
              vals =
                Enum.map(cols, fn c ->
                  case Map.get(row, c) do
                    true -> 1
                    false -> 0
                    v -> v
                  end
                end)

              {:ok, stmt} = Exqlite.Sqlite3.prepare(db, sql)
              :ok = Exqlite.Sqlite3.bind(stmt, vals)
              :done = Exqlite.Sqlite3.step(db, stmt)
              :ok = Exqlite.Sqlite3.release(db, stmt)
            end

            MapSet.put(populated, tname)
          end

        _ ->
          populated
      end
    end)
  end

  defp caller_opts(caller, others) do
    base = [
      tenant: Map.get(caller, "tenant"),
      scopes: Map.get(caller, "scopes", %{}),
      capabilities: Map.get(caller, "capabilities", []),
      read_only: Map.get(caller, "read_only", false),
      domains: others
    ]

    Enum.reduce(
      [max_rows: "max_rows", fields: "fields", filters: "filters", others: "others"],
      base,
      fn {opt_k, str_k}, acc ->
        if Map.has_key?(caller, str_k),
          do: Keyword.put(acc, opt_k, Map.get(caller, str_k)),
          else: acc
      end
    )
  end

  describe "lookup.cases.json conformance" do
    for entry <- @cases_doc["cases"] do
      @entry entry
      test "lookup/#{entry["id"]}", %{selecto: selecto, others: others, callers: callers} do
        caller = Map.fetch!(callers, @entry["caller"])
        ask = @entry["request"]
        want_err = @entry["error"]

        result = Lookup.execute(selecto, ask, caller_opts(caller, others))

        if want_err != nil do
          assert {:error, refused} = result,
                 "case #{@entry["id"]}: expected error #{want_err} (#{@entry["status"]}), got #{inspect(result)}"

          assert refused.code == want_err,
                 "case #{@entry["id"]}: expected code #{want_err}, got #{inspect(refused)}"

          if @entry["status"] != nil do
            assert refused.status == @entry["status"],
                   "case #{@entry["id"]}: expected status #{@entry["status"]}, got #{refused.status}"
          end

          if is_map(@entry["details"]) do
            for {dk, dv} <- @entry["details"] do
              assert Decode.json_equal?(Map.get(refused.details, dk), dv),
                     "case #{@entry["id"]}: detail #{dk} expected #{inspect(dv)}, got #{inspect(refused.details)}"
            end
          end
        else
          assert {:ok, data} = result,
                 "case #{@entry["id"]}: expected success, got #{inspect(result)}"

          assert Decode.json_equal?(data["rows"], @entry["rows"]),
                 "case #{@entry["id"]}: rows mismatch\ngot:  #{inspect(data["rows"])}\nwant: #{inspect(@entry["rows"])}"

          assert data["has_more"] == @entry["has_more"],
                 "case #{@entry["id"]}: has_more mismatch got #{inspect(data["has_more"])}, want #{inspect(@entry["has_more"])}"

          envelope = %{"ok" => true, "data" => data}

          assert :ok == JSONSchema.validate("remote-lookup-success.v1.schema.json", envelope),
                 "case #{@entry["id"]}: response failed remote-lookup-success.v1.schema.json"
        end
      end
    end
  end

  describe "Lookup.describe/3 cross-domain isolation" do
    test "exposes lookup.domain only when caller may use both domains and target does not chain",
         %{
           selecto: selecto,
           others: others,
           callers: callers
         } do
      office = Map.fetch!(callers, "office")

      assert %{"lookup" => %{"search" => true, "domain" => "contacts"}} ==
               Lookup.describe(selecto, %{"column" => "contact_id"}, caller_opts(office, others))

      jobs_only = Map.fetch!(callers, "jobs_only")

      assert nil ==
               Lookup.describe(
                 selecto,
                 %{"column" => "contact_id"},
                 caller_opts(jobs_only, others)
               )

      assert nil ==
               Lookup.describe(selecto, %{"column" => "listed_id"}, caller_opts(office, others))
    end
  end
end
