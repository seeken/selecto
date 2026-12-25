defmodule Selecto.JsonWriteCardinalityTest do
  use ExUnit.Case, async: true

  alias SelectoUpdato.PortableCommand

  test "JSON-loaded bulk policies keep their declared cardinality on update and delete" do
    domain = load_domain("many", true)

    for kind <- [:update, :delete] do
      draft = domain |> SelectoUpdato.new() |> SelectoUpdato.filter({"name", "before"})

      draft =
        if kind == :update,
          do: SelectoUpdato.update(draft, %{"name" => "changed"}),
          else: SelectoUpdato.delete(draft)

      draft = SelectoUpdato.expected_cardinality(draft, {:exactly, 2})

      assert {:ok, command, _} = PortableCommand.compile(draft)
      assert command.operation == kind
      assert command.expected_cardinality == {:exactly, 2}
    end
  end

  test "a JSON policy declares each form of the cardinality as a list" do
    for {json, expected} <- [
          {["exactly", 2], {:exactly, 2}},
          {["at_most", 5], {:at_most, 5}},
          {["at_least", 1], {:at_least, 1}},
          {["between", 1, 5], {:between, 1, 5}}
        ],
        kind <- [:update, :delete] do
      draft =
        json |> load_domain(false) |> SelectoUpdato.new() |> SelectoUpdato.filter({"name", "a"})

      draft =
        if kind == :update,
          do: SelectoUpdato.update(draft, %{"name" => "changed"}),
          else: SelectoUpdato.delete(draft)

      assert {:ok, %{operation: ^kind, expected_cardinality: ^expected}, _} =
               PortableCommand.compile(draft)

      # A caller may ask for less, not for more.
      assert {:error, %{details: %{code: :expected_cardinality_policy_violation}}} =
               draft |> SelectoUpdato.expected_cardinality(:many) |> PortableCommand.compile()
    end
  end

  test "a JSON policy that names no number of rows is refused" do
    for json <- [
          "one",
          2,
          [],
          ["many"],
          ["up_to", 2],
          ["at_most"],
          ["at_most", 1, 2],
          ["at_most", -1],
          ["at_most", 1.5],
          ["at_most", "2"],
          ["exactly", 0],
          ["between", 2, 1]
        ] do
      document = document(json, false)
      assert {:error, error} = Selecto.Domain.load_json(Jason.encode!(document))

      assert Enum.any?(error.details.errors, &(&1.code == :invalid_write_cardinality)),
             inspect(json)

      assert {:error, _} = SelectoUpdato.DirectWrite.import_domain(document)
    end
  end

  test "an omitted JSON policy keeps the one-row default" do
    draft =
      load_domain(nil, false)
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(%{"name" => "changed"})
      |> SelectoUpdato.filter({"name", "before"})
      |> SelectoUpdato.expected_cardinality({:exactly, 2})

    assert {:error, %{details: %{code: :expected_cardinality_policy_violation}}} =
             PortableCommand.compile(draft)
  end

  test "JSON-loaded upserts publish the declared conflict targets to adapters" do
    domain = load_domain("many", true)

    domain =
      put_in(domain, [:writes, "operations", "upsert"], %{
        "enabled" => true,
        "conflict_targets" => [["id"]]
      })

    domain = put_in(domain, [:writes, "fields", "id"], %{"insertable" => true})

    domain =
      put_in(domain, [:writes, "fields", "name"], %{"insertable" => true, "updatable" => true})

    draft =
      domain |> SelectoUpdato.new() |> SelectoUpdato.upsert(%{"id" => 2, "name" => "changed"})

    assert {:ok, command, _} = PortableCommand.compile(draft)
    assert command.metadata.conflict_target == ["id"]
    assert command.metadata.declared_conflict_targets == [["id"]]
  end

  defp load_domain(cardinality, bulk) do
    {:ok, domain} = Selecto.Domain.load_json(Jason.encode!(document(cardinality, bulk)))
    domain
  end

  defp document(cardinality, bulk) do
    operation = %{"enabled" => true, "bulk" => bulk}

    operation =
      if cardinality, do: Map.put(operation, "expected_cardinality", cardinality), else: operation

    %{
      "schema_version" => 1,
      "name" => "Bulk policy",
      "source" => %{
        "source_table" => "bulk_items",
        "primary_key" => "id",
        "fields" => ["id", "name"],
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}},
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{},
      "writes" => %{
        "operations" => %{"update" => operation, "delete" => operation},
        "fields" => %{"name" => %{"updatable" => true}}
      }
    }
  end
end
