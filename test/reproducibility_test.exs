defmodule Selecto.ReproducibilityTest do
  # SEL-107: governed TABLESAMPLE ... REPEATABLE (seed), seeded setseed,
  # parallel floating-point determinism and statistical_provenance.v1
  # envelopes. SQL generation and validation only; the live behavior is
  # verified against RAM-disk PostgreSQL 17 in reproducibility_live_test.exs.
  use ExUnit.Case, async: true

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Reproducibility
  alias Selecto.Reproducibility.Error
  alias Selecto.Reproducibility.Provenance
  alias Selecto.Reproducibility.Sample

  defp domain do
    %{
      name: "Readings",
      source: %{
        source_table: "readings",
        primary_key: :id,
        fields: [:id, :sensor, :reading, :amount, :taken_at_seq, :secret],
        redact_fields: [:secret],
        columns: %{
          id: %{type: :integer},
          sensor: %{type: :string},
          reading: %{type: :float},
          amount: %{type: :decimal},
          taken_at_seq: %{type: :integer},
          secret: %{type: :float}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp selecto(adapter \\ nil) do
    {:ok, selecto} = Selecto.configure(domain(), nil)
    if adapter, do: %{selecto | adapter: adapter}, else: selecto
  end

  defp sql(query) do
    {sql, params} = Selecto.to_sql(query)
    {sql |> String.split() |> Enum.join(" "), params}
  end

  defp sampled(opts, adapter \\ nil) do
    adapter |> selecto() |> Selecto.select(["id"]) |> Selecto.tablesample(opts)
  end

  defp refusal(fun) do
    error = assert_raise ScopeRefusal, fun
    error
  end

  describe "TABLESAMPLE on PostgreSQL" do
    test "BERNOULLI with a seed follows the root relation and its alias" do
      {sql, params} = [method: :bernoulli, percent: 25, seed: 42] |> sampled() |> sql()
      assert sql =~ "from readings selecto_root TABLESAMPLE BERNOULLI (25) REPEATABLE (42)"
      assert params == []
    end

    test "SYSTEM without a seed is not repeatable" do
      {sql, _} = [method: :system, percent: 50] |> sampled() |> sql()
      assert sql =~ "selecto_root TABLESAMPLE SYSTEM (50)"
      refute sql =~ "REPEATABLE"
    end

    test "bernoulli is the default method; percents are written as validated decimals" do
      for {percent, text} <- [
            {12.5, "12.5"},
            {100, "100"},
            {Decimal.new("0.000001"), "0.000001"},
            {Decimal.new("33.500000"), "33.5"},
            {1.0, "1"}
          ] do
        {sql, _} = [percent: percent, seed: 7] |> sampled() |> sql()
        assert sql =~ "TABLESAMPLE BERNOULLI (#{text}) REPEATABLE (7)", inspect(percent)
      end
    end

    test "seed bounds 0 and 2^31 - 1 are accepted" do
      {sql, _} = [percent: 10, seed: 0] |> sampled() |> sql()
      assert sql =~ "REPEATABLE (0)"
      {sql, _} = [percent: 10, seed: 2_147_483_647] |> sampled() |> sql()
      assert sql =~ "REPEATABLE (2147483647)"
    end

    test "bind: :param binds size and seed in statement order" do
      {sql, params} =
        [method: :bernoulli, percent: 25, seed: 42, bind: :param]
        |> sampled()
        |> Selecto.filter([{"sensor", "north"}])
        |> sql()

      assert sql =~ "selecto_root TABLESAMPLE BERNOULLI ($1) REPEATABLE ($2)"
      assert sql =~ "selecto_root.sensor = $3"
      assert params == [25.0, 42.0, "north"]
    end

    test "the sample is taken before filters, grouping and ordering" do
      {sql, _} =
        selecto()
        |> Selecto.select(["sensor", {:avg, "reading"}])
        |> Selecto.filter([{"id", {:>, 10}}])
        |> Selecto.group_by(["sensor"])
        |> Selecto.order_by(["sensor"])
        |> Selecto.tablesample(method: :system, percent: 50, seed: 42)
        |> sql()

      assert sql =~
               ~r/from readings selecto_root TABLESAMPLE SYSTEM \(50\) REPEATABLE \(42\) where .* group by/
    end

    test "reservoir is refused" do
      error =
        refusal(fn -> [method: :reservoir, rows: 10] |> sampled() |> Selecto.to_sql() end)

      assert error.reason == :sampling_method_unsupported
    end
  end

  describe "TABLESAMPLE on DuckDB" do
    test "percent methods use DuckDB's function form" do
      {sql, _} =
        [method: :bernoulli, percent: 10, seed: 42] |> sampled(SelectoDBDuckDB.Adapter) |> sql()

      assert sql =~ "from readings selecto_root TABLESAMPLE bernoulli(10 PERCENT) REPEATABLE (42)"

      {sql, _} = [method: :system, percent: 12.5] |> sampled(SelectoDBDuckDB.Adapter) |> sql()
      assert sql =~ "TABLESAMPLE system(12.5 PERCENT)"
      refute sql =~ "REPEATABLE"
    end

    test "reservoir samples a row count" do
      {sql, _} =
        [method: :reservoir, rows: 100, seed: 42] |> sampled(SelectoDBDuckDB.Adapter) |> sql()

      assert sql =~ "TABLESAMPLE reservoir(100 ROWS) REPEATABLE (42)"
    end

    test "bound sizes are refused" do
      error =
        refusal(fn ->
          [percent: 10, seed: 1, bind: :param]
          |> sampled(SelectoDBDuckDB.Adapter)
          |> Selecto.to_sql()
        end)

      assert error.reason == :sampling_invalid
    end
  end

  describe "adapters without TABLESAMPLE" do
    test "SQLite, MySQL and MariaDB refuse before any SQL is written" do
      for adapter <- [SelectoDBSQLite.Adapter, SelectoDBMySQL.Adapter, SelectoDBMariaDB.Adapter] do
        error =
          refusal(fn ->
            [percent: 10, seed: 42] |> sampled(adapter) |> Selecto.to_sql()
          end)

        assert error.reason == :sampling_dialect_unsupported
        assert error.message =~ "does not support TABLESAMPLE"
      end
    end

    test "execution on SQLite returns a typed error" do
      {:ok, db} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)
      :ok = Exqlite.Sqlite3.execute(db, "CREATE TABLE readings (id INTEGER, reading REAL)")

      result =
        domain()
        |> Selecto.configure!(db, adapter: SelectoDBSQLite.Adapter)
        |> Selecto.select(["id"])
        |> Selecto.tablesample(percent: 10, seed: 42)
        |> Selecto.execute()

      assert {:error, %Selecto.Error{} = error} = result
      assert error.message =~ "does not support TABLESAMPLE"
    end
  end

  describe "sampling validation" do
    defp assert_code(code, opts) do
      error = assert_raise Error, fn -> Selecto.tablesample(selecto(), opts) end
      assert error.code == code, "#{inspect(opts)}: #{error.code} #{error.message}"
    end

    test "percent must be a finite number in (0, 100] with at most 6 decimals" do
      assert_code(:sampling_percent_out_of_range, percent: 0)
      assert_code(:sampling_percent_out_of_range, percent: -5)
      assert_code(:sampling_percent_out_of_range, percent: 100.0001)
      assert_code(:sampling_percent_out_of_range, percent: Decimal.new("NaN"))
      assert_code(:sampling_percent_out_of_range, percent: Decimal.new("Infinity"))
      assert_code(:sampling_invalid, percent: 1.0e-7)
      assert_code(:sampling_invalid, percent: Decimal.new("0.0000001"))
      assert_code(:sampling_invalid, percent: :NaN)
      assert_code(:sampling_invalid, percent: :inf)
      assert_code(:sampling_invalid, percent: "10) REPEATABLE (1); DROP TABLE readings; --")
      assert_code(:sampling_invalid, percent: "25")
      assert_code(:sampling_invalid, method: :bernoulli)
    end

    test "seed must be an integer in [0, 2^31 - 1]" do
      assert_code(:sampling_seed_out_of_range, percent: 10, seed: -1)
      assert_code(:sampling_seed_out_of_range, percent: 10, seed: 2_147_483_648)
      assert_code(:sampling_seed_out_of_range, percent: 10, seed: 1.5)
      assert_code(:sampling_seed_out_of_range, percent: 10, seed: :NaN)
      assert_code(:sampling_seed_out_of_range, percent: 10, seed: :inf)
      assert_code(:sampling_seed_out_of_range, percent: 10, seed: Decimal.new("42"))
      assert_code(:sampling_seed_out_of_range, percent: 10, seed: "42); DROP TABLE readings; --")
    end

    test "repeatable and seed go together" do
      assert_code(:sampling_invalid, percent: 10, repeatable: true)
      assert_code(:sampling_invalid, percent: 10, seed: 1, repeatable: false)
      assert_code(:sampling_invalid, percent: 10, seed: 1, repeatable: "yes")

      assert %Sample{repeatable: true, seed: 3} =
               Reproducibility.sample(
                 Selecto.tablesample(selecto(), percent: 1, seed: 3, repeatable: true)
               )
    end

    test "sizes follow the method; options and methods are closed" do
      assert_code(:sampling_invalid, method: :bernoulli, rows: 10)
      assert_code(:sampling_invalid, method: :reservoir, percent: 10)
      assert_code(:sampling_invalid, method: :reservoir, rows: 0)
      assert_code(:sampling_invalid, method: :reservoir, rows: 1_000_000_001)
      assert_code(:sampling_invalid, method: :reservoir, rows: 1.5)
      assert_code(:sampling_method_unsupported, method: :hash, percent: 10)
      assert_code(:sampling_method_unsupported, method: "bernoulli(10); --", percent: 10)

      # The message names the value that was given.
      assert_raise Selecto.Reproducibility.Error, ~r/got: "hash"/, fn ->
        sampled(method: "hash", percent: 10)
      end

      assert_code(:sampling_invalid, percent: 10, sql: "TABLESAMPLE SYSTEM (100)")
      assert_code(:sampling_invalid, percent: 10, bind: :raw)
      assert_code(:sampling_invalid, "percent=10")
    end

    test "a string method is accepted case-insensitively" do
      assert %Sample{method: :system} =
               Reproducibility.sample(
                 Selecto.tablesample(selecto(), method: "SYSTEM", percent: 5)
               )
    end

    test "tablesample cannot follow a set operation" do
      left = Selecto.select(selecto(), ["id"])
      right = Selecto.select(selecto(), ["id"])
      union = Selecto.union(left, right)

      assert_raise ArgumentError, ~r/tablesample cannot be applied after a set operation/, fn ->
        Selecto.tablesample(union, percent: 10)
      end
    end

    test "each union operand keeps its own sample" do
      left = [percent: 10, seed: 1] |> sampled()
      right = [percent: 20, seed: 2] |> sampled()
      {sql, _} = left |> Selecto.union(right) |> sql()
      assert sql =~ "TABLESAMPLE BERNOULLI (10) REPEATABLE (1)"
      assert sql =~ "TABLESAMPLE BERNOULLI (20) REPEATABLE (2)"
    end
  end

  describe "parallel float determinism" do
    defp aggregate_sql(selector, mode_opts, adapter \\ nil) do
      adapter
      |> selecto()
      |> Selecto.reproducibility(mode_opts)
      |> Selecto.select([selector])
      |> sql()
      |> elem(0)
    end

    test ":ordered compiles float aggregates as ordered aggregates" do
      assert aggregate_sql({:sum, "reading"}, parallel_float: :ordered) =~
               "sum(selecto_root.reading ORDER BY selecto_root.reading)"

      assert aggregate_sql({:avg, "reading"}, parallel_float: :ordered) =~
               "avg(selecto_root.reading ORDER BY selecto_root.reading)"

      assert aggregate_sql({:stddev_samp, "reading"}, parallel_float: :ordered) =~
               "STDDEV_SAMP(selecto_root.reading ORDER BY selecto_root.reading)"
    end

    test ":ordered orders by the order_key fields" do
      assert aggregate_sql({:sum, "reading"},
               parallel_float: :ordered,
               order_key: ["taken_at_seq", "id"]
             ) =~
               "sum(selecto_root.reading ORDER BY selecto_root.taken_at_seq, selecto_root.id)"
    end

    test ":ordered keeps a FILTER outside the ordered call" do
      assert aggregate_sql({:sum, "reading", [{"sensor", "north"}]}, parallel_float: :ordered) =~
               ~r/sum\(selecto_root.reading ORDER BY selecto_root.reading\) FILTER \(where/i
    end

    test ":numeric accumulates in NUMERIC and returns DOUBLE PRECISION" do
      assert aggregate_sql({:sum, "reading"}, parallel_float: :numeric) =~
               "CAST(sum(CAST(selecto_root.reading AS NUMERIC)) AS DOUBLE PRECISION)"

      assert aggregate_sql({:var_pop, "reading"}, parallel_float: :numeric) =~
               "CAST(VAR_POP(CAST(selecto_root.reading AS NUMERIC)) AS DOUBLE PRECISION)"

      assert aggregate_sql({:avg, "reading", [{"sensor", "north"}]}, parallel_float: :numeric) =~
               ~r/CAST\(avg\(CAST\(selecto_root.reading AS NUMERIC\)\) FILTER \(where .*\) AS DOUBLE PRECISION\)/i
    end

    test "exact operands and non-accumulating aggregates are left as written" do
      for mode <- [:ordered, :numeric] do
        assert aggregate_sql({:sum, "amount"}, parallel_float: mode) =~ "sum(selecto_root.amount)"

        assert aggregate_sql({:max, "reading"}, parallel_float: mode) =~
                 "max(selecto_root.reading)"

        assert aggregate_sql({:count, "reading"}, parallel_float: mode) =~
                 "count(selecto_root.reading)"
      end
    end

    test ":single_worker and :unconstrained leave the SQL unchanged" do
      for mode <- [:single_worker, :unconstrained] do
        assert aggregate_sql({:sum, "reading"}, parallel_float: mode) =~
                 "sum(selecto_root.reading)"
      end

      assert aggregate_sql({:sum, "reading"}, []) =~ "sum(selecto_root.reading)"
    end

    test "DuckDB supports :ordered and refuses :numeric" do
      assert aggregate_sql({:sum, "reading"}, [parallel_float: :ordered], SelectoDBDuckDB.Adapter) =~
               "sum(selecto_root.reading ORDER BY selecto_root.reading)"

      error =
        refusal(fn ->
          aggregate_sql({:sum, "reading"}, [parallel_float: :numeric], SelectoDBDuckDB.Adapter)
        end)

      assert error.reason == :parallel_determinism_unsupported
    end

    test "adapters without the rewrite refuse it" do
      error =
        refusal(fn ->
          aggregate_sql({:sum, "reading"}, [parallel_float: :ordered], SelectoDBSQLite.Adapter)
        end)

      assert error.reason == :parallel_determinism_unsupported
    end

    test "mode options are validated" do
      assert_raise Error, fn -> Selecto.reproducibility(selecto(), parallel_float: :fast) end
      assert_raise Error, fn -> Selecto.reproducibility(selecto(), workers: 0) end

      assert_raise Error, fn ->
        Selecto.reproducibility(selecto(), parallel_float: :numeric, order_key: ["id"])
      end

      assert_raise Error, fn ->
        Selecto.reproducibility(selecto(), parallel_float: :ordered, order_key: [])
      end

      assert_raise Error, fn ->
        Selecto.reproducibility(selecto(), parallel_float: :ordered, order_key: ["id", "id"])
      end

      assert %{parallel_float: :ordered} =
               Reproducibility.mode(
                 Selecto.reproducibility(selecto(), parallel_float: :ordered_aggregate)
               )

      assert %{parallel_float: :numeric} =
               Reproducibility.mode(
                 Selecto.reproducibility(selecto(), parallel_float: :numeric_accumulation)
               )
    end

    test "an order_key names governed fields of the query" do
      assert_raise ArgumentError, fn ->
        Selecto.reproducibility(selecto(), parallel_float: :ordered, order_key: ["nope"])
      end

      assert_raise ArgumentError, fn ->
        Selecto.reproducibility(selecto(),
          parallel_float: :ordered,
          order_key: ["id; DROP TABLE readings"]
        )
      end

      # A redacted field is not a field of the query.
      assert_raise ArgumentError, ~r/secret/, fn ->
        Selecto.reproducibility(selecto(), parallel_float: :ordered, order_key: ["secret"])
      end
    end
  end

  describe "setseed and session statements" do
    test "integer seeds map to seed / 2147483647" do
      assert Reproducibility.setseed_value(0) == 0.0
      assert Reproducibility.setseed_value(2_147_483_647) == 1.0
      assert Reproducibility.setseed_value(42) == 42 / 2_147_483_647
      assert Reproducibility.setseed_value(-0.5) == -0.5
      assert Reproducibility.setseed_value(1.0) == 1.0

      for seed <- [-1, 2_147_483_648, 1.5, -1.0001, :NaN, :inf, "0.5", nil, Decimal.new("0.5")] do
        error = assert_raise Error, fn -> Reproducibility.setseed_value(seed) end
        assert error.code == :sampling_seed_out_of_range
      end
    end

    test "PostgreSQL setseed statements" do
      assert Reproducibility.setseed_statement(selecto(), 42) ==
               {"SELECT setseed(CAST(42 AS DOUBLE PRECISION) / 2147483647)", []}

      assert Reproducibility.setseed_statement(SelectoDBPostgreSQL.Adapter, 0.25) ==
               {"SELECT setseed(CAST($1 AS DOUBLE PRECISION))", [0.25]}

      assert_raise Error, fn ->
        Reproducibility.setseed_statement(selecto(), "1); DROP TABLE x; --")
      end
    end

    test "DuckDB setseed; other adapters refuse" do
      assert Reproducibility.setseed_statement(SelectoDBDuckDB.Adapter, 7) ==
               {"SELECT setseed(CAST(7 AS DOUBLE) / 2147483647)", []}

      error = refusal(fn -> Reproducibility.setseed_statement(SelectoDBSQLite.Adapter, 7) end)
      assert error.reason == :sampling_dialect_unsupported
    end

    test "parallel guard statements" do
      assert Reproducibility.parallel_guard_statements(:postgresql, :single_worker) == [
               {"SET LOCAL max_parallel_workers_per_gather = 0", []},
               {"SET LOCAL synchronize_seqscans = off", []}
             ]

      assert Reproducibility.parallel_guard_statements(selecto(), :ordered) == [
               {"SET LOCAL max_parallel_workers_per_gather = 0", []}
             ]

      assert Reproducibility.parallel_guard_statements(:postgresql, :numeric) == []

      assert Reproducibility.parallel_guard_statements(:duckdb, :single_worker) == [
               {"SET threads = 1", []}
             ]

      assert Reproducibility.parallel_guard_statements(:sqlite, :unconstrained) == []

      error =
        refusal(fn -> Reproducibility.parallel_guard_statements(:sqlite, :single_worker) end)

      assert error.reason == :parallel_determinism_unsupported
    end

    test "statements/2 orders the guard, sampling session settings and setseed" do
      query = Selecto.reproducibility(selecto(), parallel_float: :single_worker)

      assert Reproducibility.statements(query, seed: 42) == [
               {"SET LOCAL max_parallel_workers_per_gather = 0", []},
               {"SET LOCAL synchronize_seqscans = off", []},
               {"SELECT setseed(CAST(42 AS DOUBLE PRECISION) / 2147483647)", []}
             ]

      assert Reproducibility.statements(selecto(), seed: 1) == [
               {"SET LOCAL max_parallel_workers_per_gather = 0", []},
               {"SELECT setseed(CAST(1 AS DOUBLE PRECISION) / 2147483647)", []}
             ]

      assert Reproducibility.statements(selecto()) == []

      duck =
        SelectoDBDuckDB.Adapter
        |> selecto()
        |> Selecto.tablesample(method: :reservoir, rows: 10, seed: 3)

      assert Reproducibility.statements(duck) == [{"SET threads = 1", []}]
    end
  end

  describe "statistical provenance" do
    test "an unsampled, unconstrained ieee_f64 mean" do
      {:ok, p} =
        Reproducibility.provenance(selecto(),
          statistic: :mean,
          field: "reading",
          sample_size: 90,
          null_count: 10
        )

      assert %DateTime{} = p.compiled_at

      assert Provenance.to_map(p) == %{
               "format" => "selecto.statistical-provenance",
               "format_version" => 1,
               "profile" => "statistical_provenance.v1",
               "statistic" => "mean",
               "field" => "reading",
               "dialect" => "postgresql",
               "rows_considered" => 100,
               "sample_size" => 90,
               "null_count" => 10,
               "non_finite_count" => 0,
               "non_finite_policy" => "propagate",
               "sampling" => %{"method" => "none", "repeatable" => false},
               "precision_mode" => %{"mode" => "ieee_f64"},
               "rounding_policy" => %{"mode" => "ieee_nearest_even", "stage" => "every_operation"},
               "parallel_determinism" => %{"mode" => "unconstrained", "bit_reproducible" => false}
             }
    end

    test "sampling and determinism are read from the query" do
      query =
        selecto()
        |> Selecto.tablesample(method: :bernoulli, percent: 25, seed: 42)
        |> Selecto.reproducibility(parallel_float: :ordered)

      {:ok, p} =
        Reproducibility.provenance(query,
          statistic: :stddev,
          field: "reading",
          sample_size: 25,
          estimator: :sample
        )

      map = Provenance.to_map(p)

      assert map["sampling"] == %{
               "method" => "bernoulli",
               "percent" => "25",
               "seed" => 42,
               "repeatable" => true,
               "clause" => "TABLESAMPLE BERNOULLI (25) REPEATABLE (42)"
             }

      assert map["parallel_determinism"] == %{
               "mode" => "ordered_aggregate",
               "bit_reproducible" => true,
               "order_key" => ["reading"]
             }

      assert map["estimator"] == %{"kind" => "sample_n_minus_1", "ddof" => 1}
    end

    test "unseeded sampling is never bit-reproducible" do
      query =
        selecto()
        |> Selecto.tablesample(method: :system, percent: 10)
        |> Selecto.reproducibility(parallel_float: :numeric)

      {:ok, p} =
        Reproducibility.provenance(query, statistic: :sum, field: "reading", sample_size: 3)

      assert p.parallel_determinism == %{
               "mode" => "numeric_accumulation",
               "bit_reproducible" => false
             }

      assert {:error, %Error{code: :provenance_determinism_invalid}} =
               Reproducibility.provenance(query,
                 statistic: :sum,
                 field: "reading",
                 sample_size: 3,
                 parallel_determinism: %{mode: :numeric_accumulation, bit_reproducible: true}
               )
    end

    test "single_worker records the worker count without claiming bit-reproducibility" do
      query = Selecto.reproducibility(selecto(), parallel_float: :single_worker)

      {:ok, p} =
        Reproducibility.provenance(query, statistic: :sum, field: "reading", sample_size: 3)

      assert p.parallel_determinism == %{
               "mode" => "unconstrained",
               "bit_reproducible" => false,
               "workers" => 1
             }
    end

    test "count invariants" do
      assert {:error, %Error{code: :provenance_count_mismatch}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 rows_considered: 10,
                 sample_size: 5,
                 null_count: 1
               )

      assert {:ok, %{rows_considered: 12}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 5,
                 null_count: 1,
                 non_finite_count: 6,
                 non_finite_policy: :exclude
               )

      assert {:error, %Error{code: :provenance_count_mismatch}} =
               Provenance.new(statistic: :sum, field: "x", sample_size: 2, non_finite_count: 3)

      assert {:error, %Error{code: :provenance_count_mismatch}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 2,
                 non_finite_count: 1,
                 non_finite_policy: :refuse
               )

      assert {:error, %Error{code: :provenance_censoring_untreated}} =
               Provenance.new(statistic: :sum, field: "x", sample_size: 2, censored_count: 1)

      assert {:ok, %{rows_considered: 3}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 2,
                 censored_count: 1,
                 censoring_treatment: :exclude
               )

      assert {:error, %Error{}} = Provenance.new(statistic: :sum, field: "x", sample_size: -1)
      assert {:error, %Error{}} = Provenance.new(statistic: :sum, field: "", sample_size: 1)
      assert {:error, %Error{}} = Provenance.new(statistic: :median, field: "x", sample_size: 1)

      assert {:error, %Error{}} =
               Provenance.new(statistic: :sum, field: "x", sample_size: 1, extra: 1)
    end

    test "estimators are required exactly for the variance family" do
      assert {:error, %Error{code: :provenance_estimator_mismatch}} =
               Provenance.new(statistic: :variance, field: "x", sample_size: 3)

      assert {:error, %Error{code: :provenance_estimator_mismatch}} =
               Provenance.new(statistic: :mean, field: "x", sample_size: 3, estimator: :sample)

      assert {:ok, %{estimator: %{"kind" => "population_n", "ddof" => 0}}} =
               Provenance.new(
                 statistic: :z_score,
                 field: "x",
                 sample_size: 3,
                 estimator: :population
               )

      assert {:ok, %{estimator: %{"kind" => "custom", "name" => "unbiased.kish", "ddof" => 2}}} =
               Provenance.new(
                 statistic: :stddev,
                 field: "x",
                 sample_size: 3,
                 estimator: {:custom, "unbiased.kish", 2}
               )

      assert {:error, %Error{code: :provenance_estimator_mismatch}} =
               Provenance.new(
                 statistic: :stddev,
                 field: "x",
                 sample_size: 3,
                 estimator: %{kind: :sample_n_minus_1, ddof: 0}
               )
    end

    test "rounding policy follows the precision mode" do
      {:ok, p} =
        Provenance.new(
          statistic: :sum,
          field: "amount",
          sample_size: 3,
          precision_mode: %{mode: :exact_decimal, precision: 38, scale: 4, rounding: :half_even},
          parallel_determinism: %{mode: :unconstrained, bit_reproducible: true}
        )

      assert p.rounding_policy == %{"mode" => "half_even", "stage" => "final", "scale" => 4}

      assert {:ok, %{rounding_policy: %{"mode" => "none", "stage" => "none"}}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 1,
                 precision_mode: :exact_rational
               )

      assert {:error, %Error{code: :rounding_policy_inconsistent}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 1,
                 rounding_policy: %{mode: :half_up, stage: :final, scale: 2}
               )

      assert {:error, %Error{code: :precision_mode_unsupported}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 1,
                 precision_mode: :bfloat16
               )

      assert {:error, %Error{code: :provenance_determinism_invalid}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 1,
                 parallel_determinism: %{mode: :unconstrained, bit_reproducible: true}
               )

      assert {:error, %Error{code: :provenance_determinism_invalid}} =
               Provenance.new(
                 statistic: :sum,
                 field: "x",
                 sample_size: 1,
                 parallel_determinism: %{mode: :ordered_aggregate, bit_reproducible: true}
               )
    end

    test "sampling members are validated" do
      for {sampling, code} <- [
            {%{method: :none, repeatable: true}, :sampling_invalid},
            {%{method: :bernoulli, repeatable: false}, :sampling_invalid},
            {%{method: :bernoulli, percent: "101", repeatable: false},
             :sampling_percent_out_of_range},
            {%{method: :bernoulli, percent: "1.0000001", repeatable: false}, :sampling_invalid},
            {%{method: :system, percent: "5", repeatable: true}, :sampling_invalid},
            {%{method: :system, percent: "5", seed: -1, repeatable: true},
             :sampling_seed_out_of_range},
            {%{method: :reservoir, rows: 0, repeatable: false}, :sampling_invalid},
            {%{method: :hash, repeatable: false}, :sampling_method_unsupported}
          ] do
        assert {:error, %Error{code: ^code}} =
                 Provenance.new(statistic: :count, field: "x", sample_size: 1, sampling: sampling),
               inspect(sampling)
      end

      sample = Sample.new!(method: :system, percent: 12.5, seed: 9)

      assert {:ok, %{sampling: %{"method" => "system", "percent" => "12.5", "seed" => 9}}} =
               Provenance.new(statistic: :count, field: "x", sample_size: 1, sampling: sample)
    end

    test "from_values counts NULLs and IEEE special values" do
      values = [1.0, nil, :NaN, 2.5, :inf, nil, :"-inf", Decimal.new("NaN"), 3]

      {:ok, p} = Provenance.from_values(values, statistic: :sum, field: "x")
      assert {p.rows_considered, p.sample_size, p.null_count, p.non_finite_count} == {9, 7, 2, 4}

      {:ok, p} =
        Provenance.from_values(values, statistic: :sum, field: "x", non_finite_policy: :exclude)

      assert {p.rows_considered, p.sample_size, p.null_count, p.non_finite_count} == {9, 3, 2, 4}

      assert {:error, %Error{code: :provenance_count_mismatch}} =
               Provenance.from_values(values,
                 statistic: :sum,
                 field: "x",
                 non_finite_policy: :refuse
               )
    end

    test "compiled_at is host metadata, not part of the closed protocol object" do
      at = ~U[2026-12-13 12:00:00Z]
      {:ok, p} = Provenance.new(statistic: :count, field: "x", sample_size: 1, compiled_at: at)
      assert p.compiled_at == at
      refute Map.has_key?(Provenance.to_map(p), "compiled_at")
    end
  end
end
