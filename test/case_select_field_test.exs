defmodule Selecto.CaseSelectFieldTest do
  # The tested column of case_select is a field of the query: resolved,
  # qualified and checked as a selected field is, never written as given.
  use ExUnit.Case, async: false

  alias Selecto.Expr

  @statements [
    ~s|CREATE TABLE case_accounts (id INTEGER, tenant_id INTEGER, "user" TEXT, active INTEGER, secret TEXT)|,
    ~s|CREATE TABLE case_orders (id INTEGER, tenant_id INTEGER, account_id INTEGER, "user" TEXT, "current_date" TEXT, "Mixed Name" TEXT, amount NUMERIC(10,2), day DATE, secret TEXT, undeclared TEXT, hidden_doc TEXT)|,
    "INSERT INTO case_accounts VALUES (1, 7, 'ann', 1, 's1'), (1, 8, 'other tenant', 1, 's8'), (2, 7, 'bob', 0, 's2')",
    ~s|INSERT INTO case_orders VALUES (1, 7, 1, 'ann', 'x', 'm', 10.50, '2026-01-01', 's1', 'u1', '{"k":"s1"}'), (2, 7, 2, 'bob', 'y', 'n', 20, '2026-02-01', 's2', 'u2', NULL), (3, 7, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL), (4, 8, 1, 'ann', 'x', 'm', 10.50, '2026-01-01', 's8', 'u8', NULL)|
  ]

  defp domain do
    %{
      name: "Orders",
      source: %{
        source_table: "case_orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [
          :id,
          :tenant_id,
          :account_id,
          :user,
          :current_date,
          :"Mixed Name",
          :amount,
          :day,
          :secret,
          :hidden_doc,
          :loud
        ],
        redact_fields: [:secret, :hidden_doc],
        columns: %{
          :id => %{type: :integer},
          :tenant_id => %{type: :integer},
          :account_id => %{type: :integer},
          :user => %{type: :string},
          :current_date => %{type: :string},
          :"Mixed Name" => %{type: :string},
          :amount => %{type: :decimal},
          :day => %{type: :date},
          :secret => %{type: :string},
          :hidden_doc => %{type: :json},
          :loud => %{
            type: :string,
            computed: %{kind: :expression, expression: ["upper", ["field", "user"]]}
          }
        },
        associations: %{
          account: %{
            queryable: :accounts,
            field: :account,
            owner_key: :account_id,
            related_key: :id,
            cardinality: :one,
            where: %{active: 1}
          }
        }
      },
      schemas: %{
        accounts: %{
          source_table: "case_accounts",
          primary_key: :id,
          tenant_field: :tenant_id,
          fields: [:id, :tenant_id, :user, :active, :secret],
          redact_fields: [:secret],
          columns: %{
            id: %{type: :integer},
            tenant_id: %{type: :integer},
            user: %{type: :string},
            active: %{type: :integer},
            secret: %{type: :string}
          },
          associations: %{}
        }
      },
      joins: %{account: %{type: :left, name: "account"}}
    }
  end

  defp query(adapter, db, opts) do
    domain()
    |> Selecto.configure!(db, [adapter: adapter] ++ opts)
    |> Selecto.with_tenant(7)
    |> Selecto.order_by(["id"])
  end

  defp labels(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    Enum.map(rows, &List.last/1)
  end

  defp check_fields(adapter, db, typed \\ []) do
    for opts <- [[], [mode: :strict]],
        {field, values, expected} <-
          typed ++
            [
              {"user", ["ann", "bob"], ["A", "B", "other"]},
              {"current_date", ["x", "y"], ["A", "B", "other"]},
              {"Mixed Name", ["m", "n"], ["A", "B", "other"]},
              {"loud", ["ANN", "BOB"], ["A", "B", "other"]},
              # Account 2 is inactive, and account 1 exists in both tenants.
              {"account.user", ["ann", "bob"], ["A", "other", "other"]},
              {"account.user", ["other tenant", "ann"], ["B", "other", "other"]}
            ] do
      query = adapter |> query(db, opts) |> Selecto.select(["id"])
      clauses = Enum.zip(values, ["A", "B"])
      searched = Enum.map(clauses, fn {value, label} -> {[{field, value}], label} end)
      options = [else: "other", as: "label"]

      assert labels(Selecto.case_select(query, field, clauses, options)) == expected, field
      assert labels(Selecto.case_when_select(query, searched, options)) == expected, field
    end
  end

  defp check_refusals(adapter, db) do
    for opts <- [[], [mode: :strict]],
        field <- [
          "secret",
          "account.secret",
          "hidden_doc.k",
          "undeclared",
          "case_orders.user",
          "upper(secret)"
        ] do
      query = adapter |> query(db, opts) |> Selecto.select(["id"])

      assert_raise ArgumentError, ~r/not found/, fn ->
        Selecto.case_select(query, field, [{"s1", "A"}], as: "label")
      end
    end
  end

  # A database gives no type to a parameter that is a result of a CASE.
  defp check_plain_values(adapter, db) do
    query = domain() |> Selecto.configure!(db, adapter: adapter) |> Selecto.with_tenant(7)
    first = {"id", 1}

    results = fn selector ->
      assert {:ok, {rows, _, _}} =
               query |> Selecto.select([Expr.as(selector, "e")]) |> Selecto.execute()

      List.flatten(rows)
    end

    assert Enum.sort(results.(Expr.case_when([{first, 1}], 0))) |> Enum.uniq() == [0, 1]
    assert results.({:sum, Expr.case_when([{first, 1}], 0)}) == [1]
    assert 1 in results.(Expr.case_when([{first, 1}]))
    assert nil in results.(Expr.case_when([{first, 1}]))
    assert Enum.any?(results.(Expr.case_when([{first, true}], false)), &(&1 in [true, 1]))
  end

  describe "on SQLite" do
    setup do
      {:ok, db} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)
      for statement <- @statements, do: :ok = Exqlite.Sqlite3.execute(db, statement)
      %{db: db}
    end

    test("tests root, joined and computed fields", %{db: db},
      do: check_fields(SelectoDBSQLite.Adapter, db)
    )

    test("gives a CASE of plain values a type", %{db: db},
      do: check_plain_values(SelectoDBSQLite.Adapter, db)
    )

    test("refuses withheld fields and names that are not fields", %{db: db},
      do: check_refusals(SelectoDBSQLite.Adapter, db)
    )
  end

  describe "on PostgreSQL" do
    @describetag :requires_db

    setup do
      {:ok, db} =
        Postgrex.start_link(Selecto.PostgresTestServer.options(pool_size: 1))

      for statement <- @statements do
        statement = String.replace(statement, "CREATE TABLE", "CREATE TEMPORARY TABLE")
        Postgrex.query!(db, statement, [])
      end

      %{db: db}
    end

    test "tests root, joined, computed and typed fields", %{db: db} do
      check_fields(SelectoDBPostgreSQL.Adapter, db, [
        {"amount", [Decimal.new("10.5"), Decimal.new("20")], ["A", "B", "other"]},
        {"day", [~D[2026-01-01], ~D[2026-02-01]], ["A", "B", "other"]}
      ])
    end

    test("gives a CASE of plain values a type", %{db: db},
      do: check_plain_values(SelectoDBPostgreSQL.Adapter, db)
    )

    test("refuses withheld fields and names that are not fields", %{db: db},
      do: check_refusals(SelectoDBPostgreSQL.Adapter, db)
    )
  end

  test "a simple CASE cannot be built without its query" do
    spec = Selecto.Advanced.CaseExpression.create_simple_case("user", [{"ann", "A"}])

    assert_raise ArgumentError, ~r/needs the query/, fn ->
      Selecto.Builder.CaseExpression.build_case_expression(spec)
    end
  end
end
