Code.require_file("support/child_condition_cases.exs", __DIR__)

defmodule Selecto.WriteAssociationRowsTest do
  # What a graph asks of an adapter for children that an association limits. The adapters
  # run the shared cases against their databases.
  use ExUnit.Case, async: true

  alias Selecto.Write.{AssociationRows, Capabilities}
  alias SelectoTest.ChildConditionCases, as: Cases
  alias SelectoUpdato.PortableCommand

  @line %{id: :integer, order_id: :integer, status: :string, kind: :string}
  @edge %{parent: "orders", parent_key: :id, child: "lines", child_key: :order_id}

  test "an insert is checked, an update too, and a delete is narrowed" do
    for {op, checked?, narrowed?} <- [
          {"insert", true, false},
          {"update", true, true},
          {"delete", false, true}
        ] do
      child = %{"op" => op, "id" => 10, "set" => %{"id" => 10, "body" => "x"}}
      graph = graph("open_lines", "open_lines", child)
      command = child_command(graph)

      assert {op, match?([%{mode: :child}], command.metadata[:reference_conditions] || [])} ==
               {op, checked?}

      assert {op, :reference_conditions in Capabilities.requirements(graph)} == {op, checked?}

      assert {op, inspect(command.predicate, limit: :infinity) =~ ~r/\bassociated\b/} ==
               {op, narrowed?}
    end
  end

  test "an association that takes every child asks for nothing" do
    for op <- ~w(insert update delete) do
      child = %{"op" => op, "id" => 10, "set" => %{"id" => 10, "body" => "x"}}
      graph = graph("plain", "lines", child)

      refute :reference_conditions in Capabilities.requirements(graph)
      refute inspect(graph, limit: :infinity) =~ ~r/\bassociated\b/
    end
  end

  test "a where takes one value for each field" do
    for where <- [%{status: ["open", "held"]}, %{status: {:gt, 1}}, [status: "open"]] do
      assert {:error, %{type: :invalid_domain, details: %{code: :invalid_association_where}}} =
               new(%{where: where})
    end

    for where <- [%{status: "open"}, %{status: nil}, %{status: {:ne, {:field, :kind}}}],
        do: assert({:ok, %{where: ^where}} = new(%{where: where}))
  end

  test "nothing to compare, or a relationship that writes the table in between" do
    assert {:ok, nil} = new(%{})
    assert {:ok, nil} = new(%{where: %{}, conditions: []})

    # `queryable` is the lines, and the relationship writes the rows that join them.
    edge = %{@edge | child: "order_lines"}
    child = relation("order_lines", %{order_id: :integer, line_id: :integer})
    through = %{where: %{status: "open"}, through: %{table: "order_lines"}}
    assert {:ok, nil} = new(through, child, edge)
    assert {:ok, %{}} = new(through)
  end

  test "a condition before the parent is written compares with the value it gets" do
    {:ok, association} = new(%{conditions: [%{left: :kind, op: :eq, right: :kind}]})
    compile = fn predicate, offset -> {:ok, %{text: inspect(predicate), params: [offset]}} end

    condition = fn assignments ->
      command = %Selecto.Write.Command{
        operation: :update,
        relation: "orders",
        assignments: assignments
      }

      association
      |> AssociationRows.before(command)
      |> AssociationRows.condition(SelectoDBPostgreSQL.Adapter, nil, 0, compile)
    end

    assert {:ok, %{text: "EXISTS (" <> _stored, params: []}} = condition.([])

    given = fn value -> [%{field: :kind, value: value}] end
    assert {:ok, %{text: text}} = condition.(given.({:literal, "b"}))
    assert text =~ ~s({:eq, {:field, "kind"}, {:literal, "b"}})
    refute text =~ "EXISTS"

    assert {:error, %{details: %{code: :required_data_rule_pending, field: "kind"}}} =
             condition.(given.({:add, {:field, :kind}, 1}))
  end

  defp new(more, child \\ relation("lines", @line), edge \\ @edge) do
    association = Map.merge(%{queryable: :lines, owner_key: :id, related_key: :order_id}, more)

    source =
      relation("orders", %{id: :integer, kind: :string})
      |> Map.put(:associations, %{lines: association})

    AssociationRows.new(source, %{lines: relation("lines", @line)}, "lines", child, edge)
  end

  defp relation(table, columns) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
      associations: %{}
    }
  end

  defp graph(domain, relationship, child) do
    %{"write" => write} = Cases.write([child], domain, relationship, %{})

    assert {:ok, graph, _context} =
             domain
             |> Cases.domain("graph", false)
             |> strip_schema_version()
             |> Cases.operation(write, "graph")
             |> PortableCommand.compile(context: %{tenant_id: 7})

    graph
  end

  defp strip_schema_version(map) when is_map(map) and not is_struct(map) do
    map
    |> Map.drop(["schema_version", :schema_version])
    |> Map.new(fn {k, v} -> {k, strip_schema_version(v)} end)
  end

  defp strip_schema_version(list) when is_list(list), do: Enum.map(list, &strip_schema_version/1)
  defp strip_schema_version(other), do: other

  defp child_command(graph) do
    [_root, %{rows: [%{command: command}]}] = graph.nodes
    command
  end
end
