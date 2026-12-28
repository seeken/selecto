defmodule Selecto.ComputedValueColumnsTest do
  use ExUnit.Case, async: true

  alias Selecto.Builder.Sql.Select
  alias Selecto.Domain.Contract.ComputedValues, as: ContractComputedValues

  alias Selecto.Domain.Contract.ComputedValues

  defmodule AlternateDialect do
    def render_computed_value(
          %Selecto.Dialect.ComputedValue{operation: :cast, type: "integer"} = fragment,
          _selecto
        ),
        do: {:ok, ["CAST(", fragment.expression, " AS INTEGER)"]}
  end

  defmodule AlternateAdapter do
    def name, do: :sqlite
    def dialect, do: AlternateDialect
    defdelegate placeholder(index), to: SelectoDBSQLite.Adapter
    defdelegate quote_identifier(identifier), to: SelectoDBSQLite.Adapter
  end

  defp columns(extra) do
    Map.merge(
      %{
        id: %{type: :integer},
        person_id: %{type: :integer},
        state: %{type: :string},
        total: %{type: :decimal},
        payload: %{type: :jsonb},
        buyer: %{
          type: :string,
          computed: %{
            kind: :expression,
            expression: [
              "coalesce",
              ["field", "person.nickname"],
              ["field", "person.name"],
              ["literal", "Unassigned"]
            ]
          }
        },
        order_band: %{
          type: :string,
          computed: %{
            kind: :expression,
            expression: [
              "case",
              [["gte", "total", 20], ["literal", "large"]],
              [["eq", "state", "orphan"], ["literal", "orphan"]],
              ["else", ["literal", "standard"]]
            ]
          }
        },
        half_total: %{
          type: :decimal,
          computed: %{
            kind: :expression,
            expression: ["divide", ["field", "total"], ["literal", 2]]
          }
        },
        first_sku: %{
          type: :string,
          computed: %{
            kind: :expression,
            expression: ["json_text", "payload", ["items", 0, "sku"]]
          }
        }
      },
      extra
    )
  end

  defp domain(extra \\ %{}) do
    cols = columns(extra)

    %{
      name: "Orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        fields: Map.keys(cols),
        redact_fields: [],
        columns: cols,
        associations: %{
          person: %{queryable: :person, owner_key: :person_id, related_key: :id}
        }
      },
      schemas: %{
        person: %{
          source_table: "people",
          primary_key: :id,
          fields: [:id, :name, :nickname],
          columns: %{id: %{type: :integer}, name: %{type: :string}, nickname: %{type: :string}},
          redact_fields: [],
          associations: %{}
        }
      },
      joins: %{person: %{type: :left, name: "Person"}}
    }
  end

  defp v3_domain(extra \\ %{}) do
    base_cols = %{
      "id" => %{"type" => "integer"},
      "person_id" => %{"type" => "integer"},
      "state" => %{"type" => "string"},
      "total" => %{"type" => "decimal"},
      "payload" => %{"type" => "json"},
      "buyer" => %{
        "type" => "string",
        "computed" => %{
          "kind" => "expression",
          "expression" => [
            "coalesce",
            ["field", "person.nickname"],
            ["field", "person.name"],
            ["literal", "Unassigned"]
          ]
        }
      },
      "order_band" => %{
        "type" => "string",
        "computed" => %{
          "kind" => "expression",
          "expression" => [
            "case",
            [["gte", "total", 20], ["literal", "large"]],
            [["eq", "state", "orphan"], ["literal", "orphan"]],
            ["else", ["literal", "standard"]]
          ]
        }
      },
      "half_total" => %{
        "type" => "decimal",
        "computed" => %{
          "kind" => "expression",
          "expression" => ["divide", ["field", "total"], ["literal", 2]]
        }
      },
      "first_sku" => %{
        "type" => "string",
        "computed" => %{
          "kind" => "expression",
          "expression" => ["json_text", "payload", ["items", "0", "sku"]]
        }
      }
    }

    %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => Map.merge(base_cols, extra),
        "associations" => %{
          "person" => %{
            "to" => "person",
            "on" => %{"person_id" => "id"},
            "cardinality" => "one",
            "join" => "left"
          }
        }
      },
      "schemas" => %{
        "person" => %{
          "source_table" => "people",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "name" => %{"type" => "string"},
            "nickname" => %{"type" => "string"}
          }
        }
      }
    }
  end

  defp sql(query) do
    {sql, _aliases, params} = Selecto.gen_sql(query, [])
    {sql, params}
  end

  test "value expressions validate as part of the canonical contract" do
    assert {:ok, _normalized, _diagnostics} = Selecto.Domain.validate(v3_domain())
  end

  test "coalesce across an association introduces its join and binds the literal" do
    {sql, params} =
      domain()
      |> Selecto.configure!(:compile_only)
      |> Selecto.select(["id", "buyer"])
      |> sql()

    assert sql =~ ~r/COALESCE\(/
    assert String.downcase(sql) =~ "join people"
    assert "Unassigned" in params
  end

  test "a string literal under a cast keeps its inferred type, marked; a written one does not" do
    assert {:ok, ["cast", ["literal", "1.5", "decimal", "inferred"], "integer"]} =
             ContractComputedValues.normalize([
               "cast",
               ["literal", "1.5"],
               "integer"
             ])

    assert {:ok, ["cast", ["literal", "1.5", "decimal"], "integer"]} =
             ContractComputedValues.normalize([
               "cast",
               ["literal", "1.5", "decimal"],
               "integer"
             ])

    {:ok, once} =
      ContractComputedValues.normalize(["cast", ["literal", "1"], "integer"])

    assert {:ok, ^once} = ContractComputedValues.normalize(once)
  end

  test "case, divide, and json_text compile with bound values" do
    {sql, params} =
      domain()
      |> Selecto.configure!(:compile_only)
      |> Selecto.select(["order_band", "half_total", "first_sku"])
      |> sql()

    assert sql =~ "CASE WHEN"
    assert sql =~ "AS NUMERIC) / CAST("
    assert sql =~ "JSONB_EXTRACT_PATH_TEXT(CAST("
    assert ["large", "orphan", "standard"] -- params == []
    assert ["items", "0", "sku"] -- params == []
  end

  test "computed values can be filtered, grouped, and ordered" do
    {sql, _params} =
      domain()
      |> Selecto.configure!(:compile_only)
      |> Selecto.select(["order_band", {:count}])
      |> Selecto.filter({"order_band", {:!=, "orphan"}})
      |> Selecto.group_by(["order_band"])
      |> Selecto.order_by("order_band")
      |> sql()

    # Grouping and ordering refer to the selected output by position, so the
    # separately numbered parameters cannot make the expressions differ.
    assert String.downcase(sql) =~ ~r/group by 1\s/
    assert String.downcase(sql) =~ ~r/order by 1 asc/
    assert length(Regex.scan(~r/CASE WHEN/, sql)) == 2
  end

  test "CASE field comparisons qualify local references while retaining outer references" do
    domain =
      domain(%{
        self_parent: %{
          type: :string,
          computed: %{
            kind: :expression,
            expression: [
              "case",
              [["eq", "id", ["field", "person_id"]], ["literal", "self"]],
              ["else", ["literal", "other"]]
            ]
          }
        }
      })

    query =
      domain
      |> Selecto.configure!(:compile_only)
      |> Selecto.select(["self_parent", "person.name"])

    {sql, params} = sql(query)
    assert sql =~ ~r/selecto_root\."?id"?\s*=\s*selecto_root\."?person_id"?/
    assert "self" in params
    assert "other" in params

    {outer, _, []} =
      Select.prep_selector(query, {:ref, "selecto_root.id"}, %{})

    assert IO.iodata_to_binary(outer) == ~s(__selecto_outer__."id")
  end

  defp rejected?(extra) do
    case Selecto.Domain.validate(v3_domain(extra)) do
      {:error, %{errors: errors}} ->
        errors != [] and not Enum.any?(errors, &(&1.code == :invalid_schema_version))

      _ ->
        false
    end
  end

  test "unsafe or ill-typed value expressions fail closed" do
    assert rejected?(%{
             "bad" => %{
               "type" => "string",
               "computed" => %{"kind" => "expression", "expression" => ["sql", "now()"]}
             }
           })

    assert rejected?(%{
             "bad" => %{
               "type" => "string",
               "computed" => %{"kind" => "expression", "expression" => ["literal", %{}]}
             }
           })

    assert rejected?(%{
             "bad" => %{
               "type" => "string",
               "computed" => %{
                 "kind" => "expression",
                 "expression" => ["cast", ["field", "id"], "bytea"]
               }
             }
           })

    assert rejected?(%{
             "bad" => %{
               "type" => "string",
               "computed" => %{
                 "kind" => "expression",
                 "expression" => ["json_text", "state", ["k"]]
               }
             }
           })

    assert rejected?(%{
             "bad" => %{
               "type" => "string",
               "computed" => %{
                 "kind" => "expression",
                 "expression" => ["json_text", "payload", []]
               }
             }
           })

    assert rejected?(%{
             "bad" => %{
               "type" => "string",
               "computed" => %{
                 "kind" => "expression",
                 "expression" => ["upper", ["field", "total"]]
               }
             }
           })

    assert rejected?(%{
             "bad" => %{
               "type" => "integer",
               "computed" => %{"kind" => "expression", "expression" => ["field", "state"]}
             }
           })

    assert rejected?(%{
             "loop_a" => %{
               "type" => "string",
               "computed" => %{
                 "kind" => "expression",
                 "expression" => ["upper", ["field", "loop_b"]]
               }
             },
             "loop_b" => %{
               "type" => "string",
               "computed" => %{
                 "kind" => "expression",
                 "expression" => ["lower", ["field", "loop_a"]]
               }
             }
           })
  end

  test "untyped literals infer the same types as other runtimes" do
    assert {:ok, ["literal", 100, "integer"]} = ComputedValues.normalize(["literal", 100])
    assert {:ok, ["literal", 2.5, "decimal"]} = ComputedValues.normalize(["literal", 2.5])
    assert {:ok, ["literal", "x", "string"]} = ComputedValues.normalize(["literal", "x"])
    assert {:ok, ["literal", true, "boolean"]} = ComputedValues.normalize(["literal", true])
  end

  test "a different dialect chooses its cast target and retains the literal binding" do
    query =
      domain(%{
        one: %{type: :integer, computed: %{kind: :expression, expression: ["literal", 1]}}
      })
      |> Selecto.configure!(:compile_only)
      |> Selecto.select(["one"])

    {sql, params} = sql(%{query | adapter: AlternateAdapter})
    assert sql =~ "CAST(? AS INTEGER)"
    refute sql =~ "BIGINT"
    assert params == [1]
  end

  test "dialects without the optional callback reject casts and JSON text extraction" do
    fragment = %Selecto.Dialect.ComputedValue{
      operation: :cast,
      expression: {:param, 1},
      type: "integer"
    }

    assert {:error, %Selecto.Error{details: %{unsupported_feature: :computed_value}}} =
             Selecto.DialectSupport.render_computed_value(SelectoDBSQLite.Adapter, fragment, %{})

    for selected <- ["buyer", "first_sku", "half_total"] do
      query = domain() |> Selecto.configure!(:compile_only) |> Selecto.select([selected])

      assert_raise Selecto.Builder.ScopeRefusal,
                   ~r/does not support the requested SQL fragment/,
                   fn ->
                     sql(%{query | adapter: SelectoDBSQLite.Adapter})
                   end
    end
  end

  test "computed expressions without adapter-owned fragments still compile on every dialect" do
    extra = %{
      normalized: %{
        type: :string,
        computed: %{kind: :expression, expression: ["lower", ["field", "state"]]}
      },
      fallback: %{
        type: :string,
        computed: %{
          kind: :expression,
          expression: ["coalesce", ["field", "state"], ["field", "state"]]
        }
      },
      combined: %{
        type: :integer,
        computed: %{
          kind: :expression,
          expression: ["add", ["field", "id"], ["field", "person_id"]]
        }
      }
    }

    query = domain(extra) |> Selecto.configure!(:compile_only) |> Selecto.select(Map.keys(extra))

    for adapter <- [
          SelectoDBPostgreSQL.Adapter,
          SelectoDBSQLite.Adapter,
          SelectoDBMySQL.Adapter
        ] do
      {sql, []} = sql(%{query | adapter: adapter})
      assert sql =~ "LOWER("
      assert sql =~ "COALESCE("
      refute sql =~ "CAST("
      refute sql =~ "JSONB"
    end
  end
end
