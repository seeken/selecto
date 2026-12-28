defmodule Selecto.FieldDescriptionTest do
  use ExUnit.Case, async: true

  # Column and filter-choice descriptions: plain text for people choosing or
  # reading a field.

  alias Selecto.Domain

  defp v3_domain(description \\ :keep) do
    total =
      %{
        "type" => "decimal",
        "label" => "Total",
        "description" => "What the customer pays.\nTaxes included."
      }

    total =
      case description do
        :keep -> total
        :drop -> Map.delete(total, "description")
        value -> Map.put(total, "description", value)
      end

    %{
      "schema_version" => 3,
      "name" => "orders",
      "domain_version" => "1",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "total" => total,
          "secret" => %{"type" => "string", "hidden" => true, "description" => "Never shown."},
          "customer_id" => %{"type" => "integer"}
        },
        "associations" => %{
          "customer" => %{
            "to" => "customers",
            "on" => %{"customer_id" => "id"},
            "cardinality" => "one",
            "join" => "left"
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
            "name" => %{"type" => "string", "description" => "The trading name."}
          }
        }
      }
    }
  end

  defp runtime_domain(description \\ :keep) do
    total =
      %{
        type: :decimal,
        label: "Total",
        description: "What the customer pays.\nTaxes included."
      }

    total =
      case description do
        :keep -> total
        :drop -> Map.delete(total, :description)
        value -> Map.put(total, :description, value)
      end

    %{
      name: "Orders",
      domain_version: "1",
      source: %{
        source_table: "orders",
        primary_key: :id,
        fields: [:id, :total, :secret, :customer_id],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          total: total,
          secret: %{type: :string, internal: true, description: "Never shown."},
          customer_id: %{type: :integer}
        },
        associations: %{
          customer: %{
            queryable: :customers,
            field: :customer,
            owner_key: :customer_id,
            related_key: :id,
            cardinality: :one
          }
        }
      },
      schemas: %{
        customers: %{
          source_table: "customers",
          primary_key: :id,
          fields: [:id, :name],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string, description: "The trading name."}
          }
        }
      },
      joins: %{},
      components: %{
        filter_choices: %{
          total: %{
            label: "Size",
            description: "Order size bands.",
            choices: [%{value: "1", label: "Small"}]
          }
        }
      }
    }
  end

  defp accepted?(domain), do: match?({:ok, _, _}, Domain.validate(domain))

  test "reads descriptions by field path" do
    assert Domain.field_description(v3_domain(), "total") ==
             "What the customer pays.\nTaxes included."

    assert Domain.field_description(v3_domain(), "customer.name") == "The trading name."
    assert Domain.field_description(v3_domain(), :id) == nil
    assert Domain.field_description(v3_domain(), "customer.missing") == nil
    assert Domain.filter_choice_description(runtime_domain(), "total") == "Order size bands."
  end

  test "reads descriptions from a validated Domain v3 document and compiled runtime domain" do
    {:ok, normalized, _diagnostics} = Domain.validate(v3_domain())

    assert Domain.field_description(normalized, "total") ==
             "What the customer pays.\nTaxes included."

    assert Domain.field_description(normalized, "customer.name") == "The trading name."

    {:ok, compiled} = Domain.load_json(Jason.encode!(v3_domain()))

    assert Domain.field_description(compiled, "total") ==
             "What the customer pays.\nTaxes included."

    assert Domain.field_description(compiled, "customer.name") == "The trading name."

    {:ok, rt_normalized, _} = Domain.validate_runtime(runtime_domain())
    assert Domain.filter_choice_description(rt_normalized, :total) == "Order size bands."
  end

  test "a valid description is accepted" do
    assert accepted?(v3_domain())
    assert accepted?(v3_domain(:drop))
    assert accepted?(v3_domain("Line one\nLine two"))
    assert accepted?(v3_domain("Prix TTC, été"))
    assert accepted?(v3_domain(String.duplicate("x", 1000)))
    # Code points, not UTF-16 units: an emoji is one character.
    assert accepted?(v3_domain(String.duplicate("😀", 1000)))
  end

  test "an invalid column description makes the domain invalid" do
    for value <- [nil, "", [1], %{}, 5] do
      assert {:error, diagnostics} = Domain.validate(v3_domain(value)), inspect(value)
      assert diagnostics.errors != []
      refute Enum.any?(diagnostics.errors, &(&1.code == :invalid_schema_version))
    end

    for value <- [
          nil,
          "",
          "   ",
          [1],
          %{},
          5,
          String.duplicate("x", 1001),
          String.duplicate("😀", 1001),
          "a\tb",
          "a\rb",
          "a\u007Fb",
          "a\u0000b"
        ] do
      assert {:error, diagnostics} = Domain.validate_runtime(runtime_domain(value)),
             inspect(value)

      assert Enum.any?(
               diagnostics.errors,
               &(&1.code == :invalid_column_description and
                   &1.path == [:source, :columns, :total, :description])
             )
    end
  end

  test "an associated schema's column description follows the rule" do
    bad_v3 = put_in(v3_domain(), ["schemas", "customers", "columns", "name", "description"], "")
    assert {:error, diagnostics} = Domain.validate(bad_v3)
    assert diagnostics.errors != []

    bad_rt = put_in(runtime_domain(), [:schemas, :customers, :columns, :name, :description], " ")
    assert {:error, diagnostics} = Domain.validate_runtime(bad_rt)
    assert Enum.any?(diagnostics.errors, &(&1.code == :invalid_column_description))
  end

  test "a filter choice description follows the rule" do
    path = [:components, :filter_choices, :total, :description]
    assert {:ok, _, _} = Domain.validate_runtime(put_in(runtime_domain(), path, "Bands."))

    for value <- [%{}, nil, "", "a\tb"] do
      assert {:error, diagnostics} =
               Domain.validate_runtime(put_in(runtime_domain(), path, value))

      assert Enum.any?(diagnostics.errors, &(&1.code == :invalid_filter_choice_description))
    end
  end

  test "the runtime validator applies the rule too" do
    assert :ok = Selecto.DomainValidator.validate_domain(atomize(v3_domain()))
    assert {:error, _} = Selecto.DomainValidator.validate_domain(atomize(v3_domain(5)))
  end

  test "Domain v3 inline association columns take a description" do
    inline =
      v3_domain()
      |> Map.delete("schemas")
      |> put_in(["source", "associations", "customer", "to"], %{
        "source_table" => "customers",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "name" => %{"type" => "string", "description" => "The trading name."}
        }
      })

    assert accepted?(inline)
    assert Domain.field_description(inline, "customer.name") == "The trading name."

    bad = put_in(inline, ["source", "columns", "total", "description"], 5)
    assert {:error, _} = Domain.validate(bad)
  end

  defp atomize(domain) do
    %{
      name: "Orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        fields: [:id, :total],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          total:
            Map.new(domain["source"]["columns"]["total"], fn {k, v} -> {String.to_atom(k), v} end)
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end
end
