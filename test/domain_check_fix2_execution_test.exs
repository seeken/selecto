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

    for version <- [1, 2], form <- ["segments", "segment_groups"] do
      source = %{
        "source_table" => "items",
        "primary_key" => "id",
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}},
        "associations" => %{}
      }

      source = if version == 1, do: Map.put(source, "fields", ["id", "name"]), else: source

      included =
        if form == "segments", do: ["a"], else: [%{"operator" => "and", "segments" => ["a"]}]

      doc = %{
        "schema_version" => version,
        "name" => "Items",
        "source" => source,
        "joins" => %{},
        "query_library" => %{
          "segments" => %{
            "a" => %{
              "parameters" => %{"p" => %{"type" => "integer"}},
              "filters" => [["eq", "id", ["param", "p"]]]
            },
            "b" => %{form => included, "filters" => [["eq", "id", ["param", "p"]]]}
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

  test "native atom parameter keys accept portable string operands" do
    domain = %{
      name: "Items",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      query_library: %{
        segments: %{
          s: %{parameters: %{p: %{type: :integer}}, filters: [["eq", "id", ["param", "p"]]]}
        }
      }
    }

    assert {:ok, _, _} = Domain.validate(domain)
  end

  test "unsupported portable operators fail at load even under boolean groups" do
    for op <- ["starts_with", "csv_in"],
        filter <- [[op, "name", "ap"], ["not", [op, "name", "ap"]]] do
      doc = %{
        "schema_version" => 2,
        "name" => "Items",
        "source" => %{
          "source_table" => "items",
          "primary_key" => "id",
          "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}},
          "associations" => %{}
        },
        "schemas" => %{},
        "joins" => %{},
        "query_library" => %{"segments" => %{"s" => %{"filters" => [filter]}}}
      }

      refute Domain.check(doc)["valid"]
      assert {:error, _} = Domain.load_json(Jason.encode!(doc))
    end
  end

  test "unknown exists association has only its structural diagnostic" do
    doc = %{
      "schema_version" => 2,
      "name" => "Items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "columns" => %{"id" => %{"type" => "integer"}},
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{},
      "query_library" => %{
        "segments" => %{"s" => %{"filters" => [["exists", "nope", ["eq", "id", 1]]]}}
      }
    }

    assert Enum.map(Domain.check(doc)["errors"], & &1["code"]) == ["invalid_query_library"]
  end
end
