defmodule Selecto.Domain.Check do
  @moduledoc false
  require Logger
  alias Selecto.Domain
  alias Selecto.Domain.Check.TenantPaths
  alias Selecto.Domain.Check.UnknownKeys
  alias Selecto.Domain.JsonAdmission
  alias Selecto.Domain.JsonInput
  alias Selecto.Domain.JsonV1
  alias Selecto.Domain.SchemaV2
  alias Selecto.Domain.V3

  @codes ~w(
    conflicting_write_scope invalid_expected_cardinality invalid_relationship_bounds fts5_index_not_root db_context_required domain_fingerprint_mismatch domain_fingerprint_unrepresentable domain_input_too_deep
    domain_input_too_large domain_schema_deprecated domain_string_too_long event_item_on_non_list field_not_public
    fields_removed foreign_key_tenant_scope_undeclared invalid_action_confirmation invalid_adapter invalid_catalog invalid_columns
    invalid_data_rules_contract invalid_db_context invalid_domain invalid_event_additional_fields invalid_event_data_contract
    invalid_event_enum invalid_event_field_id invalid_event_field_option invalid_event_field_spec invalid_event_id
    invalid_event_schema_version invalid_event_spec invalid_field_order invalid_field_rules invalid_host_bound_field
    invalid_host_bound_fields invalid_identifier invalid_join_conditions invalid_query_library invalid_query_member
    invalid_query_segment_group invalid_readonly invalid_related_value_rule invalid_relationship_ownership invalid_row_revision invalid_rule_version
    invalid_schema_version invalid_section_shape invalid_segment_parameter invalid_source_kind invalid_tenant
    invalid_tenant_context invalid_tenant_field invalid_tenant_pin invalid_tenant_pins invalid_tenant_satisfied_by
    invalid_tenant_write_field invalid_text_pattern invalid_unique_key invalid_unique_keys invalid_write_field_operation
    invalid_write_field_option join_table_unfiltered missing_field_description owner_key_compare_undeclared owner_key_types_differ query_definition_not_found query_field_not_found query_projection_cycle
    query_segment_cycle rule_never_applies shared_to_tenant tenant_field_removed tenant_undeclared unknown_association unknown_domain_key
    unknown_field unknown_rule_option unknown_tenant_key unresolved_rule_reference unsupported_event_field_type
    unsupported_feature unsupported_rule_operator unused_join unused_schema write_field_not_found
    writes_scope_tenant_removed
  )a

  # A conservative inventory includes diagnostics from adjacent native APIs too.
  # Declaration-shape refusals use the generic invalid_domain admission row
  # (domain-check-v1.md:100); specific table rows are handled below first.
  @declaration_codes ~w(
    not_version_1 invalid_required_filter
    action_capability_not_found action_event_not_found action_execution_set_mismatch action_missing_transition
    action_precondition_field_not_found action_transition_edge_not_found action_transition_field_not_found action_transition_missing_required_keys
    ambiguous_domain_keys blank capability_empty_operations capability_missing_operations
    choice_source_redacted_field co_domain_redacted_field
    choice_source_capability_not_found choice_source_missing_required_keys choice_source_not_found choice_source_relationship_not_found
    configuration_error declared_fingerprint_dropped duplicate_import_header_alias duplicate_import_key_field
    duplicate_import_option duplicate_join_alias duplicate_write_field_id duplicate_write_operation_id
    duplicate_write_relationship_id equal_to_excluded excluded forbidden
    host_bound_field host_bound_upsert_unsupported import_action_input_not_found import_action_not_found
    import_field_not_found import_field_not_write_enabled import_key_field_not_found incompatible_contract_version
    incomplete_consumer_target incompatible_type invalid_choice_source_caption_source invalid_choice_source_description_source invalid_choice_source_domain
    invalid_choice_source_filter_expression invalid_choice_source_filter_operands invalid_choice_source_filter_operator invalid_choice_source_filter_path
    invalid_choice_source_label_field invalid_choice_source_presentation_cardinality invalid_choice_source_presentation_control invalid_choice_source_presentation_mode
    invalid_choice_source_source_path invalid_choice_source_value_field invalid_choice_source_value_source invalid_co_domain_domain
    invalid_co_domain_id invalid_co_domain_projection invalid_co_domain_view invalid_collection_count
    invalid_contract_value invalid_detail_action_capability invalid_domain_id invalid_editor_collection_id
    invalid_editor_id invalid_field_reference_caption_source invalid_field_reference_value_source invalid_filter_capability
    invalid_function_capability invalid_import_action_id invalid_import_action_input_id invalid_import_field_id
    invalid_import_key_set_id invalid_join_alias invalid_operand invalid_published_view_capability
    invalid_registry invalid_registry_context invalid_registry_result invalid_resolver
    invalid_resolver_result invalid_runtime_domain invalid_source_relationship_capability invalid_source_relationship_filter_expression
    invalid_source_relationship_filter_operands invalid_source_relationship_filter_operator invalid_source_relationship_filter_path invalid_source_relationship_target_domain
    invalid_source_relationship_target_field invalid_static_filter_expression invalid_text_length missing_features
    missing_field missing_filter missing_query_member negated_rule_matched
    nested_identity_required nested_omission_policy_required nested_read_bounds_required normalizer_error
    normalizer_profile normalizer_type not_equal not_included
    not_integer not_multiple not_version_ null
    null_values_foreign_key numeric_bound numeric_range offline_nested_controls_required
    optimistic_lock_field_not_found pattern_mismatch projection_sections proposed_sections
    read_only_relationship_mutation record_editor_not_found record_editor_target_not_required related_value_comparison
    required required_import_action_input_missing resolver_required row_revision_upsert_unsupported
    shared_relationship_target_mutation temporal_comparison tenant_scope_field_not_found text_mismatch
    transition_field_not_found unsafe_write_fragment unsupported_json_filter_shape validation
    validation_error write_capability_missing computed_owner_key_read_only computed_predicate_cycle
    computed_predicate_not_boolean domain_composition_collision domain_migration_ambiguous duplicate_collection_value
    duplicate_composition_path_id duplicate_editor_collection duplicate_editor_field duplicate_import_key_set_id
    duplicate_values_foreign_key duplicate_write_authoring editor_action_not_found editor_collection_not_many
    editor_readonly_required event_stream_execution_has_write_keys field_choice_source_not_bound field_choice_source_not_found
    field_not_found field_reference_caption_field_not_found field_reference_choice_source_not_found foreign_key_field_not_found
    invalid_action_capability invalid_action_eligibility_field invalid_action_execution invalid_action_execution_kind
    invalid_action_execution_operation invalid_action_execution_set invalid_action_id invalid_action_input_id
    invalid_action_input_required invalid_action_possible_events invalid_action_precondition invalid_action_precondition_comparator
    invalid_action_precondition_field invalid_action_precondition_value invalid_action_preconditions invalid_action_selection
    invalid_action_transition invalid_action_transition_field invalid_action_transition_state invalid_association_join_strategy
    invalid_association_mutation_mode invalid_capability_id invalid_capability_operation invalid_capability_operations
    invalid_choice_source_capability invalid_choice_source_constraint_policy invalid_choice_source_constraint_policy_key invalid_choice_source_constraint_policy_mode
    invalid_choice_source_filters invalid_choice_source_id invalid_choice_source_order_by invalid_choice_source_order_by_direction
    invalid_choice_source_order_by_entry invalid_choice_source_presentation invalid_choice_source_relationship invalid_co_domain
    invalid_co_domain_field invalid_co_domain_parameters invalid_co_domain_reference invalid_co_domain_result
    invalid_co_domain_result_field invalid_co_domain_search invalid_co_domain_search_configuration invalid_co_domain_search_mode
    invalid_co_domain_search_rank invalid_co_domain_shape invalid_collection_item invalid_collection_sum
    invalid_consumer_feature_scope invalid_consumer_registry_id invalid_detail_action_id invalid_domain_contract
    invalid_domain_dependency invalid_domain_dependency_identifier invalid_domain_dependency_reference invalid_domain_dependency_reference_list
    invalid_domain_dependency_string invalid_domain_dependency_uses invalid_domain_overlay invalid_editor_action
    invalid_editor_actions invalid_editor_boolean invalid_editor_collection invalid_editor_collection_field
    invalid_editor_collection_fields invalid_editor_collection_limit invalid_editor_collection_order invalid_editor_collections
    invalid_editor_control invalid_editor_option invalid_editor_options invalid_editor_rows
    invalid_editor_string invalid_event_stream_aggregate invalid_event_stream_bounded_context invalid_event_stream_consistency
    invalid_event_stream_id invalid_field_choice_source invalid_field_reference invalid_field_reference_caption_field
    invalid_field_reference_choice_source invalid_filter_choice_description invalid_filter_config invalid_filter_field
    invalid_filter_id invalid_filter_type invalid_foreign_key_constraint invalid_foreign_key_reference
    invalid_foreign_key_required invalid_foreign_key_source invalid_foreign_key_tenant_field invalid_foreign_keys
    invalid_fts5_index invalid_function_allowed_in invalid_function_arg_name invalid_function_arg_source
    invalid_function_arg_spec invalid_function_args invalid_function_call_site invalid_function_id
    invalid_function_kind invalid_function_returns invalid_function_spec invalid_function_sql_name
    invalid_import_action_input_spec invalid_import_action_inputs invalid_import_action_spec invalid_import_actions
    invalid_import_boolean invalid_import_contract_version invalid_import_default_decision invalid_import_enabled
    invalid_import_enum_list invalid_import_field_policy invalid_import_field_spec invalid_import_fields
    invalid_import_header_alias invalid_import_header_aliases invalid_import_idempotency invalid_import_key_fields
    invalid_import_key_set invalid_import_key_sets invalid_import_label invalid_import_option
    invalid_import_trusted_provider invalid_link_delta_ownership invalid_normalized_domain invalid_operation
    invalid_optimistic_lock invalid_options_request_target invalid_pattern invalid_published_surface_reference
    invalid_published_surface_result_type invalid_published_view_column invalid_published_view_columns invalid_published_view_database_name
    invalid_published_view_id invalid_published_view_index invalid_published_view_index_columns invalid_published_view_index_option
    invalid_published_view_indexes invalid_published_view_kind invalid_published_view_query invalid_published_view_refresh
    invalid_published_view_spec invalid_query invalid_query_function_id invalid_query_group_wrapper
    invalid_query_order_direction invalid_ratio_measure invalid_record_editor_navigation invalid_record_editor_payload
    invalid_record_editor_size invalid_record_editor_title invalid_related_value_type invalid_relation_source
    invalid_relation_values invalid_relation_values_row invalid_relationship_cardinality_mode invalid_root_values
    invalid_source_relationship invalid_source_relationship_filters invalid_source_relationship_id invalid_source_relationship_source_field
    invalid_source_relationship_source_path invalid_source_relationship_virtual_join invalid_source_relationship_virtual_join_entry invalid_source_relationship_virtual_join_required
    invalid_source_relationship_virtual_join_source_field invalid_source_relationship_virtual_join_working_field invalid_sum_value invalid_temporal_value
    invalid_tenant_required invalid_tenant_scope invalid_transition_field invalid_transition_state
    invalid_transition_targets invalid_type invalid_write_cardinality invalid_write_operation
    invalid_write_operation_fields invalid_write_relationship invalid_write_relationship_operation invalid_write_relationship_option
    missing_column missing_table missing_contract missing_detail_action_module missing_foreign_key_reference
    missing_function_arg_type missing_import_trusted_provider missing_object_key missing_provider_contract
    missing_related_value missing_sum_field missing_unique_field missing_write_relationship_policy
    provider_fingerprint_changed query_function_arg_count_mismatch query_function_call_site_not_allowed query_function_not_found
    rule_evaluation_error schema_version_inferred source_relationship_missing_required_keys source_relationship_not_found
    source_relationship_source_field_not_found source_relationship_virtual_join_missing_required_keys source_relationship_virtual_join_working_field_not_found unknown_co_domain_key
    unknown_domain_dependency_key unknown_foreign_key_tenant_field unknown_import_property unknown_object_key
    unknown_sections unknown_write_operation unsatisfied_required_filter unsupported_consumer_projection
    unsupported_nested_extensions unsupported_rule unsupported_schema_version write_operation_field_not_found
    write_policy_missing
  )a

  @rule_shape_codes ~w(
    conflicting_rule_bounds duplicate_rule_id invalid_logical_rule invalid_membership_rule
    invalid_native_constraint invalid_normalizer invalid_normalizer_profile invalid_normalizer_steps
    invalid_number_literal invalid_numeric_factor invalid_numeric_range invalid_object_shape_rule
    invalid_path_test_rule invalid_rule_bound invalid_rule_bounds invalid_rule_entry
    invalid_rule_enum invalid_rule_id invalid_rule_length_unit invalid_rule_message
    invalid_rule_operations invalid_rule_projection invalid_rule_reference invalid_rule_subject
    invalid_rules_input invalid_temporal_comparison_rule invalid_text_rule invalid_type_rule
    invalid_unique_rule invalid_value_rule missing_rule_action missing_rule_bound
    rule_depth_exceeded rule_subject_type_mismatch
  )a

  @catalog Path.expand("../../../priv/domain_check_diagnostics.v1.json", __DIR__)
  @external_resource @catalog
  @diagnostics @catalog |> File.read!() |> Jason.decode!()

  @no_tenant "No table of this domain declares a tenant column, so its tenant paths were not checked."

  def check(input, opts \\ []) do
    if v3_input?(input) do
      result = V3.Check.check_json(input)

      if Keyword.has_key?(opts, :adapter_config) do
        adapter = adapter_errors(opts[:adapter_config])
        valid = result["valid"] and adapter == []

        result
        |> Map.put("valid", valid)
        |> Map.put("adapter_errors", findings(adapter, "error"))
      else
        result
      end
    else
      check_v1_v2(input, opts)
    end
  end

  defp v3_input?(input) when is_map(input), do: V3.Check.version_3?(input)

  defp v3_input?(input) when is_binary(input) do
    case :json.decode(input) do
      doc when is_map(doc) -> V3.Check.version_3?(doc)
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp v3_input?(_), do: false

  defp check_v1_v2(input, opts) do
    {document, errors, warnings} =
      case collect(input, :portable) do
        {:ok, document, _, warnings} -> {document, [], warnings}
        {:error, errors, document, warnings} -> {document, errors, warnings}
      end

    adapter =
      if Keyword.has_key?(opts, :adapter_config),
        do: adapter_errors(opts[:adapter_config]),
        else: []

    valid = errors == [] and adapter == []

    result = %{
      "valid" => valid,
      "domain" => domain_name(document),
      "schema_version" => if(is_map(document), do: JsonAdmission.version(document)),
      "errors" => findings(errors, "error"),
      "warnings" => findings(warnings ++ advice(document), "warning")
    }

    result = if no_tenant?(document), do: Map.put(result, "notes", [@no_tenant]), else: result

    result =
      if Keyword.has_key?(opts, :adapter_config),
        do: Map.put(result, "adapter_errors", findings(adapter, "error")),
        else: result

    if valid,
      do:
        Map.put(
          result,
          "fingerprint",
          if(JsonAdmission.version(document) == 2, do: SchemaV2.fingerprint(document))
        ),
      else: result
  end

  # A note changes neither `valid` nor an exit status.
  defp no_tenant?(document),
    do: is_map(document) and document |> TenantPaths.domains() |> TenantPaths.no_tenant?()

  # Only the check asks for this advice; a domain loads without it.
  defp advice(document) when is_map(document) do
    domains = TenantPaths.domains(document)
    Enum.reject(TenantPaths.findings(domains), & &1.refused?) ++ UnknownKeys.warnings(domains)
  end

  defp advice(_document), do: []

  # This is the sole authored-JSON load path. Both callers consume its errors;
  # the check projection changes only diagnostic text, ordering and warnings.
  def collect(input, projection \\ :native) do
    case JsonInput.read(input) do
      # The database schema of a publication is not a part of the domain.
      {:ok, %{"database_schema" => _} = document} when not is_struct(document) ->
        document |> Map.delete("database_schema") |> collect_document(projection)

      {:ok, document} ->
        collect_document(document, projection)

      {:error, errors} ->
        {:error, errors, nil, []}
    end
  end

  defp collect_document(document, projection) do
    {nested_errors, nested_warnings} = nested(document, projection)
    # Only the whole document shows which nested domains are owned children.
    refused = TenantPaths.document_errors(document)
    nested_errors = refused ++ nested_errors

    case guard_document(document, &collect_local/1) do
      {:ok, doc, normalized, warnings} when nested_errors == [] ->
        {:ok, doc, normalized, warnings ++ nested_warnings}

      {:ok, doc, _, warnings} ->
        {:error, nested_errors, doc, warnings ++ nested_warnings}

      {:error, errors, doc, warnings} ->
        others = project_errors(errors, projection) ++ (nested_errors -- refused)

        {:error, TenantPaths.first(refused, others, document), doc, warnings ++ nested_warnings}
    end
  end

  @doc false
  def guard_document(document, collector) do
    collector.(document)
  rescue
    exception -> {:error, unexpected_errors(exception, __STACKTRACE__), document, []}
  end

  @doc false
  def unexpected_errors(exception, stacktrace) do
    # Log only the exception class and code site, never exception text, arguments
    # or submitted content. CI/fuzzing enables this flag to expose every fallback.
    site =
      case Enum.find(stacktrace, fn {module, _, _, _} ->
             String.starts_with?(Atom.to_string(module), "Elixir.Selecto")
           end) do
        {module, function, arity, _} ->
          {module, function, if(is_list(arity), do: length(arity), else: arity)}

        _ ->
          :unknown
      end

    Logger.error(
      "domain document validation rescue: #{inspect(exception.__struct__)} at #{inspect(site)}"
    )

    if System.get_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE") == "1",
      do: reraise(exception, stacktrace)

    [%{code: :invalid_domain, path: []}]
  end

  defp collect_local(document) do
    version = JsonAdmission.version(document)

    key_errors = JsonV1.errors(document, version)

    errors =
      JsonAdmission.errors(document) ++
        key_errors ++
        Selecto.Domain.Contract.Relations.raw_json_errors(document)

    warnings = JsonAdmission.warnings(document)
    # Schema-2 shape errors suppress conversion, while all raw independent
    # declarations above are still evaluated.
    shape = if version == 2, do: SchemaV2.validate(document), else: []

    if shape == [] and not is_nil(version) and root_ready?(document) and
         JsonAdmission.constructible?(document) do
      execution =
        if version == 2,
          do: SchemaV2.to_version_1(document),
          else: Map.put(document, "schema_version", 1)

      # Omitted authored registries use empty defaults; native authoring keeps
      # its existing required-section diagnostics.
      execution = Map.put_new(execution, "schemas", %{})

      execution = Selecto.Domain.JsonRuntime.function_declarations(execution)

      case Domain.validate_json_contract(validation_form(execution, version)) do
        {:ok, normalized, diagnostics} ->
          errors = errors ++ contract_errors(diagnostics.errors, document, key_errors)

          if errors == [] do
            runtime_errors = runtime_errors(document)

            if runtime_errors == [],
              do: {:ok, document, normalized, warnings},
              else: {:error, runtime_errors, document, warnings}
          else
            {:error, errors, document, warnings}
          end

        {:error, diagnostics} ->
          {:error, errors ++ contract_errors(diagnostics.errors, document, key_errors), document,
           warnings}
      end
    else
      independent = independent_errors(document)
      {:error, errors ++ independent, document, warnings}
    end
  end

  defp independent_errors(document) do
    rules =
      case Map.fetch(document, "rules") do
        :error ->
          []

        {:ok, nil} ->
          [%{code: :invalid_data_rules_contract, path: [:rules]}]

        {:ok, rules} ->
          case Selecto.Rule.Contract.compile_rules(rules, diagnostics: :portable) do
            {:ok, _} -> []
            {:error, errors} -> errors
          end
      end

    events =
      if Map.has_key?(document, "events"),
        do: Selecto.Domain.Contract.Events.validate([], document["events"]),
        else: []

    rules ++ events
  end

  defp nested(document, projection, prefix \\ [], findings \\ {[], []}) do
    JsonAdmission.object(JsonAdmission.object(document["writes"])["relationships"])
    |> Enum.reduce(findings, fn {name, spec}, {errors, warnings} = acc ->
      case Map.fetch(JsonAdmission.object(spec), "domain") do
        {:ok, domain} ->
          prefix = ["domain", name, "relationships", "writes" | prefix]

          {de, dw} =
            case nested_local(domain) do
              {:ok, _, _, warnings} -> {[], warnings}
              {:error, errors, _, warnings} -> {project_errors(errors, projection), warnings}
            end

          prepend = fn rows, acc ->
            Enum.reduce(rows, acc, fn row, acc ->
              [Map.put(row, :path, Enum.reverse(prefix, Map.get(row, :path, []))) | acc]
            end)
          end

          acc = {prepend.(de, errors), prepend.(dw, warnings)}
          if is_map(domain), do: nested(domain, projection, prefix, acc), else: acc

        _ ->
          acc
      end
    end)
  end

  # The root input walk has already bounded and admitted every nested value.
  defp nested_local(domain) when is_map(domain), do: guard_document(domain, &collect_local/1)
  defp nested_local(_), do: {:error, [%{code: :invalid_domain, path: []}], nil, []}

  # The v2 portable ordering tuple is represented by a JSON array. Convert
  # only that syntax for contract validation; identity uses the authored bytes.
  defp validation_form(%{"query_library" => %{"orderings" => orderings} = library} = doc, 2)
       when is_map(orderings) do
    orderings =
      Map.new(orderings, fn {id, spec} ->
        value =
          if is_map(spec) and is_list(spec["order_by"]) do
            Map.update!(spec, "order_by", fn entries ->
              Enum.map(entries, fn
                [field, direction]
                when direction in ~w(asc desc asc_nulls_first asc_nulls_last desc_nulls_first desc_nulls_last) ->
                  {field, direction}

                entry ->
                  entry
              end)
            end)
          else
            spec
          end

        {id, value}
      end)

    Map.put(doc, "query_library", Map.put(library, "orderings", orderings))
  end

  defp validation_form(doc, _version), do: doc

  defp query_library_field_path([:query_library, registry, _id, member | _] = path)
       when registry in [:projections, :orderings, :segments] and
              member in [:fields, :associations, :order_by, :filters],
       do: Enum.take(path, 4)

  defp query_library_field_path(path), do: path

  defp runtime_errors(document) do
    domain = Selecto.Domain.JsonRuntime.from_document(document)

    for {:functions_invalid, {id, message}} <-
          Selecto.DomainValidator.validate_functions([], domain),
        do: %{code: :invalid_function_spec, path: [:functions, id], message: message}
  rescue
    error in Selecto.Error ->
      [%{code: :invalid_domain, path: Map.get(error.details || %{}, :path, [])}]
  end

  defp root_ready?(doc) do
    is_map(doc["source"]) and
      Enum.all?(~w(schemas joins writes actions), &(not Map.has_key?(doc, &1) or is_map(doc[&1])))
  end

  # A refused relation's unknown keys already prevent its construction. Do
  # not add a constructor-only missing primary-key error for that relation.
  defp contract_errors(errors, document, key_errors) do
    unknown =
      key_errors
      |> Enum.filter(&(&1.reason == :unknown_domain_key))
      |> MapSet.new(& &1.path)

    errors
    |> Enum.map(fn
      %{code: :invalid_write_relationship_option, path: [:writes, :relationships, name, :domain]} =
          error ->
        # A paired write contract is independently refused at its relationship;
        # the nested collector still reports the scalar child at /domain.
        spec =
          JsonAdmission.object(
            JsonAdmission.object(JsonAdmission.object(document["writes"])["relationships"])[name]
          )

        if is_map(spec["write"]),
          do: %{error | path: [:writes, :relationships, name]},
          else: error

      error ->
        error
    end)
    |> Enum.reject(fn error ->
      error.code == :missing_required_keys and Map.get(error, :keys) == [:primary_key] and
        MapSet.member?(unknown, Map.get(error, :path))
    end)
    |> Kernel.++(
      if Map.has_key?(document, "rules") and is_nil(document["rules"]),
        do: [%{code: :invalid_data_rules_contract, path: [:rules]}],
        else: []
    )
  end

  defp domain_name(nil), do: nil

  defp domain_name(doc) do
    value = doc["name"]

    cond do
      is_integer(value) -> Integer.to_string(value)
      is_float(value) -> SchemaV2.jcs(value)
      is_binary(value) or is_boolean(value) -> to_string(value)
      true -> nil
    end
  end

  defp project_errors(errors, :native), do: errors
  defp project_errors(errors, :portable), do: translate(errors)

  defp translate(errors), do: Enum.flat_map(errors, &translate_error/1)

  @doc false
  def translate_error(%{reason: :unknown_domain_key, path: path, keys: keys}) do
    Enum.map(keys, &%{code: :unknown_domain_key, path: path ++ [&1]})
  end

  def translate_error(%{
        code: :invalid_domain,
        path: [:writes, :scope, :tenant, :required] = path,
        message: message
      }) do
    [%{code: :invalid_domain, path: path, advice: message}]
  end

  def translate_error(%{code: code} = error) do
    path = Map.get(error, :path, [])
    legacy = Map.get(error, :legacy_code, code)
    code = if code == :invalid_domain, do: Map.get(error, :reason, code), else: code

    {code, path} =
      case code do
        :invalid_join_conditions ->
          {:invalid_join_conditions,
           Enum.take_while(path, &(&1 not in [:conditions, "conditions"]))}

        :invalid_json ->
          {:invalid_domain, path}

        :invalid_column_description ->
          {:invalid_domain, Enum.drop(path, -1)}

        c when c in [:invalid_column_definition, :invalid_quantitative_column] ->
          {:invalid_domain, path}

        c
        when c in [
               :invalid_computed_predicate,
               :invalid_computed_value,
               :invalid_column_storage,
               :invalid_array_column,
               :unsupported_computed_column
             ] ->
          {:invalid_domain, path}

        c
        when c in [
               :detail_action_field_not_found,
               :editor_field_not_public,
               :editor_field_not_updatable
             ] ->
          {:unknown_field, path}

        :invalid_tenant_requirement ->
          {:invalid_tenant_context, []}

        c
        when c in [
               :missing_required_section,
               :missing_required_keys,
               :invalid_source_table,
               :invalid_primary_key,
               :primary_key_not_found
             ] ->
          {:invalid_domain, []}

        :duplicate_match_key ->
          {:invalid_domain, []}

        :invalid_rules_schema ->
          {:invalid_data_rules_contract, [:rules]}

        :invalid_data_rules_contract when legacy == :invalid_rules_schema ->
          {:invalid_data_rules_contract, [:rules]}

        :invalid_data_rules_contract
        when legacy in [:invalid_rule_subject_path, :invalid_rule_path] ->
          {:invalid_data_rules_contract, semantic_path_location(path)}

        :invalid_data_rules_contract when legacy == :unresolved_rule_subject ->
          {:invalid_data_rules_contract, path}

        :invalid_data_rules_contract ->
          {:invalid_data_rules_contract, rule_declaration(path)}

        c when c in [:invalid_rule_version, :invalid_text_pattern, :unknown_rule_option] ->
          {c, rule_declaration(path)}

        :unsupported_normalizer ->
          {:invalid_data_rules_contract, rule_declaration(path)}

        c when c in [:invalid_rule_subject_path, :invalid_rule_path] ->
          {:invalid_data_rules_contract, semantic_path_location(path)}

        :unresolved_rule_subject ->
          {:invalid_data_rules_contract, path}

        :unresolved_normalizer_reference ->
          {:unresolved_rule_reference, rule_declaration(path)}

        :unresolved_rule_reference ->
          {:unresolved_rule_reference, rule_declaration(path)}

        c
        when c in [
               :invalid_rule_binding,
               :invalid_rule_definition,
               :invalid_rule_normalizer,
               :invalid_rule_test,
               :invalid_rule_registry,
               :invalid_rules_section
             ] ->
          {:invalid_data_rules_contract, rule_declaration(path)}

        c
        when c in [
               :invalid_synonyms,
               :synonym_collision,
               :domain_name_collision,
               :association_not_root
             ] ->
          {:invalid_domain, path}

        # Native contract names are projected onto the admission table, never
        # exposed as an open-ended wire vocabulary.
        c
        when c in [
               :join_missing_association,
               :join_association_missing_queryable,
               :join_target_schema_not_found,
               :unsupported_join_type,
               :outer_join_requires_direct_association,
               :invalid_display_fallback,
               :invalid_through
             ] ->
          {:invalid_domain, path}

        c
        when c in [
               :invalid_query_member_group,
               :invalid_query_member_query,
               :invalid_query_member_spec
             ] ->
          {:invalid_query_member, rule_declaration(path)}

        c
        when c in [
               :query_segment_not_found,
               :query_projection_not_found,
               :query_ordering_not_found,
               :query_view_not_found
             ] ->
          {:query_definition_not_found, path}

        c
        when c in [
               :invalid_query_definition,
               :invalid_query_definition_id,
               :invalid_query_library_registry,
               :invalid_query_projection_association
             ] ->
          {:invalid_query_library, path}

        c
        when c in [
               :invalid_detail_action_name,
               :invalid_detail_action_payload,
               :invalid_detail_action_required_field,
               :invalid_detail_action_required_fields,
               :invalid_detail_action_spec,
               :invalid_detail_action_type,
               :missing_detail_action_url_template,
               :invalid_editor,
               :invalid_editor_field,
               :invalid_editor_fields,
               :unknown_editor_property,
               :editor_update_not_enabled
             ] ->
          {:invalid_domain, Enum.take(path, 2)}

        c
        when c in [
               :invalid_action_input_spec,
               :invalid_action_input_type,
               :invalid_action_inputs,
               :invalid_consumer_registry_entry,
               :invalid_editors,
               :invalid_fields,
               :invalid_list,
               :invalid_query_field_reference,
               :invalid_write_field_spec,
               :invalid_write_operation_option,
               :invalid_write_operation_spec,
               :source_field_missing_column,
               :schema_field_missing_column
             ] ->
          {:invalid_domain, declaration_path(path)}

        :query_field_not_found ->
          {:query_field_not_found, query_library_field_path(path)}

        :filter_field_not_found ->
          case path do
            [:query_library, :projections | _] ->
              {:query_field_not_found, query_library_field_path(path)}

            _ ->
              {:invalid_domain, Enum.take(path, 1)}
          end

        c when c in [:conflicting_normalizers, :evaluation_limit] ->
          {:invalid_data_rules_contract, rule_declaration(path)}

        :invalid_section_shape ->
          if path in [[:events], ["events"]],
            do: {:invalid_section_shape, path},
            else:
              {:invalid_domain,
               if(path in [[:schemas], [:joins], [:writes], [:actions]],
                 do: [],
                 else: declaration_path(path)
               )}

        c when c in ~w(invalid_query_member_capability)a ->
          {:invalid_query_member, Enum.take(path, 3)}

        c
        when c in ~w(invalid_query_member_alias invalid_query_member_columns invalid_query_member_field invalid_query_member_id invalid_query_member_join invalid_query_member_join_id invalid_query_member_join_type invalid_query_member_kind invalid_query_member_on invalid_query_member_options invalid_query_member_ordinality invalid_query_member_rows invalid_query_member_source)a ->
          {:invalid_query_member, Enum.take(path, 3)}

        c when c in @rule_shape_codes ->
          {:invalid_data_rules_contract, rule_declaration(path)}

        c when c in @declaration_codes ->
          {:invalid_domain, declaration_path(path)}

        c when c in @codes ->
          {c, path}

        other ->
          # Never put internal diagnostics (or submitted values) on the wire.
          # The exhaustive source-inventory test, rather than this path, enforces
          # mapping completeness. An unexpected refusal uses the generic row.
          Logger.warning("unmapped domain-check diagnostic: #{inspect(other)}")
          {:invalid_domain, declaration_path(path)}
      end

    [%{code: code, path: path}]
  end

  # Row 130 is a declaration shape error. Row 137 retains an offending
  # array element, recognizable by its integer index, even below an AST node.
  defp semantic_path_location(path) do
    if is_integer(List.last(path)), do: path, else: rule_declaration(path)
  end

  defp rule_declaration([root, kind, name, rules, index | _])
       when root in [:writes, "writes"] and
              kind in [:fields, "fields", :relationships, "relationships"] and
              rules in [:rules, "rules"] and is_integer(index),
       do: [root, kind, name, rules, index]

  defp rule_declaration([root, action, inputs, name, rules, index | _])
       when root in [:actions, "actions"] and inputs in [:inputs, "inputs"] and
              rules in [:rules, "rules"] and is_integer(index),
       do: [root, action, inputs, name, rules, index]

  defp rule_declaration(path), do: Enum.take(path, 3)

  # Generic declaration refusals point at authored declarations, not options.
  # The source inventory also exercises native-only diagnostic codes here.
  defp declaration_path([root, kind, name, domain])
       when root in [:writes, "writes"] and kind in [:relationships, "relationships"] and
              domain in [:domain, "domain"],
       do: [root, kind, name, domain]

  defp declaration_path([root, kind, _name, rules, index | _] = path)
       when root in [:writes, "writes"] and
              kind in [:fields, "fields", :relationships, "relationships"] and
              rules in [:rules, "rules"] and is_integer(index),
       do: rule_declaration(path)

  defp declaration_path([root, _action, inputs, _name, rules, index | _] = path)
       when root in [:actions, "actions"] and inputs in [:inputs, "inputs"] and
              rules in [:rules, "rules"] and is_integer(index),
       do: rule_declaration(path)

  # Canonical column metadata belongs to the submitted column declaration
  # (row 107), whereas computed/items/storage have their own declaration rows.
  defp declaration_path([root, columns, field | tail])
       when root in [:source, "source"] and columns in [:columns, "columns"],
       do: column_declaration([root, columns, field], tail)

  defp declaration_path([root, schema, columns, field | tail])
       when root in [:schemas, "schemas"] and columns in [:columns, "columns"],
       do: column_declaration([root, schema, columns, field], tail)

  defp declaration_path([root | _]) when root in [:ratio_measures, "ratio_measures"], do: []

  defp declaration_path([root, id, fields, index | _])
       when root in [:editors, "editors"] and fields in [:fields, "fields"] and is_integer(index),
       do: [root, id, fields, index]

  defp declaration_path([root | _] = path)
       when root in [
              :editors,
              "editors",
              :detail_actions,
              "detail_actions",
              :co_domains,
              "co_domains",
              :actions,
              "actions",
              :filters,
              "filters",
              :choice_sources,
              "choice_sources",
              :source_relationships,
              "source_relationships",
              :capabilities,
              "capabilities",
              :functions,
              "functions",
              :published_views,
              "published_views"
            ],
       do: Enum.take(path, 2)

  defp declaration_path([root, kind | _] = path)
       when root in [:writes, "writes"] and
              kind in [
                :relationships,
                "relationships",
                :fields,
                "fields",
                :operations,
                "operations",
                :constraints,
                "constraints",
                :transitions,
                "transitions"
              ],
       do: Enum.take(path, 3)

  defp declaration_path([root | _] = path) when root in [:imports, "imports"],
    do: Enum.take(path, 1)

  defp declaration_path([root | _] = path) when root in [:rules, "rules"],
    do: rule_declaration(path)

  defp declaration_path(path), do: path

  defp column_declaration(prefix, [kind | tail])
       when kind in [:computed, "computed", :items, "items", :storage, "storage"] do
    case {kind, tail} do
      {computed, [inputs, id | _]}
      when computed in [:computed, "computed"] and inputs in [:inputs, "inputs"] ->
        prefix ++ [kind, inputs, id]

      _ ->
        prefix ++ [kind]
    end
  end

  defp column_declaration(prefix, _tail), do: prefix

  def findings(errors, severity) do
    # Cache each token's pointer escape and UTF-16 ordering key once. Deep
    # branching trees repeat almost every token across thousands of findings.
    {rows, _cache} =
      Enum.map_reduce(errors, %{}, fn error, cache ->
        path =
          Enum.map(Map.get(error, :path, []), &if(is_integer(&1), do: &1, else: to_string(&1)))

        {tokens, cache} = Enum.map_reduce(path, cache, &finding_token/2)
        code = to_string(error.code)

        row =
          {Enum.map(tokens, &elem(&1, 0)), code, path, Enum.map(tokens, &elem(&1, 1)), error}

        {row, cache}
      end)

    rows
    |> Enum.uniq_by(fn {_, code, path, _, _} -> {path, code} end)
    |> Enum.sort_by(fn {key, code, _, _, _} -> {key, code} end)
    |> Enum.map(fn {_, code, path, pointer, error} ->
      pointer = IO.iodata_to_binary(pointer)

      %{
        "code" => code,
        "severity" => severity,
        "path" => path,
        "pointer" => pointer,
        "message" =>
          case error do
            %{code: code, advice: advice}
            when code in [:possible_tenant_field, :tenant_undeclared] ->
              ~s(At "#{pointer}", #{advice})

            %{advice: advice} ->
              advice

            _ when severity == "error" ->
              "Domain validation failed: #{code}."

            _ ->
              "Domain authoring advice: #{code}."
          end,
        "suggestion" =>
          Map.get_lazy(error, :suggestion, fn ->
            Map.get(@diagnostics["suggestions"], code, @diagnostics["default_suggestion"])
          end)
      }
    end)
  end

  defp finding_token(token, cache) do
    case Map.fetch(cache, token) do
      {:ok, value} ->
        {value, cache}

      :error ->
        key = if is_integer(token), do: {0, token}, else: {1, token_order(token)}
        text = to_string(token)

        escaped =
          if :binary.match(text, ["~", "/"]) == :nomatch,
            do: text,
            else: text |> String.replace("~", "~0") |> String.replace("/", "~1")

        value = {key, ["/", escaped]}
        {value, Map.put(cache, token, value)}
    end
  end

  defp token_order(token) do
    # ASCII's byte order equals UTF-16. Widen it without Unicode conversion;
    # keep the common key representation so mixed Unicode sorting is correct.
    if ascii?(token),
      do: for(<<c <- token>>, into: <<>>, do: <<0, c>>),
      else: :unicode.characters_to_binary(token, :utf8, {:utf16, :big})
  end

  defp ascii?(<<>>), do: true
  defp ascii?(<<c, tail::binary>>) when c < 128, do: ascii?(tail)
  defp ascii?(_), do: false

  def adapter_errors(input) do
    case JsonInput.read(input) do
      {:ok, config} -> Selecto.DBContext.check_config(config)
      {:error, errors} -> errors
    end
  end
end
