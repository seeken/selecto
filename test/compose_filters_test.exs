defmodule Selecto.ComposeFiltersTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  # An overlay adds to required_filters and association where clauses, and takes none away.
  @shared "fixtures/compose_filters.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  for %{"name" => name} = shared_case <- @shared["cases"] do
    @shared_case shared_case

    test name do
      composed = Domain.compose(@shared["base"], @shared_case["overlays"])

      if @shared_case["refused"] do
        assert {:error, _diagnostics} = composed
      else
        {:ok, %{domain: domain}, _diagnostics} = composed
        {:ok, contract} = Domain.contract_json(domain)

        for {place, filters} <- @shared_case["filters"] do
          actual =
            case place do
              "domain" ->
                contract["required_filters"] || []

              "owner" ->
                get_in(contract, ["source", "associations", "owner", "where"]) || []

              "team" ->
                get_in(contract, ["schemas", "people", "associations", "team", "where"]) || []
            end

          assert {place, actual} == {place, filters}
        end
      end
    end
  end

  test "an owned child association keeps its where filters across overlays" do
    base = %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"}
        },
        "associations" => %{
          "lines" => %{
            "to" => "lines",
            "on" => %{"id" => "order_id"},
            "cardinality" => "many",
            "join" => "left",
            "owned" => true,
            "write" => ["insert", "update"]
          }
        }
      },
      "schemas" => %{
        "lines" => %{
          "source_table" => "order_lines",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "columns" => %{
            "id" => %{"type" => "integer"},
            "tenant_id" => %{"type" => "integer"},
            "order_id" => %{"type" => "integer"},
            "qty" => %{"type" => "integer", "write" => ["insert", "update"]},
            "state" => %{"type" => "string", "write" => ["insert", "update"]}
          }
        }
      },
      "writes" => %{"insert" => %{}, "update" => %{}}
    }

    overlay = fn filters ->
      %{"source" => %{"associations" => %{"lines" => %{"where" => filters}}}}
    end

    overlays = Enum.map([[["eq", "state", "ok"]], [["gt", "qty", 0]], []], overlay)
    {:ok, %{domain: domain}, _diagnostics} = Domain.compose(base, overlays)

    assert get_in(domain, ["source", "associations", "lines", "where"]) == [
             ["eq", "state", "ok"],
             ["gt", "qty", 0]
           ]

    base_with_where =
      put_in(base, ["source", "associations", "lines", "where"], [["eq", "state", "ok"]])

    assert {:error, _diagnostics} = Domain.compose(base_with_where, [overlay.(nil)])
  end

  test "layered overlays combine required_filters and association where without removing any" do
    overlay = %{
      "required_filters" => [["lt", "total", 100]],
      "source" => %{"associations" => %{"owner" => %{"where" => [["eq", "age", 18]]}}}
    }

    {:ok, %{domain: domain}, _diagnostics} = Domain.compose(@shared["base"], [overlay])

    assert domain["required_filters"] == [
             ["gt", "total", 0],
             ["eq", "status", "open"],
             ["lt", "total", 100]
           ]

    assert get_in(domain, ["source", "associations", "owner", "where"]) == [
             ["eq", "state", "active"],
             ["eq", "age", 18]
           ]
  end
end
