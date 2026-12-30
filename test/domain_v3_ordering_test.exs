defmodule Selecto.DomainV3OrderingTest do
  use ExUnit.Case, async: true

  test "a named ordering of a format 3 document is applied" do
    document = %{
      "schema_version" => 3,
      "name" => "products",
      "source" => %{
        "source_table" => "products",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}}
      },
      "query_library" => %{
        "orderings" => %{"by_name" => %{"order_by" => [["name", "desc"], ["id", "asc"]]}}
      }
    }

    {sql, []} =
      document
      |> Selecto.configure!(:mock_connection, adapter: SelectoDBPostgreSQL.Adapter)
      |> Selecto.select(["id"])
      |> Selecto.QueryLibrary.apply_ordering("by_name")
      |> Selecto.to_sql()

    assert sql =~ ~r/order by\s+\S*name\S* desc.*,\s*\S*id\S* asc/is
  end
end
