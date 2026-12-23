defmodule SelectoUpdato.AssignmentShapeTest do
  use ExUnit.Case, async: true

  alias Selecto.Write.Command
  alias SelectoUpdato.{Mutation, PortableCommand}

  @scalars [
    :string,
    "text",
    "varchar(20)",
    :integer,
    :id,
    :decimal,
    "decimal(12,2)",
    :float,
    :boolean,
    :date,
    :time,
    :time_usec,
    :naive_datetime,
    :utc_datetime,
    :utc_datetime_usec,
    "timestamptz",
    :uuid,
    :binary
  ]
  @structures [
    %{"sql" => "evil"},
    %{sql: "evil"},
    %{},
    ["evil"],
    [],
    [%{"sql" => "evil"}],
    {:a, 1}
  ]

  defp domain(type) do
    writable = %{insertable: true, updatable: true}

    %{
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id, :value],
        redact_fields: [],
        columns: %{id: %{type: :integer}, value: %{type: type}},
        associations: %{}
      },
      schemas: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[:id]]}
        },
        fields: %{id: %{insertable: true}, value: writable}
      }
    }
  end

  defp compile(type, value, operation \\ :update) do
    new = type |> domain() |> SelectoUpdato.new()

    case operation do
      :insert ->
        SelectoUpdato.insert(new, %{value: value})

      :update ->
        new |> SelectoUpdato.filter({:id, 1}) |> SelectoUpdato.update(%{value: value})

      :upsert ->
        new
        |> SelectoUpdato.upsert(%{id: 1, value: value})
        |> SelectoUpdato.conflict_target([:id])
    end
    |> PortableCommand.compile()
  end

  defp stored(type, value) do
    assert {:ok, %Command{assignments: [%{field: "value", value: stored}]}, _context} =
             compile(type, value)

    stored
  end

  test "a scalar column takes no map, list or tuple" do
    for type <- @scalars, value <- @structures, operation <- [:insert, :update, :upsert] do
      assert {:error, error} = compile(type, value, operation)
      assert error.type == :invalid_value, "#{inspect(type)} #{operation}: #{inspect(error)}"
      assert error.details == %{field: "value", type: type}
    end
  end

  test "an array column takes a list of its elements" do
    for {type, valid} <- [
          {{:array, :string}, ["a", nil]},
          {{:array, :string}, [["a"], ["b"]]},
          {{:list, :integer}, [1]},
          {{:array, :map}, [%{"a" => 1}]},
          {"integer[]", [1, 2]},
          {:array, [%{"a" => 1}]}
        ],
        do: assert(stored(type, valid) == {:literal, valid})

    for type <- [{:array, :string}, {:list, :integer}, "integer[]", :array],
        do: assert({:error, %{type: :invalid_value}} = compile(type, %{"sql" => "evil"}))

    for type <- [{:array, :string}, {:list, :integer}, "integer[]"],
        value <- [[%{"sql" => "evil"}], [["a", %{}]]],
        do: assert({:error, %{type: :invalid_value}} = compile(type, value))
  end

  test "what a scalar column takes is for the adapter" do
    for {type, value} <- [{:integer, "x"}, {:decimal, "abc"}, {:boolean, "maybe"}, {:text, 1}],
        do: assert(stored(type, value) == {:literal, value})
  end

  test "an array column takes no scalar, and checks its elements" do
    for {type, value} <- [
          {{:array, :integer}, ["x"]},
          {{:array, :integer}, [[1], ["x"]]},
          {{:array, :boolean}, ["x"]},
          {{:array, :string}, "x"},
          {{:array, :string}, 1},
          {:array, true}
        ],
        do: assert({:error, %{type: :invalid_value}} = compile(type, value))

    for {type, value} <- [
          {{:array, :integer}, ["1", 2, nil]},
          {{:array, :float}, ["1e3", "-1.5", "NaN", "-Infinity"]},
          {{:array, :boolean}, ["true", "F", "0", true, nil]},
          {{:array, :string}, ~s(["a"])},
          {{:array, :string}, "{a,b}"},
          {{:array, :string}, nil}
        ],
        do: assert(stored(type, value) == {:literal, value})
  end

  test "a JSON column, and one of a type not known here, takes any data" do
    for type <- [:json, :jsonb, "jsonb", :map, :geometry, {:parameterized, :custom}],
        value <- [%{"sql" => "kept"}, [%{"sql" => "kept"}], "text"],
        do: assert(stored(type, value) == {:literal, value})
  end

  test "expressions, the database's clock and typed structs are values" do
    assert {:mutation, {:add, _, :integer}} = stored(:integer, Mutation.increment(:value))
    assert {:literal, {:system, :now}} = stored(:utc_datetime, {:system, :now})
    assert {:literal, ~D[2026-01-12]} = stored(:date, ~D[2026-01-12])
    assert {:literal, %Decimal{}} = stored(:decimal, Decimal.new("1.5"))
  end
end
