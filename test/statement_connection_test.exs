defmodule Selecto.StatementConnectionTest do
  @moduledoc """
  A statement runs on one connection, so a query on another one is refused inside it.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias Selecto.Runtime.Context
  alias SelectoDBSQLite.Adapter

  @domain %{
    name: "Items",
    source: %{
      source_table: "items",
      primary_key: :id,
      fields: [:id, :label],
      redact_fields: [],
      columns: %{id: %{type: :integer}, label: %{type: :string}},
      associations: %{}
    },
    schemas: %{},
    joins: %{}
  }

  defmodule Named do
    @moduledoc "Hands every connection back, as the drivers' adapters do."
    def name, do: :named
    def dialect, do: Selecto.TestDialect.SQLite
    def supports?(_feature), do: true
    def capability(feature), do: %{feature: feature, supported?: true}
    def quote_identifier(name), do: ~s("#{name}")
    def placeholder(_index), do: "?"
    def connect(options) when is_list(options), do: {:ok, spawn(fn -> :ok end)}
    def connect(connection), do: {:ok, connection}

    def execute(_connection, sql, _params, _opts) do
      send(self(), {:sql, sql})
      {:ok, %{rows: [], columns: ["id"], num_rows: 0}}
    end

    def transaction(_connection, fun, _opts), do: {:ok, fun.(make_ref())}
    def rollback(_connection, reason), do: throw(reason)
  end

  defmodule Repo do
    use Ecto.Repo, otp_app: :selecto, adapter: Ecto.Adapters.Postgres
  end

  setup do
    [one, two] = for rows <- ["one", "two"], do: database(rows)
    %{one: query(one), two: query(two), same: query(one)}
  end

  test "each way to combine or nest a query refuses one on another connection", ctx do
    for {name, build} <- compositions() do
      # The adapter of these tests has no LATERAL.
      if name == :lateral,
        do: assert(refusal(build, ctx.one, ctx.same) == :query_rule_not_evaluable),
        else: assert({name, {:ok, [[1]]}} == {name, rows(build.(ctx.one, ctx.same))})

      assert {name, :connection_mismatch} == {name, refusal(build, ctx.one, ctx.two)}
    end
  end

  test "a query built when the statement runs is refused before any SQL" do
    one = Selecto.configure!(@domain, self(), adapter: Named) |> Selecto.select(["id"])
    other = Selecto.configure!(@domain, spawn(fn -> :ok end), adapter: Named)

    query =
      one
      |> Selecto.with_cte("others", fn -> Selecto.select(other, ["id"]) end, columns: ["id"])
      |> Selecto.join(:others, source: "others", owner_key: :id, related_key: :id)

    assert {:error, %Selecto.Error{code: :connection_mismatch}} = Selecto.execute(query)

    assert {:error, %Selecto.Error{code: :connection_mismatch}} =
             Selecto.execute_with_metadata(query)

    refute_received {:sql, _sql}
  end

  test "one connection has several names" do
    pool = start_supervised!({Agent, fn -> nil end})
    name = :"pool_#{System.unique_integer([:positive])}"
    Process.register(pool, name)
    {:ok, _} = Registry.start_link(keys: :unique, name: __MODULE__.Registry)
    via = {:via, Registry, {__MODULE__.Registry, "pool"}}
    {:ok, viewed} = Agent.start_link(fn -> nil end, name: via)

    for {one, other} <- [
          {pool, name},
          {name, pool},
          {pool, {:pool, %{adapter: Other, pool: pool, name: name}}},
          {{:pool, %{adapter: Other, pool: pool}}, {:pool, pool}},
          {viewed, via},
          {pool, %{adapter: Named, connection: pool}},
          {Context.new(Named, pool), pool},
          {MyApp.Repo, MyApp.Repo},
          {Repo, Repo}
        ] do
      assert %Selecto{} = Selecto.union(named(one), named(other))
    end

    for {one, other} <- [{pool, viewed}, {name, via}, {MyApp.Repo, Repo}, {name, MyApp.Repo}] do
      assert :connection_mismatch == refusal(&Selecto.union/2, named(one), named(other))
    end
  end

  test "the same options open one database, unless it is in memory" do
    server = [hostname: "db", username: "app", password: "one", database: "shop"]
    assert %Selecto{} = Selecto.union(named(server), named(Enum.reverse(server)))
    assert %Selecto{} = Selecto.union(named(server), named(Map.new(server)))
    refute inspect(named(server).runtime) =~ "one"

    for {one, other} <- [
          {server, Keyword.put(server, :database, "stock")},
          {[database: ":memory:"], [database: ":memory:"]},
          {[database: "file:a?mode=memory"], [database: "file:a?mode=memory"]},
          {[], []}
        ] do
      assert :connection_mismatch == refusal(&Selecto.union/2, named(one), named(other))
    end
  end

  test "a transaction runs what was built on its connection, before it or in it" do
    pool = spawn(fn -> :ok end)
    query = named(pool)
    before = Selecto.filter(query, {:exists, named(pool)})

    assert {:ok, :done} =
             Selecto.transaction(query, fn tx ->
               tx = Selecto.replace_select(tx, ["id"])
               assert {:ok, _} = Selecto.execute(Selecto.union(tx, tx))
               assert {:ok, _} = Selecto.execute(Selecto.union(tx, query))
               assert {:ok, _} = Selecto.execute(Selecto.union(query, tx))

               joined = Selecto.with_runtime_connection(before, tx.connection)
               assert {:ok, _} = Selecto.execute(joined)

               assert :connection_mismatch == refusal(&Selecto.union/2, tx, named(self()))

               {:ok, :done} =
                 Selecto.transaction(tx, fn inner ->
                   assert {:ok, _} = Selecto.execute(Selecto.union(inner, tx))
                   :done
                 end)

               :done
             end)
  end

  test "a query moved to another connection takes its parts along, and no new ones" do
    [here, there] = for _ <- 1..2, do: spawn(fn -> :ok end)
    whole = Selecto.filter(named(here), {:exists, named(here)})
    moved = Selecto.with_runtime_connection(whole, there)
    assert {:ok, _} = Selecto.execute(moved)
    assert Selecto.with_runtime_connection(moved, here) == whole

    outer = Selecto.with_runtime_connection(named(here), there)

    for {name, build} <- compositions() do
      assert {name, :connection_mismatch} == {name, refusal(build, outer, named(here))}
      assert {^name, %Selecto{}} = {name, build.(outer, named(there))}
    end
  end

  defp compositions do
    [
      union: &Selecto.union/2,
      intersect: &Selecto.intersect/2,
      except: fn one, two ->
        Selecto.except(one, Selecto.filter(two, {"id", 7}))
      end,
      chain: fn one, two -> one |> Selecto.union(one) |> Selecto.union(two) end,
      cte: fn one, two ->
        one
        |> Selecto.with_cte("others", fn -> two end, columns: ["id"])
        |> Selecto.join(:others, source: "others", owner_key: :id, related_key: :id, type: :inner)
      end,
      recursive_cte: fn one, two ->
        one
        |> Selecto.with_recursive_cte("walk",
          base_query: fn -> two end,
          recursive_query: fn _cte -> Selecto.filter(two, {"id", 7}) end,
          columns: ["id"]
        )
        |> Selecto.join(:walk, source: "walk", owner_key: :id, related_key: :id, type: :inner)
      end,
      join_subquery: fn one, two ->
        Selecto.join_subquery(one, :others, two,
          type: :inner,
          on: [%{left: "id", right: "id"}]
        )
      end,
      lateral: fn one, two ->
        Selecto.lateral_join(one, :inner, fn _outer -> Selecto.limit(two, 1) end, "others")
      end,
      exists: fn one, two -> Selecto.filter(one, {:exists, two}) end,
      in: fn one, two -> Selecto.filter(one, {"id", {:subquery, :in, two}}) end,
      inside_not: fn one, two -> Selecto.filter(one, {:not, {:not, {:exists, two}}}) end,
      nested_twice: fn one, two ->
        Selecto.filter(one, {:exists, Selecto.filter(one, {:exists, two})})
      end,
      selected: fn one, two ->
        one
        |> Selecto.replace_select([])
        |> Selecto.select([
          Expr.as({:case, [{{:exists, two}, {:literal, 1}}], {:literal, 0}}, "found")
        ])
      end
    ]
  end

  defp refusal(build, one, two) do
    case Selecto.execute(build.(one, two)) do
      {:error, %Selecto.Error{code: code}} -> code
      {:ok, result} -> {:read, result}
    end
  rescue
    refusal in Selecto.Builder.ScopeRefusal -> Selecto.Error.from_reason(refusal).code
  end

  defp rows(query) do
    with {:ok, {rows, _columns, _aliases}} <- Selecto.execute(query), do: {:ok, rows}
  end

  defp query(connection),
    do: @domain |> Selecto.configure!(connection, adapter: Adapter) |> Selecto.select(["id"])

  defp named(connection),
    do: @domain |> Selecto.configure!(connection, adapter: Named) |> Selecto.select(["id"])

  defp database(label) do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE items (id INTEGER, label TEXT)",
          "INSERT INTO items VALUES (1, '#{label}')"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    connection
  end
end
