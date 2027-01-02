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
      assert error.details.errors != [], inspect(json)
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
    doc =
      document("many", true)
      |> put_in(["source", "columns", "id", "write"], ["insert"])
      |> put_in(["source", "columns", "name", "write"], ["insert", "update"])
      |> put_in(["writes", "upsert"], %{"conflict_targets" => [["id"]]})

    {:ok, domain} = Selecto.Domain.load_json(Jason.encode!(doc))

    draft =
      domain |> SelectoUpdato.new() |> SelectoUpdato.upsert(%{"id" => 2, "name" => "changed"})

    assert {:ok, command, _} = PortableCommand.compile(draft)
    assert command.metadata.conflict_target == ["id"]
    assert command.metadata.declared_conflict_targets == [["id"]]
  end

  test "direct write import preserves a loaded v3 document and still validates it" do
    domain = load_domain("many", true)
    assert {:ok, imported} = SelectoUpdato.DirectWrite.import_domain(domain)
    assert imported.v3_document === domain.v3_document
    assert {:ok, again} = SelectoUpdato.DirectWrite.import_domain(imported)
    assert again.v3_document === domain.v3_document

    for version <- [1, 2, "3", nil] do
      invalid = put_in(domain, [:v3_document, "schema_version"], version)
      assert {:error, %{type: :invalid_domain}} = SelectoUpdato.DirectWrite.import_domain(invalid)
    end

    duplicate = put_in(domain, [:v3_document, :schema_version], 3)
    assert {:error, %{type: :invalid_write}} = SelectoUpdato.DirectWrite.import_domain(duplicate)
  end

  defp load_domain(cardinality, bulk) do
    {:ok, domain} = Selecto.Domain.load_json(Jason.encode!(document(cardinality, bulk)))
    domain
  end

  defp document(cardinality, bulk) do
    operation = %{"bulk" => bulk}

    operation =
      if cardinality, do: Map.put(operation, "expected_cardinality", cardinality), else: operation

    %{
      "schema_version" => 3,
      "name" => "bulk_policy",
      "source" => %{
        "source_table" => "bulk_items",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "name" => %{"type" => "string", "write" => ["update"]}
        }
      },
      "writes" => %{
        "update" => operation,
        "delete" => operation
      }
    }
  end
end
