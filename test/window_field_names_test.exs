defmodule Selecto.WindowFieldNamesTest do
  # A window reads fields of the query, written as select writes them: a
  # declared field works whatever its name, through the function, PARTITION
  # BY and ORDER BY, at the root, through a join and when computed. A name written in quotes,
  # SQL text and a withheld field are refused. These run against databases.
  use ExUnit.Case, async: false

  @statements [
    ~s|CREATE TABLE win_accounts (id INTEGER, tenant_id INTEGER, "user" TEXT, "Rank" INTEGER, "group by" TEXT, secret INTEGER)|,
    ~s|CREATE TABLE win_orders (id INTEGER, tenant_id INTEGER, account_id INTEGER, "user" TEXT, "Mixed Case" INTEGER, "with space" INTEGER, "order" INTEGER, amount INTEGER, secret INTEGER)|,
    ~s|INSERT INTO win_accounts VALUES (1, 7, 'ann', 2, 'g1', 91), (2, 7, 'bob', 1, 'g1', 92), (1, 8, 'other tenant', 9, 'g9', 98)|,
    ~s|INSERT INTO win_orders VALUES (1, 7, 1, 'ann', 10, 1, 3, 100, 51), (2, 7, 2, 'bob', 20, 1, 1, 200, 52), (3, 7, 1, 'ann', 30, 2, 2, 300, 53), (4, 8, 1, 'zed', 40, 2, 4, 400, 58)|
  ]

  defp domain do
    %{
      name: "Orders",
      source: %{
        source_table: "win_orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [
          :id,
          :tenant_id,
          :account_id,
          :user,
          :"Mixed Case",
          :"with space",
          :order,
          :amount,
          :secret,
          :loud
        ],
        redact_fields: [:secret],
        columns: %{
          :id => %{type: :integer},
          :tenant_id => %{type: :integer},
          :account_id => %{type: :integer},
          :user => %{type: :string},
          :"Mixed Case" => %{type: :integer},
          :"with space" => %{type: :integer},
          :order => %{type: :integer},
          :amount => %{type: :integer},
          :secret => %{type: :integer},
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
            cardinality: :one
          }
        }
      },
      schemas: %{
        accounts: %{
          source_table: "win_accounts",
          primary_key: :id,
          tenant_field: :tenant_id,
          fields: [:id, :tenant_id, :user, :Rank, :"group by", :secret],
          redact_fields: [:secret],
          columns: %{
            :id => %{type: :integer},
            :tenant_id => %{type: :integer},
            :user => %{type: :string},
            :Rank => %{type: :integer},
            :"group by" => %{type: :string},
            :secret => %{type: :integer}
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
    |> Selecto.select(["id"])
    |> Selecto.order_by(["id"])
  end

  defp window_values(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    Enum.map(rows, fn row -> row |> List.last() |> plain() end)
  end

  defp plain(%Decimal{} = value), do: Decimal.to_integer(value)
  defp plain(value) when is_float(value), do: trunc(value)
  defp plain(value), do: value

  # Rows 1..3 of tenant 7. Row 4 and account (1, 8) are another tenant's.
  @cases [
    {"function field", :sum, ["Mixed Case"], [order_by: ["id"]], [10, 30, 60]},
    {"spaced function field", :sum, ["with space"], [order_by: ["id"]], [1, 2, 4]},
    {"keyword function field", :max, ["user"], [order_by: ["id"]], ["ann", "bob", "bob"]},
    {"keyword offset field", :lag, ["user"], [order_by: ["id"]], [nil, "ann", "bob"]},
    {"computed field", :max, ["loud"], [order_by: ["id"]], ["ANN", "BOB", "BOB"]},
    {"partition by computed field", :sum, ["amount"], [partition_by: ["loud"]], [400, 200, 400]},
    {"partition by spaced name", :sum, ["order"], [partition_by: ["with space"]], [4, 4, 2]},
    {"partition by keyword", :sum, ["Mixed Case"], [partition_by: ["user"]], [40, 20, 40]},
    {"order by keyword", :first_value, ["Mixed Case"], [order_by: ["order"]], [20, 20, 20]},
    {"order by mixed case descending", :first_value, ["user"],
     [order_by: [{"Mixed Case", :desc}]], ["ann", "ann", "ann"]},
    {"order by spaced and keyword", :row_number, [],
     [order_by: [{"with space", :desc}, {"order", :asc}]], [3, 2, 1]},
    {"joined keyword field", :max, ["account.user"], [order_by: ["id"]], ["ann", "bob", "bob"]},
    {"joined mixed case partition", :sum, ["amount"], [partition_by: ["account.Rank"]],
     [400, 200, 400]},
    {"joined spaced partition, keyword order", :first_value, ["account.user"],
     [partition_by: ["account.group by"], order_by: [{"account.Rank", :desc}]],
     ["ann", "ann", "ann"]}
  ]

  defp check_fields(adapter, db) do
    for opts <- [[], [mode: :strict]], {label, function, args, over, expected} <- @cases do
      query =
        adapter
        |> query(db, opts)
        |> Selecto.window_function(function, args, over: over, as: "w")

      assert window_values(query) == expected, label
    end
  end

  @refused [
    {[~s|"Mixed Case"|], []},
    {["mixed case"], []},
    {["USER"], []},
    {["secret"], []},
    {["account.secret"], []},
    {[~s|account."Rank"|], []},
    {["selecto_root.amount"], []},
    {["win_orders.amount"], []},
    {["amount + 1"], []},
    {["upper(user)"], []},
    {["amount"], [partition_by: [~s|"with space"|]]},
    {["amount"], [partition_by: ["secret"]]},
    {["amount"], [order_by: ["account.secret"]]},
    {["amount"], [order_by: ["amount desc"]]}
  ]

  defp check_refusals(adapter, db) do
    for opts <- [[], [mode: :strict]], {args, over} <- @refused do
      query = query(adapter, db, opts)

      assert_raise ArgumentError, ~r/not found/, fn ->
        Selecto.window_function(query, :sum, args, over: over, as: "w")
      end
    end
  end

  describe "on SQLite" do
    setup do
      {:ok, db} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)
      for statement <- @statements, do: :ok = Exqlite.Sqlite3.execute(db, statement)
      %{db: db}
    end

    test("reads fields of any name through a window", %{db: db},
      do: check_fields(SelectoDBSQLite.Adapter, db)
    )

    test("refuses quoted names, SQL text and withheld fields", %{db: db},
      do: check_refusals(SelectoDBSQLite.Adapter, db)
    )
  end

  describe "on PostgreSQL" do
    @describetag :requires_db

    setup do
      {:ok, db} =
        Postgrex.start_link(
          hostname: System.get_env("SELECTO_POSTGRES_HOST", "localhost"),
          port: String.to_integer(System.fetch_env!("SELECTO_POSTGRES_PORT")),
          username: System.get_env("SELECTO_POSTGRES_USER", "postgres"),
          password: System.get_env("SELECTO_POSTGRES_PASSWORD", "password"),
          database: System.get_env("SELECTO_POSTGRES_DATABASE", "selecto_test"),
          pool_size: 1
        )

      for statement <- @statements do
        statement = String.replace(statement, "CREATE TABLE", "CREATE TEMPORARY TABLE")
        Postgrex.query!(db, statement, [])
      end

      %{db: db}
    end

    test("reads fields of any name through a window", %{db: db},
      do: check_fields(SelectoDBPostgreSQL.Adapter, db)
    )

    test("refuses quoted names, SQL text and withheld fields", %{db: db},
      do: check_refusals(SelectoDBPostgreSQL.Adapter, db)
    )
  end

  test "without a domain, each part of a window field name is quoted, never written as given" do
    selecto = %Selecto{domain: %{}, config: %{}, connection: [], set: %{}}

    sql = fn args, over ->
      selecto
      |> Selecto.window_function(:sum, args, over: over, as: "w")
      |> Selecto.Builder.Window.build_window_functions()
      |> elem(1)
      |> IO.iodata_to_binary()
    end

    assert sql.(["amount"], partition_by: ["region"]) =~
             "SUM(selecto_root.amount) OVER (PARTITION BY selecto_root.region)"

    assert sql.(["Mixed Case"], order_by: ["account.Rank"]) =~ ~s|SUM(selecto_root."Mixed Case")|
    assert sql.(["Mixed Case"], order_by: ["account.Rank"]) =~ ~s|account."Rank"|

    assert_raise RuntimeError, ~r/Invalid Table\/Column\/Alias Name/, fn ->
      sql.([~s|x"); DROP TABLE t; --|], [])
    end
  end

  test "a reference an adapter has already quoted is written as it is, and nothing else is" do
    selecto = %Selecto{domain: %{}, config: %{}, connection: [], set: %{}}

    sql = fn field ->
      spec = %Selecto.Window.Spec{function: :row_number, arguments: [], partition_by: [field]}

      %{selecto | set: %{window_functions: [spec]}}
      |> Selecto.Builder.Window.build_window_functions()
      |> elem(1)
      |> IO.iodata_to_binary()
    end

    assert sql.(~s|"selecto_root"."Mixed Case"|) =~
             ~s|PARTITION BY "selecto_root"."Mixed Case"|

    assert sql.(~s|"selecto_root"."quo""te"|) =~ ~s|PARTITION BY "selecto_root"."quo""te"|

    for text <- [
          ~s|"selecto_root"."a" OR 1=1|,
          ~s|"selecto_root".a|,
          ~s|"selecto_root".|,
          ~s|"a"b"|,
          ~s|"a" ; DROP TABLE t|
        ] do
      assert_raise RuntimeError, ~r/Invalid Table\/Column\/Alias Name/, fn -> sql.(text) end
    end
  end
end
