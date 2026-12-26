defmodule Selecto.HiddenScopeFieldsTest do
  # A scope that the domain or the engine holds may be on a field that the domain
  # redacts. A text search may not name one, whichever way it is written.
  use ExUnit.Case, async: true

  @adapters [SelectoDBPostgreSQL.Adapter, SelectoDBSQLite.Adapter]

  defp relation(table, associations \\ %{}) do
    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: [:id, :tenant_id, :dept_id, :open, :secret],
      redact_fields: [:tenant_id, :secret],
      columns: %{
        id: %{type: :integer},
        tenant_id: %{type: :integer},
        dept_id: %{type: :integer},
        open: %{type: :string},
        secret: %{type: :string}
      },
      associations: associations
    }
  end

  defp domain(more) do
    Map.merge(
      %{
        name: "Staff",
        source:
          relation("hs_staff", %{
            dept: %{queryable: :depts, field: :dept, owner_key: :dept_id, related_key: :id}
          }),
        schemas: %{depts: relation("hs_depts")},
        joins: %{dept: %{type: :left, name: "dept"}}
      },
      more
    )
  end

  defp staff(adapter, more \\ %{}) do
    Selecto.configure!(domain(more), [], adapter: adapter)
  end

  defp tenant(selecto), do: Selecto.with_tenant(selecto, %{tenant_id: 7})

  for adapter <- @adapters do
    @adapter adapter

    test "a redacted tenant field and required filters limit a read on #{inspect(adapter)}" do
      required = %{
        required_filters: [
          {"secret", "x"},
          {"dept.secret", "y"},
          {:related_exists, "dept", {"secret", "z"}}
        ]
      }

      {sql, params} =
        @adapter
        |> staff(required)
        |> tenant()
        |> Selecto.select(["open", "dept.open"])
        |> Selecto.to_sql()

      assert sql =~ ~r/tenant_id\W* = /
      assert sql =~ ~r/secret\W* = /
      assert 7 in params and "x" in params and "y" in params and "z" in params
    end

    test "a text search on #{inspect(adapter)} names public fields only" do
      for field <- ["secret", "dept.secret", "missing"] do
        for search <- [
              &Selecto.filter(&1, {[field], {:text_search, "x"}}),
              &Selecto.filter(&1, {["open", field], {:text_search, "x"}}),
              &Selecto.filter(&1, {field, {:text_search, "x"}}),
              &Selecto.text_search_rank(&1, [field], query: "x"),
              &Selecto.text_search_rank(&1, [field], query: "x", configuration: "simple")
            ] do
          named = field |> String.split(".") |> List.last()

          assert_raise ArgumentError, ~r/'?#{named}/, fn ->
            @adapter
            |> staff()
            |> tenant()
            |> Selecto.select(["open"])
            |> search.()
            |> Selecto.to_sql()
          end
        end
      end
    end
  end
end
