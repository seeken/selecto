defmodule Selecto.QueryLibraryTextParametersTest do
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias Selecto.QueryLibrary
  alias SelectoDBSQLite.Adapter

  @text_operators [
    :starts_with,
    :text_contains,
    :ends_with,
    :starts_with_ci,
    :text_contains_ci,
    :ends_with_ci
  ]

  setup do
    assert {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    assert {:ok, _} =
             Adapter.execute(connection, "CREATE TABLE items (id INTEGER, name TEXT)", [], [])

    for {id, name} <- [
          {1, "A%_!tail"},
          {2, "headA%_!tail"},
          {3, "headA%_!"},
          {4, "Axx!tail"},
          {5, "unrelated"}
        ] do
      assert {:ok, _} =
               Adapter.execute(connection, "INSERT INTO items VALUES (?, ?)", [id, name], [])
    end

    {:ok, connection: connection}
  end

  for operation <- @text_operators do
    @operation operation

    test "#{operation} helper parameters match canonical SQL and SQLite results", context do
      operation = @operation
      helper = {operation, :name, {:param, :needle}}
      canonical = {:name, {operation, {:param, :needle}}}

      needle =
        if operation in [:starts_with_ci, :text_contains_ci, :ends_with_ci],
          do: "a%_!",
          else: "A%_!"

      query = configured(context.connection, helper)
      assert QueryLibrary.parameterized_fields(query, [:named]) == ["name"]
      assert apply(Expr, operation, [:name, {:param, :needle}]) == canonical
      assert Expr.normalize_filter(helper) == canonical

      applied = Selecto.apply_segment(query, :named, needle: needle)

      equivalent =
        context.connection
        |> configured(canonical)
        |> Selecto.apply_segment(:named, %{"needle" => needle})

      assert Selecto.to_sql(applied) == Selecto.to_sql(equivalent)
      {sql, params} = Selecto.to_sql(applied)
      escaped = if needle == "a%_!", do: "a!%!_!!", else: "A!%!_!!"

      {pattern, ids} = expected_match(operation, escaped)

      assert sql =~ "LIKE ? ESCAPE '!'"
      assert params == [pattern]
      refute sql =~ needle
      assert {:ok, %{rows: rows}} = Adapter.execute(context.connection, sql, params, [])
      assert rows == Enum.map(ids, &[&1])
    end
  end

  test "parameterized_fields follows composed boolean groups without resolving parameters",
       context do
    filters = Enum.map(@text_operators, &{&1, :name, {:param, :needle}})
    query = configured(context.connection, {:not, {:or, filters}})
    assert QueryLibrary.parameterized_fields(query, [:named]) == ["name"]
    assert QueryLibrary.parameterized_fields(query.domain, [:named]) == ["name"]
  end

  test "missing, unknown and non-string parameters raise structured library errors", context do
    for operation <- @text_operators,
        filter <- [{operation, :name, {:param, :needle}}, {:name, {operation, {:param, :needle}}}] do
      query = configured(context.connection, filter)

      for params <- [
            %{},
            %{other: "text"},
            %{needle: 42},
            %{needle: 1.5},
            %{needle: true},
            %{needle: ["text"]},
            %{needle: %{}},
            %{needle: Decimal.new("1")}
          ] do
        assert_raise ArgumentError, fn -> Selecto.apply_segment(query, :named, params) end
      end

      undeclared = configured(context.connection, filter, %{})
      assert_raise ArgumentError, fn -> Selecto.apply_segment(undeclared, :named) end
    end
  end

  test "malformed literal operands and resolved non-text types fail closed", context do
    for operation <- @text_operators, value <- [nil, 42, [], %{}, {:param, []}] do
      error =
        assert_raise Selecto.Error, fn -> Expr.normalize_filter({operation, :name, value}) end

      assert error.type == :validation_error

      query = configured(context.connection, {:name, {operation, value}}, %{})

      error =
        try do
          query |> Selecto.apply_segment(:named) |> Selecto.to_sql()
          nil
        rescue
          error -> error
        end

      assert error.__struct__ in [Selecto.Error, ArgumentError]
    end

    for operation <- @text_operators, {type, value} <- [{:integer, 42}, {:string, nil}] do
      query =
        configured(context.connection, {operation, :name, {:param, :needle}}, %{
          needle: %{type: type}
        })

      assert_raise Selecto.Error, fn ->
        query |> Selecto.apply_segment(:named, needle: value) |> Selecto.to_sql()
      end
    end
  end

  test "text parameters cannot gain fixed-filter access to redacted fields", context do
    for operation <- @text_operators do
      query = configured(context.connection, {operation, :name, {:param, :needle}})
      domain = put_in(query.domain, [:source, :redact_fields], [:name])
      query = Selecto.configure!(domain, context.connection, adapter: Adapter)
      assert QueryLibrary.parameterized_fields(query, [:named]) == ["name"]

      assert_raise ArgumentError, ~r/name/, fn ->
        query
        |> Selecto.select([:id])
        |> Selecto.apply_segment(:named, needle: "A")
        |> Selecto.to_sql()
      end
    end
  end

  test "other helper predicates retain parameter substitution and canonical parity", context do
    for {helper, canonical, params, specs} <-
          [
            {{:like, :name, {:param, :needle}}, {:name, {:like, {:param, :needle}}},
             %{needle: "A%"}, %{needle: %{type: :string}}},
            {{:case_insensitive_like, :name, {:param, :needle}},
             {:name, {:case_insensitive_like, {:param, :needle}}}, %{needle: "a%"},
             %{needle: %{type: :string}}},
            {{:in, :id, {:param, :ids}}, {:id, {:in, {:param, :ids}}}, %{ids: [1, 3]},
             %{ids: %{type: :id_list}}},
            {{:in, :id, [{:param, :minimum}]}, {:id, {:in, [{:param, :minimum}]}},
             %{minimum: "1"}, %{minimum: %{type: :integer}}},
            {{:not_in, :id, [{:param, :minimum}]}, {:id, {:not_in, [{:param, :minimum}]}},
             %{minimum: "1"}, %{minimum: %{type: :integer}}},
            {{:between, :id, {:param, :minimum}, {:param, :maximum}},
             {:id, {:between, {:param, :minimum}, {:param, :maximum}}},
             %{minimum: "1", maximum: "3"},
             %{minimum: %{type: :integer}, maximum: %{type: :integer}}}
          ] ++
            Enum.map([:eq, :neq, :gt, :gte, :lt, :lte], fn operation ->
              value =
                if operation == :eq,
                  do: {:param, :minimum},
                  else: {if(operation == :neq, do: :ne, else: operation), {:param, :minimum}}

              {{operation, :id, {:param, :minimum}}, {:id, value}, %{minimum: "2"},
               %{minimum: %{type: :integer}}}
            end) do
      query = configured(context.connection, helper, specs)
      assert QueryLibrary.parameterized_fields(query, [:named]) != []
      applied = Selecto.apply_segment(query, :named, params)

      equivalent =
        context.connection
        |> configured(canonical, specs)
        |> Selecto.apply_segment(:named, params)

      assert Selecto.query_filters(applied) == Selecto.query_filters(equivalent)

      outcome = compile_outcome(applied)
      assert outcome == compile_outcome(equivalent)

      case outcome do
        {:ok, {sql, values}} ->
          assert {:ok, _} = Adapter.execute(context.connection, sql, values, [])

        {:refused, _reason} ->
          # The test dialect has no renderer for case_insensitive_like.
          assert elem(helper, 0) == :case_insensitive_like
      end
    end
  end

  defp compile_outcome(query) do
    {:ok, Selecto.to_sql(query)}
  rescue
    error in Selecto.Builder.ScopeRefusal -> {:refused, error.reason}
  end

  defp expected_match(operation, escaped) do
    case operation do
      op when op in [:starts_with, :starts_with_ci] -> {escaped <> "%", [1]}
      op when op in [:text_contains, :text_contains_ci] -> {"%" <> escaped <> "%", [1, 2, 3]}
      op when op in [:ends_with, :ends_with_ci] -> {"%" <> escaped, [3]}
    end
  end

  defp configured(connection, filter, parameters \\ %{needle: %{type: :string, required: true}}) do
    domain = %{
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id, :name],
        redact_fields: [],
        columns: %{id: %{type: :integer}, name: %{type: :string}},
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      query_library: %{segments: %{named: %{filters: [filter], parameters: parameters}}}
    }

    domain
    |> Selecto.configure!(connection, adapter: Adapter)
    |> Selecto.select([:id])
    |> Selecto.order_by([:id])
  end
end
