defmodule Selecto.DomainImportsTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  defp import_domain do
    %{
      "schema_version" => 3,
      "name" => "equipment",
      "source" => %{
        "source_table" => "equipment",
        "primary_key" => "id",
        "rows" => %{"tenant" => "client_id"},
        "columns" => %{
          "id" => %{"type" => "integer"},
          "client_id" => %{"type" => "integer"},
          "vin" => %{"type" => "string", "write" => ["insert", "update"]},
          "description" => %{"type" => "string"}
        }
      },
      "writes" => %{
        "insert" => %{},
        "update" => %{}
      },
      "actions" => %{
        "record_odometer" => %{
          "label" => "Record odometer",
          "host" => %{"command" => "record_odometer"},
          "inputs" => %{
            "miles" => %{"label" => "Miles", "type" => "integer", "required" => true},
            "read_date" => %{"type" => "date", "required" => false}
          }
        }
      },
      "imports" => %{
        "contract_version" => 1,
        "enabled" => true,
        "field_policy" => "declared_only",
        "fields" => %{
          "vin" => %{
            "sources" => ["column"],
            "header_aliases" => ["VIN"],
            "transforms" => ["trim", "uppercase"]
          }
        },
        "actions" => %{
          "record_odometer" => %{
            "inputs" => %{
              "miles" => %{"sources" => ["column"], "header_aliases" => ["Odometer"]},
              "read_date" => %{"sources" => ["static"]}
            }
          }
        },
        "key_sets" => [
          %{
            "id" => "vin",
            "fields" => ["vin"],
            "cardinality" => "zero_or_one",
            "allowed_on_match" => ["update", "skip", "error"],
            "allowed_on_missing" => ["insert", "skip", "error"],
            "default_on_match" => "update",
            "default_on_missing" => "insert"
          }
        ],
        "idempotency" => %{"supported" => true}
      }
    }
  end

  test "validates a Domain v3 governed import contract and preserves it through compilation" do
    assert {:ok, normalized, diagnostics} = Domain.validate(import_domain())
    assert diagnostics.errors == []
    assert normalized.imports["contract_version"] == 1
    assert normalized.imports["enabled"] == true
    assert normalized.imports["fields"]["vin"]["header_aliases"] == ["VIN"]

    assert {:ok, compiled} = Domain.load_json(Jason.encode!(import_domain()))
    assert compiled.imports == import_domain()["imports"]
  end

  test "rejects invalid import key_sets, unknown fields, and non-writable fields" do
    bad_field =
      put_in(import_domain(), ["imports", "fields", "missing"], %{"sources" => ["column"]})

    assert {:error, _} = Domain.validate(bad_field)

    bad_unwritable =
      put_in(import_domain(), ["imports", "fields", "description"], %{"sources" => ["column"]})

    assert {:error, diag} = Domain.validate(bad_unwritable)
    assert Enum.any?(diag.errors, &(&1.code == "import_not_writable"))

    bad_key_set =
      put_in(import_domain(), ["imports", "key_sets", Access.at(0), "fields"], [])

    assert {:error, _} = Domain.validate(bad_key_set)

    no_writes = Map.delete(import_domain(), "writes")
    assert {:error, diag} = Domain.validate(no_writes)
    assert Enum.any?(diag.errors, &(&1.code == "import_not_writable"))
  end

  test "rejects unsafe matching decisions and non-map action inputs" do
    bad_match =
      put_in(
        import_domain(),
        ["imports", "key_sets", Access.at(0), "allowed_on_match"],
        ["insert"]
      )

    assert {:error, _} = Domain.validate(bad_match)

    bad_inputs =
      put_in(import_domain(), ["actions", "record_odometer", "inputs"], [%{"id" => "miles"}])

    assert {:error, _} = Domain.validate(bad_inputs)
  end
end
