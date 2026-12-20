defmodule Selecto.InstantTest do
  @moduledoc """
  Which instant a value names. The adapters' repositories compare the rows, in
  sessions and queries of several zones.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias Selecto.SQL.TypedParam
  alias Selecto.Temporal

  @reading "2026-03-08 06:30:00"

  defp params(filter, zone), do: filter |> statement(zone) |> elem(1)

  defp statement(filter, zone) do
    columns = %{
      id: %{type: :integer},
      paid_at: %{type: :utc_datetime},
      created_at: %{type: :utc_datetime, storage: :naive_utc}
    }

    source = %{
      source_table: "sales",
      primary_key: :id,
      fields: Map.keys(columns),
      redact_fields: [],
      columns: columns,
      associations: %{}
    }

    %{name: "Sales", source: source, schemas: %{}, joins: %{}}
    |> Selecto.configure!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
    |> Selecto.timezone(zone)
    |> Selecto.select(["id"])
    |> Selecto.filter(filter)
    |> Selecto.to_sql()
  end

  test "a local time that occurs twice is the later one, and a skipped one keeps the offset before" do
    for {local, instant} <- [
          {~N[2026-07-01 12:00:00], ~U[2026-07-01 18:00:00Z]},
          {~N[2026-11-01 01:30:00], ~U[2026-11-01 08:30:00Z]},
          {~N[2026-03-08 02:30:00], ~U[2026-03-08 09:30:00Z]}
        ],
        do: assert(Temporal.from_local(local, "America/Denver") == instant)
  end

  test "a filter binds a value without a zone as a reading in the query's zone" do
    midnight = ~U[2026-03-07 15:00:00Z]
    instant = ~U[2026-03-07 21:30:00Z]

    for {value, bound} <- [
          {@reading, [instant]},
          {~N[2026-03-08 06:30:00], [instant]},
          {{:>=, "2026-03-08"}, [midnight]},
          {{:>=, ~D[2026-03-08]}, [midnight]},
          {{:between, "2026-03-08", @reading}, [midnight, instant]}
        ],
        do: assert({value, params({"paid_at", value}, "Asia/Tokyo")} == {value, bound})
  end

  # Bound twice, it would be two values, and no group key.
  test "a literal beside an instant is the same text wherever it is written" do
    {sql, params} =
      statement({Expr.coalesce(["paid_at", Expr.lit(@reading)]), @reading}, "Asia/Tokyo")

    assert sql =~ "'2026-03-07T21:30:00Z'"
    assert params == [~U[2026-03-07 21:30:00Z]]
  end

  # Typed, it would turn a timestamp without a zone into the session's time.
  test "a literal takes the type of the column beside it" do
    literal = ["literal", @reading, "utc_datetime"]

    for nullif <- [
          Expr.nullif("paid_at", Expr.lit(@reading)),
          {:nullif, ["paid_at", {:computed_value, literal}]},
          {:computed_value, ["nullif", ["field", "paid_at"], literal]},
          {:computed_value, ["nullif", ["field", "paid_at"], ["cast", literal, "utc_datetime"]]}
        ] do
      {sql, _params} = statement({nullif, nil}, "Asia/Tokyo")
      assert sql =~ ~r/nullif\(.*paid_at"?, '2026-03-07T21:30:00Z'\s*\)/i
    end
  end

  test "a reading in a session's zone is the instant that a read binds" do
    reading = %TypedParam{value: ~N[2026-03-08 02:30:00], cast: :session_instant}

    assert TypedParam.instant(reading, "America/Denver") == ~U[2026-03-08 09:30:00Z]
    # A read takes a session whose zone has no IANA name to be in UTC.
    assert TypedParam.instant(reading, "<+03>-03") == ~U[2026-03-08 02:30:00Z]
  end

  test "a value with an offset is bound in UTC" do
    tokyo = DateTime.shift_zone!(~U[2026-03-08 06:30:00Z], "Asia/Tokyo", Tzdata.TimeZoneDatabase)

    for field <- ["paid_at", "created_at"], value <- [tokyo, "2026-03-08T15:30:00+09:00"] do
      assert [bound] = params({field, value}, "America/Denver")
      assert to_string(bound) =~ @reading
    end
  end

  test "a column that holds UTC without a zone is compared with a reading as it is stored" do
    assert [bound] = params({"created_at", @reading}, "Asia/Tokyo")
    assert to_string(bound) =~ @reading
  end
end
