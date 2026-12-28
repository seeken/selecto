defmodule Selecto.DomainCheckTest do
  use ExUnit.Case, async: false
  alias Selecto.Domain
  @corpus Path.expand("fixtures/domain_check/v1.json", __DIR__) |> File.read!() |> Jason.decode!()

  def baseline do
    %{
      "schema_version" => 2,
      "name" => "Items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "columns" => %{
          "id" => %{"type" => "integer", "description" => "Identifier"},
          "org_id" => %{"type" => "integer", "description" => "Organization"},
          "name" => %{"type" => "string", "description" => "Display name"}
        },
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{}
    }
  end

  def input(%{"input_recipe" => recipe}) do
    doc = baseline()
    count = recipe["count"]

    case recipe["kind"] do
      "bytes" ->
        text = Jason.encode!(doc)
        text <> String.duplicate(" ", count - byte_size(text))

      "string" ->
        Map.put(doc, "name", String.duplicate("x", count))

      "key" ->
        Map.put(doc, "extensions", %{String.duplicate("x", count) => 0})

      "depth" ->
        leaf = if recipe["leaf"] == "scalar", do: 0, else: %{}
        tree = Enum.reduce(2..count, leaf, fn _, node -> %{"deep" => node} end)
        Map.put(doc, "extensions", tree)
    end
  end

  def input(probe), do: probe["document"]

  test "crash hardening retains refusal of container action operations" do
    for operation <- [%{"type" => nil}, ["update"]] do
      document =
        Map.put(baseline(), "actions", %{
          "submit" => %{"execution" => %{"operation" => operation}}
        })

      assert {:error, diagnostics} = Domain.validate(document)
      assert Enum.any?(diagnostics.errors, &(&1.code == :invalid_action_execution_operation))
      assert {:error, _} = Domain.normalize(document)
      assert {:error, _} = Selecto.Rule.Contract.compile(document)
      assert {:error, %{code: :invalid_domain}} = Domain.load_json(Jason.encode!(document))
      result = Domain.check(document)
      refute result["valid"]

      assert Enum.any?(
               result["errors"],
               &(&1["pointer"] == "/actions/submit")
             )
    end
  end

  test "the JSON loader retains its public error codes" do
    assert {:error, %{code: :invalid_json}} = Domain.load_json("{")

    for document <- [
          nil,
          [],
          %{},
          Map.put(baseline(), "rules", 5),
          Map.put(baseline(), "query_library", %{"segments" => []})
        ] do
      assert {:error, %{code: :invalid_domain}} = Domain.load_json(Jason.encode!(document))
    end

    assert_raise ArgumentError, fn -> Domain.load_json(%{}) end
  end

  test "the public rule compiler retains normalization refusals" do
    document = %{
      "source" => %{
        "columns" => %{
          "refund_days" => %{
            "type" => "integer",
            "computed" => %{"kind" => "temporal_delta", "unit" => %{}}
          }
        }
      }
    }

    assert {:ok, _, %{errors: [_ | _]}} = Domain.normalize(document)
    assert {:error, [_ | _]} = Selecto.Rule.Contract.compile(document)
  end

  for probe <- @corpus["cases"] do
    @probe probe
    test "shared normative probe #{probe["id"]}" do
      doc = input(@probe)

      opts =
        if Map.has_key?(@probe, "adapter_config"),
          do: [adapter_config: @probe["adapter_config"]],
          else: []

      result = Domain.check(doc, opts)

      if @probe["id"] == "document-058" do
        # schema_version 3 is now supported (Domain v3); this legacy v1-shaped
        # probe is still refused on load, now by the Domain v3 checker.
        assert result["valid"] == false
        assert result["schema_version"] == 3
        assert result["errors"] != []
        json = if is_binary(doc), do: doc, else: Jason.encode!(doc)
        assert {:error, _} = Domain.load_json(json)
      else
        sig = fn list -> Enum.map(list, &Map.take(&1, ["code", "path"])) end
        assert sig.(result["errors"]) == @probe["expected_errors"]
        # The shared admission corpus predates the tenant column warnings.
        later = ["possible_tenant_field", "tenant_undeclared"]
        warnings = Enum.reject(result["warnings"], &(&1["code"] in later))
        assert sig.(warnings) == @probe["expected_warnings"]

        assert sig.(Map.get(result, "adapter_errors", [])) ==
                 Map.get(@probe, "expected_adapter_errors", [])

        assert Map.has_key?(result, "adapter_errors") == Map.has_key?(@probe, "adapter_config")
        assert result["domain"] == @probe["expected_domain"]
        assert result["schema_version"] == @probe["expected_schema_version"]
        assert result == Domain.check(doc, opts)
        json = if is_binary(doc), do: doc, else: Jason.encode!(doc)
        loaded = Domain.load_json(json)
        assert match?({:ok, _}, loaded) == (result["errors"] == [])

        if result["valid"] do
          assert Map.has_key?(result, "fingerprint")

          if result["schema_version"] == 2 do
            assert {:ok, %{domain_fingerprint: fingerprint}} = loaded
            assert result["fingerprint"] == fingerprint
          else
            assert result["fingerprint"] == nil
          end
        else
          refute Map.has_key?(result, "fingerprint")
        end
      end
    end
  end

  test "raw sibling declarations survive a schema-shape refusal" do
    doc =
      baseline()
      |> put_in(["source", "field_order"], ["id"])
      |> put_in(["source", "columns", "name", "items"], "integer")
      |> Map.put("rules", %{
        "schema" => "selecto.data_rules.v1",
        "definitions" => %{
          "bad" => %{"version" => 1, "test" => %{"op" => "unsupported"}}
        },
        "normalizers" => %{},
        "bindings" => %{}
      })

    result = Domain.check(doc)

    assert Enum.map(result["errors"], & &1["code"]) == [
             "unsupported_rule_operator",
             "invalid_domain",
             "invalid_field_order"
           ]

    assert {:error, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "an invalid rule definition does not hide another binding's unknown subject" do
    doc =
      Map.put(baseline(), "rules", %{
        "schema" => "selecto.data_rules.v1",
        "definitions" => %{
          "bad" => %{"version" => 1, "test" => %{"op" => "unsupported"}},
          "present" => %{"version" => 1, "test" => %{"op" => "presence.required"}}
        },
        "normalizers" => %{},
        "bindings" => %{
          "subject" => %{
            "subject" => %{"scope" => "candidate", "path" => ["absent"]},
            "rule" => %{"id" => "present", "version" => 1}
          }
        }
      })

    assert Enum.map(Domain.check(doc)["errors"], & &1["code"]) == [
             "invalid_data_rules_contract",
             "unsupported_rule_operator"
           ]

    assert {:error, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "write operation masks use the write compiler's admission" do
    doc =
      Map.put(baseline(), "writes", %{"fields" => %{"name" => %{"required_on" => ["delete"]}}})

    assert [
             %{
               "code" => "invalid_write_field_operation",
               "path" => ["writes", "fields", "name", "required_on"]
             }
           ] = Domain.check(doc)["errors"]

    assert {:error, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "loader error projection keeps fixed text and never reparses a depth refusal" do
    text = String.duplicate("[", 200_000)
    assert {:error, error} = Domain.load_json(text)
    assert error.code == :invalid_domain
    assert error.details.errors == [%{code: :domain_input_too_deep, path: []}]

    doc =
      put_in(baseline(), ["source", "columns", "name", "computed"], %{
        "kind" => "private_scalar_canary"
      })

    assert {:error, error} = Domain.load_json(Jason.encode!(doc))
    refute inspect(error) =~ "private_scalar_canary"
    assert Enum.all?(error.details.errors, &(Enum.sort(Map.keys(&1)) == [:code, :path]))
  end

  test "numeric version one includes JSON's equivalent floating representation" do
    doc =
      baseline()
      |> Map.put("schema_version", 1.0)
      |> put_in(["source", "fields"], ["id", "org_id", "name"])

    assert %{"valid" => true, "schema_version" => 1, "fingerprint" => nil} = Domain.check(doc)
    assert {:ok, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "non JSON terms are refused at their submitted location before normalization" do
    for value <- [self(), make_ref(), fn -> :ok end, %URI{}, {:tuple}] do
      result = Domain.check(put_in(baseline(), ["extensions"], %{"bad" => value}))
      assert [%{"code" => "invalid_domain", "path" => ["extensions", "bad"]}] = result["errors"]
    end
  end

  test "JSON identifier dictionaries never intern submitted names" do
    before = :erlang.system_info(:atom_count)

    for i <- 1..200 do
      doc = baseline() |> Map.put("extensions", %{"payload_#{i}" => "data_#{i}"})
      assert Domain.check(doc)["valid"]
    end

    assert :erlang.system_info(:atom_count) - before < 10
  end

  for file <- Path.wildcard(Path.expand("fixtures/domain_check/review/r_*.json", __DIR__)) do
    @review_document file |> File.read!() |> Jason.decode!()
    @review_name Path.basename(file)
    test "review top-level canonical rules #{Path.basename(file)}" do
      [finding] = Domain.check(@review_document)["errors"]

      expected_code =
        if @review_name == "r_text_pattern.json",
          do: "invalid_text_pattern",
          else:
            if(@review_name == "r_enum_bad.json",
              do: "unsupported_rule_operator",
              else: "invalid_data_rules_contract"
            )

      registry =
        if @review_name in ~w(r_bad_enforcement.json r_bad_operations.json r_bad_scope.json),
          do: "bindings",
          else: "definitions"

      id = if registry == "bindings", do: "b1", else: "d"
      assert finding["code"] == expected_code

      assert finding["path"] ==
               ["rules", registry, id] ++
                 if(@review_name == "r_enum_bad.json", do: ["test", "op"], else: [])

      assert {:error, _} = Domain.load_json(Jason.encode!(@review_document))
    end
  end

  test "nested tenant and canonical rule findings retain their complete domain path" do
    unresolved = rule_domain("candidate", ["name"], "absent")

    for {child, code, tail} <- [
          {Map.put(baseline(), "tenant_required", "x"), "invalid_tenant_context", []},
          {Map.put(baseline(), "rules", 5), "invalid_data_rules_contract", ["rules"]},
          {unresolved, "unresolved_rule_reference", ["rules", "bindings", "b1"]},
          {rule_domain("candidate", ["absent"]), "invalid_data_rules_contract",
           ["rules", "bindings", "b1", "subject", "path"]}
        ] do
      doc = nested_domain(child)
      assert [finding] = Domain.check(doc)["errors"]
      assert finding["code"] == code
      assert finding["path"] == ["writes", "relationships", "kids", "domain"] ++ tail
      assert {:error, _} = Domain.load_json(Jason.encode!(doc))
      assert {:error, _} = Domain.validate(doc)
      assert {:error, _} = Domain.validate(native(doc))
    end
  end

  test "input roots need declared columns but do not require write publication in either loader" do
    for {path, valid} <- [{["name"], true}, {["absent"], false}],
        doc <- [rule_domain("input", path)] do
      assert Domain.check(doc)["valid"] == valid
      assert match?({:ok, _}, Domain.load_json(Jason.encode!(doc))) == valid
      assert match?({:ok, _, _}, Domain.validate(doc)) == valid
      assert match?({:ok, _, _}, Domain.validate(native(doc))) == valid
    end
  end

  test "evidence and transaction subjects stay host owned in both loaders" do
    for scope <- ["evidence", "transaction"] do
      doc = rule_domain(scope, ["host_owned", "payload"])
      assert Domain.check(doc)["valid"]
      assert {:ok, _} = Domain.load_json(Jason.encode!(doc))
      assert {:ok, _, _} = Domain.validate(doc)
      assert {:ok, _, _} = Domain.validate(native(doc))
    end
  end

  test "numeric names use the loaded portable string form" do
    for {number, name} <- [{1000.0, "1000"}, {1.5, "1.5"}, {0.0, "0"}, {1000, "1000"}] do
      assert Domain.check(Map.put(baseline(), "name", number))["domain"] == name
    end
  end

  test "static adapter findings have a documented public API" do
    assert Domain.check_adapter_config(%{"adapter" => "sqlite"}) == []

    assert [%{"code" => "invalid_adapter", "severity" => "error"}] =
             Domain.check_adapter_config(%{"adapter" => "absent"})
  end

  test "field rule origin identifiers never share a map with collector state" do
    doc =
      put_in(baseline(), ["writes"], %{
        "fields" => %{
          "name" => %{
            "updatable" => true,
            "rules" => [%{"present" => true}]
          }
        }
      })

    assert {:ok, _, origins, [], locations} = Selecto.Rule.FieldRules.collect(doc)
    assert map_size(origins) > 0
    assert Enum.all?(Map.keys(origins), &is_binary/1)
    assert Enum.all?(Map.keys(locations), &is_binary/1)
  end

  test "join warnings index exact dotted and join-prefixed selection uses" do
    doc =
      Map.put(baseline(), "joins", Map.new(~w(a a.b c unused), &{&1, %{}}))
      |> Map.put("default_selected", ["a.b.id", "join.c.id", "unrelated"])

    assert Enum.map(Selecto.Domain.JsonAdmission.warnings(doc), & &1.path) == [
             ["joins", "unused"]
           ]
  end

  test "a long dotted selection is handled without materializing every prefix" do
    doc =
      Map.put(baseline(), "joins", %{"j" => %{}})
      |> Map.put("default_selected", [String.duplicate("x.", 32_000) <> "id"])

    assert [%{code: :unused_join, path: ["joins", "j"]}] =
             Selecto.Domain.JsonAdmission.warnings(doc)

    refute Domain.check(doc)["valid"]
    assert {:error, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "canonical normalizer conflicts and pattern compilation budgets use table codes" do
    doc = rule_domain("candidate", ["name"])

    normalizers = %{
      "lower" => %{
        "version" => 1,
        "steps" => [%{"op" => "text.lowercase", "profile" => "ascii_v1"}]
      },
      "upper" => %{
        "version" => 1,
        "steps" => [%{"op" => "text.uppercase", "profile" => "ascii_v1"}]
      }
    }

    binding = doc["rules"]["bindings"]["b1"]

    bindings =
      Map.new(normalizers, fn {id, _} ->
        {id, Map.put(binding, "normalizer", %{"id" => id, "version" => 1})}
      end)

    doc =
      doc
      |> put_in(["rules", "normalizers"], normalizers)
      |> put_in(["rules", "bindings"], bindings)

    assert [%{"code" => "invalid_data_rules_contract", "path" => ["rules"]}] =
             Domain.check(doc)["errors"]

    assert {:error, _} = Domain.load_json(Jason.encode!(doc))

    budget =
      rule_domain("candidate", ["name"])
      |> put_in(["rules", "definitions", "present", "test"], %{
        "op" => "text.pattern",
        "profile" => "ascii_v1",
        "match" => "full",
        "pattern" => "a{10000}"
      })

    assert [
             %{
               "code" => "invalid_data_rules_contract",
               "path" => ["rules", "definitions", "present"]
             }
           ] = Domain.check(budget)["errors"]

    assert {:error, _} = Domain.load_json(Jason.encode!(budget))
  end

  test "rule registry collection retains declaration order while collecting independent failures" do
    definitions =
      Map.new(["c", "a", "b"], &{&1, %{"version" => 0, "test" => %{"op" => "presence.required"}}})

    rules = %{
      "schema" => "selecto.data_rules.v1",
      "definitions" => definitions,
      "bindings" => %{},
      "normalizers" => %{}
    }

    assert {:error, errors} = Selecto.Rule.Contract.compile_rules(rules)

    assert Enum.map(errors, & &1.path) ==
             Enum.map(~w(a b c), &[:rules, :definitions, &1, :version])
  end

  test "all rereview authoring documents return wire results and agree with load" do
    files = Path.wildcard(Path.join(__DIR__, "fixtures/domain_check/rereview/*.json"))
    assert length(files) >= 60

    for file <- files do
      json = File.read!(file)
      result = Domain.check(json)
      assert is_boolean(result["valid"]), file
      assert result["valid"] == match?({:ok, _}, Domain.load_json(json)), file
    end
  end

  test "ordinary editor and declaration authoring mistakes use their admission row" do
    for {file, code, pointer} <- [
          {"editor_dup_field", "invalid_domain", "/editors/e/fields/1"},
          {"editor_readonly_required", "invalid_domain", "/editors/e/fields/0"},
          {"editor_boolean", "invalid_domain", "/editors/e/fields/0"},
          {"editor_control", "invalid_domain", "/editors/e/fields/0"},
          {"editor_actions", "invalid_domain", "/editors/e"},
          {"editor_rows", "invalid_domain", "/editors/e"},
          {"co_domain_not_map", "invalid_domain", "/co_domains/c"},
          {"co_domain_search", "invalid_domain", "/co_domains/c"},
          {"imports_bogus", "invalid_domain", "/imports"},
          {"action_selection", "invalid_domain", "/actions/a"},
          {"action_preconditions", "invalid_domain", "/actions/a"},
          {"filters_bad", "invalid_domain", "/filters/f"},
          {"ratio_measures_bad", "invalid_domain", ""},
          {"nested_scalar", "invalid_domain", "/writes/relationships/kids/domain"}
        ] do
      result = Domain.check(review_document(file))
      assert Enum.any?(result["errors"], &(&1["code"] == code and &1["pointer"] == pointer)), file

      if file == "nested_scalar", do: assert(length(result["errors"]) == 1)
    end
  end

  test "lowered contract failures retain every submitted sibling location without synthetic definitions" do
    for {rule, code} <- [
          {%{"multiple_of" => 0}, "invalid_data_rules_contract"},
          {%{"pattern" => "("}, "invalid_text_pattern"},
          {%{"one_of" => 5}, "invalid_data_rules_contract"},
          {%{"type" => "bogus"}, "invalid_data_rules_contract"}
        ],
        kind <- ["fields", "relationships", "inputs"] do
      spec = %{"rules" => [rule, Map.put(rule, "id", "second")], "insertable" => true}

      {document, prefix} =
        if kind == "inputs" do
          {%{
             "actions" => %{
               "a" => %{
                 "inputs" => %{"name" => Map.delete(spec, "insertable")},
                 "execution" => %{"operation" => "insert", "kind" => "write"}
               }
             }
           }, "/actions/a/inputs/name/rules/"}
        else
          {%{"writes" => %{kind => %{"name" => spec}}}, "/writes/#{kind}/name/rules/"}
        end

      result = Domain.check(Map.merge(baseline(), document))
      errors = Enum.filter(result["errors"], &(&1["code"] == code))

      assert Enum.map(errors, & &1["pointer"]) == [prefix <> "0", prefix <> "1"],
             inspect({kind, rule, result})

      refute Enum.any?(result["errors"], &String.starts_with?(&1["pointer"], "/rules/"))
    end
  end

  test "non-array semantic paths use the declaration; invalid array elements retain the element" do
    for {file, pointer} <- [
          {"subject_path_str", "/rules/bindings/b1"},
          {"compare_path_str", "/rules/definitions/cmp"},
          {"subject_empty_elem", "/rules/bindings/b1/subject/path/1"},
          {"compare_path_null_elem", "/rules/definitions/cmp/test/path/1"}
        ] do
      assert [%{"code" => "invalid_data_rules_contract", "pointer" => ^pointer}] =
               Domain.check(review_document(file))["errors"]
    end
  end

  test "non-event section shapes use the generic declaration row" do
    # domain-check-v1.md:100 defines invalid root/registry shapes; :158
    # reserves invalid_section_shape for events. Nested D composes at :80-83.
    for section <-
          ~w(operations required_filters experiences domain_dependencies capabilities functions
                      published_views source_relationships required_group_by) do
      assert [%{"code" => "invalid_domain", "pointer" => pointer}] =
               Domain.check(Map.put(baseline(), section, 5))["errors"]

      assert pointer == "/" <> section
    end

    assert [%{"code" => "invalid_section_shape", "pointer" => "/events"}] =
             Domain.check(Map.put(baseline(), "events", 5))["errors"]
  end

  test "malformed normalizer and validator identifiers refuse without stringifying containers" do
    for name <-
          ~w(normalize_object validator_name_object validator_number_key_object validator_length_key_object) do
      document = review_document(name)

      assert [%{"code" => "invalid_field_rules", "pointer" => "/writes/fields/name"}] =
               Domain.check(document)["errors"]

      assert {:error, _} = Domain.load_json(Jason.encode!(document))
    end
  end

  test "canonical column metadata refusals use the column declaration" do
    for {key, value} <- [{"choice_source", 5}, {"reference", 5}] do
      result = Domain.check(put_in(baseline(), ["source", "columns", "name", key], value))

      assert [%{"code" => "invalid_domain", "pointer" => "/source/columns/name"}] =
               result["errors"]
    end
  end

  test "cached diagnostic tokens preserve mixed UTF-16 order and pointer escaping" do
    errors =
      for token <- ["a/b", "a~b", "é", "𐀀", "", "10", 10, 2],
          do: %{code: :invalid_domain, path: [token]}

    rows = Selecto.Domain.Check.findings(errors, "error")

    assert Enum.map(rows, & &1["path"]) == [
             [2],
             [10],
             ["10"],
             ["a/b"],
             ["a~b"],
             ["é"],
             ["𐀀"],
             [""]
           ]

    assert Enum.map(rows, & &1["pointer"]) == [
             "/2",
             "/10",
             "/10",
             "/a~1b",
             "/a~0b",
             "/é",
             "/𐀀",
             "/"
           ]
  end

  defp review_document(name),
    do:
      Path.join(__DIR__, "fixtures/domain_check/rereview/#{name}.json")
      |> File.read!()
      |> Jason.decode!()

  defp rule_domain(scope, path, reference \\ "present") do
    Map.put(baseline(), "rules", %{
      "schema" => "selecto.data_rules.v1",
      "definitions" => %{"present" => %{"version" => 1, "test" => %{"op" => "presence.required"}}},
      "normalizers" => %{},
      "bindings" => %{
        "b1" => %{
          "subject" => %{"scope" => scope, "path" => path},
          "rule" => %{"id" => reference, "version" => 1}
        }
      }
    })
  end

  defp nested_domain(child),
    do:
      Map.put(baseline(), "writes", %{
        "relationships" => %{"kids" => %{"domain" => child}}
      })

  # Only fixed synthetic fixture syntax is converted; production input never interns keys.
  defp native(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {Selecto.Identifier.to_atom!(k), native(v)} end)

  defp native(value) when is_list(value), do: Enum.map(value, &native/1)
  defp native(value), do: value
end
