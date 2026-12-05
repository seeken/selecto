defmodule Selecto.ReadClockSQLTest do
  use ExUnit.Case, async: true

  alias Selecto.{ReadClock, SQL.Params}

  # Echo the clock operand so these tests isolate the core clock's value and
  # scope from any adapter's type-conversion syntax.
  defmodule Dialect do
    def render_computed_value(%Selecto.Dialect.ComputedValue{expression: expression}, _query),
      do: {:ok, expression}
  end

  defmodule Adapter do
    def name, do: :sqlite
    def dialect, do: Dialect
    def placeholder(_index), do: "?"
  end

  test "host-local now is frozen for one statement, including nested compilation" do
    query = %Selecto{adapter: Adapter, set: %{timezone: "America/Denver"}}
    child = %{query | set: %{timezone: "Pacific/Auckland", as_of: "1999-01-01"}}

    ReadClock.with_context(query, fn ->
      first = ReadClock.now_sql(query)
      Process.sleep(2)

      ReadClock.with_context(child, fn ->
        assert ReadClock.now_sql(child) == first
        assert ReadClock.date(child) == ReadClock.date(query)
      end)

      assert ReadClock.now_sql(query) == first
      assert {_sql, []} = Params.finalize([first, ", ", first], adapter: Adapter)
    end)

    # The outer scope is gone; a later statement can own a different clock.
    assert ReadClock.date(child) == ~D[1999-01-01]
    refute Map.has_key?(ReadClock.context(query), :local_now)
  end

  test "clock context restores on exceptions and stays local to its process" do
    query = %Selecto{adapter: Adapter, set: %{timezone: "UTC", as_of: "2026-03-15"}}
    child = %{query | set: %{timezone: "UTC", as_of: "1999-01-01"}}

    assert_raise RuntimeError, fn ->
      ReadClock.with_context(query, fn ->
        assert Task.await(Task.async(fn -> ReadClock.date(child) end)) == ~D[1999-01-01]

        assert_raise ArgumentError, fn ->
          ReadClock.with_context(child, fn -> raise ArgumentError end)
        end

        assert ReadClock.date(child) == ~D[2026-03-15]
        raise "outer failure"
      end)
    end

    assert ReadClock.date(child) == ~D[1999-01-01]
    refute Map.has_key?(ReadClock.context(query), :local_now)
  end

  test "local dates share the frozen instant even across a midnight boundary" do
    query = %Selecto{adapter: Adapter, set: %{timezone: "America/Denver"}}

    ReadClock.with_context(query, fn ->
      # Exercise the already captured instant at a local midnight, without
      # relying on the actual wall clock or changing the public clock grammar.
      context = Map.put(ReadClock.context(query), :local_now, ~U[1994-01-01 06:59:59Z])
      Process.put({ReadClock, :context}, context)
      assert ReadClock.date(query) == ~D[1993-12-31]
      assert ReadClock.now_sql(query) == ["'", "1993-12-31T23:59:59", "'"]
      assert ReadClock.date_sql(query) == ["'", "1993-12-31", "'"]
    end)
  end

  test "explicit instants retain local-calendar and UTC elapsed-clock semantics" do
    query = %Selecto{
      adapter: Adapter,
      set: %{timezone: "America/Denver", as_of: "2026-03-16T00:30:00Z"}
    }

    ReadClock.with_context(query, fn ->
      assert ReadClock.date_sql(query) == ["'", "2026-03-15", "'"]
      assert ReadClock.now_sql(query) == ["'", "2026-03-15T18:30:00", "'"]
      assert ReadClock.now_sql(query, false) == ["'", "2026-03-16T00:30:00Z", "'"]
    end)
  end

  test "clock strings cannot introduce SQL and ordinary input remains bound" do
    query = %Selecto{adapter: Adapter, set: %{timezone: "UTC"}}
    input = "2026-03-15'); DROP TABLE clock_groups; --"

    assert_raise Selecto.Builder.ScopeRefusal, fn -> Selecto.as_of(query, input) end
    assert_raise Selecto.Builder.ScopeRefusal, fn -> ReadClock.timezone(query, "UTC' --") end

    query = Selecto.as_of(query, "2026-03-15")

    assert {sql, [^input]} =
             Params.finalize([ReadClock.date_sql(query), ", ", {:param, input}], adapter: Adapter)

    refute sql =~ "DROP TABLE"
  end
end
