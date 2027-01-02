defmodule Selecto.DomainV3ActionLimitsTest do
  @moduledoc """
  What the plan of a format 3 action asks the database for, and what it refuses before. That a
  database does so is tested by the adapters, with `test/support/ordinary_engine_cases.exs`.
  """
  use ExUnit.Case, async: true

  defmodule Shown do
    # An adapter that shows the command it would run.
    def name, do: :mysql
    def connect(connection), do: {:ok, connection}
    def execute(_, _, _, _), do: {:ok, %{rows: [], columns: []}}
    def placeholder(_index), do: "?"
    def quote_identifier(value), do: "`#{value}`"
    def supports?(_feature), do: false

    def write_capabilities(_connection),
      do: %{protocol_version: 1, insert: true, update: true, delete: true, transactions: true}

    def preview_write(_, command, _), do: {:ok, %{command: command}}
  end

  @integer %{"type" => "integer"}
  @text %{"type" => "string"}
  @both ["insert", "update"]

  defp domain(action, source \\ %{}) do
    {:ok, domain} =
      %{
        "schema_version" => 3,
        "name" => "orders",
        "domain_version" => "1",
        "source" =>
          Map.merge(
            %{
              "source_table" => "orders",
              "primary_key" => "id",
              "rows" => %{"tenant" => "tenant_id"},
              "columns" => %{
                "id" => @integer,
                "tenant_id" => @integer,
                "state" => Map.put(@text, "write", @both),
                "amount" => Map.put(@integer, "write", @both),
                "created_by" => @text,
                "customer_id" => Map.put(@integer, "write", @both)
              }
            },
            source
          ),
        "schemas" => %{
          "customers" => %{
            "source_table" => "customers",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{"id" => @integer, "tenant_id" => @integer, "name" => @text}
          }
        },
        "writes" => %{"update" => %{}},
        "actions" => %{"act" => Map.put(action, "label", "Act")}
      }
      |> Jason.encode!()
      |> Selecto.Domain.load_json()

    domain
  end

  defp plan(action, intent, context \\ %{}) do
    intent = Map.merge(%{action: "act", target: %{"id" => 1}}, intent)
    SelectoUpdato.plan_domain_action(domain(action), intent, trusted_context: context)
  end

  defp command(action, inputs, opts) do
    opts = [capability_resolver: fn _request, _context -> :enabled end] ++ opts

    result =
      action
      |> domain()
      |> Selecto.configure!(:none, adapter: Shown)
      |> Selecto.with_tenant(7)
      |> Selecto.action("act")
      |> SelectoUpdato.target(%{"id" => 1})
      |> SelectoUpdato.inputs(inputs)
      |> SelectoUpdato.preview(opts)

    with {:ok, %{command: command}} <- result, do: command
  end

  defp code({:error, error}), do: error.code

  test "the host's value and the other column of an if stand in the condition of the write" do
    asked = fn condition, context ->
      action = %{"if" => [condition], "update" => %{"state" => "x"}}
      with %{predicate: predicate} <- command(action, %{}, context: context), do: predicate
    end

    user = ["context", "user"]

    for {condition, context, expected} <- [
          {["ne", "created_by", user], %{user: "ann"},
           {:neq, {:field, "created_by"}, {:literal, "ann"}}},
          {["in", "created_by", user], %{user: ["ann", "bob"]},
           {:in, {:field, "created_by"}, [{:literal, "ann"}, {:literal, "bob"}]}},
          {["gt", "amount", ["field", "customer_id"]], %{},
           {:gt, {:field, "amount"}, {:field, "customer_id"}}}
        ] do
      assert {:and, parts} = asked.(condition, context)
      tenant = {:eq, {:field, "tenant_id"}, {:literal, 7}}
      assert {:and, [tenant, expected]} in parts
    end

    for context <- [%{}, %{user: nil}, %{other: "ann"}], op <- ["eq", "ne", "in", "not_in"] do
      assert code(asked.([op, "created_by", user], context)) == :missing_action_context_reference
    end

    assert code(asked.(["starts_with", "created_by", "a"], %{})) == :unsupported_feature
  end

  test "the input of a column is a reference of that write" do
    action = %{
      "inputs" => %{"to" => %{"refers_to" => "customers"}},
      "update" => %{"customer_id" => ["input", "to"]}
    }

    assert command(action, %{"to" => 1}, []).metadata.foreign_key_guards == [
             %{
               relation: "customers",
               field: "customer_id",
               target_field: "id",
               tenant_field: "tenant_id",
               tenant_value: 7,
               tenant_exact: false
             }
           ]

    for {inputs, set} <- [
          {%{"to" => %{"lookup_source" => "customers"}}, %{"customer_id" => ["input", "to"]}},
          {%{"to" => %{"type" => "integer", "refers_to" => "customers"}}, %{"state" => "x"}}
        ] do
      action = %{"inputs" => inputs, "update" => set}
      assert code(plan(action, %{inputs: %{"to" => 1}})) == :unsupported_feature
    end
  end

  test "an input is there if it is required, and leaves its column alone if it is not sent" do
    action = %{
      "inputs" => %{"state" => %{"required" => true}, "amount" => %{}},
      "update" => %{"state" => ["input", "state"], "amount" => ["input", "amount"]}
    }

    for inputs <- [%{}, %{"state" => nil}] do
      assert code(plan(action, %{inputs: inputs})) == :missing_required_action_input
    end

    assert {:ok, plan} = plan(action, %{inputs: %{"state" => "x"}})
    assert plan.changes == %{"state" => "x"}
    assert {:ok, plan} = plan(action, %{inputs: %{"state" => "x", "amount" => nil}})
    assert plan.changes == %{"state" => "x", "amount" => nil}
  end

  test "nothing in an intent is passed over" do
    action = %{"inputs" => %{"state" => %{}}, "update" => %{"state" => ["input", "state"]}}
    sent = %{inputs: %{"state" => "x"}}
    assert {:ok, _plan} = plan(action, sent)

    # It is for who runs the plan.
    assert {:ok, _plan} = plan(action, Map.put(sent, :dry_run, true))

    for {more, code} <- [
          {%{inputs: %{"state" => "x", "amount" => 1}}, :invalid_action_intent},
          {%{inputs: [%{"state" => "x"}]}, :invalid_action_intent},
          {%{target: %{"id" => 1, "state" => "x"}}, :invalid_action_intent},
          {%{confirmed: true}, :invalid_action_intent},
          {%{retry_key: "k"}, :unsupported_feature}
        ] do
      assert {more, code(plan(action, Map.merge(sent, more)))} == {more, code}
    end

    for more <- [%{row_revision: "sr1_x"}, %{target: %{"id" => 1, "row_revision" => "sr1_x"}}] do
      assert {:ok, plan} = plan(action, Map.merge(sent, more))
      assert plan.operation_intent.row_revision == "sr1_x"
    end
  end
end
