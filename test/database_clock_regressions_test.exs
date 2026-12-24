defmodule Selecto.DatabaseClockRegressionsTest do
  use ExUnit.Case, async: true

  defmodule TimedAdapter do
    defdelegate connect(connection), to: SelectoDBPostgreSQL.Adapter
    defdelegate dialect(), to: SelectoDBPostgreSQL.Adapter
    defdelegate placeholder(index), to: SelectoDBPostgreSQL.Adapter
    defdelegate quote_identifier(field), to: SelectoDBPostgreSQL.Adapter
    def name, do: :postgresql
    def supports?(_), do: true
    def read_clock_independence, do: __MODULE__

    def transaction(connection, fun, opts) do
      send(self(), {:checkout_timeout, opts[:timeout]})

      try do
        {:ok, fun.(connection)}
      catch
        {:rollback, reason} -> {:error, reason}
      end
    end

    def rollback(_, reason), do: throw({:rollback, reason})

    def execute(_, "SELECT current_setting('TimeZone'), CURRENT_DATE", [], opts) do
      send(self(), :sampled)
      send(self(), {:sample_budget, opts})
      Process.sleep(Process.get(:clock_sample_delay, 0))
      {:ok, %{rows: [["UTC", ~D[2026-03-15]]]}}
    end

    def execute(_, _, _, opts) do
      send(self(), :query_sent)
      send(self(), {:query_budget, opts})
      Process.sleep(20)
      {:error, %Postgrex.Error{postgres: %{code: :query_canceled, pg_code: "57014"}}}
    end
  end

  @domain %{
    name: "clock regression",
    source: %{
      source_table: "clock_rows",
      primary_key: :id,
      fields: [:id, :value],
      columns: %{id: %{type: :integer}, value: %{type: :integer}},
      associations: %{}
    },
    schemas: %{},
    joins: %{}
  }

  test "a clock-owned transaction returns the final timeout, with its original budget" do
    query =
      Selecto.configure!(@domain, self(), adapter: TimedAdapter)
      |> Selecto.select(["id"])
      |> Selecto.as_of("yesterday")

    assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 5}}} =
             Selecto.execute(query, timeout: 5)

    assert_receive :sampled
    assert_receive {:checkout_timeout, checkout_timeout}
    assert checkout_timeout > 5
  end

  test "sampling consumes the statement budget instead of restarting it" do
    query =
      Selecto.configure!(@domain, self(), adapter: TimedAdapter)
      |> Selecto.select(["id"])
      |> Selecto.as_of("yesterday")

    Process.put(:clock_sample_delay, 40)

    assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 20}}} =
             Selecto.execute(query, timeout: 20)

    assert_receive {:sample_budget, sample_opts}
    assert sample_opts[:selecto_read]
    assert sample_opts[:timeout] in 1..20
    refute_receive :query_sent
    refute Process.get(:selecto_executor_task_deadline)
  end

  test "sampling inside a host transaction also consumes the read budget" do
    query =
      Selecto.configure!(@domain, self(), adapter: TimedAdapter)
      |> Selecto.select(["id"])
      |> Selecto.as_of("yesterday")

    assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 20}}} =
             Selecto.transaction(query, fn scoped ->
               Process.put(:clock_sample_delay, 40)
               Selecto.execute(scoped, timeout: 20)
             end)

    assert_receive {:sample_budget, sample_opts}
    assert sample_opts[:timeout] in 1..20
    refute_receive :query_sent
    refute Process.get(:selecto_executor_task_deadline)
  end

  test "a read that skips the sample keeps the budget of one that does not" do
    query = Selecto.configure!(@domain, self(), adapter: TimedAdapter) |> Selecto.select(["id"])

    for {opts, budget} <- [{[timeout: 5], 5}, {[timeout: 400_000], 300_000}, {[], 30_000}] do
      Selecto.execute(Selecto.as_of(query, "yesterday"), opts)
      assert_receive {:checkout_timeout, checkout_timeout}
      assert checkout_timeout == budget + 5_000
      assert_receive {:sample_budget, _opts}
      flush_budgets()

      assert {:error, %Selecto.Error{} = error} = Selecto.execute(query, opts)
      if budget == 5, do: assert(%{type: :timeout_error, details: %{timeout: 5}} = error)

      assert_receive {:query_budget, query_opts}
      assert query_opts[:selecto_checkout_timeout] == checkout_timeout
      assert query_opts[:timeout] in 1..budget
      assert query_opts[:selecto_default_timeout] == if(opts == [], do: true)
      refute_received {:checkout_timeout, _}
      refute_received {:sample_budget, _}
    end

    refute Process.get(:selecto_executor_task_deadline)
  end

  test "a read in a caller's transaction, or with a zone, gets no checkout limit of its own" do
    query = Selecto.configure!(@domain, self(), adapter: TimedAdapter) |> Selecto.select(["id"])
    opts = [timeout: 1_000]

    Selecto.transaction(query, fn scoped -> Selecto.execute(scoped, opts) end)
    assert_receive {:query_budget, in_transaction}
    Selecto.execute(Selecto.timezone(query, "UTC"), opts)
    assert_receive {:query_budget, zoned}

    for query_opts <- [in_transaction, zoned] do
      assert query_opts[:timeout] in 1..1_000
      refute Keyword.has_key?(query_opts, :selecto_checkout_timeout)
    end
  end

  defp flush_budgets do
    receive do
      {:query_budget, _opts} -> flush_budgets()
    after
      0 -> :ok
    end
  end

  test "default clock checkout covers the full default statement budget and cleanup" do
    query = Selecto.configure!(@domain, self(), adapter: TimedAdapter) |> Selecto.select(["id"])
    assert :ok = Selecto.ReadClock.with_read(query, [], fn _ -> :ok end)
    assert_receive {:checkout_timeout, 35_000}
    assert_receive {:sample_budget, sample_opts}
    assert sample_opts[:timeout] in 1..30_000
    assert sample_opts[:selecto_default_timeout]
  end

  test "a zero budget sends no clock sample or statement" do
    query = Selecto.configure!(@domain, self(), adapter: TimedAdapter) |> Selecto.select(["id"])

    assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 0}}} =
             Selecto.execute(query, timeout: 0)

    refute_receive :sampled
    refute_receive :query_sent
    refute_receive {:checkout_timeout, _}
  end

  test "invalid grouping order sends neither a clock sample nor a checkout" do
    query =
      Selecto.configure!(@domain, self(), adapter: TimedAdapter)
      |> Selecto.select(["id", {:field, {:count, "*"}, "n"}])
      |> Selecto.group_by(Selecto.Expr.grouping_sets([["id"], []]))
      |> Selecto.order_by({"value", :asc})

    assert {:error, %Selecto.Error{}} = Selecto.execute(query)
    refute_receive :sampled
    refute_receive {:checkout_timeout, _}
  end

  test "structural refusals with elapsed clocks send no session-zone lookup" do
    domain = put_in(@domain.source.fields, [:id, :value, :started, :hours])

    domain =
      put_in(
        domain.source.columns,
        Map.merge(@domain.source.columns, %{
          started: %{type: :utc_datetime},
          hours: %{
            type: :decimal,
            computed: %{
              kind: :temporal_delta,
              from: "started",
              to: "now",
              unit: "hour"
            }
          }
        })
      )

    query =
      Selecto.configure!(domain, self(), adapter: TimedAdapter)
      |> Selecto.select(["hours"])
      |> Selecto.as_of("2026-03-15")
      |> Selecto.group_by(Selecto.Expr.grouping_sets([["hours"], []]))
      |> Selecto.order_by({"value", :asc})

    assert {:error, %Selecto.Error{details: %{reason: :ordering_not_selected}}} =
             Selecto.execute(query)

    refute_receive :sampled
    refute_receive :query_sent
    refute_receive {:checkout_timeout, _}
  end

  test "SQLite on periods compare seconds and milliseconds as indexed numbers" do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    on_exit(fn -> SelectoDBSQLite.Adapter.disconnect(connection) end)

    {:ok, _} =
      SelectoDBSQLite.Adapter.execute(
        connection,
        "CREATE TABLE clock_rows(id INTEGER, seconds INTEGER, millis INTEGER)",
        [],
        []
      )

    start = DateTime.to_unix(~U[2026-03-08 07:00:00Z])
    # Denver's DST day is 23 hours: both endpoints and NULL are exercised.
    for {id, value} <- [{1, start - 1}, {2, start}, {3, start + 82799}, {4, start + 82800}] do
      {:ok, _} =
        SelectoDBSQLite.Adapter.execute(
          connection,
          "INSERT INTO clock_rows VALUES(?, ?, ?)",
          [id, value, value * 1000],
          []
        )
    end

    {:ok, _} =
      SelectoDBSQLite.Adapter.execute(
        connection,
        "INSERT INTO clock_rows VALUES(5,NULL,NULL)",
        [],
        []
      )

    domain = put_in(@domain.source.fields, [:id, :seconds, :millis])

    domain =
      put_in(domain.source.columns, %{
        id: %{type: :integer},
        seconds: %{type: :epoch_datetime},
        millis: %{type: :utc_datetime, datetime_storage: :unix_milliseconds}
      })

    for field <- ["seconds", "millis"] do
      query =
        Selecto.configure!(domain, connection, adapter: SelectoDBSQLite.Adapter)
        |> Selecto.timezone("America/Denver")
        |> Selecto.select(["id"])
        |> Selecto.filter({field, {:on, "2026-03-08"}})
        |> Selecto.order_by(["id"])

      assert {:ok, {[[2], [3]], _, _}} = Selecto.execute(query)
    end
  end

  defmodule DuckDialect do
    def render_computed_value(%{operation: :calendar_bound, expression: value, path: [zone]}, _),
      do: {:ok, ["(CAST(", value, " AS TIMESTAMP) AT TIME ZONE ", zone, ")"]}

    def render_computed_value(%{operation: :stored_instant, expression: value}, _),
      do: {:ok, ["(CAST(", value, " AS TIMESTAMP) AT TIME ZONE 'UTC')"]}

    def render_computed_value(%{operation: :local_clock, expression: value, path: [zone]}, _),
      do: {:ok, ["(", value, " AT TIME ZONE ", zone, ")"]}

    def render_computed_value(%{operation: :cast, expression: value, type: "date"}, _),
      do: {:ok, ["CAST(", value, " AS DATE)"]}

    def render_computed_value(%{operation: :period_bound, expression: value}, _),
      do: {:ok, ["CAST(", value, " AS DATE)"]}

    def render_computed_value(%{operation: :days_between, expression: [a, b]}, _),
      do: {:ok, ["date_diff('day', ", a, ", ", b, ")"]}

    # DuckDB's formatting SPI does not admit timezone conversions.
    def render_datetime_operation(_, _),
      do: {:error, Selecto.Error.validation_error("unsupported datetime conversion")}
  end

  defmodule DuckAdapter do
    defdelegate connect(connection), to: TimedAdapter
    defdelegate placeholder(index), to: TimedAdapter
    defdelegate quote_identifier(field), to: TimedAdapter
    def name, do: :duckdb
    def dialect, do: DuckDialect
    def supports?(_), do: false
  end

  # It has no time zones, and so no conversion for `calendar_bound`.
  defmodule ZonelessDialect do
    def render_computed_value(%{operation: :hours_between, expression: [a, b]}, _),
      do: {:ok, ["hours(", a, ", ", b, ")"]}

    def render_computed_value(%{operation: :calendar_bound}, _),
      do: {:error, Selecto.Error.validation_error("unsupported computed value")}

    def render_computed_value(%{expression: value}, _), do: {:ok, [value]}

    def render_datetime_operation(_, _),
      do: {:error, Selecto.Error.validation_error("unsupported datetime conversion")}
  end

  defmodule ZonelessAdapter do
    defdelegate connect(connection), to: TimedAdapter
    defdelegate placeholder(index), to: TimedAdapter
    defdelegate quote_identifier(field), to: TimedAdapter
    def name, do: :sqlite
    def dialect, do: ZonelessDialect
    def supports?(_), do: false
  end

  test "a database without time zones takes the current time for a missing end" do
    domain = put_in(@domain.source.fields, [:id, :started, :ended, :hours])
    hours = %{kind: :temporal_delta, from: "started", to: "ended", unit: "hour", otherwise: "now"}

    domain =
      put_in(domain.source.columns, %{
        id: %{type: :integer},
        started: %{type: :utc_datetime},
        ended: %{type: :utc_datetime},
        hours: %{type: :decimal, computed: hours}
      })

    query =
      Selecto.configure!(domain, :compile_only, adapter: ZonelessAdapter)
      |> Selecto.select(["hours"])
      |> Selecto.as_of("2026-03-15")

    {sql, _params} = Selecto.to_sql(query)
    assert sql =~ "COALESCE("
    refute sql =~ "AT TIME ZONE"
  end

  test "DuckDB calendar ages localize UTC instants without requesting zoned formatting" do
    domain = put_in(@domain.source.fields, [:id, :started, :age])

    domain =
      put_in(domain.source.columns, %{
        id: %{type: :integer},
        started: %{type: :utc_datetime},
        age: %{
          type: :integer,
          computed: %{kind: :temporal_delta, from: "started", to: "now", unit: "day"}
        }
      })

    query =
      Selecto.configure!(domain, :compile_only, adapter: DuckAdapter)
      |> Selecto.select(["age"])
      |> Selecto.as_of("2026-03-15")
      |> Selecto.timezone("America/Denver")

    {sql, params} = Selecto.to_sql(query)
    assert sql =~ "AT TIME ZONE 'UTC'"
    assert sql =~ " AS DATE)"
    assert sql =~ "AT TIME ZONE 'America/Denver'"
    assert params == []
  end
end
