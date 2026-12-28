defmodule Selecto.DomainTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain
  alias Selecto.Domain.V3.Decode

  defp v3_orders do
    %{
      "schema_version" => 3,
      "domain_version" => "0.5.0",
      "name" => "orders",
      "label" => "Orders",
      "description" => "Customer orders",
      "path_aliases" => %{"buyer_region" => "customer.region"},
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer", "description" => "Order identifier"},
          "customer_id" => %{"type" => "integer"},
          "code" => %{"type" => "string", "text_case" => "uppercase"},
          "email" => %{"type" => "string", "text_case" => "lowercase"},
          "status" => %{"type" => "string"}
        },
        "associations" => %{
          "customer" => %{
            "to" => "customers",
            "on" => %{"customer_id" => "id"},
            "join" => "left",
            "cardinality" => "one"
          }
        }
      },
      "schemas" => %{
        "customers" => %{
          "source_table" => "customers",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "region_id" => %{"type" => "integer"},
            "name" => %{"type" => "string", "description" => "Customer legal name"}
          },
          "associations" => %{
            "region" => %{
              "to" => "regions",
              "on" => %{"region_id" => "id"},
              "join" => "left",
              "cardinality" => "one"
            }
          }
        },
        "regions" => %{
          "source_table" => "regions",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "label" => %{"type" => "string"}
          }
        }
      },
      "default_selected" => ["id", "status", "customer.name"]
    }
  end

  describe "validate/1, validate_json/1, and load_json/1" do
    test "validates a Domain v3 document and computes its canonical fingerprint" do
      doc = v3_orders()
      assert {:ok, normalized, diagnostics} = Domain.validate(doc)

      assert normalized.schema_version == 3
      assert normalized.domain_version == "0.5.0"
      assert normalized.domain_fingerprint == Decode.fingerprint(doc)
      assert normalized.source["source_table"] == "orders"
      assert diagnostics.errors == []
      assert diagnostics.schema_version == 3
      refute diagnostics.schema_version_inferred
    end

    test "validate_json/1 accepts both binary JSON and decoded maps" do
      doc = v3_orders()
      json = Jason.encode!(doc)

      assert {:ok, from_json, _} = Domain.validate_json(json)
      assert {:ok, from_map, _} = Domain.validate_json(doc)
      assert from_json.domain_fingerprint == from_map.domain_fingerprint
    end

    test "load_json/1 compiles a Domain v3 document into a runtime map accepted by Selecto.configure!/3" do
      json = Jason.encode!(v3_orders())
      assert {:ok, compiled} = Domain.load_json(json)
      assert compiled.schema_version == 3
      assert compiled.name == "orders"
      assert compiled.domain_fingerprint == Decode.fingerprint(v3_orders())

      selecto = Selecto.configure!(compiled, :none, validate: false)
      assert Selecto.domain(selecto).name == "orders"
    end

    test "refuses non-map inputs and non-v3 schema versions" do
      assert {:error, %{errors: [%{code: :invalid_domain}]}} = Domain.validate(:not_a_map)

      for version <- [1, 2, 4] do
        assert {:error, %{errors: [%{code: :invalid_schema_version}]}} =
                 Domain.validate(Map.put(v3_orders(), "schema_version", version))
      end
    end
  end

  describe "compose/2" do
    test "applies RFC 7386 overlay patches onto a Domain v3 base and re-validates" do
      base = v3_orders()

      overlay = %{
        "label" => "Enterprise Orders",
        "source" => %{
          "columns" => %{
            "status" => %{"description" => "Fulfillment status"}
          }
        }
      }

      assert {:ok, composed, diagnostics} = Domain.compose(base, overlay)
      assert diagnostics.errors == []
      assert composed.domain["label"] == "Enterprise Orders"
      assert composed.domain["source"]["columns"]["status"]["description"] == "Fulfillment status"
      refute composed.domain_fingerprint == Decode.fingerprint(base)
    end

    test "rejects invalid overlays that violate Domain v3 guardrails" do
      base = v3_orders()
      overlay = %{"source" => %{"source_table" => "other_table"}}
      assert {:error, diagnostics} = Domain.compose(base, overlay)
      assert diagnostics.errors != []
    end
  end

  describe "field metadata helpers" do
    test "field_description/2 reads root and associated Domain v3 column descriptions" do
      doc = v3_orders()
      assert Domain.field_description(doc, "id") == "Order identifier"
      assert Domain.field_description(doc, "customer.name") == "Customer legal name"
      assert Domain.field_description(doc, "status") == nil
      assert Domain.field_description(doc, "missing") == nil
    end

    test "normalize_field_value/3 applies declared text_case" do
      doc = v3_orders()
      assert Domain.normalize_field_value(doc, "code", "ab-12") == "AB-12"
      assert Domain.normalize_field_value(doc, "email", "Ada@Example.COM") == "ada@example.com"
      assert Domain.normalize_field_value(doc, "status", "Open") == "Open"
    end

    test "path_aliases/1 and full_path/2 resolve Domain v3 path aliases" do
      doc = v3_orders()
      assert Domain.path_aliases(doc) == %{"buyer_region" => "customer.region"}
      assert Domain.full_path(doc, "buyer_region.label") == "customer.region.label"
      assert Domain.full_path(doc, "status") == "status"
    end

    test "flag?/1 implements portable boolean flag semantics" do
      refute Domain.flag?(false)
      refute Domain.flag?(nil)
      refute Domain.flag?(0)
      refute Domain.flag?("0")
      refute Domain.flag?("")
      assert Domain.flag?(true)
      assert Domain.flag?(1)
      assert Domain.flag?("1")
    end
  end

  describe "describe/1, project/2, and query_contract/1" do
    test "projects and describes a validated Domain v3 document" do
      {:ok, normalized, _} = Domain.validate(v3_orders())
      assert {:ok, query_contract, _} = Domain.query_contract(normalized)
      assert query_contract.domain_version == "0.5.0"
      assert query_contract.domain_fingerprint == Decode.fingerprint(v3_orders())

      query_proj = Domain.project(normalized, :query)
      assert query_proj.domain_version == "0.5.0"
      assert query_proj.domain_fingerprint == Decode.fingerprint(v3_orders())
    end
  end
end
