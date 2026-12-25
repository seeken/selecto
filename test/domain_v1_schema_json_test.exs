defmodule Selecto.DomainV1SchemaJsonTest do
  use ExUnit.Case, async: true

  @repo_root Path.expand("..", __DIR__)
  @schema_path Path.join(@repo_root, "docs/schemas/domain.v1.schema.json")
  @doc_path Path.join(@repo_root, "docs/domain_schema_v1.md")

  @fixture_domains [
    {"test/fixtures/adversarial_joins_v1.json", ["domain"]},
    {"test/fixtures/compose_withheld.json", ["base"]},
    {"test/fixtures/path_aliases.json", ["domain"]},
    {"test/fixtures/record_editor_pure_v1.json", ["domain"]}
  ]

  defp load_schema do
    @schema_path
    |> File.read!()
    |> JSON.decode!()
  end

  defp ref_schema(root, %{"$ref" => "#/$defs/" <> name}) do
    Map.fetch!(root["$defs"], name)
  end

  defp ref_schema(_root, node), do: node

  defp collect_property_keys(root, node) when is_map(node) do
    node = ref_schema(root, node)

    direct =
      case node["properties"] do
        props when is_map(props) -> MapSet.new(Map.keys(props))
        _ -> MapSet.new()
      end

    combined =
      for key <- ["allOf", "anyOf", "oneOf"],
          branch <- Map.get(node, key, []),
          is_map(branch),
          reduce: direct do
        acc -> MapSet.union(acc, collect_property_keys(root, branch))
      end

    combined
  end

  defp collect_property_keys(_root, _node), do: MapSet.new()

  defp extract_doc_json_domains do
    content = File.read!(@doc_path)

    ~r/```json\n(.*?)\n```/s
    |> Regex.scan(content, capture: :all_but_first)
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {[raw], idx} ->
      case JSON.decode(raw) do
        {:ok, %{"source" => _, "schemas" => _} = domain} ->
          [{"docs/domain_schema_v1.md#json-#{idx}", domain}]

        _ ->
          []
      end
    end)
  end

  defp load_fixture_domains do
    Enum.map(@fixture_domains, fn {rel_path, key_path} ->
      data =
        @repo_root
        |> Path.join(rel_path)
        |> File.read!()
        |> JSON.decode!()

      {rel_path, get_in(data, key_path)}
    end)
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify_keys(v)} end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(other), do: other

  defp load_example_domains do
    if Code.ensure_loaded?(Selecto.Domain.Examples) do
      [
        {"Selecto.Domain.Examples.work_items/0",
         stringify_keys(Selecto.Domain.Examples.work_items())},
        {"Selecto.Domain.Examples.camp_registrations/0",
         stringify_keys(Selecto.Domain.Examples.camp_registrations())}
      ]
    else
      []
    end
  end

  defp assert_keys_subset!(map, allowed, label, path) when is_map(map) do
    unknown =
      map
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    assert unknown == [],
           "#{label} at #{path} has keys not in domain.v1.schema.json: #{inspect(unknown)}"
  end

  defp check_joins(root, joins, label, path) when is_map(joins) do
    join_keys = collect_property_keys(root, root["$defs"]["join"])

    for {join_id, join_spec} <- joins, is_map(join_spec) do
      entry_path = "#{path}.#{join_id}"
      assert_keys_subset!(join_spec, join_keys, label, entry_path)

      if is_map(join_spec["joins"]),
        do: check_joins(root, join_spec["joins"], label, "#{entry_path}.joins")
    end
  end

  defp check_joins(_root, _joins, _label, _path), do: :ok

  defp check_relation(root, relation, is_root?, label, path) when is_map(relation) do
    rel_keys =
      if is_root? do
        collect_property_keys(root, root["properties"]["source"])
      else
        collect_property_keys(root, root["$defs"]["relation"])
      end

    assert_keys_subset!(relation, rel_keys, label, path)

    if not is_root? do
      refute Map.has_key?(relation, "fts5_index"),
             "#{label} at #{path} must not declare fts5_index on a non-root schema"
    end

    col_keys = collect_property_keys(root, root["$defs"]["column"])

    for {col_id, col_spec} <- Map.get(relation, "columns", %{}), is_map(col_spec) do
      assert_keys_subset!(col_spec, col_keys, label, "#{path}.columns.#{col_id}")
    end

    assoc_keys = collect_property_keys(root, root["$defs"]["association"])

    through_keys =
      collect_property_keys(root, root["$defs"]["association"]["properties"]["through"])

    for {assoc_id, assoc_spec} <- Map.get(relation, "associations", %{}), is_map(assoc_spec) do
      assoc_path = "#{path}.associations.#{assoc_id}"
      assert_keys_subset!(assoc_spec, assoc_keys, label, assoc_path)

      if is_map(assoc_spec["through"]) do
        assert_keys_subset!(assoc_spec["through"], through_keys, label, "#{assoc_path}.through")
      end
    end
  end

  defp check_writes(root, writes, label, path) when is_map(writes) do
    writes_def = root["$defs"]["writes"]
    assert_keys_subset!(writes, collect_property_keys(root, writes_def), label, path)

    op_keys =
      collect_property_keys(root, writes_def["properties"]["operations"]["additionalProperties"])

    for {op_id, op_spec} <- Map.get(writes, "operations", %{}), is_map(op_spec) do
      assert_keys_subset!(op_spec, op_keys, label, "#{path}.operations.#{op_id}")

      refute Map.has_key?(op_spec, "cardinality"),
             "#{label} at #{path}.operations.#{op_id} must use expected_cardinality, not cardinality"
    end

    field_keys = collect_property_keys(root, root["$defs"]["writeField"])

    for {field_id, field_spec} <- Map.get(writes, "fields", %{}), is_map(field_spec) do
      assert_keys_subset!(field_spec, field_keys, label, "#{path}.fields.#{field_id}")
    end

    scope_keys = collect_property_keys(root, root["$defs"]["writeScope"])
    tenant_keys = collect_property_keys(root, root["$defs"]["writeScope"]["properties"]["tenant"])

    for scope_key <- ["scope", "scopes"] do
      if is_map(writes[scope_key]) do
        assert_keys_subset!(writes[scope_key], scope_keys, label, "#{path}.#{scope_key}")

        if is_map(writes[scope_key]["tenant"]) do
          assert_keys_subset!(
            writes[scope_key]["tenant"],
            tenant_keys,
            label,
            "#{path}.#{scope_key}.tenant"
          )
        end
      end
    end

    rel_keys = collect_property_keys(root, root["$defs"]["writeRelationship"])

    for {rel_id, rel_spec} <- Map.get(writes, "relationships", %{}), is_map(rel_spec) do
      assert_keys_subset!(rel_spec, rel_keys, label, "#{path}.relationships.#{rel_id}")
    end
  end

  defp check_writes(_root, _writes, _label, _path), do: :ok

  defp check_actions(root, actions, label, path) when is_map(actions) do
    action_def = root["$defs"]["action"]
    action_keys = collect_property_keys(root, action_def)
    exec_keys = collect_property_keys(root, action_def["properties"]["execution"])
    sel_keys = collect_property_keys(root, action_def["properties"]["selection"])

    for {action_id, action_spec} <- actions, is_map(action_spec) do
      action_path = "#{path}.#{action_id}"
      assert_keys_subset!(action_spec, action_keys, label, action_path)

      if is_map(action_spec["execution"]) do
        assert_keys_subset!(
          action_spec["execution"],
          exec_keys,
          label,
          "#{action_path}.execution"
        )
      end

      if is_map(action_spec["selection"]) do
        assert_keys_subset!(action_spec["selection"], sel_keys, label, "#{action_path}.selection")
      end
    end
  end

  defp check_actions(_root, _actions, _label, _path), do: :ok

  defp check_domain(root, domain, label) do
    top_keys = collect_property_keys(root, root)
    assert_keys_subset!(domain, top_keys, label, "$")

    assert is_map(domain["source"]), "#{label} missing source"
    assert is_map(domain["schemas"]), "#{label} missing schemas"

    check_relation(root, domain["source"], true, label, "$.source")

    for {schema_id, relation} <- domain["schemas"], is_map(relation) do
      check_relation(root, relation, false, label, "$.schemas.#{schema_id}")
    end

    check_joins(root, domain["joins"], label, "$.joins")
    check_writes(root, domain["writes"], label, "$.writes")
    check_actions(root, domain["actions"], label, "$.actions")
  end

  test "domain.v1.schema.json declares expected_cardinality and source.fts5_index" do
    schema = load_schema()
    top_keys = collect_property_keys(schema, schema)
    source_keys = collect_property_keys(schema, schema["properties"]["source"])

    op_keys =
      collect_property_keys(
        schema,
        schema["$defs"]["writes"]["properties"]["operations"]["additionalProperties"]
      )

    refute MapSet.member?(top_keys, "fts5_index")
    assert MapSet.member?(source_keys, "fts5_index")
    assert MapSet.member?(op_keys, "expected_cardinality")
    refute MapSet.member?(op_keys, "cardinality")

    if Code.ensure_loaded?(Selecto.Domain.JsonV1) do
      for key <- Selecto.Domain.JsonV1.tables().top_level do
        assert MapSet.member?(top_keys, key),
               "top-level runtime key #{inspect(key)} missing from domain.v1.schema.json"
      end
    end
  end

  test "doc JSON examples and test fixture domains match domain.v1.schema.json key names" do
    schema = load_schema()
    domains = extract_doc_json_domains() ++ load_fixture_domains() ++ load_example_domains()

    assert length(domains) >= 5

    for {label, domain} <- domains do
      check_domain(schema, domain, label)
    end
  end
end
