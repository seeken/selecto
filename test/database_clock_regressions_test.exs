defmodule Selecto.DatabaseClockRegressionsTest do
  use ExUnit.Case, async: true

  defmodule TimedAdapter do
    defdelegate connect(connection), to: SelectoDBPostgreSQL.Adapter
    defdelegate dialect(), to: SelectoDBPostgreSQL.Adapter
    defdelegate placeholder(index), to: SelectoDBPostgreSQL.Adapter
    defdelegate quote_identifier(field), to: SelectoDBPostgreSQL.Adapter
    def name, do: :postgresql
    def supports?(_), do: true

    def transaction(connection, fun, opts) do
      send(self(), {:checkout_timeout, opts[:timeout]})

      try do
        {:ok, fun.(connection)}
      catch
        {:rollback, reason} -> {:error, reason}
      end
    end

    def rollback(_, reason), do: throw({:rollback, reason})

    def execute(_, "SELECT current_setting('TimeZone'), CURRENT_DATE", [], []) do
      send(self(), :sampled)
      {:ok, %{rows: [["UTC", ~D[2026-03-15]]]}}
    end

    def execute(_, _, _, _) do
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
    query = Selecto.configure!(@domain, self(), adapter: TimedAdapter) |> Selecto.select(["id"])

    assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 5}}} =
             Selecto.execute(query, timeout: 5)

    assert_receive :sampled
    assert_receive {:checkout_timeout, checkout_timeout}
    assert checkout_timeout > 5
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
    assert "America/Denver" in params
  end
end
