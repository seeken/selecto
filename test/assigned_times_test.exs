defmodule Selecto.AssignedTimesTest do
  # The adapters test what their databases store. This is what each is given.
  use ExUnit.Case, async: true

  alias Selecto.SQL.TypedParam
  alias SelectoUpdato.FilterTimes

  @columns %{
    "paid_at" => %{type: :utc_datetime},
    "created_at" => %{type: :utc_datetime, storage: :naive_utc},
    "seconds" => %{type: :integer, presentation_type: :utc_datetime, epoch_storage: :unix_seconds},
    "local_at" => %{type: :naive_datetime},
    "day" => %{type: :date},
    "name" => %{type: :string}
  }
  @instant ~U[2026-01-12 03:00:00Z]
  @naive ~N[2026-01-12 03:00:00]

  test "an instant, with or without a zone in the column" do
    for value <- [@instant, "2026-01-12T03:00:00Z", "2026-01-12T12:00:00+09:00"] do
      assert bind(:postgresql, "paid_at", value) == @instant
      assert bind(:duckdb, "created_at", value) == @naive
      assert bind(:mysql, "created_at", value) == @instant
      assert bind(:sqlite, "seconds", value) == DateTime.to_unix(@instant)
      assert bind(:postgresql, "local_at", value) == @naive
    end
  end

  test "a reading without a zone" do
    for value <- [@naive, "2026-01-12 03:00:00", "2026-01-12T03:00:00"] do
      assert bind(:duckdb, "created_at", value) == @naive
      assert bind(:duckdb, "paid_at", value) == %TypedParam{value: @naive, cast: :session_instant}
      assert bind(:sqlite, "paid_at", value) == @instant

      assert bind(:duckdb, "paid_at", value, default_timezone: "America/Denver") ==
               ~U[2026-01-12 10:00:00Z]
    end
  end

  test "other values stay as they are" do
    for {field, value} <- [
          {"day", "2026-01-12"},
          {"name", "2026-01-12T03:00:00Z"},
          {"unknown", "2026-01-12T03:00:00Z"},
          {"seconds", 1_768_186_800},
          {"paid_at", nil}
        ],
        do: assert({field, bind(:duckdb, field, value)} == {field, value})

    clock = %{field: "created_at", value: {:literal, {:system, :utc_now}}}

    assert {:ok, [^clock]} =
             FilterTimes.bind_assignments([clock], @columns, storage_backend: :duckdb)
  end

  test "text that is no date or time is refused" do
    for field <- ~w(paid_at created_at seconds local_at), value <- ["soon", ""] do
      assert {:error, %{type: :invalid_value, details: %{field: ^field}}} =
               FilterTimes.bind_assignments(
                 [%{field: field, value: {:literal, value}}],
                 @columns,
                 storage_backend: :sqlite
               )
    end
  end

  defp bind(backend, field, value, opts \\ []) do
    assert {:ok, [%{field: ^field, value: {:literal, bound}}]} =
             FilterTimes.bind_assignments(
               [%{field: field, value: {:literal, value}}],
               @columns,
               [storage_backend: backend] ++ opts
             )

    bound
  end
end
