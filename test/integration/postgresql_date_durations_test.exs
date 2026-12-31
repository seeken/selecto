Code.require_file("../support/elixir_domain.exs", __DIR__)

defmodule Selecto.Integration.PostgreSQLDateDurationsTest do
  @moduledoc """
  Hours between dates: a date starts at its first midnight in the effective zone.
  `date_duration_zones_v1.json` is the case that every runtime can run.
  """
  use ExUnit.Case, async: true

  @moduletag :requires_db

  @case_file "test/support/date_duration_zones_v1.json"
  @external_resource @case_file
  @certification @case_file |> File.read!() |> Jason.decode!() |> Map.fetch!("cases") |> hd()

  # Core's stand-in dialect has no durations or zones; these are PostgreSQL's.
  defmodule Dialect do
    alias Selecto.Dialect.ComputedValue

    def render_computed_value(
          %ComputedValue{operation: operation, expression: [start, finish]},
          _query
        )
        when operation in [:hours_between, :fractional_days_between] do
      divisor = if operation == :hours_between, do: "3600.0", else: "86400.0"

      {:ok,
       [
         ["((EXTRACT(EPOCH FROM ", finish, ") - EXTRACT(EPOCH FROM ", start, ")) / "],
         [divisor, ")"]
       ]}
    end

    def render_computed_value(
          %ComputedValue{operation: :calendar_bound, expression: value, type: "instant"} = bound,
          _query
        ) do
      case bound.path do
        [] -> {:ok, ["CAST(", value, " AS TIMESTAMPTZ)"]}
        [zone] -> {:ok, ["(CAST(", value, " AS TIMESTAMP) AT TIME ZONE ", zone, ")"]}
      end
    end

    def render_computed_value(%ComputedValue{operation: :read_clock, expression: value}, _query),
      do: {:ok, ["CAST(CAST(", value, " AS TEXT) AS TIMESTAMPTZ) AT TIME ZONE 'UTC'"]}

    def render_computed_value(fragment, query),
      do: Selecto.TestDialect.PostgreSQL.render_computed_value(fragment, query)
  end

  defmodule Adapter do
    for {function, arity} <- SelectoDBPostgreSQL.Adapter.__info__(:functions),
        function != :dialect do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(function)(unquote_splicing(args)),
        do: SelectoDBPostgreSQL.Adapter.unquote(function)(unquote_splicing(args))
    end

    def dialect, do: Dialect
  end

  setup do
    conn = start_supervised!({Postgrex, Selecto.PostgresTestServer.options(pool_size: 1)})

    for sql <- @certification["fixture"]["setup"]["postgresql"],
        do: Postgrex.query!(conn, sql, [])

    {:ok, domain} = SelectoTest.ElixirDomain.load(@certification["fixture"]["domain"])

    %{conn: conn, domain: domain}
  end

  for probe <- @certification["fixture"]["probes"] do
    test "shared case: #{probe["probe"]}", %{conn: conn, domain: domain} do
      probe = unquote(Macro.escape(probe))
      expected = Enum.find(@certification["expected"]["postgresql"], &same_probe?(&1, probe))
      session(conn, probe["session_zone"])

      assert conn |> query(domain, probe["query"]) |> rows() ==
               Enum.map(expected["rows"], fn row -> Enum.map(row, &number/1) end)
    end
  end

  # In Havana the clock went from 01:00 back to 00:00 on 2025-11-02.
  test "a day whose midnight occurs twice starts at the first", %{conn: conn, domain: domain} do
    Postgrex.query!(conn, "DELETE FROM selecto_cert_clock_spans", [])

    Postgrex.query!(
      conn,
      "INSERT INTO selecto_cert_clock_spans VALUES " <>
        "(1, '2025-11-01', '2025-11-02'), (2, '2025-11-02', '2025-11-03')",
      []
    )

    intent = %{"select" => ["id", "hours"], "order_by" => [["id", "asc"]]}
    zoned = Map.put(intent, "timezone", "America/Havana")

    for {session, intent} <- [{"UTC", zoned}, {"America/Havana", intent}] do
      session(conn, session)
      assert conn |> query(domain, intent) |> rows() == [[1.0, 24.0], [2.0, 25.0]]
    end
  end

  test "a statement compiled without its session follows the session that runs it", context do
    {sql, params} =
      :compile_only
      |> query(context.domain, %{"select" => ["id", "hours"], "order_by" => [["id", "asc"]]})
      |> Selecto.to_sql()

    for {zone, hours} <- [{"UTC", 24.0}, {"America/Denver", 23.0}] do
      session(context.conn, zone)
      assert %{rows: [_first, [2, result] | _rest]} = Postgrex.query!(context.conn, sql, params)
      assert number(result) == hours
    end
  end

  defp same_probe?(expected, probe), do: expected["probe"] == probe["probe"]
  defp session(conn, zone), do: Postgrex.query!(conn, "SET TIME ZONE '#{zone}'", [])

  defp query(conn, domain, intent) do
    query =
      domain
      |> Selecto.configure!(conn, adapter: Adapter)
      |> Selecto.select(intent["select"])
      |> Selecto.order_by(Enum.map(intent["order_by"], fn [field, "asc"] -> {field, :asc} end))

    query = if zone = intent["timezone"], do: Selecto.timezone(query, zone), else: query
    query = if clock = intent["as_of"], do: Selecto.as_of(query, clock), else: query

    Enum.reduce(intent["filters"] || [], query, fn
      ["eq", field, value], query -> Selecto.filter(query, {field, value})
      ["gt", field, value], query -> Selecto.filter(query, {field, {:>, value}})
    end)
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query, analyze_complexity: false)
    Enum.map(rows, fn row -> Enum.map(row, &number/1) end)
  end

  defp number(nil), do: nil
  defp number(%Decimal{} = value), do: value |> Decimal.to_float() |> Float.round(9)
  defp number(value), do: Float.round(value / 1, 9)
end
