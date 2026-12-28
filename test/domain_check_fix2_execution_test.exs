defmodule Selecto.DomainCheckFix2ExecutionTest do
  use ExUnit.Case, async: true
  alias Selecto.Domain
  alias Selecto.Runtime.Context
  alias SelectoDBSQLite.Adapter

  test "missing schemas and inherited portable parameters load, configure and query" do
    {:ok, conn} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(conn) end)
    {:ok, _} = Adapter.execute(conn, "CREATE TABLE items(id INTEGER, name TEXT)", [], [])
    {:ok, _} = Adapter.execute(conn, "INSERT INTO items VALUES (1, 'apple'), (2, 'fig')", [], [])

    for form <- ["segments", "segment_groups"] do
      included =
        if form == "segments", do: ["a"], else: [%{"operator" => "and", "segments" => ["a"]}]

      doc = %{
        "schema_version" => 3,
        "name" => "items",
        "source" => %{
          "source_table" => "items",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}}
        },
        "query_library" => %{
          "segments" => %{
            "a" => %{
              "parameters" => %{"p" => %{"type" => "integer"}},
              "filters" => [["eq", "id", ["param", "p"]]]
            },
            "b" => %{
              "parameters" => %{"p" => %{"type" => "integer"}},
              form => included,
              "filters" => [["eq", "id", ["param", "p"]]]
            }
          }
        }
      }

      assert Domain.check(doc)["valid"]
      assert {:ok, domain} = Domain.load_json(Jason.encode!(doc))
      assert domain.schemas == %{}

      q =
        domain
        |> Selecto.configure!(Context.new(Adapter, conn), adapter: Adapter)
        |> Selecto.select(["id"])
        |> Selecto.apply_segment("b", %{"p" => 2})

      assert {:ok, {[[2]], _, _}} = Selecto.execute(q, analyze_complexity: false)
    end
  end

  test "unsupported portable operators fail at load even under boolean groups" do
    for op <- ["csv_in", "bogus_op"],
        filter <- [[op, "name", "ap"], ["not", [op, "name", "ap"]]] do
      doc = %{
        "schema_version" => 3,
        "name" => "items",
        "source" => %{
          "source_table" => "items",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}}
        },
        "query_library" => %{"segments" => %{"s" => %{"filters" => [filter]}}}
      }

      refute Domain.check(doc)["valid"]
      assert {:error, _} = Domain.load_json(Jason.encode!(doc))
    end
  end

  test "unknown exists association fails validation cleanly" do
    doc = %{
      "schema_version" => 3,
      "name" => "items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "columns" => %{"id" => %{"type" => "integer"}}
      },
      "query_library" => %{
        "segments" => %{"s" => %{"filters" => [["exists", "nope", ["eq", "id", 1]]]}}
      }
    }

    result = Domain.check(doc)
    refute result["valid"]
    assert result["errors"] != []
  end
end
