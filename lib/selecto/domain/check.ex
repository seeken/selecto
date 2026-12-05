defmodule Selecto.Domain.Check do
  @moduledoc false
  alias Selecto.Domain
  alias Selecto.Domain.JsonAdmission
  alias Selecto.Domain.JsonInput
  alias Selecto.Domain.JsonV1
  alias Selecto.Domain.SchemaV2

  @catalog Path.expand("../../../priv/domain_check_diagnostics.v1.json", __DIR__)
  @external_resource @catalog
  @diagnostics @catalog |> File.read!() |> Jason.decode!()

  def check(input, opts \\ []) do
    {document, errors, warnings} =
      case collect(input) do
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
      "errors" => findings(translate(errors), "error"),
      "warnings" => findings(warnings, "warning")
    }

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

  # This is the sole authored-JSON load path. Both callers consume its errors;
  # the check projection changes only diagnostic text, ordering and warnings.
  def collect(input) do
    case JsonInput.read(input) do
      {:ok, document} -> collect_document(document)
      {:error, errors} -> {:error, errors, nil, []}
    end
  end

  defp collect_document(document) do
    version = JsonAdmission.version(document)

    errors =
      JsonAdmission.errors(document) ++
        JsonV1.errors(document, version) ++
        Selecto.Domain.Contract.Relations.raw_json_errors(document)

    warnings = JsonAdmission.warnings(document)
    {nested_errors, nested_warnings} = nested(document)
    errors = errors ++ nested_errors
    warnings = warnings ++ nested_warnings
    # Schema-2 shape errors suppress conversion, while all raw independent
    # declarations above are still evaluated.
    shape = if version == 2, do: SchemaV2.validate(document), else: []

    if shape == [] and not is_nil(version) and root_ready?(document) and
         JsonAdmission.constructible?(document) do
      execution =
        if version == 2,
          do: SchemaV2.to_version_1(document),
          else: Map.put(document, "schema_version", 1)

      case Domain.validate_json_contract(validation_form(execution, version)) do
        {:ok, normalized, diagnostics} ->
          errors = errors ++ diagnostics.errors

          if errors == [] do
            runtime_errors = runtime_errors(document)

            if runtime_errors == [],
              do: {:ok, document, normalized, warnings},
              else: {:error, runtime_errors, document, warnings}
          else
            {:error, errors, document, warnings}
          end

        {:error, diagnostics} ->
          {:error, errors ++ diagnostics.errors, document, warnings}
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

  defp nested(document) do
    JsonAdmission.object(JsonAdmission.object(document["writes"])["relationships"])
    |> Enum.reduce({[], []}, fn {name, spec}, {errors, warnings} ->
      case Map.fetch(JsonAdmission.object(spec), "domain") do
        {:ok, domain} ->
          path = ["writes", "relationships", name, "domain"]

          {de, dw} =
            case collect(domain) do
              {:ok, _, _, warnings} -> {[], warnings}
              {:error, errors, _, warnings} -> {errors, warnings}
            end

          prefix = fn rows ->
            Enum.map(rows, &Map.update(&1, :path, path, fn p -> path ++ p end))
          end

          {errors ++ prefix.(de), warnings ++ prefix.(dw)}

        _ ->
          {errors, warnings}
      end
    end)
  end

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

  defp runtime_errors(document) do
    Selecto.Domain.JsonRuntime.from_document(document)
    []
  rescue
    error in Selecto.Error ->
      [%{code: :invalid_domain, path: Map.get(error.details || %{}, :path, [])}]
  end

  defp root_ready?(doc), do: is_map(doc["source"]) and is_map(Map.get(doc, "schemas", %{}))
  defp domain_name(nil), do: nil

  defp domain_name(doc) do
    value = doc["name"]
    if is_binary(value) or is_number(value) or is_boolean(value), do: to_string(value)
  end

  defp translate(errors), do: Enum.flat_map(errors, &translate_error/1)

  defp translate_error(%{reason: :unknown_domain_key, path: path, keys: keys}) do
    Enum.map(keys, &%{code: :unknown_domain_key, path: path ++ [&1]})
  end

  defp translate_error(%{code: code} = error) do
    path = Map.get(error, :path, [])
    code = if code == :invalid_domain, do: Map.get(error, :reason, code), else: code

    {code, path} =
      case code do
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

        :unsupported_normalizer ->
          {:invalid_data_rules_contract, Enum.take(path, 3)}

        c when c in [:invalid_rule_subject_path, :invalid_rule_path] ->
          {:invalid_data_rules_contract, path}

        :unresolved_rule_subject ->
          {:invalid_data_rules_contract, path}

        :unresolved_normalizer_reference ->
          {:unresolved_rule_reference, Enum.take(path, 3)}

        :unresolved_rule_reference ->
          {:unresolved_rule_reference, Enum.take(path, 3)}

        c
        when c in [
               :invalid_rule_binding,
               :invalid_rule_definition,
               :invalid_rule_normalizer,
               :invalid_rule_test,
               :invalid_rule_registry,
               :invalid_rules_section
             ] ->
          {:invalid_data_rules_contract, Enum.take(path, 3)}

        c when c in [:invalid_synonyms, :synonym_collision] ->
          {:invalid_domain, path}

        :invalid_domain ->
          {Map.get(error, :reason, code), path}

        _ ->
          {code, path}
      end

    [%{code: code, path: path}]
  end

  def findings(errors, severity) do
    errors
    |> Enum.map(fn error ->
      code = to_string(error.code)

      path =
        Enum.map(Map.get(error, :path, []), fn token ->
          if is_integer(token), do: token, else: to_string(token)
        end)

      %{
        "code" => code,
        "severity" => severity,
        "path" => path,
        "pointer" => pointer(path),
        "message" =>
          if(severity == "error",
            do: "Domain validation failed: #{code}.",
            else: "Domain authoring advice: #{code}."
          ),
        "suggestion" =>
          Map.get(@diagnostics["suggestions"], code, @diagnostics["default_suggestion"])
      }
    end)
    |> Enum.uniq_by(&{&1["path"], &1["code"]})
    |> Enum.sort_by(&{path_key(&1["path"]), &1["code"]})
  end

  defp pointer(path),
    do:
      Enum.map_join(
        path,
        "",
        &("/" <> (&1 |> to_string() |> String.replace("~", "~0") |> String.replace("/", "~1")))
      )

  defp path_key(path),
    do:
      Enum.map(path, fn token ->
        if is_integer(token),
          do: {0, token},
          else: {1, :unicode.characters_to_binary(token, :utf8, {:utf16, :big})}
      end)

  def adapter_errors(input) do
    case JsonInput.read(input) do
      {:ok, config} -> Selecto.DBContext.check_config(config)
      {:error, errors} -> errors
    end
  end
end
