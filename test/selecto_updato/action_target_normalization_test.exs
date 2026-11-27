defmodule SelectoUpdato.ActionTargetNormalizationTest do
  # Integer action targets are checked and normalized at planning, before any
  # SQL (certification cases D082 and D083). The attempts mirror the
  # certification fixture; the planner runs with no database.
  use ExUnit.Case, async: true

  alias SelectoUpdato.ActionPlan

  @max 9_223_372_036_854_775_807
  @min -9_223_372_036_854_775_808
  @safe 9_007_199_254_740_991

  @accepted [
    {"integer", "archive", 42, [42]},
    {"integer_string", "archive", "42", [42]},
    {"integral_number", "archive", 2.0, [2]},
    {"negative", "archive", -5, [-5]},
    {"zero_string", "archive", "0", [0]},
    {"wrapped_string", "archive", %{id: "7"}, [7]},
    {"beyond_safe_string", "archive", "9007199254740993", [9_007_199_254_740_993]},
    {"max_string", "archive", "9223372036854775807", [@max]},
    {"min_string", "archive", "-9223372036854775808", [@min]},
    {"bulk_mixed", "bulk_archive", %{ids: ["3", 2, 5.0]}, [3, 2, 5]}
  ]

  @refused [
    {"fractional_number", "archive", 1.5, :invalid_action_target},
    {"fractional_string", "archive", "1.5", :invalid_action_target},
    {"non_numeric_string", "archive", "abc", :invalid_action_target},
    {"empty_string", "archive", "", :invalid_action_target},
    {"padded_string", "archive", " 1", :invalid_action_target},
    {"plus_string", "archive", "+1", :invalid_action_target},
    {"leading_zero_string", "archive", "01", :invalid_action_target},
    {"exponent_string", "archive", "1e3", :invalid_action_target},
    {"overflow_string", "archive", "9223372036854775808", :invalid_action_target},
    {"underflow_string", "archive", "-9223372036854775809", :invalid_action_target},
    {"overflow_number", "archive", 9_223_372_036_854_775_808, :invalid_action_target},
    {"exponent_number", "archive", 1.0e20, :invalid_action_target},
    {"unsafe_float", "archive", 9_007_199_254_740_992.0, :invalid_action_target},
    {"boolean_true", "archive", true, :invalid_action_target},
    {"boolean_false_wrapped", "archive", %{id: false}, :invalid_action_target},
    {"array_wrapped", "archive", %{id: [7]}, :invalid_action_target},
    {"null_bare", "archive", nil, :action_scope_mismatch},
    {"null_wrapped", "archive", %{id: nil}, :action_scope_mismatch},
    {"bulk_null", "bulk_archive", %{ids: [1, nil]}, :invalid_action_target},
    {"bulk_boolean", "bulk_archive", %{ids: [1, true]}, :invalid_action_target},
    {"bulk_fraction", "bulk_archive", %{ids: [1, "1.5"]}, :invalid_action_target},
    {"bulk_normalized_duplicate", "bulk_archive", %{ids: [2, "2"]}, :invalid_action_target}
  ]

  describe "accepted integer targets (D082)" do
    for {name, action, target, ids} <- @accepted do
      test "#{name} plans with normalized ids" do
        assert {:ok, %ActionPlan{} = plan} = plan(unquote(action), unquote(Macro.escape(target)))
        assert planned_ids(plan) == unquote(ids)
        assert filter_ids(plan) == unquote(ids)
        assert plan.operation_intent.target == plan.target
      end
    end
  end

  describe "refused targets (D083)" do
    for {name, action, target, code} <- @refused do
      test "#{name} fails to plan with #{code}" do
        assert {:error, %{code: unquote(code)}} =
                 plan(unquote(action), unquote(Macro.escape(target)))
      end
    end
  end

  test "the plan keeps the target's shape and replaces only key values" do
    assert {:ok, plan} = plan("archive", %{id: "7"})
    assert plan.target == %{id: 7}
    assert plan.filters |> hd() == {"id", 7}

    assert {:ok, plan} = plan("archive", %{"id" => "7"})
    assert plan.target == %{"id" => 7}

    assert {:ok, plan} = plan("bulk_archive", %{"ids" => ["3", 2, 5.0]})
    assert plan.target == %{"ids" => [3, 2, 5]}
    assert {"id", :in, [3, 2, 5]} in plan.filters
    assert plan.expected_cardinality == {:exactly, 3}
  end

  test "string-keyed intents are normalized too" do
    assert {:ok, plan} =
             SelectoUpdato.plan_domain_action(domain(), %{
               "action" => "archive",
               "target" => "42"
             })

    assert plan.target == 42
    assert hd(plan.filters) == {"id", 42}
  end

  test "JSON-decoded bodies: integral floats, big integers and exact decimals" do
    for {json, expected} <- [
          {~s({"action":"archive","target":2.0}), {:ok, 2}},
          {~s({"action":"archive","target":20e-1}), {:ok, 2}},
          {~s({"action":"archive","target":9223372036854775807}), {:ok, @max}},
          {~s({"action":"archive","target":9223372036854775808}), :invalid_action_target},
          {~s({"action":"archive","target":1e20}), :invalid_action_target},
          {~s({"action":"archive","target":{"id":"7"}}), {:ok, %{"id" => 7}}}
        ] do
      intent = Jason.decode!(json)
      assert_planned(intent, expected)

      # The canonical HTTP host decodes fractional and exponent numbers as
      # exact Decimals.
      intent = Jason.decode!(json, floats: :decimals)
      assert_planned(intent, expected)
    end
  end

  test "float-form JSON numbers are bounded to 2^53 - 1; digits-only numbers keep 64 bits" do
    for {json, expected} <- [
          {"9007199254740992.0", :invalid_action_target},
          {"9.007199254740992e15", :invalid_action_target},
          {"-9007199254740992.0", :invalid_action_target},
          # Read as a float this rounds to ...992; it must not act on that row.
          {"9007199254740993.0", :invalid_action_target},
          {"9223372036854775807.0", :invalid_action_target},
          {"9007199254740991.0", {:ok, @safe}},
          {"-9.007199254740991e15", {:ok, -@safe}},
          {"9007199254740992", {:ok, 9_007_199_254_740_992}},
          {"9007199254740993", {:ok, 9_007_199_254_740_993}},
          {"-9007199254740993", {:ok, -9_007_199_254_740_993}}
        ] do
      body = ~s({"action":"archive","target":#{json}})
      assert_planned(Jason.decode!(body), expected)
      assert_planned(Jason.decode!(body, floats: :decimals), expected)

      assert_planned(
        %{action: "bulk_archive", target: %{ids: [1, Jason.decode!(json)]}},
        bulk_expected(expected)
      )
    end

    assert_planned(%{action: "archive", target: 9_007_199_254_740_991.0}, {:ok, @safe})
    assert_planned(%{action: "archive", target: -9_007_199_254_740_991.0}, {:ok, -@safe})
    assert_planned(%{action: "archive", target: 9_007_199_254_740_992.0}, :invalid_action_target)
    assert_planned(%{action: "archive", target: -9_007_199_254_740_992.0}, :invalid_action_target)
    assert_planned(%{action: "archive", target: %{id: 1.0e16}}, :invalid_action_target)
  end

  test "exact decimal targets are integral and bounded without expanding the exponent" do
    for {decimal, expected} <- [
          {Decimal.new("2.000"), {:ok, 2}},
          {Decimal.new("-5E0"), {:ok, -5}},
          {%Decimal{coef: 0, exp: 1_000_000_000_000_000_000}, {:ok, 0}},
          {Decimal.new("9.007199254740991E15"), {:ok, @safe}},
          {Decimal.new("-9007199254740991.0"), {:ok, -@safe}},
          {Decimal.new("9007199254740992.0"), :invalid_action_target},
          {Decimal.new("-9.007199254740992E15"), :invalid_action_target},
          {Decimal.new("9.223372036854775807E18"), :invalid_action_target},
          {Decimal.new("-9.223372036854775808E18"), :invalid_action_target},
          {%Decimal{coef: 1, exp: 1_000_000_000_000_000_000}, :invalid_action_target},
          {%Decimal{coef: 1, exp: -1_000_000_000_000_000_000}, :invalid_action_target},
          {Decimal.new("1.5"), :invalid_action_target},
          {Decimal.new("NaN"), :invalid_action_target},
          {Decimal.new("Infinity"), :invalid_action_target}
        ] do
      assert_planned(%{action: "archive", target: decimal}, expected)
    end
  end

  test "a long digit string is refused without parsing it" do
    long = String.duplicate("9", 100_000)

    assert {:error, %{code: :invalid_action_target}} = plan("archive", long)
    assert {:error, %{code: :invalid_action_target}} = plan("archive", "-0" <> long)
  end

  test "an object without the key member is a scope refusal" do
    assert {:error, %{code: :action_scope_mismatch}} = plan("archive", %{})
    assert {:error, %{code: :action_scope_mismatch}} = plan("archive", %{"name" => 7})
  end

  test "empty and non-list bulk ids stay invalid targets" do
    for ids <- [[], 7, "1,2", %{}] do
      assert {:error, %{code: :invalid_action_target}} = plan("bulk_archive", %{ids: ids})
    end
  end

  test "string keys keep their values and still refuse null ids" do
    domain =
      domain()
      |> put_in([:source, :columns, :id], %{type: :string})

    assert {:ok, plan} =
             SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: "01"})

    assert plan.target == "01"
    assert hd(plan.filters) == {"id", "01"}

    assert {:ok, plan} =
             SelectoUpdato.plan_domain_action(domain, %{
               action: "bulk_archive",
               target: %{ids: ["01", "1"]}
             })

    assert plan.target == %{ids: ["01", "1"]}

    assert {:error, %{code: :invalid_action_target}} =
             SelectoUpdato.plan_domain_action(domain, %{
               action: "bulk_archive",
               target: %{ids: ["1", nil]}
             })

    assert {:error, %{code: :action_scope_mismatch}} =
             SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: %{id: nil}})
  end

  test "bigint and smallint keys use the same integer check" do
    for type <- [:bigint, :smallint, "bigint"] do
      domain = put_in(domain(), [:source, :columns, :id], %{type: type})

      assert {:ok, %{target: 7}} =
               SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: "7"})

      assert {:error, %{code: :invalid_action_target}} =
               SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: true})
    end
  end

  # Review finding: `int` (which the JSON loader accepts), parameterized,
  # unsigned, int2/4/8, serial and DuckDB integer types skipped the check.
  test "integer key types are the scalar classifier's integer types" do
    types =
      [:int, "int", "INT(11)", " BIGINT(20) ", "bigint unsigned", "int(10) unsigned"] ++
        ~w(int2 int4 int8 int64 serial serial4 serial8 smallserial bigserial tinyint) ++
        ~w(mediumint hugeint utinyint usmallint uinteger ubigint uhugeint) ++ [:id]

    for type <- types do
      domain = put_in(domain(), [:source, :columns, :id], %{type: type})

      assert {:ok, %{target: 7}} =
               SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: "7"}),
             "#{inspect(type)} did not normalize"

      for target <- [true, 1.5, "01", "9223372036854775808"] do
        assert {:error, %{code: :invalid_action_target}} =
                 SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: target}),
               "#{inspect(type)} accepted #{inspect(target)}"
      end
    end
  end

  # Re-review: the key predicate takes exactly the contract's spellings and
  # modifiers, and leaves the query-side class alone.
  test "the integer key predicate follows the contract list and keeps query classes" do
    alias SelectoUpdato.QueryEnforcement.Scalar

    for type <- [:id, "id", "int(10) unsigned zerofill", "int64", "serial2", "INT SIGNED"] do
      assert Scalar.integer_key_type?(type), "#{inspect(type)} is an integer key type"
      domain = put_in(domain(), [:source, :columns, :id], %{type: type})

      assert {:ok, %{target: 7}} =
               SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: "7"})

      assert {:error, %{code: :invalid_action_target}} =
               SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: "007"})
    end

    for type <- ["int unsigned foo", "intx", "integer2", "serial16", "double", "uuid", nil] do
      refute Scalar.integer_key_type?(type), "#{inspect(type)} is not an integer key type"
    end

    for type <- ["int64", "serial4", "hugeint", "bigint unsigned", "id"] do
      assert Scalar.classify(type) == :identity
    end

    assert Scalar.classify("int8") == :numeric
  end

  test "digit strings on non-integer keys stay strings" do
    for type <- ["varchar(20)", "text", "numeric", "character varying"] do
      domain = put_in(domain(), [:source, :columns, :id], %{type: type})

      assert {:ok, %{target: "007"}} =
               SelectoUpdato.plan_domain_action(domain, %{action: "archive", target: "007"})

      assert {:ok, %{target: %{ids: ["007", "7"]}}} =
               SelectoUpdato.plan_domain_action(domain, %{
                 action: "bulk_archive",
                 target: %{ids: ["007", "7"]}
               })
    end
  end

  # Review finding: intent filters on the primary key made a row-scope plan
  # with the value unchecked (`filters: [%{field: "id", value: true}]`).
  describe "intent primary-key filters" do
    test "are refused when their value is not an integer key value" do
      refused = [
        %{action: "archive", filters: [%{field: "id", value: true}]},
        %{"action" => "archive", "filters" => [%{"field" => "id", "value" => true}]},
        %{action: "archive", filters: [%{field: :id, comparator: "eq", value: "1.5"}]},
        %{action: "archive", filters: [%{field: "id", value: nil}]},
        %{action: "archive", filters: [{"id", "01"}]},
        %{action: "archive", filters: [{:id, :eq, 9_007_199_254_740_992.0}]},
        %{action: "bulk_archive", filters: [{"id", :in, [1, true]}]},
        %{action: "bulk_archive", filters: [{"id", "in", ["2", nil]}]},
        %{action: "bulk_archive", filters: [%{field: "id", op: "gt", value: "abc"}]},
        %{action: "bulk_archive", filters: [{"id", {:in, [1, "x"]}}]},
        %{action: "bulk_archive", filters: [{"id", [1, false]}]}
      ]

      for intent <- refused do
        assert {:error, %{code: :invalid_action_target, path: [:intent, :filters]}} =
                 SelectoUpdato.plan_domain_action(domain(), intent),
               "planned #{inspect(intent)}"
      end
    end

    test "carry normalized integers into the plan" do
      assert {:ok, plan} =
               SelectoUpdato.plan_domain_action(domain(), %{
                 "action" => "archive",
                 "filters" => [%{"field" => "id", "value" => "7"}]
               })

      assert plan.scope == "row"
      assert hd(plan.filters) == {"id", 7}
      assert hd(plan.operation_intent.filters) == %{field: "id", comparator: "eq", value: 7}

      assert {:ok, %{filters: [{"id", :in, [3, 2]} | _]}} =
               SelectoUpdato.plan_domain_action(domain(), %{
                 action: "bulk_archive",
                 filters: [{"id", :in, ["3", 2.0]}]
               })

      assert {:ok, %{filters: [{"id", {:in, [1]}} | _]}} =
               SelectoUpdato.plan_domain_action(domain(), %{
                 action: "bulk_archive",
                 filters: [{"id", {:in, ["1"]}}]
               })

      assert {:ok, %{filters: [{"id", :is_null, nil} | _]}} =
               SelectoUpdato.plan_domain_action(domain(), %{
                 action: "bulk_archive",
                 filters: [{"id", :is_null, nil}]
               })
    end

    test "on other fields and non-integer keys keep their values" do
      assert {:ok, %{filters: [{"state", true} | _]}} =
               SelectoUpdato.plan_domain_action(domain(), %{
                 action: "bulk_archive",
                 filters: [%{field: "state", value: true}]
               })

      domain = put_in(domain(), [:source, :columns, :id], %{type: :string})

      assert {:ok, %{filters: [{"id", "007"} | _]}} =
               SelectoUpdato.plan_domain_action(domain, %{
                 action: "archive",
                 filters: [%{field: "id", value: "007"}]
               })
    end
  end

  # Review finding: event-stream actions copied the target raw, nil included.
  describe "event-stream action targets" do
    test "normalize like other targets" do
      assert {:ok, %{target: 7}} = plan_event("7")
      assert {:ok, %{target: %{id: 7}}} = plan_event(%{id: "7"})
      assert {:ok, %{target: %{"id" => 2}}} = plan_event(%{"id" => 2.0})
    end

    test "refuse invalid and missing targets" do
      for target <- [true, "01", 1.5, %{id: [7]}, "9223372036854775808"] do
        assert {:error, %{code: :invalid_action_target}} = plan_event(target),
               "planned #{inspect(target)}"
      end

      for target <- [nil, %{id: nil}, %{}] do
        assert {:error, %{code: :action_scope_mismatch}} = plan_event(target),
               "planned #{inspect(target)}"
      end
    end
  end

  defp plan_event(target) do
    domain =
      domain()
      |> Map.put(:events, %{
        item_archived: %{schema_version: 1, data: %{note: %{type: :string}}}
      })
      |> put_in([:actions, :archive_event], %{
        type: :detail_action,
        inputs: %{expected_version: %{type: :integer, required: true}},
        execution: %{
          kind: :event_stream,
          aggregate: :action_target_item,
          bounded_context: :items,
          stream_id: {:target, :id},
          consistency: :expected_version,
          possible_events: [:item_archived]
        }
      })

    SelectoUpdato.plan_domain_action(domain, %{
      action: "archive_event",
      target: target,
      inputs: %{expected_version: 1}
    })
  end

  defp assert_planned(intent, {:ok, target}) do
    assert {:ok, plan} = SelectoUpdato.plan_domain_action(domain(), intent)
    assert plan.target == target
  end

  defp assert_planned(intent, code) when is_atom(code) do
    assert {:error, %{code: ^code}} = SelectoUpdato.plan_domain_action(domain(), intent)
  end

  defp bulk_expected({:ok, id}), do: {:ok, %{ids: [1, id]}}
  defp bulk_expected(code), do: code

  defp plan(action, target),
    do: SelectoUpdato.plan_domain_action(domain(), %{action: action, target: target})

  defp planned_ids(%ActionPlan{target: %{ids: ids}}), do: ids
  defp planned_ids(%ActionPlan{target: %{id: id}}), do: [id]
  defp planned_ids(%ActionPlan{target: id}), do: [id]

  defp filter_ids(%ActionPlan{filters: filters}) do
    Enum.find_value(filters, fn
      {"id", :in, ids} -> ids
      {"id", id} -> [id]
      _filter -> nil
    end)
  end

  defp domain do
    %{
      schema_version: 1,
      name: "Action Target Normalization",
      source: %{
        source_table: "action_target_items",
        primary_key: "id",
        fields: ["id", "state"],
        columns: %{id: %{type: :integer}, state: %{type: :string}},
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{update: %{enabled: true, require_filter: true, bulk: true}},
        fields: %{state: %{updatable: true}},
        transitions: %{state: %{"done" => ["archived"]}}
      },
      actions: %{
        archive: %{
          type: :transition,
          scope: :row,
          transition: %{field: "state", from: "done", to: "archived"},
          execution: %{kind: :updato, operation: :update, set: %{state: "archived"}}
        },
        bulk_archive: %{
          type: :bulk_action,
          scope: :bulk,
          execution: %{kind: :updato, operation: :update, set: %{state: "archived"}}
        }
      },
      capabilities: %{}
    }
  end
end
