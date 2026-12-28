defmodule Selecto.DomainCheckTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain
  alias Selecto.Domain.JsonRuntime
  alias Selecto.Domain.V3.Decode

  defp v3_doc do
    %{
      "schema_version" => 3,
      "name" => "items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer", "description" => "Identifier"},
          "name" => %{"type" => "string", "description" => "Display name"}
        }
      }
    }
  end

  defp v1_doc do
    %{
      "schema_version" => 1,
      "name" => "Items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "fields" => ["id", "name"],
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}},
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{}
    }
  end

  defp v2_doc do
    %{
      "schema_version" => 2,
      "name" => "Items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}},
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{}
    }
  end

  describe "Domain.check/2 on Domain v3" do
    test "validates both map and JSON text identically and returns fingerprint" do
      doc = v3_doc()
      json = Jason.encode!(doc)
      result = Domain.check(doc)

      assert result["valid"] == true
      assert result["schema_version"] == 3
      assert result["domain"] == "items"
      assert result["fingerprint"] == Decode.fingerprint(doc)
      assert result["errors"] == []
      assert result == Domain.check(json)
    end

    test "rejects duplicate object keys in raw JSON text" do
      raw =
        ~s({"schema_version":3,"name":"items","name":"items","source":{"source_table":"items","primary_key":"id","rows":"shared","columns":{"id":{"type":"integer"}}}})

      result = Domain.check(raw)

      refute result["valid"]
      refute Map.has_key?(result, "fingerprint")
      assert Enum.any?(result["errors"], &(&1["code"] == "invalid_domain"))
    end

    test "rejects malformed JSON text" do
      result = Domain.check("{not json")
      refute result["valid"]
      assert Enum.any?(result["errors"], &(&1["code"] == "invalid_domain"))
    end

    test "attaches adapter_config errors separately and marks overall valid false" do
      result = Domain.check(v3_doc(), adapter_config: "{bad")
      assert result["errors"] == []
      assert result["valid"] == false
      assert length(result["adapter_errors"]) == 1
      assert hd(result["adapter_errors"])["code"] == "invalid_domain"
    end

    test "check_adapter_config accepts valid config and rejects non-object config" do
      assert Domain.check_adapter_config(%{"adapter" => "sqlite"}) == []
      errors = Domain.check_adapter_config("[]")
      assert length(errors) == 1
      assert hd(errors)["code"] == "invalid_domain"
    end
  end

  describe "v1/v2 cutover refusals across all public entrypoints" do
    for {label, doc} <- [{"v1", %{"schema_version" => 1}}, {"v2", %{"schema_version" => 2}}] do
      @label label
      @version doc["schema_version"]

      test "refuses #{@label} documents across validate, validate_json, load_json, check, compose, JsonRuntime, and configure" do
        legacy = if @version == 1, do: v1_doc(), else: v2_doc()
        json = Jason.encode!(legacy)

        assert {:error, diag} = Domain.validate(legacy)
        assert Enum.any?(diag.errors, &(&1.code == :invalid_schema_version))

        assert {:error, diag} = Domain.validate_json(json)
        assert Enum.any?(diag.errors, &(&1.code == :invalid_schema_version))

        assert {:error, %Selecto.Error{code: :invalid_schema_version}} = Domain.load_json(json)

        check = Domain.check(legacy)
        refute check["valid"]
        assert Enum.any?(check["errors"], &(&1["code"] == "invalid_schema_version"))

        assert {:error, compose_diag} = Domain.compose(legacy, %{})
        assert Enum.any?(compose_diag.errors, &(&1.code == :invalid_schema_version))

        assert_raise Selecto.Error, fn ->
          JsonRuntime.from_document(legacy)
        end

        assert_raise Selecto.Error, ~r/Domain v3/, fn ->
          Selecto.configure!(legacy, :none)
        end
      end
    end
  end
end
