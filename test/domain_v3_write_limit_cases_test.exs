defmodule Selecto.DomainV3WriteLimitCasesTest do
  @moduledoc """
  Writes that go past a limit of the domain, and some next to them that are allowed. After a
  refusal every table is as before. Go and TypeScript run the same cases.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Write
  alias SelectoDBSQLite.Adapter

  @fixtures Path.expand("fixtures/domain-v3", __DIR__)
  @shared @fixtures |> Path.join("results.cases.json") |> File.read!() |> Decode.decode!()
  @limits @fixtures |> Path.join("write-limits.cases.json") |> File.read!() |> Decode.decode!()
  @base Decode.merge_patch(@shared["domain"], @limits["base_change"])

  for entry <- @limits["writes"] do
    @entry entry
    test entry["id"] do
      domain = Decode.merge_patch(@base, @entry["change"])
      assert Check.check(domain) == []

      {:ok, db} = Exqlite.Sqlite3.open(":memory:")
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)
      tables = create(db, domain, @entry["rows"] || %{})
      {:ok, engine} = Selecto.configure(domain, db, adapter: Adapter)

      before = dump(db, tables)
      caller = Map.merge(@shared["caller"], @entry["caller"] || %{})

      write = Map.take(@entry, ~w(insert update values upsert delete returning context))

      answer =
        Write.execute(engine, write,
          tenant: caller["tenant"],
          scopes: Map.drop(caller, ["tenant", "capabilities"]),
          capabilities: caller["capabilities"] || []
        )

      stored = dump(db, tables)

      if @entry["refused"] do
        assert {:error, %{code: code}} = answer
        refute code == "write_failed"
        assert stored == before
      else
        assert {:ok, _} = answer

        for {table, rows} <- @entry["stored"] || %{}, row <- rows do
          found = Enum.find(stored[table], &(&1["id"] == row["id"]))
          assert found != nil and Map.take(found, Map.keys(row)) == row
        end

        for {table, ids} <- @entry["gone"] || %{},
            id <- ids,
            do: refute(Enum.any?(stored[table], &(&1["id"] == id)))
      end
    end
  end

  defp create(db, domain, more) do
    for %{"source_table" => name} = table <- [domain["source"] | Map.values(domain["schemas"])],
        uniq: true do
      columns = Enum.reject(table["columns"], fn {_name, column} -> column["computed"] end)

      lines =
        Enum.map(columns, fn {column, spec} ->
          ~s("#{column}" #{if spec["type"] == "string", do: "TEXT", else: "INTEGER"})
        end)

      key = table["primary_key"] |> List.wrap() |> Enum.map_join(", ", &~s("#{&1}"))
      run(db, ~s|CREATE TABLE "#{name}" (#{Enum.join(lines, ", ")}, PRIMARY KEY (#{key}))|)

      for source <- [@shared["rows"], more], row <- source[name] || [] do
        insert(db, name, Map.take(row, Enum.map(columns, &elem(&1, 0))))
      end

      name
    end
  end

  defp insert(db, table, row) do
    {names, values} = Enum.unzip(row)
    marks = Enum.map_join(names, ", ", fn _ -> "?" end)
    names = Enum.map_join(names, ", ", &~s("#{&1}"))
    values = Enum.map(values, &if(is_boolean(&1), do: if(&1, do: 1, else: 0), else: &1))
    run(db, ~s|INSERT INTO "#{table}" (#{names}) VALUES (#{marks})|, values)
  end

  defp dump(db, tables) do
    Map.new(tables, fn table ->
      {:ok, %{rows: rows, columns: columns}} =
        Adapter.execute(db, ~s|SELECT * FROM "#{table}" ORDER BY 1, 2|, [], [])

      {table, Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))}
    end)
  end

  defp run(db, sql, params \\ []), do: {:ok, _} = Adapter.execute(db, sql, params, [])
end
