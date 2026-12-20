defmodule Selecto.DatabaseClockTest do
  use ExUnit.Case, async: true
  alias Selecto.ReadClock

  defmodule Adapter do
    def name, do: :postgresql

    def execute(test, "SELECT current_setting('TimeZone'), CURRENT_DATE", [], _opts) do
      send(test, :sampled)
      {:ok, %{rows: [["America/Los_Angeles", ~D[1999-12-31]]]}}
    end
  end

  defp query,
    do: %Selecto{
      set: %{},
      adapter: Adapter,
      connection: self(),
      runtime: Selecto.Runtime.Context.new(Adapter, self())
    }

  test "configure refuses default_timezone, which belongs to execute" do
    assert {:error, %Selecto.Error{message: message, details: %{option: :default_timezone}}} =
             Selecto.configure(%{}, self(), adapter: Adapter, default_timezone: "Asia/Tokyo")

    assert message =~ "Selecto.execute/2"
  end

  test "session zone and date are one immutable sample across branches and nested compiles" do
    assert {:ok, prepared} = query() |> Selecto.as_of("yesterday") |> ReadClock.prepare()
    assert prepared.set.timezone == "America/Los_Angeles"
    assert prepared.set.as_of == "1999-12-30"
    assert_receive :sampled
    assert {:ok, ^prepared} = ReadClock.prepare(prepared)
    refute_receive :sampled

    ReadClock.with_context(prepared, fn ->
      assert ReadClock.date(query()) == ~D[1999-12-30]
      assert ReadClock.current_date() == ~D[1999-12-30]
      {start, _finish} = Selecto.Helpers.Date.val_to_dates(%{"value" => "today", "value2" => ""})
      assert DateTime.to_date(start) == ~D[1999-12-30]
      assert start.time_zone == "America/Los_Angeles"
    end)
  end

  test "host and explicit zones bypass sampling and trusted clocks supply local today once" do
    clock = fn ->
      send(self(), :clock)
      ~U[2026-03-15 03:30:00Z]
    end

    assert {:ok, prepared} =
             ReadClock.prepare(query(), default_timezone: "Asia/Tokyo", clock: clock)

    assert prepared.set.timezone == "Asia/Tokyo"
    assert ReadClock.date(prepared) == ~D[2026-03-15]
    assert_receive :clock
    refute_receive :clock
    refute_receive :sampled

    assert {:ok, prepared} =
             query()
             |> Selecto.timezone("UTC")
             |> ReadClock.prepare(default_timezone: "Asia/Tokyo", clock: clock)

    assert prepared.set.timezone == "UTC"
    assert_receive :clock
    refute_receive :sampled
  end

  test "trusted clock beats the sample and UTC-only hosts do not sample" do
    assert {:ok, prepared} = ReadClock.prepare(query(), clock: ~U[2026-03-15 03:30:00Z])
    assert ReadClock.date(prepared) == ~D[2026-03-14]
    assert_receive :sampled

    assert {:ok, utc} =
             ReadClock.prepare(query(), timezones: "utc", clock: ~U[2026-03-15 03:30:00Z])

    assert utc.set.timezone == "UTC"
    assert ReadClock.date(utc) == ~D[2026-03-15]
    refute_receive :sampled
  end

  defmodule ScopedAdapter do
    def name, do: :postgresql

    def transaction(connection, fun, _opts) do
      send(connection, :checkout)
      {:ok, fun.({:checked_out, connection})}
    end

    def rollback(_, reason), do: throw(reason)

    def execute({:checked_out, test}, _, _, _) do
      send(test, :sample_inside_checkout)
      {:ok, %{rows: [["America/Los_Angeles", ~D[2026-03-14]]]}}
    end

    def execute(test, _, _, _) do
      send(test, :sample_outside_checkout)
      {:ok, %{rows: [["Asia/Tokyo", ~D[2026-03-15]]]}}
    end
  end

  test "a pooled sample and the read share the transaction checkout" do
    query = %{
      query()
      | adapter: ScopedAdapter,
        runtime: Selecto.Runtime.Context.new(ScopedAdapter, self())
    }

    assert {:ok, _} =
             ReadClock.with_read(query, [], fn prepared ->
               assert prepared.connection == {:checked_out, self()}
               assert prepared.runtime.metadata.read_clock_owned
               assert prepared.set.timezone == "America/Los_Angeles"
               {:ok, :read}
             end)

    assert_receive :checkout
    assert_receive :sample_inside_checkout
    refute_receive :sample_outside_checkout
  end

  defmodule HostAdapter do
    defdelegate name(), to: ScopedAdapter
    defdelegate execute(connection, sql, params, opts), to: ScopedAdapter
    defdelegate transaction(connection, fun, opts), to: ScopedAdapter
    defdelegate rollback(connection, reason), to: ScopedAdapter
    def in_transaction?(_connection), do: true
  end

  test "an adapter-reported host transaction samples without opening or ending a scope" do
    query = %{
      query()
      | adapter: HostAdapter,
        runtime: Selecto.Runtime.Context.new(HostAdapter, self())
    }

    refusal = {:error, %{status: 422, code: "invalid_query"}}

    assert ^refusal =
             ReadClock.with_read(query, [], fn prepared ->
               assert prepared.connection == self()
               refute Map.has_key?(prepared.runtime.metadata, :transaction_scope)
               refute Map.has_key?(prepared.runtime.metadata, :read_clock_owned)
               refusal
             end)

    assert_receive :sample_outside_checkout
    refute_receive :checkout
  end

  # DBConnection semantics: rollback/2 aborts the transaction fun, and
  # transaction/3 returns {:error, reason}.
  defmodule RollbackAdapter do
    def name, do: :postgresql
    def supports?(_), do: true

    def transaction(connection, fun, _opts) do
      {:ok, fun.({:checked_out, connection})}
    catch
      :throw, {__MODULE__, :rollback, reason} -> {:error, reason}
    end

    def rollback(_, reason), do: throw({__MODULE__, :rollback, reason})

    def execute({:checked_out, test}, _, _, _) do
      send(test, :sample_inside_checkout)
      {:ok, %{rows: [["America/Los_Angeles", ~D[2026-03-14]]]}}
    end
  end

  test "a scoped read returns the callback's own refusal unchanged after rollback" do
    query = %{
      query()
      | adapter: RollbackAdapter,
        runtime: Selecto.Runtime.Context.new(RollbackAdapter, self())
    }

    refusal = {:error, %{status: 422, code: "invalid_query"}}
    assert ^refusal = ReadClock.with_read(query, [], fn _prepared -> refusal end)
    assert_receive :sample_inside_checkout

    typed =
      {:error,
       Selecto.Error.new(:policy_violation, "refused", details: %{code: :field_not_allowed})}

    assert ^typed = ReadClock.with_read(query, [], fn _prepared -> typed end)

    # A later successful read in the same process is not shadowed by it.
    assert {:ok, :read} = ReadClock.with_read(query, [], fn _prepared -> {:ok, :read} end)
  end

  test "legacy day bounds handle midnight gaps and folds without shifting the next day" do
    for {zone, day, hours} <- [
          {"America/Havana", "2026-03-08", 23},
          {"America/Santiago", "2026-09-06", 23},
          {"America/Havana", "2025-11-02", 25}
        ] do
      query = query() |> Selecto.timezone(zone) |> Selecto.as_of(day)

      ReadClock.with_context(query, fn ->
        {first, last} = Selecto.Helpers.Date.val_to_dates(%{"value" => "today", "value2" => ""})
        assert DateTime.compare(first, ReadClock.instant(day, zone)) == :eq
        tomorrow = day |> Date.from_iso8601!() |> Date.add(1) |> Date.to_iso8601()
        assert DateTime.compare(last, ReadClock.instant(tomorrow, zone)) == :eq
        assert DateTime.diff(last, first, :hour) == hours
      end)
    end
  end

  defmodule TupleDateAdapter do
    def name, do: :duckdb
    def execute(_, _, _, _), do: {:ok, %{rows: [["UTC", {2026, 3, 15}]]}}
  end

  test "DuckDB's native calendar tuple is a sampled local date" do
    query = %{
      query()
      | adapter: TupleDateAdapter,
        runtime: Selecto.Runtime.Context.new(TupleDateAdapter, self())
    }

    assert {:ok, prepared} = ReadClock.prepare(query)
    assert ReadClock.date(prepared) == ~D[2026-03-15]
  end
end
