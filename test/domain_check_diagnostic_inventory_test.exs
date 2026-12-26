defmodule Selecto.DomainCheckDiagnosticInventoryTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Selecto.Domain.Check

  # Conservatively include every diagnostic literal in the loader, all Domain
  # contracts (including adjacent native APIs), and rule compiler/evaluator.
  # Registered literals catch helper-selected codes; the diagnostic prefixes
  # also catch new unregistered codes. Tests never infer coverage from Check's
  # mapping lists, and production never scans source files.
  defp emitted_codes do
    root = Path.expand("../lib/selecto", __DIR__)

    files =
      [
        "domain.ex",
        "ratio_measures.ex",
        "computed_owner_keys.ex",
        "related_row_filter.ex",
        "query_library.ex",
        "write/shared_contract.ex"
      ]
      |> Enum.map(&Path.join(root, &1))

    files =
      files ++
        Path.wildcard(root <> "/domain/**/*.ex") ++
        Path.wildcard(root <> "/rule/**/*.ex") ++ Path.wildcard(root <> "/query_library/**/*.ex")

    known = MapSet.new(Selecto.Error.Codes.all())

    codes =
      files
      # The registry finds a stored domain; what it refuses is no finding about a document.
      |> Enum.reject(&String.ends_with?(&1, ["/check.ex", "/domain/registry.ex"]))
      |> Enum.flat_map(fn p ->
        {_, found} =
          Macro.prewalk(Code.string_to_quoted!(File.read!(p)), [], fn node, acc ->
            if is_atom(node) and
                 (MapSet.member?(known, node) or
                    Regex.match?(
                      ~r/^(invalid_|unknown_|missing_|unsupported_|unresolved_|duplicate_|conflicting_)/,
                      Atom.to_string(node)
                    )), do: {node, [node | acc]}, else: {node, acc}
          end)

        found
      end)
      |> Enum.uniq()
      |> Enum.sort()

    codes
  end

  test "every enumerated load and contract diagnostic has an explicit admission-table mapping" do
    assert length(emitted_codes()) > 400

    log =
      capture_log(fn ->
        for code <- emitted_codes() do
          [finding] = Check.translate_error(%{code: code, path: [:actions, "a", :option]})
          assert is_list(finding.path)
          # Formatting must also accept every projection without leaking an
          # internal code; full vocabulary is asserted below from the spec table.
          [wire] = Check.findings([finding], "error")
          assert wire["code"] in wire_codes()
        end
      end)

    assert log == ""
  end

  defp wire_codes do
    # Admission table snapshot, independently maintained from production code.
    ~w(
      conflicting_write_scope invalid_expected_cardinality invalid_relationship_bounds invalid_text_pattern db_context_required domain_fingerprint_mismatch domain_fingerprint_unrepresentable domain_input_too_deep
      domain_input_too_large domain_schema_deprecated domain_string_too_long event_item_on_non_list field_not_public
      fields_removed foreign_key_tenant_scope_undeclared invalid_adapter invalid_catalog invalid_columns
      invalid_data_rules_contract invalid_db_context invalid_domain invalid_event_additional_fields invalid_event_data_contract
      invalid_event_enum invalid_event_field_id invalid_event_field_option invalid_event_field_spec invalid_event_id
      invalid_event_schema_version invalid_event_spec invalid_field_order invalid_field_rules invalid_host_bound_field
      invalid_host_bound_fields invalid_identifier invalid_join_conditions invalid_query_library invalid_query_member
      invalid_query_segment_group invalid_readonly invalid_related_value_rule invalid_relationship_ownership invalid_row_revision invalid_rule_version
      invalid_schema_version invalid_section_shape invalid_segment_parameter invalid_source_kind invalid_tenant
      invalid_tenant_context invalid_tenant_field invalid_tenant_pin invalid_tenant_pins invalid_tenant_satisfied_by
      invalid_tenant_write_field invalid_unique_key invalid_unique_keys invalid_write_field_operation invalid_write_field_option
      join_table_unfiltered missing_field_description owner_key_compare_undeclared owner_key_types_differ query_definition_not_found query_field_not_found query_projection_cycle query_segment_cycle
      rule_never_applies shared_to_tenant tenant_field_removed tenant_undeclared unknown_association unknown_domain_key unknown_field
      unknown_rule_option unknown_tenant_key unresolved_rule_reference unsupported_event_field_type unsupported_feature
      unsupported_rule_operator unused_join unused_schema write_field_not_found writes_scope_tenant_removed
    )
  end

  test "an unexpected internal code is logged and safely projected at the nearest declaration" do
    log =
      capture_log(fn ->
        assert [%{code: :invalid_domain, path: [:actions, "a"]}] =
                 Check.translate_error(%{
                   code: :future_domain_diagnostic,
                   path: [:actions, "a", :selection]
                 })
      end)

    for path <- [
          [:rules, :definitions, "d", :test, :option],
          ["writes", "fields", "name", "rules", 0, "option"],
          ["actions", "a", "inputs", "name", "rules", 0, "option"],
          [:source, :columns, "name", :reference, :option]
        ] do
      capture_log(fn ->
        [finding] = Check.translate_error(%{code: :future_domain_diagnostic, path: path})
        assert finding.path == Enum.drop(path, if(List.last(path) == :option, do: -2, else: -1))
      end)
    end

    assert log =~ "future_domain_diagnostic"
    [wire] = Check.findings([%{code: :invalid_domain, path: [:actions, "a"]}], "error")
    refute inspect(wire) =~ "future_domain_diagnostic"
  end
end
