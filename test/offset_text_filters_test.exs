defmodule Selecto.OffsetTextFiltersTest do
  # Text with an offset names an instant. A date, or a time without a time zone, holds
  # none to compare it with, so a filter refuses it.
  use ExUnit.Case, async: true

  alias Selecto.Builder.Sql.Where
  alias SelectoUpdato.FilterTimes

  @columns %{
    id: %{type: :integer},
    day: %{type: :date},
    wall: %{type: :naive_datetime},
    exact: %{type: :naive_datetime_usec},
    seen: %{type: :utc_datetime},
    note: %{type: :string}
  }
  @offsets [
    "2026-03-01T09:00:00Z",
    "2026-03-01 09:00:00+09:00",
    "2026-03-01T09:00:00.5-0500",
    "2026-03-01 09:00:00 UTC",
    "2026-03-01Z"
  ]

  defmodule Adapter do
    def connect(connection), do: {:ok, connection}
    def placeholder(index), do: "$#{index}"
    def quote_identifier(name), do: ["\"", to_string(name), "\""]
    def supports?(_), do: false
  end

  defp query do
    Selecto.configure!(
      %{
        name: "Visits",
        source: %{
          source_table: "visits",
          primary_key: :id,
          fields: Map.keys(@columns),
          associations: %{},
          columns: @columns
        },
        schemas: %{},
        joins: %{}
      },
      :unused,
      adapter: Adapter,
      validate: false
    )
  end

  test "a read refuses it" do
    for text <- @offsets, field <- ~w(day wall exact) do
      for filter <- [
            {field, text},
            {field, {:gte, text}},
            {field, {:lt, text}},
            {field, {:in, ["2026-03-01", text]}},
            {field, {:between, "2026-01-01", text}},
            {:not, {field, text}},
            {:or, [{"id", 1}, {field, text}]}
          ] do
        assert_raise Selecto.Builder.ScopeRefusal, ~r/offset/, fn ->
          Where.build(query(), filter)
        end
      end

      assert_raise Selecto.Builder.ScopeRefusal, ~r/offset/, fn ->
        query()
        |> Selecto.select([{:case, [{{field, text}, {:literal, 1}}], {:literal, 0}}])
        |> Selecto.to_sql()
      end
    end
  end

  test "a write refuses it" do
    columns = Map.new(@columns, fn {field, conf} -> {to_string(field), conf} end)

    bind = fn field, text ->
      FilterTimes.bind(
        {:and, [{:eq, {:field, "id"}, {:literal, 1}}, {:eq, {:field, field}, {:literal, text}}]},
        columns,
        storage_backend: :postgresql
      )
    end

    for text <- @offsets, field <- ~w(day wall exact) do
      assert {:error, %{type: :invalid_value}} = bind.(field, text)

      assert {:error, %{type: :invalid_value}} =
               FilterTimes.bind(
                 {:in, {:field, field}, [{:literal, "2026-03-01"}, {:literal, text}]},
                 columns,
                 storage_backend: :postgresql
               )
    end

    assert {:ok, _} = bind.("day", "2026-03-01")
    assert {:ok, _} = bind.("wall", "2026-03-01 09:00:00")
    assert {:ok, _} = bind.("seen", "2026-03-01T18:00:00+09:00")
    assert {:ok, _} = bind.("note", "2026-03-01T09:00:00Z")
  end

  test "an instant takes an offset, and the others a text without one" do
    for filter <- [
          {"seen", "2026-03-01T18:00:00+09:00"},
          {"seen", "2026-03-01T09:00:00Z"},
          {"day", "2026-03-01"},
          {"wall", "2026-03-01 09:00:00"},
          {"note", "2026-03-01T09:00:00Z"}
        ],
        do: Where.build(query(), filter)
  end
end
