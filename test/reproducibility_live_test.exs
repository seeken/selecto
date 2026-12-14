defmodule Selecto.ReproducibilityLiveTest.TxAdapter do
  # The shared test PostgreSQL adapter, with a real Postgrex transaction for
  # a raw connection (its own transaction/3 serves connection pools only), so
  # SET LOCAL and setseed run inside the transaction under test.
  @delegate SelectoDBPostgreSQL.Adapter
  @own [transaction: 2, transaction: 3, rollback: 2, execute: 4]

  for {name, arity} <- @delegate.__info__(:functions), {name, arity} not in @own do
    args = Macro.generate_arguments(arity, __MODULE__)
    def unquote(name)(unquote_splicing(args)), do: @delegate.unquote(name)(unquote_splicing(args))
  end

  def transaction(connection, fun, opts \\ []), do: Postgrex.transaction(connection, fun, opts)

  # A checked-out transaction connection is a DBConnection struct.
  def execute(%DBConnection{} = connection, query, params, opts) do
    case Postgrex.query(connection, IO.iodata_to_binary(query), params, opts) do
      {:ok, result} ->
        {:ok, %{rows: result.rows || [], columns: Enum.map(result.columns || [], &to_string/1)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def execute(connection, query, params, opts),
    do: @delegate.execute(connection, query, params, opts)

  def rollback(connection, reason), do: Postgrex.rollback(connection, reason)
end

defmodule Selecto.ReproducibilityLiveTest do
  # SEL-107 against an ephemeral RAM-disk PostgreSQL 17
  # (`mise run pg:ram:start` then `mise run test:db <this file>`), each test
  # in its own schema: REPEATABLE samples are bit-identical across runs and
  # differ across seeds, PostgreSQL accepts both literal and bound
  # TABLESAMPLE arguments, setseed pins random(), and the parallel guard and
  # float accumulation modes execute.
  use ExUnit.Case, async: false

  alias Selecto.Reproducibility
  alias Selecto.Reproducibility.Provenance
  alias Selecto.ReproducibilityLiveTest.TxAdapter

  @moduletag :requires_db
  @rows 20_000

  defp domain do
    %{
      name: "Observations",
      source: %{
        source_table: "obs",
        primary_key: :id,
        fields: [:id, :grp, :x],
        redact_fields: [],
        columns: %{id: %{type: :integer}, grp: %{type: :integer}, x: %{type: :float}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  setup do
    config = [
      hostname: System.get_env("SELECTO_POSTGRES_HOST", "localhost"),
      port: String.to_integer(System.get_env("SELECTO_POSTGRES_PORT", "5432")),
      username: System.get_env("SELECTO_POSTGRES_USER", "postgres"),
      password: System.get_env("SELECTO_POSTGRES_PASSWORD", "password"),
      database: System.get_env("SELECTO_POSTGRES_DATABASE", "selecto_test"),
      pool_size: 1
    ]

    schema = "selecto_t_#{System.unique_integer([:positive])}"
    {:ok, db} = Postgrex.start_link(config)
    Postgrex.query!(db, ~s|CREATE SCHEMA "#{schema}"|, [])
    Postgrex.query!(db, ~s|SET search_path TO "#{schema}"|, [])

    # Values spanning many magnitudes, so float summation order matters.
    Postgrex.query!(
      db,
      """
      CREATE TABLE obs AS
      SELECT g AS id, g % 7 AS grp,
             (sin(g) * power(10, (g % 13) - 6))::double precision AS x
      FROM generate_series(1, #{@rows}) AS g
      """,
      []
    )

    Postgrex.query!(db, "ANALYZE obs", [])

    on_exit(fn ->
      {:ok, cleanup} = Postgrex.start_link(config)
      Postgrex.query!(cleanup, ~s|DROP SCHEMA "#{schema}" CASCADE|, [])
      GenServer.stop(cleanup)
    end)

    %{db: db}
  end

  defp query(db, adapter \\ SelectoDBPostgreSQL.Adapter),
    do: Selecto.configure!(domain(), db, adapter: adapter)

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  defp sampled_ids(db, opts) do
    db
    |> query()
    |> Selecto.select(["id"])
    |> Selecto.tablesample(opts)
    |> Selecto.order_by(["id"])
    |> rows()
    |> List.flatten()
  end

  describe "TABLESAMPLE REPEATABLE" do
    test "BERNOULLI (25) REPEATABLE (42) is bit-identical across runs and differs for seed 99",
         %{db: db} do
      runs = for _ <- 1..3, do: sampled_ids(db, method: :bernoulli, percent: 25, seed: 42)
      [first | _] = runs
      assert Enum.uniq(runs) == [first]

      # Bernoulli keeps each row with p = 0.25: 5000 expected, sd ~61.
      assert length(first) in 4_500..5_500

      other = sampled_ids(db, method: :bernoulli, percent: 25, seed: 99)
      assert other != first
      assert length(other) in 4_500..5_500
    end

    test "SYSTEM (50) REPEATABLE (42) is bit-identical across runs and differs for seed 99",
         %{db: db} do
      runs = for _ <- 1..3, do: sampled_ids(db, method: :system, percent: 50, seed: 42)
      [first | _] = runs
      assert Enum.uniq(runs) == [first]
      assert first != []

      assert sampled_ids(db, method: :system, percent: 50, seed: 99) != first
    end

    test "PostgreSQL 17 accepts bound parameters and literals alike", %{db: db} do
      literal = sampled_ids(db, method: :bernoulli, percent: 25, seed: 42)
      bound = sampled_ids(db, method: :bernoulli, percent: 25, seed: 42, bind: :param)
      assert bound == literal

      {sql, params} =
        db
        |> query()
        |> Selecto.select(["id"])
        |> Selecto.tablesample(method: :system, percent: 50, seed: 42, bind: :param)
        |> Selecto.to_sql()

      assert sql =~ "TABLESAMPLE SYSTEM ($1) REPEATABLE ($2)"
      assert params == [50.0, 42.0]
      assert sampled_ids(db, method: :system, percent: 50, seed: 42) |> length() > 0

      # The raw forms PostgreSQL resolves: integer and numeric literals, and
      # parameters typed real / double precision by the server.
      for {sql, params} <- [
            {"SELECT count(*) FROM obs TABLESAMPLE BERNOULLI (25) REPEATABLE (42)", []},
            {"SELECT count(*) FROM obs TABLESAMPLE BERNOULLI (12.5) REPEATABLE (42)", []},
            {"SELECT count(*) FROM obs TABLESAMPLE BERNOULLI ($1) REPEATABLE ($2)", [25.0, 42.0]},
            {"SELECT count(*) FROM obs TABLESAMPLE BERNOULLI ($1) REPEATABLE ($2)", [25, 42]}
          ] do
        assert %{rows: [[count]]} = Postgrex.query!(db, sql, params)
        assert count > 0
      end

      assert %{rows: [[a]]} =
               Postgrex.query!(
                 db,
                 "SELECT count(*) FROM obs TABLESAMPLE BERNOULLI (25) REPEATABLE (42)",
                 []
               )

      assert %{rows: [[^a]]} =
               Postgrex.query!(
                 db,
                 "SELECT count(*) FROM obs TABLESAMPLE BERNOULLI ($1) REPEATABLE ($2)",
                 [25, 42]
               )
    end

    test "sampled aggregates are reproducible and the provenance records the sample",
         %{db: db} do
      sampled =
        db
        |> query()
        |> Selecto.tablesample(method: :bernoulli, percent: 25, seed: 42)
        |> Selecto.reproducibility(parallel_float: :ordered)

      stats = fn ->
        sampled |> Selecto.select([{:count, "x"}, {:sum, "x"}, {:stddev_samp, "x"}]) |> rows()
      end

      [[n, sum, sd]] = stats.()
      assert stats.() == [[n, sum, sd]]

      values = sampled |> Selecto.select(["x"]) |> rows() |> List.flatten()

      assert {:ok, provenance} =
               Reproducibility.provenance(sampled,
                 statistic: :stddev,
                 field: "x",
                 estimator: :sample,
                 values: values
               )

      map = Provenance.to_map(provenance)
      assert map["sample_size"] == n
      assert map["rows_considered"] == n
      assert map["dialect"] == "postgresql"
      assert map["sampling"]["clause"] == "TABLESAMPLE BERNOULLI (25) REPEATABLE (42)"
      assert map["parallel_determinism"]["bit_reproducible"] == true
    end

    test "reservoir is refused before execution", %{db: db} do
      result =
        db
        |> query()
        |> Selecto.select(["id"])
        |> Selecto.tablesample(method: :reservoir, rows: 10)
        |> Selecto.execute()

      assert {:error, %Selecto.Error{} = error} = result
      assert error.message =~ "reservoir"
    end
  end

  describe "setseed" do
    defp randoms(scoped) do
      connection = Selecto.Runtime.Context.connection(scoped)

      %{rows: rows} =
        Postgrex.query!(connection, "SELECT random() FROM generate_series(1, 5)", [])

      List.flatten(rows)
    end

    test "the same seed draws the same random() sequence", %{db: db} do
      q = query(db, TxAdapter)

      assert {:ok, a} = Reproducibility.with_seed(q, 42, &randoms/1)
      assert {:ok, b} = Reproducibility.with_seed(q, 42, &randoms/1)
      assert {:ok, c} = Reproducibility.with_seed(q, 99, &randoms/1)
      assert {:ok, d} = Reproducibility.with_seed(q, -0.5, &randoms/1)
      assert {:ok, e} = Reproducibility.with_seed(q, -0.5, &randoms/1)

      assert a == b
      assert d == e
      assert a != c
      assert a != d
      assert length(Enum.uniq(a)) == 5
    end

    test "seeding matches a manual setseed of seed / 2147483647", %{db: db} do
      assert {:ok, seeded} = Reproducibility.with_seed(query(db, TxAdapter), 42, &randoms/1)

      {:ok, manual} =
        Postgrex.transaction(db, fn conn ->
          Postgrex.query!(conn, "SELECT setseed($1)", [42 / 2_147_483_647])

          conn
          |> Postgrex.query!("SELECT random() FROM generate_series(1, 5)", [])
          |> Map.fetch!(:rows)
          |> List.flatten()
        end)

      assert seeded == manual
    end
  end

  describe "parallel float determinism" do
    defp show(connection, setting) do
      %{rows: [[value]]} = Postgrex.query!(connection, "SHOW #{setting}", [])
      value
    end

    defp force_parallel!(db) do
      for setting <- [
            "parallel_setup_cost = 0",
            "parallel_tuple_cost = 0",
            "min_parallel_table_scan_size = 0",
            "max_parallel_workers_per_gather = 4"
          ] do
        Postgrex.query!(db, "SET #{setting}", [])
      end
    end

    defp plan(db, query) do
      {sql, params} = Selecto.to_sql(query)
      %{rows: rows} = Postgrex.query!(db, "EXPLAIN " <> sql, params)
      Enum.map_join(rows, "\n", &hd/1)
    end

    test "SET LOCAL max_parallel_workers_per_gather = 0 runs cleanly and is transaction-scoped",
         %{db: db} do
      force_parallel!(db)

      q =
        db
        |> query(TxAdapter)
        |> Selecto.reproducibility(parallel_float: :single_worker)
        |> Selecto.select([{:sum, "x"}])

      assert plan(db, q) =~ "Gather"

      assert {:ok, {settings, sum_rows, inner_plan}} =
               Reproducibility.run(q, fn scoped ->
                 connection = Selecto.Runtime.Context.connection(scoped)

                 {
                   {show(connection, "max_parallel_workers_per_gather"),
                    show(connection, "synchronize_seqscans")},
                   rows(scoped),
                   plan(connection, scoped)
                 }
               end)

      assert settings == {"0", "off"}
      assert [[sum]] = sum_rows
      assert is_float(sum)
      refute inner_plan =~ "Gather"

      # SET LOCAL ended with the transaction.
      assert show(db, "max_parallel_workers_per_gather") == "4"
      assert show(db, "synchronize_seqscans") == "on"
    end

    test "ordered float aggregates are never split into parallel partials", %{db: db} do
      force_parallel!(db)

      plain = db |> query() |> Selecto.select([{:sum, "x"}])

      ordered =
        db
        |> query()
        |> Selecto.reproducibility(parallel_float: :ordered)
        |> Selecto.select([{:sum, "x"}])

      assert plan(db, plain) =~ "Partial Aggregate"
      refute plan(db, ordered) =~ "Partial Aggregate"

      runs = for _ <- 1..5, do: rows(ordered)
      assert length(Enum.uniq(runs)) == 1

      # The ordered sum is the sequential sum of the sorted values.
      values = db |> query() |> Selecto.select(["x"]) |> rows()
      expected = values |> List.flatten() |> Enum.sort() |> Enum.reduce(0.0, &(&2 + &1))
      assert [[^expected]] = hd(runs)
    end

    test "numeric accumulation is reproducible under a parallel plan", %{db: db} do
      force_parallel!(db)

      q =
        db
        |> query()
        |> Selecto.reproducibility(parallel_float: :numeric)
        |> Selecto.select([
          {:sum, "x"},
          {:avg, "x"},
          {:stddev_samp, "x"},
          {:var_pop, "x", [{"grp", 3}]}
        ])

      runs = for _ <- 1..5, do: rows(q)
      assert [[sum, avg, sd, var]] = hd(runs)
      assert length(Enum.uniq(runs)) == 1
      assert Enum.all?([sum, avg, sd, var], &is_float/1)

      # PostgreSQL converts each double to NUMERIC at 15 significant digits
      # (float8_numeric uses DBL_DIG), then sums exactly and rounds once.
      %{rows: [[expected]]} =
        Postgrex.query!(
          db,
          "SELECT CAST(SUM(CAST(x AS NUMERIC)) AS DOUBLE PRECISION) FROM obs",
          []
        )

      assert sum == expected

      %{rows: [[digits]]} =
        Postgrex.query!(
          db,
          "SELECT CAST(CAST(1.0000000000000002 AS DOUBLE PRECISION) AS NUMERIC)",
          []
        )

      assert Decimal.equal?(digits, 1)
    end

    test "random()-dependent queries repeat under with_seed and the parallel guard", %{db: db} do
      force_parallel!(db)
      q = db |> query(TxAdapter) |> Selecto.select(["id"]) |> Selecto.order_by(["id"])

      draw = fn scoped ->
        {sql, params} = Selecto.to_sql(scoped)
        connection = Selecto.Runtime.Context.connection(scoped)

        %{rows: rows} =
          Postgrex.query!(
            connection,
            "SELECT id, random() FROM (" <> sql <> ") AS s ORDER BY id LIMIT 50",
            params
          )

        {show(connection, "max_parallel_workers_per_gather"), rows}
      end

      assert {:ok, {"0", a}} = Reproducibility.with_seed(q, 7, draw)
      assert {:ok, {"0", b}} = Reproducibility.with_seed(q, 7, draw)
      assert a == b
      assert length(a) == 50
    end
  end
end
