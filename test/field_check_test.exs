defmodule Selecto.FieldCheckTest do
  # Window function arguments, array_select columns and subselect fields,
  # filters and order name fields of the query, checked as `select` checks
  # them: a withheld, undeclared or made-up column is refused before any SQL.
  use ExUnit.Case, async: true

  defp domain do
    %{
      name: "Items",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id, :name, :secret, :amount],
        redact_fields: [:secret],
        columns: %{
          id: %{type: :integer},
          name: %{type: :string},
          secret: %{type: :string},
          amount: %{type: :integer}
        },
        associations: %{
          orders: %{queryable: :orders, field: :orders, owner_key: :id, related_key: :item_id}
        }
      },
      schemas: %{
        orders: %{
          source_table: "orders",
          primary_key: :order_id,
          fields: [:item_id, :product, :qty, :cost_secret],
          redact_fields: [:cost_secret],
          columns: %{
            order_id: %{type: :integer},
            item_id: %{type: :integer},
            product: %{type: :string},
            qty: %{type: :integer},
            cost_secret: %{type: :integer}
          },
          associations: %{}
        }
      },
      joins: %{orders: %{type: :left, name: "orders"}}
    }
  end

  defp base(opts \\ []),
    do: domain() |> Selecto.configure!(:mock_connection, opts) |> Selecto.select(["id"])

  # Three ways a query gets an `as:` alias of the caller's choosing.
  defp alias_sources(name) do
    [
      &Selecto.window_function(&1, :row_number, [], over: [order_by: ["id"]], as: name),
      &Selecto.array_select(&1, {:array_agg, "amount", as: name}),
      &Selecto.json_select(&1, {:json_extract, "name", "$.a", as: name})
    ]
  end

  defp window(function, arguments) do
    Selecto.window_function(base(), function, arguments, over: [order_by: ["id"]], as: "w")
  end

  defp sql(selecto), do: selecto |> Selecto.to_sql() |> elem(0)

  describe "a window function" do
    test "reads a field, a join field, a number or every row" do
      assert sql(window(:sum, ["amount"])) =~ "SUM(selecto_root.amount)"
      assert sql(window(:sum, [:amount])) =~ "SUM(selecto_root.amount)"
      assert sql(window(:lag, ["name", 2])) =~ "LAG(selecto_root.name"
      assert sql(window(:first_value, ["orders.product"])) =~ "FIRST_VALUE(orders.product)"
      assert sql(window(:sum, [5])) =~ "SUM(5)"
      assert sql(window(:count, ["*"])) =~ "COUNT(*)"
      assert sql(window(:count, [:*])) =~ "COUNT(*)"
    end

    test "refuses another select's alias in its field, PARTITION BY and ORDER BY" do
      for opts <- [[], [mode: :strict]],
          name <- [~s|"selecto_root"."secret"|, "selecto_root.secret", ~s|"selecto_root"|, "w0"],
          source <- alias_sources(name),
          use <- [
            &Selecto.window_function(&1, :max, [name], over: [order_by: ["id"]], as: "w"),
            &Selecto.window_function(&1, :lag, [name, 1], over: [order_by: ["id"]], as: "w"),
            &Selecto.window_function(&1, :row_number, [], over: [partition_by: [name]], as: "w"),
            &Selecto.window_function(&1, :row_number, [], over: [order_by: [name]], as: "w"),
            &Selecto.window_function(&1, :row_number, [],
              over: [order_by: [{name, :desc}]],
              as: "w"
            )
          ] do
        query = source.(base(opts))
        assert_raise ArgumentError, ~r/not found/, fn -> use.(query) end
      end
    end

    test "refuses anything but a field name or a number, with ArgumentError" do
      for opts <- [[], [mode: :strict]],
          term <- [{:raw_sql, "secret"}, {:field, "secret"}, {:subquery, "select 1", []}],
          over <- [
            [order_by: ["id"]],
            [partition_by: [term]],
            [order_by: [{term, :asc}]]
          ] do
        args = if over == [order_by: ["id"]], do: [term], else: ["amount"]

        assert_raise ArgumentError, fn ->
          Selecto.window_function(base(opts), :sum, args, over: over, as: "w")
        end
      end

      for function <- [:ntile, :row_number] do
        assert_raise ArgumentError, fn ->
          window(function, [{:raw_sql, "secret"}])
        end
      end
    end

    test "refuses SQL in place of a field" do
      for {function, arguments} <- [
            {:sum, ["amount + 1"]},
            {:max, ["upper(name)"]},
            {:lead, ["amount - 1"]},
            {:nth_value, ["amount + 1", 2]},
            {:sum, ["selecto_root.amount * 0 + length(selecto_root.secret)"]}
          ] do
        assert_raise ArgumentError, ~r/not found/, fn -> window(function, arguments) end
      end
    end

    test "refuses a withheld or undeclared field" do
      assert_raise ArgumentError, ~r/not found/, fn -> window(:sum, ["secret"]) end
      assert_raise ArgumentError, ~r/not found/, fn -> window(:sum, ["extra"]) end
    end
  end

  describe "array_select" do
    test "reads a declared field" do
      assert sql(Selecto.array_select(base(), {:array_agg, "name", as: "names"})) =~
               ~s|ARRAY_AGG("selecto_root"."name")|
    end

    test "refuses a withheld, undeclared or missing column, and order by a withheld one" do
      for spec <- [
            {:array_agg, "secret", as: "s"},
            {:array_agg, "extra", as: "s"},
            {:array_agg, "nosuch", as: "s"},
            {:array_agg, "orders.cost_secret", as: "s"},
            {:array_agg, "name", order_by: ["secret"], as: "s"}
          ] do
        assert_raise ArgumentError, ~r/not found/, fn -> Selecto.array_select(base(), spec) end
      end
    end

    test "refuses an option a dialect would write as SQL text" do
      for spec <- [
            {:array_cat, "name", [], value_expression: "ARRAY[secret]", as: "a"},
            {:array_agg, "name", column_sql: "secret", as: "a"},
            {:array_agg, "name", order_by_sql: "secret", as: "a"}
          ] do
        assert_raise ArgumentError, ~r/would be written as SQL text/, fn ->
          Selecto.array_select(base(), spec)
        end
      end
    end

    test "refuses such an option in a spec built by hand" do
      spec = %Selecto.Advanced.ArrayOperations.Spec{
        id: "a",
        operation: :array_cat,
        column: "name",
        options: %{value_expression: "ARRAY[secret]"},
        validated: true
      }

      assert_raise ArgumentError, ~r/would be written as SQL text/, fn ->
        Selecto.array_filter(base(), spec)
      end

      assert_raise ArgumentError, ~r/would be written as SQL text/, fn ->
        Selecto.Builder.ArrayOperations.build_array_sql(spec, [], base())
      end
    end

    test "still concatenates arrays that Selecto writes itself" do
      assert sql(Selecto.select(base(), [{:array_cat, "name", "name"}])) =~ "ARRAY_CAT("
    end
  end

  describe "json_select" do
    test "refuses an option a dialect would write as SQL text" do
      # The operation contract already refuses these at the call.
      for spec <- [
            {:json_extract, "name", "$.a", column_sql: "secret", as: "j"},
            {:json_agg, "name", column_sql: "secret", as: "j"},
            {:json_object_agg, "id", "name", key_sql: "secret", value_sql: "secret", as: "j"}
          ] do
        assert_raise Selecto.Advanced.JsonOperations.ValidationError,
                     ~r/unsupported arguments/,
                     fn ->
                       Selecto.json_select(base(), spec)
                     end
      end

      # A spec built by hand is refused when SQL is built from it.
      spec = %Selecto.Advanced.JsonOperations.Spec{
        id: "j",
        operation: :json_agg,
        column: "name",
        options: %{column_sql: "secret"},
        validated: true
      }

      assert_raise ArgumentError, ~r/would be written as SQL text/, fn ->
        Selecto.Builder.JsonOperations.build_json_select(spec, adapter: base().adapter)
      end
    end
  end

  describe "a subselect" do
    defp orders(config), do: Map.merge(%{fields: ["product"], target_schema: :orders}, config)

    test "reads, filters and orders by declared fields, and orders by the primary key" do
      for spec <- [
            ["orders.product,qty"],
            [orders(%{filters: [{"qty", 3}]})],
            [orders(%{order_by: [{:desc, "qty"}]})],
            [orders(%{order_by: [{"desc", "qty"}]})],
            [orders(%{order_by: [{:desc, :order_id}]})],
            [orders(%{order_by: [{:asc, "qty"}], limit: 1})]
          ] do
        assert [_config] = Selecto.subselect(base(), spec).set.subselected
      end

      assert [_config] =
               Selecto.subselect(base(), ["orders.product"], order_by: [:order_id]).set.subselected
    end

    test "refuses a withheld field, filter or order" do
      assert_raise ArgumentError, ~r/not found in schema orders/, fn ->
        Selecto.subselect(base(), ["orders.cost_secret"])
      end

      assert_raise ArgumentError, ~r/filters are invalid/, fn ->
        Selecto.subselect(base(), [orders(%{filters: [{"cost_secret", 100}]})])
      end

      for order <- [[{:desc, "cost_secret"}], [:cost_secret]] do
        assert_raise ArgumentError, ~r/order is invalid/, fn ->
          Selecto.subselect(base(), [orders(%{order_by: order})])
        end

        assert_raise ArgumentError, ~r/order is invalid/, fn ->
          Selecto.subselect(base(), ["orders.product"], order_by: order)
        end
      end
    end

    test "refuses an order by an undeclared or missing column" do
      for order <- [["undeclared"], ["nosuch"], [{:asc, "undeclared"}], [{:asc, 1}], "qty"] do
        assert_raise ArgumentError, ~r/order is invalid/, fn ->
          Selecto.subselect(base(), [orders(%{order_by: order})])
        end
      end
    end
  end
end
