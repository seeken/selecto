defmodule Selecto.Integration.PostgreSQLReadClockGroupingTest do
  use ExUnit.Case, async: true

  @moduletag :requires_db

  # Core's stand-in dialect predates relative buckets. These small renderers
  # exercise the real core read-clock, bucket and GROUPING compilation without
  # making the core test suite depend on a companion checkout.
  defmodule Dialect do
    def render_computed_value(
          %Selecto.Dialect.ComputedValue{
            operation: :local_clock,
            expression: value,
            path: [zone]
          },
          _query
        ),
        do: {:ok, ["(", value, " AT TIME ZONE ", zone, ")"]}

    def render_computed_value(
          %Selecto.Dialect.ComputedValue{operation: :period_bound, expression: value, type: type},
          _query
        ) do
      target = if type == "date", do: "DATE", else: "TIMESTAMP"
      {:ok, ["CAST(CAST(", value, " AS TEXT) AS ", target, ")"]}
    end

    def render_computed_value(
          %Selecto.Dialect.ComputedValue{operation: :months_between, expression: [start, finish]},
          _query
        ) do
      {:ok,
       [
         "((EXTRACT(YEAR FROM ",
         finish,
         ") - EXTRACT(YEAR FROM ",
         start,
         ")) * 12 + ",
         "EXTRACT(MONTH FROM ",
         finish,
         ") - EXTRACT(MONTH FROM ",
         start,
         "))"
       ]}
    end

    def render_computed_value(fragment, query),
      do: Selecto.TestDialect.PostgreSQL.render_computed_value(fragment, query)

    def render_bucket(
          %Selecto.Dialect.Bucket.Expression{
            kind: :numeric_ranges,
            expression: expression,
            ranges: [{0, 0, "current"}]
          },
          _query
        ),
        do: {:ok, ["CASE WHEN ", expression, " = 0 THEN 'current' ELSE 'Other' END"]}
  end

  defmodule Adapter do
    for {function, arity} <- SelectoDBPostgreSQL.Adapter.__info__(:functions),
        function not in [:dialect, :supports?] do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(function)(unquote_splicing(args)),
        do: SelectoDBPostgreSQL.Adapter.unquote(function)(unquote_splicing(args))
    end

    def dialect, do: Dialect
    def supports?(feature) when feature in [:rollup, :cube, :grouping_sets], do: true
    def supports?(feature), do: SelectoDBPostgreSQL.Adapter.supports?(feature)
  end

  setup do
    conn =
      start_supervised!(
        {Postgrex,
         hostname: System.get_env("SELECTO_POSTGRES_HOST", "localhost"),
         port: String.to_integer(System.fetch_env!("SELECTO_POSTGRES_PORT")),
         username: System.get_env("SELECTO_POSTGRES_USER", "postgres"),
         password: System.get_env("SELECTO_POSTGRES_PASSWORD", "password"),
         database: System.get_env("SELECTO_POSTGRES_DATABASE", "selecto_test"),
         pool_size: 1}
      )

    Postgrex.query!(conn, "SET TIME ZONE 'America/Denver'", [])
    Postgrex.query!(conn, "CREATE TEMP TABLE clock_groups (id int, day date)", [])
    %{conn: conn}
  end

  for grouping <- [:rollup, :cube],
      kind <- [:elapsed_days_ranges, :month_ranges],
      clock <- [:sampled, "2026-03-15", "2026-03-16T00:30:00Z"] do
    test "#{grouping} #{kind} with #{clock} keeps SELECT, GROUPING, GROUP BY and ORDER BY identical",
         %{conn: conn} do
      assert_bucket_grouping(conn, unquote(grouping), unquote(kind), unquote(clock))
    end
  end

  for grouping <- [:rollup, :cube], clock <- [:sampled, "2026-03-15", "2026-03-16T00:30:00Z"] do
    test "#{grouping} repeats the local now expression with #{clock}", %{conn: conn} do
      Postgrex.query!(conn, "INSERT INTO clock_groups VALUES (1, CURRENT_DATE)", [])
      query = clock_query(conn, unquote(clock))
      now = {:computed_value, ["now"]}

      query =
        query
        |> Selecto.select([now, {:count, "*"}, {:grouping, [now]}])
        |> Selecto.group_by([{unquote(grouping), [now]}])
        |> Selecto.order_by([{now, :asc}])

      assert {:ok, {rows, _, _}, %{params: []}} = Selecto.execute_with_metadata(query)
      assert [[nil, 1, 1], detail] = Enum.sort(rows)
      assert [%NaiveDateTime{} = local_now, 1, 0] = detail

      if unquote(clock) != :sampled do
        expected =
          if unquote(clock) == "2026-03-15",
            do: ~N[2026-03-15 00:00:00],
            else: ~N[2026-03-15 18:30:00]

        assert NaiveDateTime.compare(local_now, expected) == :eq
      end
    end
  end

  defp clock_query(conn, clock) do
    domain = %{
      name: "Read-clock grouping",
      source: %{
        source_table: "clock_groups",
        primary_key: :id,
        fields: [:id, :day],
        columns: %{id: %{type: :integer}, day: %{type: :date}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    query = Selecto.configure!(domain, conn, adapter: Adapter)
    query = if clock == :sampled, do: query, else: Selecto.as_of(query, clock)
    assert is_nil(query.set[:as_of]) == (clock == :sampled)
    query
  end

  defp assert_bucket_grouping(conn, grouping, kind, clock) do
    day =
      if clock == :sampled,
        do: hd(hd(Postgrex.query!(conn, "SELECT CURRENT_DATE", []).rows)),
        else: ~D[2026-03-15]

    Postgrex.query!(conn, "INSERT INTO clock_groups VALUES (1, $1), (2, $2)", [
      day,
      Date.add(day, -400)
    ])

    bucket = {:bucket, "day", %{kind: kind, ranges: [{0, 0, "current"}]}}
    query = clock_query(conn, clock)

    query =
      query
      |> Selecto.select([bucket, {:count, "*"}, {:grouping, [bucket]}])
      |> Selecto.group_by([{grouping, [bucket]}])
      |> Selecto.order_by([{bucket, :asc}])
      |> Selecto.filter({"id", {:gt, 0}})

    assert {:ok, {rows, _columns, _aliases}, metadata} = Selecto.execute_with_metadata(query)
    assert Enum.sort(rows) == Enum.sort([["current", 1, 0], ["Other", 1, 0], [nil, 2, 1]])
    # The date/instant is derived by the clock; ordinary user filters stay bound.
    assert metadata.params == [0]
  end
end
