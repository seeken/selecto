defmodule Selecto.DomainContractExportTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain
  alias Selecto.Domain.ContractExport
  alias Selecto.Domain.V3.Decode

  defp base do
    %{
      "schema_version" => 3,
      "name" => "synthetic_items",
      "source" => %{
        "source_table" => "contract_items",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "label" => %{"type" => "string", "hidden" => true},
          "site_id" => %{"type" => "integer"}
        }
      }
    }
  end

  describe "contract_json/1 on Domain v3" do
    test "exports a validated Domain v3 document with deterministic JCS and fingerprint" do
      doc = base()
      assert {:ok, export} = Domain.contract_json(doc)
      assert export == doc
      assert Decode.jcs(export) == Decode.jcs(doc)
      assert Decode.fingerprint(export) == Decode.fingerprint(doc)
    end

    test "exports the underlying Domain v3 document from a compiled domain or %Selecto{}" do
      {:ok, compiled} = Domain.load_json(Jason.encode!(base()))
      selecto = Selecto.configure!(compiled, :none, validate: false)

      assert {:ok, export_from_compiled} = Domain.contract_json(compiled)
      assert {:ok, export_from_selecto} = Domain.contract_json(selecto)
      assert export_from_compiled == base()
      assert export_from_selecto == base()
    end

    test "refuses non-v3 documents, ambiguous keys, non-JSON values, and non-maps" do
      assert {:error, %{errors: [%{code: :invalid_schema_version}]}} =
               Domain.contract_json(Map.put(base(), "schema_version", 1))

      assert {:error, %{errors: [%{code: :invalid_schema_version}]}} =
               Domain.contract_json(Map.put(base(), "schema_version", 2))

      assert {:error, %{errors: [%{code: :ambiguous_domain_keys}]}} =
               Domain.contract_json(Map.put(base(), :name, "twice"))

      assert {:error, %{errors: [%{code: :invalid_contract_value}]}} =
               Domain.contract_json(put_in(base(), ["source", "hook"], fn -> :ok end))

      assert {:error, %{errors: [_ | _]}} = Domain.contract_json(Map.delete(base(), "source"))
      assert {:error, _diagnostics} = Domain.contract_json(:not_a_domain)
    end
  end

  describe "contract_keys/0" do
    test "returns the Domain v3 schema key tables" do
      keys = Domain.contract_keys()

      assert Map.keys(keys) |> Enum.sort() ==
               [:association, :join, :join_types, :relation, :source, :through, :top_level]

      assert "schema_version" in keys.top_level
      assert "source" in keys.top_level
      assert "hidden_paths" in keys.top_level
      assert "synonyms" in keys.top_level
      assert "rows" in keys.source
      assert "to" in keys.association
      assert "on" in keys.association
      assert "join" in keys.association
      assert keys.join_types == ~w(left inner right full)
    end
  end

  describe "ContractExport.truthy?/1" do
    test "implements portable flag truth semantics" do
      for falsy <- [false, nil, 0, 0.0, "", "0"] do
        refute ContractExport.truthy?(falsy)
      end

      for truthy <- [true, 1, -1, 1.5, "1", "true", "false", [], %{}] do
        assert ContractExport.truthy?(truthy)
      end
    end
  end

  describe "V3.Decode.jcs/1 and fingerprint/1" do
    test "serializes the RFC 8785 example" do
      input =
        ~S({"numbers":[333333333.33333329,1E30,4.50,2e-3,0.000000000000000000000000001],) <>
          ~S("string":"€$\u000F\u000aA'B\"\\\\\"\/","literals":[null,true,false]})

      expected =
        ~S({"literals":[null,true,false],"numbers":[333333333.3333333,1e+30,4.5,0.002,1e-27],) <>
          ~s("string":"€$\\u000f\\nA'B\\"\\\\\\\\\\"/"})

      assert input |> Jason.decode!() |> Decode.jcs() == expected
    end

    test "orders keys by UTF-16 code units" do
      assert Decode.jcs(%{"\u{FB33}" => 1, "\u{1F600}" => 2, "a" => 3}) ==
               ~s({"a":3,"\u{1F600}":2,"\u{FB33}":1})
    end

    test "computes deterministic sha256 fingerprint over JCS canonical JSON" do
      doc = %{"schema_version" => 3, "name" => "orders"}
      expected = :crypto.hash(:sha256, ~S({"name":"orders","schema_version":3}))
      assert Decode.fingerprint(doc) == Base.encode16(expected, case: :lower)
    end
  end
end
