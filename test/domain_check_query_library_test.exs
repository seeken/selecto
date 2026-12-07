defmodule Selecto.DomainCheckQueryLibraryTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  defp document(version \\ 2) do
    %{
      "schema_version" => version,
      "name" => "Items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "fields" => ["id"],
        "columns" => %{"id" => %{"type" => "integer", "description" => "Identifier"}},
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{},
      "query_library" => %{}
    }
    |> then(fn doc ->
      if version == 2, do: update_in(doc["source"], &Map.delete(&1, "fields")), else: doc
    end)
  end

  defp assert_refusal(doc, code, path) do
    result = Domain.check(doc)
    refute result["valid"]
    refute Map.has_key?(result, "fingerprint")

    assert Enum.map(result["errors"], &Map.take(&1, ["code", "path"])) == [
             %{"code" => code, "path" => path}
           ]

    assert {:error, diagnostics} = Domain.validate_json(doc)

    assert diagnostics.errors
           |> Enum.flat_map(&Selecto.Domain.Check.translate_error/1)
           |> Enum.map(&{to_string(&1.code), Enum.map(&1.path, fn key -> to_string(key) end)})
           |> Enum.uniq() == [{code, path}]

    assert {:error, %{code: :invalid_domain, details: %{errors: errors}}} =
             Domain.load_json(Jason.encode!(doc))

    assert errors
           |> Enum.flat_map(&Selecto.Domain.Check.translate_error/1)
           |> Enum.map(&{to_string(&1.code), Enum.map(&1.path, fn key -> to_string(key) end)})
           |> Enum.uniq() == [{code, path}]

    result
  end

  test "portable filters validate undeclared comparison subjects through load admission" do
    for version <- [1, 2],
        filter <- [
          ["eq", "nope", 1],
          ["and", [["eq", "id", 1], ["eq", "nope", 1]]],
          ["not", ["eq", "nope", 1]]
        ] do
      doc =
        put_in(document(version), ["query_library", "segments"], %{
          "active" => %{"filters" => [filter]}
        })

      assert_refusal(doc, "query_field_not_found", [
        "query_library",
        "segments",
        "active",
        "filters"
      ])
    end
  end

  test "portable operands resolve fields and parameters in their segment scope" do
    for version <- [1, 2],
        {tag, code} <- [
          {"field", "query_field_not_found"},
          {"param", "invalid_segment_parameter"}
        ] do
      for known <- [true, false] do
        name = if known, do: "id", else: "missing"

        doc =
          put_in(document(version), ["query_library", "segments"], %{
            "active" => %{
              "parameters" => %{"id" => %{"type" => "integer"}},
              "filters" => [["and", ["eq", "id", [tag, name]], ["eq", "id", 1]]]
            }
          })

        if known do
          assert Domain.check(doc)["valid"]
          assert {:ok, _} = Domain.load_json(Jason.encode!(doc))
        else
          assert_refusal(doc, code, ["query_library", "segments", "active", "filters"])
        end
      end
    end
  end

  test "missing schemas load and projections require an executable declared join" do
    for version <- [1, 2] do
      bare = Map.delete(document(version), "schemas")
      assert Domain.check(bare)["valid"]
      assert {:ok, _} = Domain.load_json(Jason.encode!(bare))
      relation = document(version)["source"]

      doc =
        document(version)
        |> put_in(["schemas"], %{"parents" => relation})
        |> put_in(["source", "associations"], %{
          "par" => %{"queryable" => "parents", "owner_key" => "id", "related_key" => "id"}
        })
        |> put_in(["query_library"], %{
          "projections" => %{"p" => %{"fields" => ["par.id"]}},
          "segments" => %{"s" => %{"filters" => [["exists", "par", ["eq", "id", 1]]]}}
        })

      assert_refusal(doc, "query_field_not_found", ["query_library", "projections", "p", "fields"])

      doc = put_in(doc, ["joins"], %{"par" => %{"type" => "left"}})
      assert Domain.check(doc)["valid"]
      assert {:ok, _} = Domain.load_json(Jason.encode!(doc))
      invalid = put_in(doc, ["query_library", "projections", "p", "fields"], ["par.missing"])

      assert_refusal(invalid, "query_field_not_found", [
        "query_library",
        "projections",
        "p",
        "fields"
      ])
    end
  end

  test "portable projection containers refuse on the shared check and load path" do
    for version <- [1, 2], field <- [%{}, %{"a" => 1}, [%{}]] do
      doc =
        put_in(document(version), ["query_library", "projections"], %{
          "summary" => %{"fields" => [field]}
        })

      assert_refusal(doc, "query_field_not_found", [
        "query_library",
        "projections",
        "summary",
        "fields"
      ])
    end
  end

  test "schema-2 ordering tuples still validate their field operand" do
    for field <- [%{}, %{"a" => 1}, [%{}]] do
      doc =
        put_in(document(), ["query_library", "orderings"], %{
          "by_id" => %{"order_by" => [[field, "asc"]]}
        })

      assert_refusal(doc, "query_field_not_found", [
        "query_library",
        "orderings",
        "by_id",
        "order_by"
      ])
    end
  end

  test "portable segment values cannot contain objects, including in boolean groups" do
    for version <- [1, 2],
        value <- [%{"a" => 1}, [%{}], [[%{}]]],
        filter <- [["eq", "id", value], ["and", [["eq", "id", value]]]] do
      doc =
        put_in(document(version), ["query_library", "segments"], %{
          "active" => %{"filters" => [filter]}
        })

      assert_refusal(doc, "invalid_query_library", [
        "query_library",
        "segments",
        "active",
        "filters"
      ])
    end
  end

  test "JSON segment filter objects refuse while native map filters remain valid" do
    for version <- [1, 2],
        filter <- [
          %{},
          %{"a" => 1},
          %{"field" => "id", "op" => "eq", "value" => 1},
          %{"field" => "nope", "op" => "eq", "value" => 1}
        ] do
      doc =
        put_in(document(version), ["query_library", "segments"], %{
          "active" => %{"filters" => [filter]}
        })

      assert_refusal(doc, "invalid_query_library", [
        "query_library",
        "segments",
        "active",
        "filters"
      ])
    end

    doc =
      put_in(document(1), ["query_library", "segments"], %{
        "active" => %{filters: [%{field: "id", op: :eq, value: 1}]}
      })

    assert {:ok, _, %{errors: []}} = Domain.validate(doc)
  end

  test "malformed ordering entries use the invalid library shape diagnostic" do
    for version <- [1, 2],
        order <- [["id", "sideways"], %{}, %{"field" => "id", "direction" => "asc"}] do
      doc =
        put_in(document(version), ["query_library", "orderings"], %{
          "by_id" => %{"order_by" => [order]}
        })

      assert_refusal(doc, "invalid_query_library", [
        "query_library",
        "orderings",
        "by_id",
        "order_by"
      ])
    end
  end

  test "native diagnostics preserve distinct findings sharing a code and path" do
    # Missing projection references share the member path but retain the
    # authored value in each finding's details.
    doc =
      put_in(document(1), ["query_library", "projections"], %{
        "summary" => %{"projections" => ["missing", "other_missing", "missing"]}
      })

    assert {:error, diagnostics} = Domain.validate(doc)
    errors = Enum.filter(diagnostics.errors, &(&1.code == :query_projection_not_found))
    assert length(errors) == 2

    assert Enum.uniq(Enum.map(errors, & &1.path)) == [
             [:query_library, :projections, "summary", :projections]
           ]

    assert length(Enum.uniq(Enum.map(errors, & &1.message))) == 2
  end

  test "projection paths stop at fields and retain escaped identifiers" do
    for version <- [1, 2] do
      doc =
        put_in(document(version), ["query_library", "projections"], %{
          "summary/~" => %{"fields" => ["nope", "missing"]}
        })

      result =
        assert_refusal(doc, "query_field_not_found", [
          "query_library",
          "projections",
          "summary/~",
          "fields"
        ])

      assert hd(result["errors"])["pointer"] == "/query_library/projections/summary~1~0/fields"
    end
  end

  test "undeclared association fields point at the projection associations member" do
    doc =
      put_in(document(), ["query_library", "projections"], %{
        "summary" => %{"associations" => [%{"name" => "missing", "fields" => ["id"]}]}
      })

    assert_refusal(doc, "query_field_not_found", [
      "query_library",
      "projections",
      "summary",
      "associations"
    ])
  end

  test "valid projections, schema-2 orderings, scalar lists and parameters retain identity" do
    for value <- [nil, true, 1, "x", [1, 2], ["param", "minimum"], ["field", "id"]] do
      doc =
        Map.put(document(), "query_library", %{
          "projections" => %{"summary" => %{"fields" => ["id"]}},
          "orderings" => %{"by_id" => %{"order_by" => [["id", "asc"]]}},
          "segments" => %{
            "active" => %{
              "filters" => [["eq", "id", value]],
              "parameters" => %{"minimum" => %{"type" => "integer", "default" => 1}}
            }
          }
        })

      assert %{"valid" => true, "fingerprint" => fingerprint} = Domain.check(doc)
      assert {:ok, _} = Domain.load_json(Jason.encode!(doc))
      assert fingerprint == Selecto.Domain.SchemaV2.fingerprint(doc)
    end
  end

  test "native library validation also refuses malformed path fields" do
    for library <- [
          %{"projections" => %{"summary" => %{"fields" => [%{}]}}},
          %{"orderings" => %{"by_id" => %{"order_by" => [{%{}, :asc}]}}}
        ] do
      assert {:error, diagnostics} =
               Domain.validate(Map.put(document(1), "query_library", library))

      assert Enum.any?(diagnostics.errors, &(&1.code == :query_field_not_found))
    end
  end

  test "native selection map and tuple expressions retain their existing admission" do
    doc =
      document(1)
      |> Map.put("default_selected", [%{"field" => "id"}, {:field, "id"}])
      |> Map.put("required_order_by", [%{"field" => "id"}, {:asc, "id"}])

    assert {:ok, _, %{errors: []}} = Domain.validate(doc)
  end

  test "native and JSON action errors occur once per code and path" do
    for operation <- [%{"type" => nil}, ["update"], []] do
      doc =
        Map.put(document(1), "actions", %{
          "submit" => %{
            "inputs" => %{"id" => %{"type" => "integer"}},
            "execution" => %{"operation" => operation}
          },
          "other" => %{"execution" => %{"operation" => operation}}
        })

      assert {:error, diagnostics} = Domain.validate(doc)
      errors = Enum.filter(diagnostics.errors, &(&1.code == :invalid_action_execution_operation))

      assert Enum.sort(Enum.map(errors, & &1.path)) == [
               [:actions, "other", :execution, :operation],
               [:actions, "submit", :execution, :operation]
             ]

      assert {:error, %{details: %{errors: errors}}} = Domain.load_json(Jason.encode!(doc))
      assert length(errors) == 2
      assert Enum.uniq_by(errors, &{&1.code, &1.path}) == errors
    end
  end
end
