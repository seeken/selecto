defmodule Selecto.SubselectJsonDomainTest do
  use ExUnit.Case, async: true

  # JSON-loaded domains key their schemas by string. The "schema.field" string
  # form must find them even when the schema name is also an existing atom.
  @domain_json Jason.encode!(%{
                 "schema_version" => 1,
                 "name" => "Orders",
                 "source" => %{
                   "source_table" => "orders",
                   "primary_key" => "id",
                   "fields" => ["id", "total"],
                   "columns" => %{
                     "id" => %{"type" => "integer"},
                     "total" => %{"type" => "decimal"}
                   },
                   "associations" => %{
                     "lines" => %{
                       "queryable" => "lines",
                       "field" => "lines",
                       "owner_key" => "id",
                       "related_key" => "order_id",
                       "cardinality" => "many"
                     }
                   }
                 },
                 "schemas" => %{
                   "lines" => %{
                     "source_table" => "order_lines",
                     "primary_key" => "id",
                     "fields" => ["id", "order_id", "sku", "quantity"],
                     "columns" => %{
                       "id" => %{"type" => "integer"},
                       "order_id" => %{"type" => "integer"},
                       "sku" => %{"type" => "string"},
                       "quantity" => %{"type" => "integer"}
                     },
                     "associations" => %{}
                   }
                 },
                 "joins" => %{"lines" => %{"type" => "left"}}
               })

  setup do
    # Make sure the schema name exists as an atom, as it would in any app
    # that also names it in code.
    _ = :lines
    {:ok, domain} = Selecto.Domain.load_json(@domain_json)
    {:ok, selecto: Selecto.configure!(domain, nil, validate: false)}
  end

  test "the string form finds a string-keyed schema", %{selecto: selecto} do
    {sql, _params} =
      selecto
      |> Selecto.select(["id", "total"])
      |> Selecto.subselect(["lines.sku,quantity"])
      |> Selecto.to_sql()

    assert sql =~
             ~r/json_build_object\('sku', sub_lines\."sku", 'quantity', sub_lines\."quantity"\)/i

    assert sql =~ ~r/from order_lines sub_lines/i
    assert sql =~ ~r/sub_lines\."order_id" = selecto_root\."id"/i
    assert sql =~ ~r/as "lines"/i
  end

  test "the map form takes an atom target for a string-keyed schema", %{selecto: selecto} do
    {sql, _params} =
      selecto
      |> Selecto.select(["id"])
      |> Selecto.subselect([%{target_schema: :lines, fields: ["sku"], alias: "lines"}])
      |> Selecto.to_sql()

    assert sql =~ ~r/from order_lines sub_lines/i
  end

  test "an unknown schema is still refused", %{selecto: selecto} do
    assert_raise ArgumentError, ~r/Target schema nope not found/, fn ->
      Selecto.subselect(selecto, ["nope.sku"])
    end
  end
end
