defmodule Selecto.ReadClockTokensTest do
  use ExUnit.Case, async: true
  alias Selecto.ReadClock

  test "each token follows Monday weeks and calendar month, quarter and year boundaries" do
    cases = [
      {~U[2026-06-15 12:00:00Z], ~w(2026-06-14 2026-06-14 2026-05-31 2026-03-31 2025-12-31)},
      {~U[2026-06-21 12:00:00Z], ~w(2026-06-20 2026-06-14 2026-05-31 2026-03-31 2025-12-31)},
      {~U[2026-01-01 12:00:00Z], ~w(2025-12-31 2025-12-28 2025-12-31 2025-12-31 2025-12-31)},
      {~U[2026-04-01 12:00:00Z], ~w(2026-03-31 2026-03-29 2026-03-31 2026-03-31 2025-12-31)},
      {~U[2026-03-31 12:00:00Z], ~w(2026-03-30 2026-03-29 2026-02-28 2025-12-31 2025-12-31)},
      {~U[2024-03-01 12:00:00Z], ~w(2024-02-29 2024-02-25 2024-02-29 2023-12-31 2023-12-31)}
    ]

    for {clock, dates} <- cases, {token, expected} <- Enum.zip(ReadClock.tokens(), dates) do
      assert ReadClock.validate!(token) == token
      assert ReadClock.resolve_token!(token, "Etc/UTC", clock) == expected
    end
  end

  test "tokens use the local date, including week, quarter and year transitions" do
    clock = ~U[2026-01-01 00:30:00Z]
    dates = ~w(2025-12-30 2025-12-28 2025-11-30 2025-09-30 2024-12-31)

    for {token, expected} <- Enum.zip(ReadClock.tokens(), dates) do
      assert ReadClock.resolve_token!(token, "America/Los_Angeles", clock) == expected
    end

    assert ReadClock.resolve_token!("yesterday", "Pacific/Auckland", ~U[2026-04-01 12:30:00Z]) ==
             "2026-04-01"
  end

  test "resolution is immutable, invokes the host clock once, and survives nested contexts" do
    clock = fn ->
      send(self(), :clock)
      ~U[2026-04-01 00:30:00Z]
    end

    original = %Selecto{set: %{timezone: "America/Los_Angeles"}}
    bound = original |> Selecto.as_of("yesterday") |> ReadClock.resolve(clock)
    assert bound.set.as_of == "2026-03-30"
    assert ReadClock.resolve(bound, clock) == bound
    assert_receive :clock
    refute_receive :clock
    assert ReadClock.metadata(bound) == %{"as_of" => "yesterday", "as_of_date" => "2026-03-30"}
    refute Map.has_key?(original.set, :as_of)
    child = %Selecto{set: %{as_of: "end_of_last_year"}}

    ReadClock.with_context(bound, fn ->
      ReadClock.with_context(child, fn -> assert ReadClock.date(child) == ~D[2026-03-30] end)
    end)

    rebound = Selecto.as_of(bound, "2026-04-01T00:00:00Z")
    assert ReadClock.metadata(rebound) == %{"as_of" => "2026-04-01T00:00:00Z"}
  end

  for entry <- [:execute, :execute_with_metadata, :execute_count_with_metadata] do
    test "#{entry} resolves once at entry while the trusted clock crosses midnight" do
      adapter = SelectoDBSQLite.Adapter
      {:ok, db} = adapter.connect(database: ":memory:")
      on_exit(fn -> adapter.disconnect(db) end)
      {:ok, _} = adapter.execute(db, "CREATE TABLE clock_dates(id INTEGER, day DATE)", [], [])

      {:ok, _} =
        adapter.execute(
          db,
          "INSERT INTO clock_dates VALUES(1,'2026-03-30'),(2,'2026-03-31')",
          [],
          []
        )

      domain = %{
        name: "Clock dates",
        source: %{
          source_table: "clock_dates",
          primary_key: :id,
          fields: [:id, :day],
          columns: %{id: %{type: :integer}, day: %{type: :date}},
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      }

      query =
        domain
        |> Selecto.configure!(db, adapter: adapter)
        |> Selecto.select(["id"])
        |> Selecto.as_of("yesterday")
        |> Selecto.filter({"id", 1})

      clock_calls = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      clock = fn ->
        Agent.get_and_update(clock_calls, fn calls ->
          instant = if calls == 0, do: ~U[2026-03-31 23:59:59Z], else: ~U[2026-04-01 00:00:01Z]
          {instant, calls + 1}
        end)
      end

      result = apply(Selecto, unquote(entry), [query, [clock: clock]])

      case unquote(entry) do
        :execute ->
          assert {:ok, {[[1]], _, _}} = result

        :execute_with_metadata ->
          assert {:ok, {[[1]], _, _}, %{params: params}} = result
          assert params == [1]

        :execute_count_with_metadata ->
          assert {:ok, 1, %{params: params}} = result
          assert params == [1]
      end

      assert Agent.get(clock_calls, & &1) == 1
      assert query.set.as_of == "yesterday"
    end
  end

  test "trusted clock forms bypass the strict wire grammar and process timezone" do
    for clock <- [
          ~U[1994-12-31 12:00:00Z],
          "1994-12-31T12:00:00Z",
          fn -> ~U[1994-12-31 12:00:00Z] end
        ] do
      assert ReadClock.resolve_token!("yesterday", "Etc/UTC", clock) == "1994-12-30"

      assert ReadClock.resolve_token!("end_of_last_month", "Pacific/Auckland", clock) ==
               "1994-12-31"
    end
  end

  test "the token grammar is closed and exact" do
    for value <- [
          nil,
          false,
          1,
          [],
          %{},
          "today",
          "Yesterday",
          "YESTERDAY",
          " yesterday",
          "yesterday ",
          "yesterday\n",
          "end_of_last_week\t"
        ] do
      assert_raise Selecto.Builder.ScopeRefusal, fn -> ReadClock.validate!(value) end
    end
  end
end
