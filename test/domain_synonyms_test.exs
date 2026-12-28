defmodule Selecto.DomainSynonymsTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain
  alias Selecto.Domain.V3.Decode

  defp v3_domain do
    %{
      "schema_version" => 3,
      "name" => "orders",
      "synonyms" => ["Sales Orders", "Purchase Receipts"],
      "hidden_paths" => ["customer.internal_code"],
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "customer_id" => %{"type" => "integer"},
          "total" => %{"type" => "decimal", "synonyms" => ["Order Total", "Amount"]},
          "secret" => %{"type" => "string", "hidden" => true, "synonyms" => ["Hidden code"]},
          "api_key" => %{
            "type" => "string",
            "write_only" => true,
            "write" => ["insert"],
            "synonyms" => ["API Secret"]
          }
        },
        "associations" => %{
          "customer" => %{
            "to" => "customers",
            "on" => %{"customer_id" => "id"},
            "join" => "left",
            "cardinality" => "one",
            "synonyms" => ["Buyer", "Account"]
          }
        }
      },
      "writes" => %{"insert" => %{}},
      "schemas" => %{
        "customers" => %{
          "source_table" => "customers",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "name" => %{"type" => "string", "synonyms" => ["Customer Name"]},
            "internal_code" => %{"type" => "string", "synonyms" => ["Internal Ref"]}
          }
        }
      }
    }
  end

  test "reads domain, field, and association synonyms on raw, validated, and compiled Domain v3" do
    doc = v3_domain()
    assert {:ok, normalized, _} = Domain.validate(doc)
    assert {:ok, compiled} = Domain.load_json(Jason.encode!(doc))

    for input <- [doc, normalized, compiled] do
      assert Domain.synonyms(input) == ["Sales Orders", "Purchase Receipts"]
      assert Domain.field_synonyms(input, "total") == ["Order Total", "Amount"]
      assert Domain.field_synonyms(input, "customer.name") == ["Customer Name"]
      assert Domain.field_synonyms(input, "secret") == ["Hidden code"]
      assert Domain.association_synonyms(input, "customer") == ["Buyer", "Account"]
      assert Domain.field_synonyms(input, "missing") == []
      assert Domain.field_synonyms(input, "customer.missing") == []
      assert Domain.association_synonyms(input, "missing") == []
    end
  end

  test "resolve_term resolves public names and synonyms with ASCII case-folding and withholds hidden, write_only, and hidden_paths fields" do
    doc = v3_domain()

    assert Domain.resolve_term(doc, "order total") == [%{kind: "field", path: "total"}]
    assert Domain.resolve_term(doc, "TOTAL") == [%{kind: "field", path: "total"}]
    assert Domain.resolve_term(doc, "buyer") == [%{kind: "association", name: "customer"}]
    assert Domain.resolve_term(doc, "CUSTOMER NAME") == [%{kind: "field", path: "customer.name"}]

    # Withheld columns and hidden_paths are never returned by resolve_term
    assert Domain.resolve_term(doc, "secret") == []
    assert Domain.resolve_term(doc, "Hidden code") == []
    assert Domain.resolve_term(doc, "api_key") == []
    assert Domain.resolve_term(doc, "API Secret") == []
    assert Domain.resolve_term(doc, "customer.internal_code") == []
    assert Domain.resolve_term(doc, "Internal Ref") == []
  end

  test "changing synonyms changes the Domain v3 fingerprint and export retains them" do
    doc = v3_domain()
    changed = put_in(doc, ["source", "columns", "total", "synonyms"], ["Grand Total"])

    assert {:ok, exported} = Domain.contract_json(doc)
    assert exported["synonyms"] == ["Sales Orders", "Purchase Receipts"]
    refute Decode.fingerprint(changed) == Decode.fingerprint(doc)
  end

  test "invalid synonyms fail Domain v3 validation" do
    dup = put_in(v3_domain(), ["source", "columns", "total", "synonyms"], ["Amount", "Amount"])
    assert {:error, _} = Domain.validate(dup)

    empty_list = put_in(v3_domain(), ["synonyms"], [])
    assert {:error, _} = Domain.validate(empty_list)

    refute Selecto.Domain.Synonyms.valid?([" leading"])
  end
end
