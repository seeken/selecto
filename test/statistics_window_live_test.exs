defmodule Selecto.StatisticsWindowLiveTest do
  # SEL-112: the new statistical aggregates and window clauses execute and
  # return the right values. SQLite runs in memory in every suite; PostgreSQL
  # runs (`:requires_db`) against an ephemeral RAM-disk instance
  # (`mise run pg:ram:start` then `mise run test:db <this file>`), each test
  # in its own schema.
  use ExUnit.Case, async: false

  @rows [
    # id, grp, x, y, amt, status, day
    {1, "a", 1.0, 2.1, "10.50", "paid", 1},
    {2, "a", 2.0, 3.9, "20.25", "open", 1},
    {3, "a", 3.0, 6.2, "30.00", "paid", 2},
    {4, "a", 4.0, 7.8, nil, "paid", 3},
    {5, "a", 10.0, 20.5, "99.99", "open", 3},
    {6, "b", 5.0, 1.0, "5.00", "paid", 1},
    {7, "b", 6.0, 0.5, "6.00", "paid", 2},
    {8, "b", 6.0, 0.4, "6.00", "open", 2},
    {9, "b", 9.0, 0.1, "9.00", "paid", 4}
  ]

  defp domain do
    %{
      name: "Observations",
      source: %{
        source_table: "stat_obs",
        primary_key: :id,
        fields: [:id, :grp, :x, :y, :amt, :status, :day],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          grp: %{type: :string},
          x: %{type: :float},
          y: %{type: :float},
          amt: %{type: :decimal},
          status: %{type: :string},
          day: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp values_sql do
    Enum.map_join(@rows, ", ", fn {id, grp, x, y, amt, status, day} ->
      amt = if amt, do: amt, else: "NULL"
      "(#{id}, '#{grp}', #{x}, #{y}, #{amt}, '#{status}', #{day})"
    end)
  end

  defp query(%{adapter: adapter, db: db}), do: Selecto.configure!(domain(), db, adapter: adapter)

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    Enum.map(rows, fn row -> Enum.map(row, &plain/1) end)
  end

  defp plain(%Decimal{} = d), do: Decimal.to_float(d)
  defp plain(value) when is_integer(value), do: value
  defp plain(value) when is_float(value), do: value
  defp plain(value) when is_list(value), do: Enum.map(value, &plain/1)
  defp plain(value), do: value

  defp assert_close(actual, expected, tolerance \\ 1.0e-9) do
    assert is_number(actual), "expected a number, got #{inspect(actual)}"

    assert abs(actual - expected) <= tolerance * max(1.0, abs(expected)),
           "expected #{expected}, got #{actual}"
  end

  # -- reference statistics (two-pass, in floats) ---------------------------

  defp group(grp), do: for({_, ^grp, x, y, _, _, _} <- @rows, do: {x, y})
  defp mean(xs), do: Enum.sum(xs) / length(xs)

  defp moments(xs) do
    m = mean(xs)
    n = length(xs)
    m2 = Enum.sum(for x <- xs, do: :math.pow(x - m, 2))
    m3 = Enum.sum(for x <- xs, do: :math.pow(x - m, 3))
    m4 = Enum.sum(for x <- xs, do: :math.pow(x - m, 4))
    {n, m2, m3, m4}
  end

  defp skewness(xs) do
    {n, m2, m3, _} = moments(xs)
    g1 = m3 / n / :math.pow(m2 / n, 1.5)
    g1 * :math.sqrt(n * (n - 1)) / (n - 2)
  end

  defp kurtosis(xs) do
    {n, m2, _, m4} = moments(xs)
    g2 = n * m4 / (m2 * m2) - 3
    (n - 1) / ((n - 2) * (n - 3)) * ((n + 1) * g2 + 6)
  end

  defp covar(pairs, ddof) do
    {xs, ys} = Enum.unzip(pairs)
    mx = mean(xs)
    my = mean(ys)
    Enum.sum(for {x, y} <- pairs, do: (x - mx) * (y - my)) / (length(pairs) - ddof)
  end

  defp var(xs, ddof) do
    m = mean(xs)
    Enum.sum(for x <- xs, do: :math.pow(x - m, 2)) / (length(xs) - ddof)
  end

  # -- PostgreSQL --------------------------------------------------------------

  describe "on PostgreSQL" do
    @describetag :requires_db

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

      Postgrex.query!(
        db,
        "CREATE TABLE stat_obs (id INTEGER, grp TEXT, x DOUBLE PRECISION, y DOUBLE PRECISION, amt NUMERIC, status TEXT, day INTEGER)",
        []
      )

      Postgrex.query!(db, "INSERT INTO stat_obs VALUES #{values_sql()}", [])

      on_exit(fn ->
        {:ok, cleanup} = Postgrex.start_link(config)
        Postgrex.query!(cleanup, ~s|DROP SCHEMA "#{schema}" CASCADE|, [])
        GenServer.stop(cleanup)
      end)

      %{db: db, adapter: SelectoDBPostgreSQL.Adapter}
    end

    test "ordered-set aggregates", ctx do
      [[median_a, p90, disc, quartiles, mode_b, filtered]] =
        ctx
        |> query()
        |> Selecto.select([
          {:median, "x"},
          {:percentile_cont, 0.9, "x"},
          {:percentile_disc, 0.5, {"x", :desc}},
          {:percentile_cont, [0.25, 0.75], "x"},
          {:mode, "x"},
          {:median, "x", filter: [{"status", "paid"}]}
        ])
        |> Selecto.filter([{"grp", "a"}])
        |> rows()

      # x in group a: 1, 2, 3, 4, 10; paid: 1, 3, 4
      assert_close(median_a, 3.0)
      assert_close(p90, 4.0 + 0.6 * 6.0)
      assert_close(disc, 3.0)
      assert [q1, q3] = quartiles
      assert_close(q1, 2.0)
      assert_close(q3, 4.0)
      assert_close(mode_b, 1.0)
      assert_close(filtered, 3.0)

      [[mode]] =
        ctx
        |> query()
        |> Selecto.select([{:mode, "x"}])
        |> Selecto.filter([{"grp", "b"}])
        |> rows()

      assert_close(mode, 6.0)
    end

    test "explicit estimators and bivariate statistics", ctx do
      [[grp | stats]] =
        ctx
        |> query()
        |> Selecto.select([
          "grp",
          {:stddev_samp, "x"},
          {:stddev_pop, "x"},
          {:var_samp, "x"},
          {:var_pop, "x"},
          {:corr, "y", "x"},
          {:covar_samp, "y", "x"},
          {:covar_pop, "y", "x"},
          {:regr_slope, "y", "x"},
          {:regr_intercept, "y", "x"},
          {:regr_r2, "y", "x"},
          {:regr_count, "y", "x"}
        ])
        |> Selecto.filter([{"grp", "a"}])
        |> Selecto.group_by(["grp"])
        |> rows()

      assert grp == "a"
      pairs = group("a")
      {xs, ys} = Enum.unzip(pairs)

      [sd_s, sd_p, v_s, v_p, corr, cv_s, cv_p, slope, intercept, r2, count] = stats
      assert_close(sd_s, :math.sqrt(var(xs, 1)))
      assert_close(sd_p, :math.sqrt(var(xs, 0)))
      assert_close(v_s, var(xs, 1))
      assert_close(v_p, var(xs, 0))

      expected_corr = covar(pairs, 0) / :math.sqrt(var(xs, 0) * var(ys, 0))
      assert_close(corr, expected_corr)
      assert_close(cv_s, covar(pairs, 1))
      assert_close(cv_p, covar(pairs, 0))
      assert_close(slope, covar(pairs, 0) / var(xs, 0))
      assert_close(intercept, mean(ys) - covar(pairs, 0) / var(xs, 0) * mean(xs))
      assert_close(r2, expected_corr * expected_corr)
      assert count == 5
    end

    test "exact NUMERIC estimators stay exact", ctx do
      [[sd]] =
        ctx
        |> query()
        |> Selecto.select([{:var_pop, "amt"}])
        |> Selecto.filter([{"grp", "b"}])
        |> rows()

      # amt in b: 5, 6, 6, 9 -> mean 6.5, population variance 2.25
      assert_close(sd, 2.25)
    end

    test "skewness and kurtosis match the sample estimators, NULL when undefined", ctx do
      [[skew, kurt, skew_paid]] =
        ctx
        |> query()
        |> Selecto.select([
          {:skewness, "x"},
          {:kurtosis, "x"},
          {:skewness, "x", filter: [{"status", "paid"}]}
        ])
        |> rows()

      xs = for {_, _, x, _, _, _, _} <- @rows, do: x
      paid = for {_, _, x, _, _, "paid", _} <- @rows, do: x
      assert_close(skew, skewness(xs), 1.0e-9)
      assert_close(kurt, kurtosis(xs), 1.0e-9)
      assert_close(skew_paid, skewness(paid), 1.0e-9)

      # Two rows: skewness and kurtosis are undefined (NULL), not a division error.
      [[nil, nil]] =
        ctx
        |> query()
        |> Selecto.select([{:skewness, "x"}, {:kurtosis, "x"}])
        |> Selecto.filter([{"id", {:in, [1, 2]}}])
        |> rows()

      # Constant input: NULL rather than division by zero.
      [[nil]] =
        ctx
        |> query()
        |> Selecto.select([{:kurtosis, "x"}])
        |> Selecto.filter([{"id", {:in, [7, 8]}}])
        |> rows()
    end

    test "skewness is stable for data with a large mean", ctx do
      db = ctx.db

      Postgrex.query!(
        db,
        "CREATE TABLE big_obs (id INTEGER, grp TEXT, x DOUBLE PRECISION, y DOUBLE PRECISION, amt NUMERIC, status TEXT, day INTEGER)",
        []
      )

      offsets = [1.0, 2.0, 3.0, 4.0, 10.0, 0.5]

      values =
        offsets
        |> Enum.with_index(1)
        |> Enum.map_join(", ", fn {o, i} -> "(#{i}, 'a', #{1.0e9 + o}, 0, 0, 'paid', 1)" end)

      Postgrex.query!(db, "INSERT INTO big_obs VALUES #{values}", [])

      domain = put_in(domain(), [:source, :source_table], "big_obs")

      [[skew]] =
        domain
        |> Selecto.configure!(db, adapter: ctx.adapter)
        |> Selecto.select([{:skewness, "x"}])
        |> rows()

      # Shift-invariant: equals the skewness of the offsets themselves.
      assert_close(skew, skewness(offsets), 1.0e-6)
    end

    test "width_bucket", ctx do
      result =
        ctx
        |> query()
        |> Selecto.select(["id", {:width_bucket, "x", 0, 10, 5}, {:width_bucket, "x", [0, 5, 9]}])
        |> Selecto.order_by(["id"])
        |> rows()

      assert Enum.map(result, &Enum.at(&1, 1)) == [1, 2, 2, 3, 6, 3, 4, 4, 5]
      assert Enum.map(result, &Enum.at(&1, 2)) == [1, 1, 1, 1, 3, 2, 2, 2, 3]
    end

    test "GROUPS frames, EXCLUDE, FILTER and expression arguments", ctx do
      result =
        ctx
        |> query()
        |> Selecto.select(["id"])
        |> Selecto.filter([{"grp", "a"}])
        |> Selecto.window_function(:sum, ["x"],
          over: [order_by: ["day"], frame: {:groups, {:preceding, 1}, :current_row}],
          as: "groups_sum"
        )
        |> Selecto.window_function(:sum, ["x"],
          over: [
            order_by: ["day"],
            frame: {:rows, :unbounded_preceding, :unbounded_following, exclude: :current_row}
          ],
          as: "others"
        )
        |> Selecto.window_function(:sum, ["x"],
          over: [order_by: ["day"], frame: {:range, :current_row, :current_row, exclude: :ties}],
          as: "no_ties"
        )
        |> Selecto.window_function(:count, ["*"],
          over: [],
          filter: [{"status", "paid"}],
          as: "paid_count"
        )
        |> Selecto.window_function(
          :sum,
          [{:computed_value, ["multiply", ["field", "x"], ["field", "day"]]}],
          over: [],
          as: "weighted"
        )
        |> Selecto.order_by(["id"])
        |> rows()

      # group a: (id, x, day) = (1,1,1) (2,2,1) (3,3,2) (4,4,3) (5,10,3)
      assert Enum.map(result, &Enum.at(&1, 1)) |> Enum.map(&trunc/1) == [3, 3, 6, 17, 17]
      assert Enum.map(result, &Enum.at(&1, 2)) |> Enum.map(&trunc/1) == [19, 18, 17, 16, 10]
      assert Enum.map(result, &Enum.at(&1, 3)) |> Enum.map(&trunc/1) == [1, 2, 3, 4, 10]
      assert Enum.all?(result, &(Enum.at(&1, 4) == 3))
      assert Enum.all?(result, &(trunc(Enum.at(&1, 5)) == 1 + 2 + 6 + 12 + 30))
    end

    test "named windows, bivariate windows and QUALIFY", ctx do
      result =
        ctx
        |> query()
        |> Selecto.select(["grp", "id"])
        |> Selecto.window(:by_grp, partition_by: ["grp"])
        |> Selecto.window(:ranked, window: :by_grp, order_by: [{"x", :desc}])
        |> Selecto.window_function(:row_number, over: :ranked, as: "rn")
        |> Selecto.window_function(:corr, ["y", "x"], over: :by_grp, as: "grp_corr")
        |> Selecto.window_function(:sum, ["x"],
          over: [
            window: :by_grp,
            order_by: ["id"],
            frame: {:rows, :unbounded_preceding, :current_row}
          ],
          as: "running"
        )
        |> Selecto.qualify([{"rn", {:<=, 2}}])
        |> Selecto.order_by(["grp", "rn"])
        |> rows()

      assert Enum.map(result, &Enum.take(&1, 3)) == [
               ["a", 5, 1],
               ["a", 4, 2],
               ["b", 9, 1],
               ["b", 7, 2]
             ]

      [a_corr | _] = Enum.map(result, &Enum.at(&1, 3))
      pairs = group("a")
      {xs, ys} = Enum.unzip(pairs)
      assert_close(a_corr, covar(pairs, 0) / :math.sqrt(var(xs, 0) * var(ys, 0)))
      assert Enum.map(result, &trunc(Enum.at(&1, 4))) == [20, 10, 26, 11]

      # Pagination applies after QUALIFY.
      paged =
        ctx
        |> query()
        |> Selecto.select(["grp", "id"])
        |> Selecto.window_function(:row_number,
          over: [partition_by: ["grp"], order_by: [{"x", :desc}]],
          as: "rn"
        )
        |> Selecto.qualify([{"rn", 1}])
        |> Selecto.order_by(["grp"])
        |> Selecto.limit(1)
        |> Selecto.offset(1)
        |> rows()

      assert paged == [["b", 9, 1]]
    end
  end

  # -- SQLite (always runs) -----------------------------------------------------

  describe "on SQLite" do
    setup do
      {:ok, db} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)

      :ok =
        Exqlite.Sqlite3.execute(
          db,
          "CREATE TABLE stat_obs (id INTEGER, grp TEXT, x REAL, y REAL, amt NUMERIC, status TEXT, day INTEGER)"
        )

      :ok = Exqlite.Sqlite3.execute(db, "INSERT INTO stat_obs VALUES #{values_sql()}")
      %{db: db, adapter: SelectoDBSQLite.Adapter}
    end

    test "GROUPS, EXCLUDE, FILTER, named windows and emulated QUALIFY", ctx do
      result =
        ctx
        |> query()
        |> Selecto.select(["id"])
        |> Selecto.filter([{"grp", "a"}])
        |> Selecto.window(:by_day, order_by: ["day"])
        |> Selecto.window_function(:sum, ["x"],
          over: [window: :by_day, frame: {:groups, {:preceding, 1}, :current_row}],
          as: "groups_sum"
        )
        |> Selecto.window_function(:sum, ["x"],
          over: [
            order_by: ["day"],
            frame: {:rows, :unbounded_preceding, :unbounded_following, exclude: :current_row}
          ],
          as: "others"
        )
        |> Selecto.window_function(:count, ["*"],
          over: [],
          filter: [{"status", "paid"}],
          as: "paid_count"
        )
        |> Selecto.window_function(:row_number, over: [order_by: [{"x", :desc}]], as: "rn")
        |> Selecto.qualify([{"rn", {:<=, 3}}])
        |> Selecto.order_by(["id"])
        |> rows()

      assert Enum.map(result, &hd/1) == [3, 4, 5]
      assert Enum.map(result, &trunc(Enum.at(&1, 1))) == [6, 17, 17]
      assert Enum.map(result, &trunc(Enum.at(&1, 2))) == [17, 16, 10]
      assert Enum.all?(result, &(Enum.at(&1, 3) == 3))
    end
  end
end
