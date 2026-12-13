defmodule Selecto.Rule.Contract do
  @moduledoc """
  Compiles the portable `selecto.data_rules.v1` Domain section.

  The compiler is pure: it resolves definitions, normalizers, bindings, stages,
  and feature requirements without reading a database or running host code.
  """

  alias Selecto.Domain
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Rule.{CompiledPlan, Pattern}

  @schema "selecto.data_rules.v1"
  @rules_keys ~w(schema definitions normalizers bindings)
  @definition_keys ~w(version test message)
  @normalizer_keys ~w(version steps)
  @binding_keys ~w(subject operations rule normalizer condition enforcement native_constraint)
  @native_constraint_keys ~w(adapter constraint category)
  @native_constraint_categories ~w(unique_violation foreign_key_violation not_null_violation check_violation)
  @subject_keys ~w(scope path action)
  @message_keys ~w(key default)
  @ref_keys ~w(id version)
  @supported_scopes ~w(input action_input candidate transaction evidence)
  @supported_enforcement ~w(required advisory)
  @supported_normalizers ~w(text.trim text.uppercase text.lowercase text.nfc text.line_endings text.empty_to_null)
  @projection_keys ~w(schema definitions normalizers bindings required_features fingerprint evaluation)
  @max_numeric_literal_bytes 4096
  @max_json_integer 9_007_199_254_740_991
  @supported_ops ~w(
    presence.required presence.non_null presence.absent type.is text.nonblank
    text.length text.pattern text.prefix text.suffix text.contains
    number.gt number.gte number.lt number.lte number.range number.integer number.multiple_of
    membership.in membership.not_in collection.count collection.sum collection.unique_by
    object.shape path.test
    value.eq value.neq value.compare_path
    temporal.date temporal.time temporal.instant temporal.compare_path
    all any not
  )

  @enforce_keys [:definitions, :normalizers, :bindings]
  defstruct schema: @schema,
            definitions: %{},
            normalizers: %{},
            bindings: %{},
            fingerprint: nil,
            required_features: [],
            origins: %{},
            compiled: nil

  @type t :: %__MODULE__{}

  @doc "Compiles one inline rule test with the same fail-closed v1 rules as a registry definition."
  @spec compile_test(term()) :: {:ok, map()} | {:error, map()}
  def compile_test(test), do: compile_test(test, [:test], 0)

  @spec compile(term()) :: {:ok, t()} | {:error, [map()]}
  def compile(%{domain: %{}, schema_version: _} = normalized), do: compile_normalized(normalized)

  def compile(input) when is_map(input) do
    case Domain.normalize(input) do
      {:ok, normalized, %{errors: []}} -> compile_normalized(normalized)
      {:ok, _normalized, diagnostics} -> {:error, diagnostics.errors}
      {:error, diagnostics} -> {:error, diagnostics.errors}
    end
  end

  def compile(_input),
    do: {:error, [error(:invalid_rules_input, [], "rules input must be a Domain map")]}

  @doc """
  Compiles a standalone authored rules artifact without a Domain namespace.

  Registry references are resolved within the artifact. Subject paths and action
  names retain their syntax here; `compile/1` additionally resolves them against
  a Domain before governed execution. `diagnostics: :portable` reports portable
  contract error classes and retains a changed diagnostic's `legacy_code`.
  """
  @spec compile_rules(term(), keyword()) :: {:ok, t()} | {:error, [map()]}
  def compile_rules(rules, opts \\ []) do
    result =
      if is_map(rules) and
           Enum.all?([:schema, :definitions, :normalizers, :bindings], &(value(rules, &1) != nil)) do
        compile_authored_rules(rules)
      else
        {:error,
         [
           error(
             :invalid_rules_section,
             [:rules],
             "standalone rules require schema and all registries"
           )
         ]}
      end

    case {Keyword.get(opts, :diagnostics, :legacy), result} do
      {:portable, {:error, error}} when is_map(error) ->
        {:error, [portable_diagnostic(error)]}

      {:portable, {:error, errors}} ->
        {:error, Enum.map(errors, &portable_diagnostic/1)}

      {_diagnostics, {:error, error}} when is_map(error) ->
        {:error, [error]}

      {_diagnostics, result} ->
        result
    end
  end

  @doc "Returns the canonical authored artifact, without derived export fields."
  def authored(%__MODULE__{} = contract), do: contract |> project() |> authored()

  def authored(exported) when is_map(exported) do
    exported = portable(exported)

    exported
    |> Map.drop(["fingerprint", "required_features", "evaluation"])
    |> authored_registry("definitions", fn d ->
      d = Map.drop(d, ["id"])
      d = if d["message"] == %{}, do: Map.delete(d, "message"), else: d
      if Map.has_key?(d, "test"), do: Map.update!(d, "test", &authored_test/1), else: d
    end)
    |> authored_registry("normalizers", &Map.delete(&1, "id"))
    |> authored_registry("bindings", fn b ->
      b = Map.drop(b, ["id", "stage"]) |> Map.reject(fn {_k, v} -> is_nil(v) end)
      if b["condition"], do: Map.update!(b, "condition", &authored_test/1), else: b
    end)
  end

  def authored(other), do: other

  defp authored_registry(exported, key, transform) do
    case Map.fetch(exported, key) do
      {:ok, registry} when is_map(registry) ->
        Map.put(
          exported,
          key,
          Map.new(registry, fn {id, spec} ->
            {id, if(is_map(spec), do: transform.(spec), else: spec)}
          end)
        )

      _ ->
        exported
    end
  end

  @doc "Explains bindings as portable AST rows; origins never affect fingerprints."
  def explain(%__MODULE__{} = contract) do
    contract.bindings
    |> Enum.sort()
    |> Enum.map(fn {id, b} ->
      d = Map.fetch!(contract.definitions, b.rule.id)

      %{
        "id" => id,
        "path" => b.subject.path,
        "stage" => b.stage,
        "operations" => b.operations,
        "enforcement" => b.enforcement,
        "test" => authored_test(portable(d.test)),
        "message" => portable(d.message),
        "origin" => Map.get(contract.origins, id, "top-level"),
        "host_requirements" =>
          case b.stage do
            "candidate" -> ["complete_candidate"]
            "transaction" -> ["authoritative_transaction"]
            "evidence" -> ["authoritative_evidence"]
            _ -> []
          end
      }
    end)
  end

  # Only operands on numeric nodes are compiled numeric wrappers. User JSON
  # literals may contain the same keys and must remain opaque.
  defp authored_test(%{"op" => op} = test) do
    numeric =
      case op do
        op when op in ["number.gt", "number.gte", "number.lt", "number.lte"] -> ["bound"]
        "number.range" -> ["min", "max"]
        "number.multiple_of" -> ["factor"]
        "collection.sum" -> ["min", "max", "exact"]
        _ -> []
      end

    Map.new(test, fn {k, v} ->
      value =
        cond do
          k in numeric -> authored_number(v)
          k in ["test", "rule", "rules"] -> authored_test(v)
          true -> v
        end

      {k, value}
    end)
  end

  defp authored_test(v) when is_list(v), do: Enum.map(v, &authored_test/1)
  defp authored_test(v), do: v

  defp authored_number(%{"type" => type, "value" => v, "decimal" => v} = n)
       when map_size(n) == 3 and is_binary(v) do
    cond do
      type == "decimal" ->
        v

      type == "integer" and Regex.match?(~r/\A-?(?:0|[1-9][0-9]*)\z/, v) ->
        integer = String.to_integer(v)
        if abs(integer) <= @max_json_integer, do: integer, else: n

      true ->
        n
    end
  end

  defp authored_number(v), do: v

  defp portable_tests(definitions, bindings) do
    tests =
      Enum.map(definitions, fn {_, d} -> d.test end) ++
        Enum.map(bindings, fn {_, b} -> b.condition end)

    if Enum.any?(tests, &extension_test?/1),
      do:
        {:error,
         error(:unsupported_rule_operator, [:rules], "unsupported portable rule operator")},
      else: :ok
  end

  defp extension_test?(%{"op" => op})
       when op in ~w(object.shape temporal.date temporal.time temporal.instant temporal.compare_path),
       do: true

  defp extension_test?(v) when is_map(v), do: Enum.any?(Map.values(v), &extension_test?/1)
  defp extension_test?(v) when is_list(v), do: Enum.any?(v, &extension_test?/1)
  defp extension_test?(_), do: false

  defp consistent_normalizers(bindings, normalizers) do
    bindings
    |> Enum.group_by(fn {_, b} -> {b.stage, b.subject[:action], b.subject.path} end)
    |> Enum.reduce_while(:ok, fn {_, bs}, :ok ->
      pipelines =
        bs
        |> Enum.flat_map(fn {_, b} ->
          if b.normalizer, do: [Map.fetch!(normalizers, b.normalizer.id).steps], else: []
        end)
        |> Enum.uniq()

      if length(pipelines) > 1,
        do:
          {:halt,
           {:error,
            error(
              :conflicting_normalizers,
              [:rules],
              "two different normalizer pipelines on the same location; use one normalize pipeline"
            )}},
        else: {:cont, :ok}
    end)
  end

  defp portable_diagnostic(%{code: code} = diagnostic) do
    portable_code =
      case code do
        code
        when code in [
               :invalid_rule_version,
               :invalid_text_pattern,
               :evaluation_limit,
               :unknown_rule_option,
               :unsupported_rule_operator,
               :invalid_related_value_rule,
               :conflicting_normalizers
             ] ->
          code

        code when code in [:unresolved_rule_reference, :unresolved_normalizer_reference] ->
          :unresolved_rule_reference

        _code ->
          :invalid_data_rules_contract
      end

    if code == portable_code,
      do: diagnostic,
      else: diagnostic |> Map.put(:code, portable_code) |> Map.put(:legacy_code, code)
  end

  @doc """
  Verifies and compiles a server-produced portable rule projection for local,
  non-authoritative evaluation.

  The projection must exactly match the canonical artifact the compiler would
  produce. This prevents a client from treating edited bindings, requirements,
  authority markers, or a substituted fingerprint as a trusted local profile.
  """
  @spec compile_projection(map()) :: {:ok, t()} | {:error, [map()]}
  def compile_projection(projection) when is_map(projection) do
    with :ok <- known_keys(projection, @projection_keys, [:rules]),
         {:ok, contract} <- compile_authored_rules(authored_projection_rules(projection)) do
      compiled = project(contract)

      if Map.take(projection, @projection_keys) == compiled do
        {:ok, contract}
      else
        {:error,
         [
           error(
             :invalid_rule_projection,
             [:rules],
             "rule projection does not match its canonical compiled artifact"
           )
         ]}
      end
    else
      {:error, error} when is_map(error) -> {:error, [error]}
      {:error, errors} -> {:error, errors}
    end
  end

  def compile_projection(_projection),
    do: {:error, [error(:invalid_rule_projection, [:rules], "rule projection must be a map")]}

  defp authored_projection_rules(projection) do
    projection
    |> Map.take(@rules_keys)
    |> Map.update("definitions", %{}, fn entries ->
      Map.new(drop_projection_fields(entries, ["id"]), fn {id, d} ->
        {id, Map.update!(d, "test", &authored_test/1)}
      end)
    end)
    |> Map.update("normalizers", %{}, &drop_projection_fields(&1, ["id"]))
    |> Map.update("bindings", %{}, fn entries ->
      Map.new(drop_projection_fields(entries, ["id", "stage"]), fn {id, b} ->
        {id, Map.update(b, "condition", nil, &authored_test/1)}
      end)
    end)
  end

  defp drop_projection_fields(entries, fields) when is_map(entries) do
    Map.new(entries, fn {id, entry} -> {id, Map.drop(entry, fields)} end)
  end

  @doc false
  @spec compile_normalized(map()) :: {:ok, t()} | {:error, [map()]}
  def compile_normalized(normalized) do
    rules = Map.get(normalized, :rules, %{})

    {contract, errors} =
      case collect_authored_rules(rules) do
        {:ok, contract} -> {contract, []}
        {:partial, contract, errors} -> {contract, errors}
        {:error, errors} -> {nil, List.wrap(errors)}
      end

    result =
      if contract do
        case resolve_subjects(contract, normalized) do
          {:ok, resolved} when errors == [] ->
            {:ok, %{resolved | origins: Map.get(normalized, :rule_origins, %{})}}

          {:ok, _} ->
            {:error, errors}

          {:error, findings} ->
            {:error, errors ++ List.wrap(findings)}
        end
      else
        {:error, errors}
      end

    case result do
      {:ok, _} = ok ->
        ok

      {:error, errors} ->
        errors = List.wrap(errors)

        errors =
          if Map.get(normalized, :json_admission, false) or
               map_size(Map.get(normalized, :rule_locations, %{})) > 0,
             do: Enum.map(errors, &portable_diagnostic/1),
             else: errors

        {:error, remap_locations(errors, Map.get(normalized, :rule_locations, %{}))}
    end
  end

  @doc false
  # Shared by field lowering and final contract compilation so generated
  # definitions/bindings never escape as submitted diagnostic locations.
  def remap_locations(errors, locations) do
    Enum.map(errors, fn error ->
      case Map.get(error, :path) do
        [:rules, registry, id | tail] when registry in [:definitions, :bindings] ->
          case Map.get(locations, id) do
            nil ->
              error

            path ->
              Map.put(
                error,
                :path,
                path ++
                  if(error.code == :invalid_related_value_rule, do: [], else: Enum.drop(tail, 1))
              )
          end

        _ ->
          error
      end
    end)
  end

  @doc false
  @spec errors(map()) :: [map()]
  def errors(normalized) do
    case compile_normalized(normalized) do
      {:ok, _contract} -> []
      {:error, errors} -> errors
    end
  end

  @doc """
  Projects a compiled contract into a deterministic consumer artifact.

  The projection contains only bindings for the requested stages and only the
  definitions and normalizers those bindings reference. Evaluation markers are
  descriptive: local evaluation is a user-experience optimization and every
  submitted value still requires authoritative server evaluation.
  """
  @spec project(t(), keyword()) :: map()
  def project(%__MODULE__{} = contract, opts \\ []) do
    stages =
      opts
      |> Keyword.get(:stages, @supported_scopes)
      |> normalize_projected_stages()

    bindings =
      contract.bindings
      |> Enum.filter(fn {_id, binding} -> MapSet.member?(stages, binding.stage) end)
      |> Map.new(fn {id, binding} -> {id, portable_binding(binding)} end)

    definition_ids = MapSet.new(bindings, fn {_id, binding} -> binding.rule.id end)

    normalizer_ids =
      bindings
      |> Enum.flat_map(fn
        {_id, %{normalizer: %{id: id}}} -> [id]
        _ -> []
      end)
      |> MapSet.new()

    semantic = %{
      schema: @schema,
      definitions:
        if(Keyword.has_key?(opts, :stages),
          do: Map.take(contract.definitions, MapSet.to_list(definition_ids)),
          else: contract.definitions
        ),
      normalizers:
        if(Keyword.has_key?(opts, :stages),
          do: Map.take(contract.normalizers, MapSet.to_list(normalizer_ids)),
          else: contract.normalizers
        ),
      bindings: bindings,
      required_features: required_features(contract, bindings)
    }

    projected = portable(semantic)

    projected
    |> Map.put("fingerprint", semantic_fingerprint(semantic))
    |> Map.put("evaluation", evaluation_markers(bindings))
  end

  @spec normalize_projected_stages(:all | [term()]) :: MapSet.t(String.t())
  defp normalize_projected_stages(:all), do: normalize_projected_stages(@supported_scopes)

  defp normalize_projected_stages(stages) when is_list(stages),
    do: MapSet.new(stages, &to_string/1)

  defp compile_authored_rules(rules) do
    case collect_authored_rules(rules) do
      {:partial, _, errors} -> {:error, errors}
      result -> result
    end
  end

  defp collect_authored_rules(rules) when rules in [nil, %{}] do
    {:ok, finish(%__MODULE__{definitions: %{}, normalizers: %{}, bindings: %{}})}
  end

  defp collect_authored_rules(rules) when is_map(rules) do
    with :ok <- known_keys(rules, @rules_keys, [:rules]), :ok <- require_schema(rules) do
      {definitions, de} = compile_registry(value(rules, :definitions, %{}), :definition)
      {normalizers, ne} = compile_registry(value(rules, :normalizers, %{}), :normalizer)
      {bindings, be} = compile_registry(value(rules, :bindings, %{}), :binding)
      # A declared but invalid definition/normalizer is a failed prerequisite;
      # independently valid bindings and their subjects still get evaluated.
      declared_definitions = declared_rule_ids(value(rules, :definitions, %{}))
      declared_normalizers = declared_rule_ids(value(rules, :normalizers, %{}))

      ready =
        Map.reject(bindings, fn {_, binding} ->
          (de != [] and map_size(definitions) == 0) or
            (Map.has_key?(declared_definitions, binding.rule.id) and
               not Map.has_key?(definitions, binding.rule.id)) or
            (not is_nil(binding.normalizer) and
               ((ne != [] and map_size(normalizers) == 0) or
                  (Map.has_key?(declared_normalizers, binding.normalizer.id) and
                     not Map.has_key?(normalizers, binding.normalizer.id))))
        end)

      {bindings, reference_errors} =
        Enum.reduce(ready, {%{}, []}, fn {id, binding}, {valid, errors} ->
          case validate_binding(id, binding, definitions, normalizers) do
            [] -> {Map.put(valid, id, binding), errors}
            findings -> {valid, Enum.reverse(findings, errors)}
          end
        end)

      extra =
        Enum.flat_map(
          [portable_tests(definitions, bindings), consistent_normalizers(bindings, normalizers)],
          fn
            :ok -> []
            {:error, errors} -> List.wrap(errors)
          end
        )

      errors = de ++ ne ++ be ++ Enum.reverse(reference_errors) ++ extra

      contract =
        finish(%__MODULE__{
          definitions: definitions,
          normalizers: normalizers,
          bindings: bindings
        })

      if errors == [], do: {:ok, contract}, else: {:partial, contract, errors}
    end
  end

  defp collect_authored_rules(other) do
    {:error,
     [error(:invalid_rules_section, [:rules], "rules must be a map", actual: kind(other))]}
  end

  # A plain map (not MapSet) keeps Dialyzer's opaque-type check quiet.
  defp declared_rule_ids(registry) when is_map(registry),
    do: Map.new(Map.keys(registry), &{maybe_id(&1), true})

  defp declared_rule_ids(_), do: %{}

  defp require_schema(rules) do
    case value(rules, :schema) do
      @schema ->
        :ok

      schema ->
        {:error,
         [
           error(:invalid_rules_schema, [:rules, :schema], "rules schema must be #{@schema}",
             actual: schema
           )
         ]}
    end
  end

  defp compile_registry(registry, entry_kind) when is_map(registry) do
    registry
    |> Enum.sort_by(fn {id, _spec} -> maybe_id(id) || "" end)
    |> Enum.reduce({%{}, []}, fn {id, spec}, {acc, errors} ->
      valid_id? = non_empty_id?(id)
      id = maybe_id(id)

      result =
        cond do
          not valid_id? ->
            {:error,
             error(:invalid_rule_id, [:rules, plural(entry_kind)], "rule ids must be non-empty")}

          Map.has_key?(acc, id) ->
            {:error,
             error(
               :duplicate_rule_id,
               [:rules, plural(entry_kind), id],
               "normalized rule ids must be unique"
             )}

          true ->
            compile_entry(entry_kind, id, spec)
        end

      case result do
        {:ok, compiled} -> {Map.put(acc, id, compiled), errors}
        {:error, error} -> {acc, Enum.reverse(List.wrap(error), errors)}
      end
    end)
    |> then(fn {entries, errors} -> {entries, Enum.reverse(errors)} end)
  end

  defp compile_registry(other, entry_kind) do
    {%{},
     [
       error(
         :invalid_rule_registry,
         [:rules, plural(entry_kind)],
         "#{plural(entry_kind)} must be a map",
         actual: kind(other)
       )
     ]}
  end

  defp compile_entry(:definition, id, spec) when is_map(spec) do
    path = [:rules, :definitions, id]

    with :ok <- known_keys(spec, @definition_keys, path),
         {:ok, version} <- positive_version(value(spec, :version), path ++ [:version]),
         {:ok, test} <- compile_test(value(spec, :test), path ++ [:test], 0),
         {:ok, message} <- compile_message(value(spec, :message, %{}), path ++ [:message]) do
      {:ok, %{id: id, version: version, test: test, message: message}}
    end
  end

  defp compile_entry(:normalizer, id, spec) when is_map(spec) do
    path = [:rules, :normalizers, id]

    with :ok <- known_keys(spec, @normalizer_keys, path),
         {:ok, version} <- positive_version(value(spec, :version), path ++ [:version]),
         {:ok, steps} <- compile_steps(value(spec, :steps), path ++ [:steps]) do
      {:ok, %{id: id, version: version, steps: steps}}
    end
  end

  defp compile_entry(:binding, id, spec) when is_map(spec) do
    path = [:rules, :bindings, id]

    with :ok <- known_keys(spec, @binding_keys, path),
         {:ok, subject} <- compile_subject(value(spec, :subject), path ++ [:subject]),
         {:ok, rule} <- compile_ref(value(spec, :rule), path ++ [:rule]),
         {:ok, normalizer} <-
           compile_optional_ref(value(spec, :normalizer), path ++ [:normalizer]),
         {:ok, native_constraint} <-
           compile_optional_native_constraint(
             value(spec, :native_constraint),
             path ++ [:native_constraint]
           ),
         {:ok, enforcement} <-
           enum(
             value(spec, :enforcement, "required"),
             @supported_enforcement,
             path ++ [:enforcement]
           ),
         {:ok, operations} <- operations(value(spec, :operations, []), path ++ [:operations]),
         {:ok, condition} <- compile_optional_test(value(spec, :condition), path ++ [:condition]) do
      binding = %{
        id: id,
        subject: subject,
        rule: rule,
        normalizer: normalizer,
        enforcement: enforcement,
        operations: operations,
        condition: condition,
        stage: subject.scope
      }

      {:ok,
       if(native_constraint,
         do: Map.put(binding, :native_constraint, native_constraint),
         else: binding
       )}
    end
  end

  defp compile_entry(kind_name, id, other) do
    {:error,
     error(:invalid_rule_entry, [:rules, plural(kind_name), id], "rule entries must be maps",
       actual: kind(other)
     )}
  end

  defp compile_optional_native_constraint(nil, _path), do: {:ok, nil}

  defp compile_optional_native_constraint(spec, path) when is_map(spec) do
    with :ok <- known_keys(spec, @native_constraint_keys, path),
         {:ok, adapter} <- native_constraint_id(value(spec, :adapter), path ++ [:adapter]),
         {:ok, constraint} <-
           native_constraint_id(value(spec, :constraint), path ++ [:constraint]),
         {:ok, category} <-
           enum(value(spec, :category), @native_constraint_categories, path ++ [:category]) do
      {:ok, %{adapter: adapter, constraint: constraint, category: category}}
    end
  end

  defp compile_optional_native_constraint(_spec, path),
    do:
      {:error,
       error(:invalid_native_constraint, path, "native constraint declarations must be maps")}

  defp compile_message(message, path) when is_map(message) do
    with :ok <- known_keys(message, @message_keys, path) do
      key = value(message, :key)
      default = value(message, :default)

      if (is_nil(key) or (is_binary(key) and key != "")) and
           (is_nil(default) or is_binary(default)) do
        {:ok, compact(%{key: key, default: default})}
      else
        {:error,
         error(
           :invalid_rule_message,
           path,
           "rule message key must be non-empty and default must be a string"
         )}
      end
    end
  end

  defp compile_message(_message, path),
    do: {:error, error(:invalid_rule_message, path, "rule message must be a map")}

  defp compile_steps(steps, path) when is_list(steps) and steps != [] do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {step, index}, {:ok, acc} ->
      compile_normalizer_step(step, index, acc, path)
    end)
  end

  defp compile_steps(_steps, path),
    do:
      {:error,
       error(:invalid_normalizer_steps, path, "normalizer steps must be a non-empty list")}

  defp compile_step(step, path) do
    op = value(step, :op)
    profile = value(step, :profile)

    with :ok <- known_keys(step, normalizer_keys(op), path),
         :ok <- valid_normalizer_profile(op, profile, path) do
      {:ok, string_keys(step)}
    end
  end

  defp normalizer_keys(op)
       when op in ["text.trim", "text.uppercase", "text.lowercase", "text.nfc"],
       do: ~w(op profile)

  defp normalizer_keys(_op), do: ~w(op)

  defp valid_normalizer_profile("text.trim", profile, _path)
       when profile in ["ascii_v1", "ascii_whitespace_v1"],
       do: :ok

  defp valid_normalizer_profile(op, "ascii_v1", _path)
       when op in ["text.uppercase", "text.lowercase"],
       do: :ok

  defp valid_normalizer_profile("text.nfc", "unicode_nfc_v1", _path), do: :ok

  defp valid_normalizer_profile(op, nil, _path)
       when op in ["text.line_endings", "text.empty_to_null"],
       do: :ok

  defp valid_normalizer_profile(_op, profile, path) do
    {:error,
     error(:invalid_normalizer_profile, path ++ [:profile], "normalizer profile is unsupported",
       actual: profile
     )}
  end

  defp compile_subject(subject, path) when is_map(subject) do
    with :ok <- known_keys(subject, @subject_keys, path),
         {:ok, scope} <- enum(value(subject, :scope), @supported_scopes, path ++ [:scope]),
         {:ok, segments} <- semantic_path(value(subject, :path), path ++ [:path]) do
      action = value(subject, :action)

      cond do
        scope == "action_input" and not non_empty_id?(action) ->
          {:error,
           error(
             :missing_rule_action,
             path ++ [:action],
             "action_input subjects must name an action"
           )}

        scope != "action_input" and Core.fetch_map_value(subject, :action) != :__missing__ ->
          {:error,
           error(
             :invalid_rule_subject,
             path ++ [:action],
             "only action_input subjects may name an action"
           )}

        true ->
          {:ok, compact(%{scope: scope, path: segments, action: maybe_id(action)})}
      end
    end
  end

  defp compile_subject(_subject, path),
    do: {:error, error(:invalid_rule_subject, path, "rule subject must be a map")}

  defp compile_ref(ref, path) when is_map(ref) do
    with :ok <- known_keys(ref, @ref_keys, path),
         true <- non_empty_id?(value(ref, :id)),
         {:ok, version} <- positive_version(value(ref, :version), path ++ [:version]) do
      {:ok, %{id: maybe_id(value(ref, :id)), version: version}}
    else
      false ->
        {:error,
         error(:invalid_rule_reference, path ++ [:id], "rule references need a non-empty id")}

      {:error, _error} = error ->
        error
    end
  end

  defp compile_ref(_ref, path),
    do: {:error, error(:invalid_rule_reference, path, "rule references must be maps")}

  defp compile_optional_ref(nil, _path), do: {:ok, nil}
  defp compile_optional_ref(ref, path), do: compile_ref(ref, path)
  defp compile_optional_test(nil, _path), do: {:ok, nil}
  defp compile_optional_test(test, path), do: compile_test(test, path, 0)

  defp compile_test(_test, path, depth) when depth > 16,
    do: {:error, error(:rule_depth_exceeded, path, "rule AST depth exceeds 16")}

  defp compile_test(test, path, depth) when is_map(test) do
    op = value(test, :op)

    cond do
      op not in @supported_ops ->
        {:error,
         error(:unsupported_rule_operator, path ++ [:op], "rule operator is unsupported",
           actual: op
         )}

      op in ["all", "any"] ->
        compile_logical_test(test, path, depth, op)

      op == "not" ->
        with :ok <- known_keys(test, ~w(op rule), path),
             {:ok, child} <- compile_test(value(test, :rule), path ++ [:rule], depth + 1) do
          {:ok, %{"op" => op, "rule" => child}}
        end

      op == "text.pattern" ->
        compile_pattern(test, path)

      op == "type.is" ->
        compile_type(test, path)

      true ->
        compile_scalar_test(test, path, depth, op)
    end
  end

  defp compile_test(_test, path, _depth),
    do: {:error, error(:invalid_rule_test, path, "rule tests must be maps")}

  defp compile_pattern(test, path) do
    with :ok <- known_keys(test, ~w(op profile pattern match flags), path),
         "ascii_v1" <- value(test, :profile),
         pattern when is_binary(pattern) <- value(test, :pattern),
         true <- byte_size(pattern) in 1..256,
         true <- ascii?(pattern),
         mode when mode in ["full", "search"] <- value(test, :match),
         flags when flags in [nil, []] <- value(test, :flags, []),
         {:ok, _automaton} <- Pattern.compile(pattern) do
      {:ok,
       %{
         "op" => "text.pattern",
         "profile" => "ascii_v1",
         "pattern" => pattern,
         "match" => mode,
         "flags" => []
       }}
    else
      {:error, :evaluation_limit} ->
        {:error, error(:evaluation_limit, path, "text pattern exceeds the compilation budget")}

      {:error, reason} ->
        {:error,
         error(:invalid_text_pattern, path, "text pattern is invalid", reason: inspect(reason))}

      _ ->
        {:error,
         error(
           :invalid_text_pattern,
           path,
           "text.pattern requires bounded ascii_v1 syntax, full/search mode, and no flags"
         )}
    end
  end

  defp compile_type(test, path) do
    supported = ~w(text string integer decimal boolean collection object)

    with :ok <- known_keys(test, ~w(op type), path),
         type when is_binary(type) <- value(test, :type) do
      if type in supported do
        {:ok, %{"op" => "type.is", "type" => if(type == "string", do: "text", else: type)}}
      else
        invalid_type_rule(path, supported)
      end
    else
      _ -> invalid_type_rule(path, supported)
    end
  end

  defp invalid_type_rule(path, supported) do
    {:error,
     error(:invalid_type_rule, path ++ [:type], "type.is requires a supported portable type",
       supported: supported
     )}
  end

  defp compile_bounds(test, path, allowed, default_unit) do
    with :ok <- known_keys(test, allowed, path),
         :ok <- non_negative_optional(value(test, :min), path ++ [:min]),
         :ok <- non_negative_optional(value(test, :max), path ++ [:max]),
         :ok <- non_negative_optional(value(test, :exact), path ++ [:exact]),
         :ok <- valid_bounds(value(test, :min), value(test, :max), value(test, :exact), path) do
      unit = value(test, :unit, default_unit)

      if default_unit && unit != default_unit do
        {:error,
         error(:invalid_rule_length_unit, path ++ [:unit], "v1 text length uses unicode_scalar")}
      else
        {:ok,
         compact(%{
           "op" => value(test, :op),
           "min" => value(test, :min),
           "max" => value(test, :max),
           "exact" => value(test, :exact),
           "unit" => unit
         })}
      end
    end
  end

  defp compile_number_bound(test, path) do
    with :ok <- known_keys(test, ~w(op bound), path),
         {:ok, bound} <- number_literal(value(test, :bound), path ++ [:bound]) do
      {:ok, %{"op" => value(test, :op), "bound" => bound}}
    end
  end

  defp compile_number_range(test, path) do
    with :ok <- known_keys(test, ~w(op min max include_min include_max), path),
         {:ok, minimum} <- number_literal(value(test, :min), path ++ [:min]),
         {:ok, maximum} <- number_literal(value(test, :max), path ++ [:max]),
         true <- is_boolean(value(test, :include_min, true)),
         true <- is_boolean(value(test, :include_max, true)),
         true <- Decimal.compare(minimum.decimal, maximum.decimal) != :gt do
      {:ok,
       %{
         "op" => "number.range",
         "min" => minimum,
         "max" => maximum,
         "include_min" => value(test, :include_min, true),
         "include_max" => value(test, :include_max, true)
       }}
    else
      false ->
        {:error,
         error(:invalid_numeric_range, path, "numeric range minimum must not exceed maximum")}

      {:error, _error} = error ->
        error
    end
  end

  defp compile_number_multiple(test, path) do
    with :ok <- known_keys(test, ~w(op factor), path),
         {:ok, factor} <- number_literal(value(test, :factor), path ++ [:factor]),
         false <- Decimal.equal?(factor.decimal, Decimal.new(0)) do
      {:ok, %{"op" => "number.multiple_of", "factor" => factor}}
    else
      true ->
        {:error,
         error(:invalid_numeric_factor, path ++ [:factor], "multiple_of factor must not be zero")}

      {:error, _error} = error ->
        error
    end
  end

  defp compile_values(test, path) do
    with :ok <- known_keys(test, ~w(op values), path),
         values when is_list(values) and values != [] <- value(test, :values),
         true <- Enum.all?(values, &portable_literal?/1) do
      {:ok, %{"op" => value(test, :op), "values" => values}}
    else
      _ ->
        {:error,
         error(
           :invalid_membership_rule,
           path ++ [:values],
           "membership rules require a non-empty values list"
         )}
    end
  end

  defp compile_unique_by(test, path) do
    with :ok <- known_keys(test, ~w(op paths), path),
         paths when is_list(paths) and paths != [] <- value(test, :paths),
         true <- Enum.all?(paths, &valid_semantic_path?/1),
         paths = Enum.map(paths, &Enum.map(&1, fn segment -> to_string(segment) end)),
         true <- MapSet.size(MapSet.new(paths)) == length(paths) do
      {:ok,
       %{
         "op" => "collection.unique_by",
         "paths" => paths
       }}
    else
      _ ->
        {:error,
         error(
           :invalid_unique_rule,
           path ++ [:paths],
           "collection.unique_by requires non-empty unique semantic paths"
         )}
    end
  end

  defp compile_collection_sum(test, path) do
    with :ok <- known_keys(test, ~w(op path min max exact), path),
         {:ok, sum_path} <- semantic_path(value(test, :path), path ++ [:path]),
         {:ok, minimum} <- optional_number_literal(value(test, :min), path ++ [:min]),
         {:ok, maximum} <- optional_number_literal(value(test, :max), path ++ [:max]),
         {:ok, exact} <- optional_number_literal(value(test, :exact), path ++ [:exact]),
         :ok <- valid_numeric_bounds(minimum, maximum, exact, path) do
      {:ok,
       compact(%{
         "op" => "collection.sum",
         "path" => sum_path,
         "min" => minimum,
         "max" => maximum,
         "exact" => exact
       })}
    end
  end

  defp compile_object_shape(test, path, depth) do
    with :ok <- known_keys(test, ~w(op required properties additional), path),
         required when is_list(required) <- value(test, :required, []),
         true <- Enum.all?(required, &object_key?/1),
         properties when is_map(properties) <- value(test, :properties, %{}),
         false <- is_struct(properties),
         true <- map_size(properties) > 0,
         additional when is_boolean(additional) <- value(test, :additional),
         {:ok, compiled_properties} <- compile_object_properties(properties, path, depth),
         true <- Enum.all?(required, &Map.has_key?(compiled_properties, to_string(&1))) do
      {:ok,
       %{
         "op" => "object.shape",
         "required" => required |> Enum.map(&to_string/1) |> Enum.sort(),
         "properties" => compiled_properties,
         "additional" => additional
       }}
    else
      _ ->
        {:error,
         error(
           :invalid_object_shape_rule,
           path,
           "object.shape requires declared properties, required keys within them, and an explicit additional policy"
         )}
    end
  end

  defp compile_object_properties(properties, path, depth) do
    if map_size(properties) <= 64 and
         Enum.all?(Map.keys(properties), &object_key?/1) and
         Map.keys(properties) |> Enum.map(&to_string/1) |> Enum.uniq() |> length() ==
           map_size(properties) do
      properties
      |> Enum.sort_by(fn {key, _test} -> to_string(key) end)
      |> Enum.reduce_while({:ok, %{}}, fn {key, property_test}, {:ok, acc} ->
        compile_object_property(property_test, path, key, depth, acc)
      end)
    else
      {:error,
       error(
         :invalid_object_shape_rule,
         path ++ [:properties],
         "object properties must be at most 64 unique non-empty keys"
       )}
    end
  end

  defp object_key?(value), do: is_atom(value) or (is_binary(value) and String.trim(value) != "")

  defp compile_path_test(test, path, depth) do
    with :ok <- known_keys(test, ~w(op path test), path),
         {:ok, target_path} <- semantic_path(value(test, :path), path ++ [:path]),
         {:ok, nested_test} <- compile_test(value(test, :test), path ++ [:test], depth + 1) do
      {:ok, %{"op" => "path.test", "path" => target_path, "test" => nested_test}}
    else
      _ ->
        {:error,
         error(
           :invalid_path_test_rule,
           path,
           "path.test requires a non-empty semantic path and a valid nested rule test"
         )}
    end
  end

  defp compile_text_operand(test, path) do
    with :ok <- known_keys(test, ~w(op text), path),
         text when is_binary(text) <- value(test, :text) do
      {:ok, %{"op" => value(test, :op), "text" => text}}
    else
      _ -> {:error, error(:invalid_text_rule, path, "text rule requires a string operand")}
    end
  end

  defp compile_literal_operand(test, path) do
    with :ok <- known_keys(test, ~w(op value), path),
         true <- has_key?(test, :value),
         true <- portable_literal?(value(test, :value)) do
      {:ok, %{"op" => value(test, :op), "value" => value(test, :value)}}
    else
      _ -> {:error, error(:invalid_value_rule, path, "value comparison requires a value")}
    end
  end

  defp compile_compare_path(test, path) do
    with :ok <- known_keys(test, ~w(op comparison path), path),
         comparison when comparison in ["gt", "gte", "lt", "lte", "eq", "neq"] <-
           value(test, :comparison),
         {:ok, related_path} <- semantic_path(value(test, :path), path ++ [:path]) do
      {:ok, %{"op" => "value.compare_path", "comparison" => comparison, "path" => related_path}}
    else
      {:error, error} ->
        {:error, error}

      _ ->
        {:error,
         error(
           :invalid_related_value_rule,
           path,
           "value.compare_path requires gt/gte/lt/lte/eq/neq and a non-empty semantic path"
         )}
    end
  end

  defp compile_temporal_compare_path(test, path) do
    with :ok <- known_keys(test, ~w(op kind comparison path), path),
         kind when kind in ["date", "time", "instant"] <- value(test, :kind),
         comparison when comparison in ["gt", "gte", "lt", "lte", "eq", "neq"] <-
           value(test, :comparison),
         {:ok, related_path} <- semantic_path(value(test, :path), path ++ [:path]) do
      {:ok,
       %{
         "op" => "temporal.compare_path",
         "kind" => kind,
         "comparison" => comparison,
         "path" => related_path
       }}
    else
      _ ->
        {:error,
         error(
           :invalid_temporal_comparison_rule,
           path,
           "temporal.compare_path requires date/time/instant, gt/gte/lt/lte/eq/neq, and a semantic path"
         )}
    end
  end

  defp compile_leaf(test, path, allowed) do
    with :ok <- known_keys(test, allowed, path), do: {:ok, %{"op" => value(test, :op)}}
  end

  defp validate_binding(id, binding, definitions, normalizers) do
    path = [:rules, :bindings, id]
    definition = Map.get(definitions, binding.rule.id)
    normalizer = binding.normalizer && Map.get(normalizers, binding.normalizer.id)

    rule_errors =
      if is_nil(definition) or definition.version != binding.rule.version,
        do: [
          error(
            :unresolved_rule_reference,
            path ++ [:rule],
            "binding rule id/version does not resolve"
          )
        ],
        else: []

    normalizer_errors =
      if binding.normalizer &&
           (is_nil(normalizer) or normalizer.version != binding.normalizer.version),
         do: [
           error(
             :unresolved_normalizer_reference,
             path ++ [:normalizer],
             "binding normalizer id/version does not resolve"
           )
         ],
         else: []

    rule_errors ++ normalizer_errors
  end

  defp resolve_subjects(contract, normalized) do
    normalized =
      Map.put(
        normalized,
        :rule_source_fields,
        MapSet.new(Core.relation_fields(Map.get(normalized, :source, %{})))
      )

    {bindings, errors} =
      Enum.reduce(contract.bindings, {%{}, []}, fn {id, binding}, {bindings, errors} ->
        case subject_type(binding.subject, normalized) do
          {:ok, type} ->
            related =
              if Map.get(normalized, :json_admission, false),
                do: related_path_errors(binding, contract, normalized),
                else: []

            case resolve_subject_type(binding, type, contract, bindings, id) do
              {:cont, {:ok, bindings}} ->
                {bindings, Enum.reverse(related, errors)}

              {:halt, {:error, error}} ->
                {bindings, Enum.reverse(List.wrap(error), Enum.reverse(related, errors))}
            end

          :error ->
            {bindings,
             [
               error(
                 :unresolved_rule_subject,
                 [:rules, :bindings, id, :subject, :path],
                 "rule subject does not resolve"
               )
               | errors
             ]}
        end
      end)

    if errors == [],
      do: {:ok, %{contract | bindings: bindings}},
      else: {:error, Enum.reverse(errors)}
  end

  # Related semantic paths share the binding namespace. Nested object members
  # are payload data; only the first segment resolves against domain columns.
  defp related_path_errors(%{subject: %{scope: scope}}, _contract, _normalized)
       when scope in ["evidence", "transaction"], do: []

  defp related_path_errors(binding, contract, normalized) do
    definition = Map.fetch!(contract.definitions, binding.rule.id)
    path = [:rules, :definitions, binding.rule.id, :test]

    related_paths(definition.test, path, binding.subject, normalized) ++
      related_paths(
        binding.condition,
        [:rules, :bindings, binding.id, :condition],
        binding.subject,
        normalized
      )
  end

  defp related_paths(test, path, subject, normalized) when is_map(test) do
    own =
      if test["op"] in ["path.test", "value.compare_path", "temporal.compare_path"] do
        target = test["path"]

        if subject[:nested_data] == true or
             match?({:ok, _}, subject_type(%{subject | path: target}, normalized)),
           do: [],
           else: [
             error(:invalid_related_value_rule, path ++ [:path], "related path does not resolve")
           ]
      else
        []
      end

    own ++
      Enum.flat_map(["test", "rule"], fn key ->
        child_subject =
          if key == "test" and test["op"] == "path.test",
            do: Map.put(subject, :nested_data, true),
            else: subject

        related_paths(test[key], path ++ [key], child_subject, normalized)
      end) ++
      (List.wrap(test["rules"])
       |> Enum.with_index()
       |> Enum.flat_map(fn {child, index} ->
         related_paths(child, path ++ [:rules, index], subject, normalized)
       end))
  end

  defp related_paths(_, _, _, _), do: []

  defp subject_type(%{scope: "action_input", action: action, path: [field | _]}, normalized) do
    case normalized |> Map.get(:actions, %{}) |> find_entry(action) |> action_input_spec(field) do
      {:ok, input} -> {:ok, input |> value(:type, "unknown") |> normalize_subject_type()}
      :error -> :error
    end
  end

  defp subject_type(%{scope: "input", path: [field | _]}, normalized) do
    if known_write_subject?(normalized, field) or
         MapSet.member?(normalized.rule_source_fields, field),
       do: {:ok, write_subject_type(normalized, field)},
       else: :error
  end

  defp subject_type(%{scope: scope}, _normalized) when scope in ["transaction", "evidence"],
    do: {:ok, "unknown"}

  defp subject_type(%{scope: "candidate", path: [field | _]}, normalized) do
    cond do
      MapSet.member?(normalized.rule_source_fields, field) ->
        {:ok, source_field_type(normalized, field)}

      known_relationship_subject?(normalized, field) ->
        {:ok, "collection"}

      true ->
        :error
    end
  end

  defp subject_type(_subject, _normalized), do: :error

  defp write_subject_type(normalized, field) do
    if known_relationship_subject?(normalized, field),
      do: "collection",
      else: source_field_type(normalized, field)
  end

  defp source_field_type(normalized, field) do
    normalized
    |> Map.get(:source, %{})
    |> value(:columns, %{})
    |> find_entry(field)
    |> value(:type, "unknown")
    |> normalize_subject_type()
  end

  defp action_input_spec(nil, _field), do: :error

  defp action_input_spec(action, field) do
    direct = action |> value(:inputs, %{}) |> find_entry(field)

    if is_map(direct) do
      {:ok, direct}
    else
      action
      |> value(:variants, [])
      |> List.wrap()
      |> Enum.find_value(:error, fn variant ->
        variant_input(variant, field)
      end)
    end
  end

  defp normalize_subject_type(type) when is_atom(type), do: Atom.to_string(type)
  defp normalize_subject_type(type) when is_binary(type) and type != "", do: type
  defp normalize_subject_type(_type), do: "unknown"

  defp validate_subject_type(_binding, "unknown", _contract), do: :ok

  # Action input schemas describe the transport accepted by an action. They are
  # not yet a portable assertion of the rule subject's semantic type: existing
  # domains commonly declare a string transport input for values normalized or
  # coerced before rule evaluation. Keep the resolved type as compiler metadata,
  # but defer compatibility to runtime until the protocol defines that stronger
  # input-type contract.
  defp validate_subject_type(%{subject: %{scope: "action_input"}}, _type, _contract), do: :ok

  defp validate_subject_type(binding, type, contract) do
    definition = Map.fetch!(contract.definitions, binding.rule.id)
    normalizer = binding.normalizer && Map.fetch!(contract.normalizers, binding.normalizer.id)

    cond do
      not test_subject_compatible?(definition.test, type) ->
        {:error,
         error(
           :rule_subject_type_mismatch,
           [:rules, :bindings, binding.id, :subject],
           "rule predicate is incompatible with its resolved subject type",
           subject_type: type,
           operator: definition.test["op"]
         )}

      normalizer && type not in ["string", "text", "citext"] ->
        {:error,
         error(
           :rule_subject_type_mismatch,
           [:rules, :bindings, binding.id, :normalizer],
           "text normalizers require a text subject type",
           subject_type: type
         )}

      true ->
        :ok
    end
  end

  defp test_subject_compatible?(%{"op" => op, "rules" => rules}, type) when op in ["all", "any"],
    do: Enum.all?(rules, &test_subject_compatible?(&1, type))

  defp test_subject_compatible?(%{"op" => "not", "rule" => rule}, type),
    do: test_subject_compatible?(rule, type)

  defp test_subject_compatible?(%{"op" => "path.test"}, _type), do: true

  defp test_subject_compatible?(%{"op" => "object.shape"}, type),
    do: type in ["map", "object"]

  defp test_subject_compatible?(%{"op" => op}, type)
       when op in [
              "text.nonblank",
              "text.length",
              "text.pattern",
              "text.prefix",
              "text.suffix",
              "text.contains"
            ],
       do: type in ["string", "text", "citext"]

  defp test_subject_compatible?(%{"op" => op}, type)
       when op in [
              "number.gt",
              "number.gte",
              "number.lt",
              "number.lte",
              "number.range",
              "number.integer",
              "number.multiple_of"
            ],
       do: type in ["integer", "decimal", "numeric"]

  defp test_subject_compatible?(%{"op" => op}, type)
       when op in ["collection.count", "collection.sum", "collection.unique_by"],
       do: type == "collection"

  defp test_subject_compatible?(%{"op" => op}, type)
       when op in ["temporal.date", "temporal.time", "temporal.instant"],
       do: type in ["date", "time", "datetime", "utc_datetime", "naive_datetime"]

  defp test_subject_compatible?(_test, _type), do: true

  defp known_write_subject?(normalized, field) do
    writes = Map.get(normalized, :writes, %{})

    field in entry_ids(value(writes, :fields, %{})) or
      field in entry_ids(value(writes, :relationships, %{}))
  end

  defp known_relationship_subject?(normalized, field) do
    normalized
    |> Map.get(:writes, %{})
    |> value(:relationships, %{})
    |> entry_ids()
    |> MapSet.member?(field)
  end

  @spec entry_ids(term()) :: MapSet.t(String.t())
  defp entry_ids(entries) when is_map(entries),
    do: MapSet.new(entries, fn {id, _} -> to_string(id) end)

  defp entry_ids(_entries), do: MapSet.new([], &to_string/1)

  defp find_entry(entries, id) when is_map(entries) do
    case Enum.find(entries, fn {candidate, _value} ->
           Selecto.Rule.Identity.normalize(candidate) == id
         end) do
      {_key, value} -> value
      nil -> nil
    end
  end

  defp find_entry(entries, id) when is_list(entries) do
    Enum.find_value(entries, fn
      {key, spec} -> if Selecto.Rule.Identity.normalize(key) == id, do: spec
      %{} = spec -> if Selecto.Rule.Identity.entry(spec, true) == id, do: spec
      _ -> nil
    end)
  end

  defp find_entry(_entries, _id), do: nil

  defp finish(contract) do
    features = required_features(contract, contract.bindings)

    semantic = %{
      schema: @schema,
      definitions: contract.definitions,
      normalizers: contract.normalizers,
      bindings: portable_bindings(contract.bindings),
      required_features: features
    }

    fingerprint = semantic_fingerprint(semantic)

    %{
      contract
      | fingerprint: fingerprint,
        required_features: features,
        compiled: CompiledPlan.build(contract)
    }
  end

  defp required_features(contract, bindings) do
    definition_ids = MapSet.new(bindings, fn {_id, binding} -> binding.rule.id end)

    definition_features =
      contract.definitions
      |> Enum.filter(fn {id, _definition} -> MapSet.member?(definition_ids, id) end)
      |> Enum.flat_map(fn {_id, definition} -> test_features(definition.test) end)

    condition_features =
      bindings
      |> Enum.flat_map(fn
        {_id, %{condition: nil}} -> []
        {_id, binding} -> ["rule:condition" | test_features(binding.condition)]
      end)

    normalizer_features =
      bindings
      |> Enum.flat_map(fn
        {_id, %{normalizer: nil}} ->
          []

        {_id, binding} ->
          contract.normalizers
          |> Map.fetch!(binding.normalizer.id)
          |> Map.fetch!(:steps)
          |> Enum.map(&"normalizer:#{&1["op"]}")
      end)

    native_constraint_features =
      bindings
      |> Enum.flat_map(fn
        {_id, %{native_constraint: native}} -> ["native_constraint:#{native.adapter}"]
        _ -> []
      end)

    stage_features =
      Enum.map(bindings, fn {_id, binding} -> "rule_stage:#{binding.stage}" end)

    (definition_features ++
       condition_features ++ normalizer_features ++ native_constraint_features ++ stage_features)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp evaluation_markers(bindings) do
    binding_markers =
      bindings
      |> Enum.sort_by(fn {id, _binding} -> id end)
      |> Enum.map(fn {id, binding} ->
        %{
          "binding" => id,
          "stage" => binding.stage,
          "local_eligible" => binding.stage in ["input", "action_input"],
          "server_required" => true,
          "external_evidence_required" => binding.stage == "evidence"
        }
      end)

    %{
      "client_results_authoritative" => false,
      "server_revalidation_required" => binding_markers != [],
      "bindings" => binding_markers
    }
  end

  defp portable_bindings(bindings),
    do: Map.new(bindings, fn {id, binding} -> {id, portable_binding(binding)} end)

  defp portable_binding(binding), do: Map.delete(binding, :subject_type)

  defp semantic_fingerprint(value) do
    digest =
      :crypto.hash(:sha256, canonical_json(value))
      |> Base.encode16(case: :lower)

    "sha256:#{digest}"
  end

  def canonical_json(value),
    do: value |> portable() |> encode_canonical_json() |> IO.iodata_to_binary()

  defp encode_canonical_json(map) when is_map(map) do
    members =
      map
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
      |> Enum.map(fn {key, value} ->
        [Jason.encode!(to_string(key)), ?:, encode_canonical_json(value)]
      end)

    [?{, Enum.intersperse(members, ?,), ?}]
  end

  defp encode_canonical_json(list) when is_list(list),
    do: [?[, Enum.intersperse(Enum.map(list, &encode_canonical_json/1), ?,), ?]]

  defp encode_canonical_json(value)
       when is_binary(value) or is_integer(value) or is_boolean(value) or is_nil(value),
       do: Jason.encode!(value)

  defp test_features(%{"op" => op} = test) when op in ["all", "any"],
    do: ["rule:logic", "rule:#{op}"] ++ Enum.flat_map(test["rules"], &test_features/1)

  defp test_features(%{"op" => "not", "rule" => rule}),
    do: ["rule:logic", "rule:not" | test_features(rule)]

  defp test_features(%{"op" => "path.test", "test" => test}),
    do: ["rule:path.test" | test_features(test)]

  defp test_features(%{"op" => op}), do: ["rule:#{op}"]

  defp known_keys(map, allowed, path) do
    unknown =
      map |> Map.keys() |> Enum.map(&maybe_id/1) |> Enum.reject(&(&1 in allowed)) |> Enum.sort()

    if unknown == [],
      do: :ok,
      else:
        {:error,
         error(:unknown_rule_option, path, "rule contains unsupported options", options: unknown)}
  end

  defp positive_version(version, _path) when is_integer(version) and version > 0,
    do: {:ok, if(version <= 9_007_199_254_740_991, do: version, else: Integer.to_string(version))}

  defp positive_version(version, path) when is_binary(version) and byte_size(version) <= 4096 do
    if Regex.match?(~r/\A[1-9][0-9]*\z/, version),
      do:
        {:ok,
         if(
           byte_size(version) < 16 or (byte_size(version) == 16 and version <= "9007199254740991"),
           do: String.to_integer(version),
           else: version
         )},
      else: invalid_version(path)
  end

  defp positive_version(_version, path), do: invalid_version(path)

  defp invalid_version(path),
    do:
      {:error,
       error(
         :invalid_rule_version,
         path,
         "rule versions must be positive integers or canonical digit strings of at most 4096 bytes"
       )}

  defp semantic_path(path, error_path) when is_list(path) and path != [] do
    if Enum.all?(path, &non_empty_id?/1) do
      {:ok, Enum.map(path, &to_string/1)}
    else
      {:error,
       error(
         :invalid_rule_path,
         error_path ++ [Enum.find_index(path, &(not non_empty_id?(&1)))],
         "rule paths must contain non-empty string/atom segments"
       )}
    end
  end

  defp semantic_path(_path, error_path),
    do:
      {:error,
       error(
         :invalid_rule_path,
         error_path,
         "rule paths must be non-empty lists of non-empty string/atom segments"
       )}

  defp valid_semantic_path?(path),
    do: is_list(path) and path != [] and Enum.all?(path, &non_empty_id?/1)

  defp operations(operations, path) when is_list(operations) do
    values = Enum.map(operations, &maybe_id/1)

    if Enum.all?(values, &(&1 in ~w(insert update delete upsert))) and
         MapSet.size(MapSet.new(values)) == length(values),
       do: {:ok, values},
       else:
         {:error,
          error(
            :invalid_rule_operations,
            path,
            "rule operations must be unique insert, update, delete, or upsert values"
          )}
  end

  defp operations(_operations, path),
    do: {:error, error(:invalid_rule_operations, path, "rule operations must be a list")}

  defp enum(value, allowed, path) do
    value = if is_atom(value), do: Atom.to_string(value), else: value

    if value in allowed,
      do: {:ok, value},
      else:
        {:error,
         error(:invalid_rule_enum, path, "rule value is unsupported",
           actual: value,
           allowed: allowed
         )}
  end

  defp non_negative_optional(nil, _path), do: :ok

  defp non_negative_optional(value, _path)
       when is_integer(value) and value >= 0 and value <= @max_json_integer, do: :ok

  defp non_negative_optional(_value, path),
    do: {:error, error(:invalid_rule_bound, path, "rule bounds must be non-negative integers")}

  defp valid_bounds(minimum, maximum, exact, path) do
    cond do
      missing_bounds?(minimum, maximum, exact) ->
        {:error, error(:missing_rule_bound, path, "rule requires min, max, or exact")}

      conflicting_bounds?(minimum, maximum, exact) ->
        {:error, error(:conflicting_rule_bounds, path, "exact cannot be combined with min/max")}

      is_integer(minimum) and is_integer(maximum) and minimum > maximum ->
        {:error, error(:invalid_rule_bounds, path, "minimum must not exceed maximum")}

      true ->
        :ok
    end
  end

  defp number_literal(%Decimal{} = literal, path) do
    case decimal(literal) do
      {:ok, decimal} ->
        {:ok, %{type: "decimal", value: Decimal.to_string(decimal, :normal), decimal: decimal}}

      :error ->
        {:error,
         error(:invalid_number_literal, path, "numeric literals must be finite exact values")}
    end
  end

  defp number_literal(%{}, path),
    do:
      {:error,
       error(
         :invalid_number_literal,
         path,
         "authored numbers must be exact integers or decimal strings"
       )}

  defp number_literal(value, path) do
    case decimal(value) do
      {:ok, decimal} ->
        {:ok,
         %{
           type: if(is_integer(value), do: "integer", else: "decimal"),
           value: to_string(value),
           decimal: decimal
         }}

      :error ->
        {:error,
         error(
           :invalid_number_literal,
           path,
           "numeric literals must be exact integers or decimal strings"
         )}
    end
  end

  defp optional_number_literal(nil, _path), do: {:ok, nil}
  defp optional_number_literal(value, path), do: number_literal(value, path)

  defp valid_numeric_bounds(minimum, maximum, exact, path) do
    cond do
      missing_bounds?(minimum, maximum, exact) ->
        {:error, error(:missing_rule_bound, path, "rule requires min, max, or exact")}

      conflicting_bounds?(minimum, maximum, exact) ->
        {:error, error(:conflicting_rule_bounds, path, "exact cannot be combined with min/max")}

      minimum && maximum && Decimal.compare(minimum.decimal, maximum.decimal) == :gt ->
        {:error, error(:invalid_rule_bounds, path, "minimum must not exceed maximum")}

      true ->
        :ok
    end
  end

  defp decimal(value) when is_integer(value) do
    if abs(value) <= @max_json_integer,
      do: {:ok, Decimal.new(value)},
      else: :error
  end

  defp decimal(value) when is_binary(value) and byte_size(value) <= @max_numeric_literal_bytes do
    if Regex.match?(~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/, value) do
      # Decimal 3 would otherwise refuse literals beyond decimal128's 34
      # digits; this contract's own byte bound is the only literal cap.
      case Decimal.parse(value,
             max_digits: @max_numeric_literal_bytes,
             max_exponent: @max_numeric_literal_bytes
           ) do
        {decimal, ""} -> {:ok, decimal}
        _ -> :error
      end
    else
      :error
    end
  end

  defp decimal(%Decimal{coef: coefficient, exp: exponent, sign: sign} = value)
       when is_integer(coefficient) and coefficient >= 0 and sign in [-1, 1] and
              is_integer(exponent) and
              abs(exponent) <= @max_numeric_literal_bytes do
    coefficient_bytes = byte_size(Integer.to_string(coefficient))
    # Bound expansion before serializing the exact value for the fingerprint.
    expanded_bytes =
      if exponent < 0,
        do: max(coefficient_bytes, 1 - exponent) + 2,
        else: coefficient_bytes + exponent

    expanded_bytes = expanded_bytes + if(sign < 0, do: 1, else: 0)
    if expanded_bytes <= @max_numeric_literal_bytes, do: {:ok, value}, else: :error
  end

  defp decimal(_value), do: :error

  defp ascii?(value), do: value |> :binary.bin_to_list() |> Enum.all?(&(&1 < 128))

  defp portable_literal?(value)
       when is_nil(value) or is_boolean(value) or is_binary(value),
       do: true

  defp portable_literal?(value) when is_integer(value), do: abs(value) <= @max_json_integer

  defp portable_literal?(values) when is_list(values), do: Enum.all?(values, &portable_literal?/1)

  defp portable_literal?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, item} ->
      (is_atom(key) or is_binary(key)) and portable_literal?(item)
    end)
  end

  defp portable_literal?(_value), do: false

  defp non_empty_id?(value),
    do:
      (is_atom(value) and value not in [nil, true, false]) or
        (is_binary(value) and value != "")

  defp native_constraint_id(value, path) do
    if is_binary(value) and String.match?(value, ~r/\A[A-Za-z][A-Za-z0-9_.-]*\z/) do
      {:ok, value}
    else
      {:error,
       error(
         :invalid_native_constraint,
         path,
         "native constraint adapter and name must start with a letter and use letters, numbers, dots, dashes, or underscores"
       )}
    end
  end

  defp maybe_id(nil), do: nil
  defp maybe_id(value) when is_atom(value), do: Atom.to_string(value)
  defp maybe_id(value) when is_binary(value), do: value
  defp maybe_id(_value), do: nil
  defp plural(:definition), do: :definitions
  defp plural(:normalizer), do: :normalizers
  defp plural(:binding), do: :bindings
  defp kind(value) when is_map(value), do: :map
  defp kind(value) when is_list(value), do: :list
  defp kind(value) when is_binary(value), do: :string
  defp kind(value) when is_integer(value), do: :integer
  defp kind(nil), do: :null
  defp kind(_value), do: :other

  defp value(map, key, default \\ nil) do
    case Core.fetch_map_value(map, key) do
      :__missing__ -> default
      value -> value
    end
  end

  defp has_key?(map, key), do: Core.has_key?(map, key)
  defp string_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp portable(%{type: type, value: value, decimal: %Decimal{}}),
    do: %{"type" => type, "value" => value, "decimal" => value}

  defp portable(%Decimal{} = value), do: Decimal.to_string(value, :normal)

  defp portable(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), portable(value)} end)

  defp portable(list) when is_list(list), do: Enum.map(list, &portable/1)
  defp portable(value) when is_boolean(value) or is_nil(value), do: value
  defp portable(value) when is_atom(value), do: Atom.to_string(value)
  defp portable(value), do: value

  defp error(code, path, message, attrs \\ []),
    do: attrs |> Map.new() |> Map.merge(%{code: code, path: path, message: message})

  defp compile_normalizer_step(step, index, acc, path) do
    step_path = path ++ [index]
    op = value(step, :op)

    cond do
      not is_map(step) ->
        {:halt, {:error, error(:invalid_normalizer, step_path, "normalizer steps must be maps")}}

      op not in @supported_normalizers ->
        {:halt,
         {:error,
          error(:unsupported_normalizer, step_path ++ [:op], "normalizer is unsupported",
            actual: op
          )}}

      true ->
        case compile_step(step, step_path) do
          {:ok, compiled} -> {:cont, {:ok, acc ++ [compiled]}}
          {:error, error} -> {:halt, {:error, error}}
        end
    end
  end

  defp compile_logical_test(test, path, depth, op) do
    children = value(test, :rules)

    with :ok <- known_keys(test, ~w(op rules), path) do
      if is_list(children) and children != [] do
        children
        |> Enum.with_index()
        |> Enum.reduce_while({:ok, []}, fn {child, index}, {:ok, acc} ->
          compile_logical_child(child, path, index, depth, acc)
        end)
        |> case do
          {:ok, compiled} -> {:ok, %{"op" => op, "rules" => compiled}}
          error -> error
        end
      else
        {:error,
         error(
           :invalid_logical_rule,
           path ++ [:rules],
           "all/any require a non-empty rules list"
         )}
      end
    end
  end

  defp compile_scalar_test(test, path, depth, op) do
    cond do
      op == "text.length" ->
        compile_bounds(test, path, ~w(op min max exact unit), "unicode_scalar")

      op == "collection.count" ->
        compile_bounds(test, path, ~w(op min max exact), nil)

      op == "collection.sum" ->
        compile_collection_sum(test, path)

      op in ["number.gt", "number.gte", "number.lt", "number.lte"] ->
        compile_number_bound(test, path)

      op == "number.range" ->
        compile_number_range(test, path)

      op == "number.multiple_of" ->
        compile_number_multiple(test, path)

      true ->
        compile_structured_test(test, path, depth, op)
    end
  end

  defp compile_structured_test(test, path, depth, op) do
    cond do
      op in ["membership.in", "membership.not_in"] ->
        compile_values(test, path)

      op == "collection.unique_by" ->
        compile_unique_by(test, path)

      op == "object.shape" ->
        compile_object_shape(test, path, depth)

      op == "path.test" ->
        compile_path_test(test, path, depth)

      true ->
        compile_operand_test(test, path, op)
    end
  end

  defp compile_operand_test(test, path, op) do
    cond do
      op in ["text.prefix", "text.suffix", "text.contains"] ->
        compile_text_operand(test, path)

      op in ["value.eq", "value.neq"] ->
        compile_literal_operand(test, path)

      op == "value.compare_path" ->
        compile_compare_path(test, path)

      op == "temporal.compare_path" ->
        compile_temporal_compare_path(test, path)

      true ->
        compile_leaf(test, path, ~w(op))
    end
  end

  defp compile_object_property(property_test, path, key, depth, acc) do
    case compile_test(property_test, path ++ [:properties, to_string(key)], depth + 1) do
      {:ok, compiled} -> {:cont, {:ok, Map.put(acc, to_string(key), compiled)}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp resolve_subject_type(binding, type, contract, bindings, id) do
    case validate_subject_type(binding, type, contract) do
      :ok ->
        {:cont, {:ok, Map.put(bindings, id, Map.put(binding, :subject_type, type))}}

      {:error, error} ->
        {:halt, {:error, error}}
    end
  end

  defp variant_input(variant, field) do
    case variant |> value(:inputs, %{}) |> find_entry(field) do
      input when is_map(input) -> {:ok, input}
      _ -> false
    end
  end

  defp missing_bounds?(minimum, maximum, exact),
    do: is_nil(minimum) and is_nil(maximum) and is_nil(exact)

  defp conflicting_bounds?(minimum, maximum, exact),
    do: not is_nil(exact) and (not is_nil(minimum) or not is_nil(maximum))

  defp compile_logical_child(child, path, index, depth, acc) do
    case compile_test(child, path ++ [:rules, index], depth + 1) do
      {:ok, compiled} -> {:cont, {:ok, acc ++ [compiled]}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end
end
