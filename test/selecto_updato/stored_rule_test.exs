defmodule SelectoUpdato.StoredRuleTest do
  @moduledoc """
  A required data rule that reads a field which the write does not give is refused where
  the adapter does not project the stored row. Each adapter runs
  test/support/stored_rule_cases.exs on its database.
  """
  use ExUnit.Case, async: true

  alias SelectoUpdato.PortableCommand

  @positive %{op: "number.gt", bound: "0"}
  @open %{op: "path.test", path: ["note"], test: %{op: "value.eq", value: "open"}}
  @new %{id: 2, tenant_id: 7}

  test "an insert gives each field that the rule or its condition reads" do
    rule = rule("quantity", @positive, condition: @open)

    assert pending(["note"]) == insert(rule, %{quantity: -1})
    assert pending(["note"]) == insert(rule, %{quantity: 1})
    assert pending(["quantity"]) == insert(rule, %{note: "open"})
    assert pending(["note", "quantity"]) == insert(rule, %{})
    assert :data_rule_failed == insert(rule, %{quantity: -1, note: "open"})
    assert :ok == insert(rule, %{quantity: 1, note: "open"})
    assert :ok == insert(rule, %{quantity: -1, note: nil})
  end

  test "a condition inside another one counts too" do
    nested = %{op: "any", rules: [%{op: "not", rule: @open}, @open]}

    assert pending(["note"]) ==
             insert(rule("quantity", @positive, condition: nested), %{quantity: 1})
  end

  test "advisory rules, rules for other operations and rules of the input hold nothing up" do
    for more <- [[enforcement: "advisory"], [operations: ["delete"]], [stage: "input"]] do
      assert :ok ==
               insert(rule("quantity", @positive, [condition: @open] ++ more), %{quantity: -1})
    end
  end

  test "a transaction rule is refused also when its condition reads nothing" do
    rule = rule("quantity", @positive, stage: "transaction", condition: @open)
    assert {:required_data_rule_pending, _} = insert(rule, %{quantity: 1})
  end

  test "a rule about a collection reads the children in the same way" do
    sum = rule("lines", %{op: "collection.sum", path: ["quantity"], max: "9"}, [])
    unique = rule("lines", %{op: "collection.unique_by", paths: [["note"]]}, [])
    count = rule("lines", %{op: "collection.count", max: 2}, [])

    assert pending(["quantity"]) == insert(sum, %{lines: [%{id: 3}]})
    assert :data_rule_failed == insert(sum, %{lines: [%{id: 3, quantity: 10}]})
    assert :ok == insert(sum, %{lines: [%{id: 3, quantity: 9}]})
    assert pending(["note"]) == insert(unique, %{lines: [%{id: 3}, %{id: 4, note: "a"}]})
    assert :ok == insert(count, %{lines: [%{id: 3}]})
  end

  test "a condition of a collection rule on the parent is not left out" do
    rule = rule("lines", %{op: "collection.count", min: 2}, condition: @open)

    for lines <- [[], [%{id: 3}]], note <- ["open", "closed"] do
      assert pending([]) == insert(rule, %{note: note, lines: lines})
    end

    assert pending([]) == insert(rule, %{note: "open"})
  end

  defp pending(fields), do: {:required_data_rule_pending, fields}

  defp insert(rules, values) do
    orders(rules)
    |> SelectoUpdato.new(tenant: %{tenant_id: 7})
    |> SelectoUpdato.insert(Map.merge(@new, values))
    |> PortableCommand.compile_internal([])
    |> case do
      {:ok, _, _} -> :ok
      {:error, %{details: %{code: :required_data_rule_pending} = d}} -> pending(d[:fields])
      {:error, %{details: %{code: code}}} -> code
    end
  end

  defp rule(path, test, more) do
    {stage, more} = Keyword.pop(more, :stage, "candidate")

    %{
      schema: "selecto.data_rules.v1",
      definitions: %{rule: %{version: 1, test: test}},
      normalizers: %{},
      bindings: %{
        rule:
          Map.merge(
            %{
              subject: %{scope: stage, path: [path]},
              operations: ["insert"],
              rule: %{id: "rule", version: 1}
            },
            Map.new(more)
          )
      }
    }
  end

  defp orders(rules) do
    lines = table("lines", %{order_id: %{type: :integer}}, %{})

    table("orders", %{}, %{
      lines: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert],
        domain: lines,
        child_key: :order_id,
        parent_key: :id,
        identity_fields: [:id]
      }
    })
    |> Map.put(:rules, rules)
  end

  defp table(name, extra, relationships) do
    columns =
      Map.merge(extra, %{
        id: %{type: :integer},
        tenant_id: %{type: :integer},
        quantity: %{type: :integer},
        note: %{type: :string}
      })

    %{
      name: name,
      schemas: %{},
      joins: %{},
      source: %{
        source_table: name,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      writes: %{
        operations: %{insert: %{enabled: true}},
        scope: %{tenant: %{field: :tenant_id, required: true}},
        fields: Map.new(columns, fn {field, _} -> {field, %{insertable: true}} end),
        relationships: relationships
      }
    }
  end
end
