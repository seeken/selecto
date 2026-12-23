defmodule Selecto.Rule.FieldRules do
  @moduledoc "Deterministic lowering of field-local maps and keyword rules into Data Rules v1."
  @simple %{
    "gt" => {"number.gt", "bound"},
    "gte" => {"number.gte", "bound"},
    "lt" => {"number.lt", "bound"},
    "lte" => {"number.lte", "bound"},
    "integer" => {"number.integer", nil},
    "multiple_of" => {"number.multiple_of", "factor"},
    "prefix" => {"text.prefix", "text"},
    "suffix" => {"text.suffix", "text"},
    "contains" => {"text.contains", "text"},
    "nonblank" => {"text.nonblank", nil},
    "present" => {"presence.required", nil},
    "not_null" => {"presence.non_null", nil},
    "absent" => {"presence.absent", nil},
    "type" => {"type.is", "type"},
    "one_of" => {"membership.in", "values"},
    "not_one_of" => {"membership.not_in", "values"},
    "eq" => {"value.eq", "value"},
    "neq" => {"value.neq", "value"}
  }
  @checks Map.keys(@simple) ++
            ~w(between length pattern count sum unique_by equals_field compare_field all any not)
  @metadata ~w(message when id on stage enforcement version)

  def lower(domain) when is_map(domain) do
    case collect(domain) do
      {:ok, lowered, origins, [], _locations} -> {:ok, lowered, origins}
      {:ok, _lowered, _origins, errors, _locations} -> {:error, errors}
      {:error, _} = error -> error
    end
  end

  @doc false
  def collect(domain) when is_map(domain) do
    try do
      writes = map_or_empty(get(domain, :writes, %{}))
      refuse(writes)
      source = get(domain, :source, %{})

      if has?(source, :table) and
           (map_size(writes) > 0 or get(domain, :actions, %{}) not in [nil, %{}, []]),
         do: fail("simple source.table writes are unsupported; use canonical source.source_table")

      rules =
        syntax(
          get(domain, :rules) ||
            %{
              schema: "selecto.data_rules.v1",
              definitions: %{},
              normalizers: %{},
              bindings: %{}
            }
        )

      origins =
        Map.new(map_or_empty(get(rules, :bindings, %{})), fn {id, _} ->
          {to_string(id), "top-level"}
        end)

      state = %{origins: origins, locations: %{}, errors: []}

      {writes, rules, state} =
        Enum.reduce([:fields, :relationships], {writes, rules, state}, fn kind, {w, r, o} ->
          {specs, r, o} = locations(get(w, kind, %{}), kind, nil, nil, r, o)
          {if(has?(w, kind) or specs != %{}, do: put(w, kind, specs), else: w), r, o}
        end)

      {actions, rules, state} =
        Enum.reduce(registry(get(domain, :actions, %{})), {%{}, rules, state}, fn {action, spec},
                                                                                  {a, r, o} ->
          # Preserve admission when replacing the old container-stringification
          # exception with a diagnostic, including when there are no input rules.
          findings =
            Selecto.Domain.Contract.Actions.execution_operation_shape_errors(
              get(spec, :execution),
              [:actions, action]
            )

          o = %{o | errors: Enum.reverse(findings, o.errors)}
          raw_operation = get(get(spec, :execution, %{}), :operation)
          operation = if is_binary(raw_operation) or is_atom(raw_operation), do: raw_operation

          {inputs, r, o} =
            locations(get(spec, :inputs, %{}), :inputs, to_string(action), operation, r, o)

          {Map.put(
             a,
             action,
             if(has?(spec, :inputs), do: put(spec, :inputs, inputs), else: spec)
           ), r, o}
        end)

      %{origins: origins, errors: errors, locations: locations} = state
      domain = if is_map(get(domain, :writes)), do: put(domain, :writes, writes), else: domain

      domain =
        if get(domain, :actions),
          do: put(domain, :actions, restore_registry(actions, get(domain, :actions))),
          else: domain

      domain =
        if map_size(map_or_empty(get(rules, :bindings, %{}))) > 0 or has?(domain, :rules),
          do:
            put(
              domain,
              :rules,
              if(Enum.any?(origins, fn {_, o} -> o != "top-level" end),
                do: rules,
                else: get(domain, :rules, rules)
              )
            ),
          else: domain

      compiled_errors =
        if Enum.any?(origins, fn {_, origin} -> origin != "top-level" end) do
          case Selecto.Rule.Contract.compile_rules(rules, diagnostics: :portable) do
            {:ok, _} -> []
            {:error, findings} -> Selecto.Rule.Contract.remap_locations(findings, locations)
          end
        else
          []
        end

      {:ok, domain, origins, Enum.reverse(errors) ++ compiled_errors, locations}
    catch
      {:field_rules, error} -> {:error, [error]}
    end
  end

  def rule(check, opts \\ []) do
    Map.merge(object(check), object(opts))
  end

  def field_rule(domain, field, check, opts \\ []),
    do: append(domain, [:writes, :fields, field, :rules], rule(check, opts))

  def relationship_rule(domain, field, check, opts \\ []),
    do: append(domain, [:writes, :relationships, field, :rules], rule(check, opts))

  def input_rule(domain, action, input, check, opts \\ []),
    do: append(domain, [:actions, action, :inputs, input, :rules], rule(check, opts))

  def normalize_field(domain, field, steps),
    do: append_steps(domain, [:writes, :fields, field, :normalize], steps)

  def normalize_input(domain, action, input, steps),
    do: append_steps(domain, [:actions, action, :inputs, input, :normalize], steps)

  defp append_steps(domain, path, steps), do: Enum.reduce(steps, domain, &append(&2, path, &1))
  defp append(map, [key], entry), do: put(map, key, get(map, key, []) ++ [entry])

  defp append(map, [key | rest], entry),
    do: put(map, key, append(get(map, key, %{}), rest, entry))

  # `[[:sku], [:kind, :position]]`: each group is unique within its parent.
  defp child_groups?(spec) do
    source = spec |> get(:domain, %{}) |> child_source()

    fields =
      MapSet.new(
        List.wrap(get(source, :fields, [])) ++ Map.keys(object(get(source, :columns, %{}))),
        &to_string/1
      )

    case get(spec, :unique_by) do
      [_ | _] = groups ->
        Enum.all?(groups, fn group ->
          is_list(group) and group != [] and
            Enum.all?(group, fn field ->
              (is_atom(field) or is_binary(field)) and to_string(field) in fields
            end)
        end)

      _other ->
        false
    end
  end

  defp child_source(domain) when is_map(domain), do: domain |> get(:source, %{}) |> object()
  defp child_source(_module), do: %{}

  defp locations(specs, kind, action, operation, rules, origins) when is_map(specs) do
    _ = if kind == :inputs, do: registry(specs, true)

    Enum.reduce(
      Enum.sort_by(specs, fn {id, _} -> to_string(id) end),
      {%{}, rules, origins},
      fn {field, spec}, {out, r, o} ->
        field_path =
          if action,
            do: ["actions", action, "inputs", to_string(field)],
            else: ["writes", to_string(kind), to_string(field)]

        try do
          if is_map(spec) or Keyword.keyword?(spec) do
            spec = object(spec)

            if has?(spec, :validations),
              do:
                fail(
                  "field validations is unsupported; use rules (validators is the deprecated alias)"
                )

            if has?(spec, :constraints),
              do: fail("field constraints is not enforced; use field rules")

            if kind == :relationships and has?(spec, :unique_by) and not child_groups?(spec),
              do:
                fail(
                  "relationship unique_by requires groups of declared child fields; use relationship rules with unique_by"
                )

            if kind == :relationships and has?(spec, :normalize),
              do: fail("relationship normalize is unsupported; put normalize on child fields")

            if kind != :fields and has?(spec, :validators),
              do: fail("validators is only a write-field alias; use rules")

            entries = get(spec, :rules, [])
            if not is_list(entries), do: fail("rules must be an array")

            entries =
              Enum.map(entries, &{&1, "field rule"}) ++
                Enum.map(aliases(get(spec, :validators, [])), &{&1, "validator alias"})

            if action && is_nil(operation) && (entries != [] or has?(spec, :normalize)),
              do:
                fail(
                  "action #{action} field rules require execution.operation so they can apply",
                  :rule_never_applies
                )

            prefix = if action, do: "#{action}.#{field}", else: to_string(field)
            stage = if action, do: "action_input", else: "candidate"

            default_ops =
              if action, do: [string(operation) || "update"], else: ~w(insert update upsert)

            writable_ops = if action, do: default_ops, else: writable_operations(spec, kind)

            {r, entries} =
              if has?(spec, :normalize) do
                id = prefix <> ".normalize"

                if Map.has_key?(r["normalizers"], id),
                  do: fail("duplicate normalizer id #{id}; use a top-level normalizer binding")

                r =
                  put_in(r, ["normalizers", id], %{
                    "version" => 1,
                    "steps" => steps(get(spec, :normalize))
                  })

                # The contract defines normalization as a separate location binding.
                {r,
                 entries ++
                   [
                     {%{
                        "id" => id,
                        "any" => [%{"present" => true}, %{"absent" => true}],
                        "on" => default_ops,
                        "stage" => stage
                      }, "field rule"}
                   ]}
              else
                {r, entries}
              end

            {r, o} =
              Enum.reduce(Enum.with_index(entries), {r, o}, fn {{entry, origin}, index}, {r, o} ->
                location =
                  if action,
                    do: ["actions", action, "inputs", to_string(field), "rules", index],
                    else: ["writes", to_string(kind), to_string(field), "rules", index]

                try do
                  entry = syntax(object(entry))
                  {test, check} = test(entry, 0, true)
                  id = Map.get(entry, "id", prefix <> "." <> check)

                  if not is_binary(id) or id == "",
                    do: fail("field rule id must be a nonempty string")

                  if Map.has_key?(r["bindings"], id) or Map.has_key?(r["definitions"], id),
                    do: fail("duplicate rule id #{id}; supply an explicit id")

                  scope = Map.get(entry, "stage", stage)

                  if scope == "action_input" != (stage == "action_input"),
                    do:
                      fail(
                        "action inputs require action_input stage; write fields cannot use action_input"
                      )

                  ops = Map.get(entry, "on", default_ops)

                  if not is_list(ops) or ops == [] or
                       Enum.any?(ops, &(&1 not in ~w(insert update upsert delete))) or
                       length(Enum.uniq(ops)) != length(ops),
                     do: fail("on must be a nonempty array of unique operations")

                  if not Enum.any?(ops, &(&1 in writable_ops)),
                    do:
                      fail(
                        "rule for #{action || field} never applies to #{operation || Enum.join(writable_ops, ",")}",
                        :rule_never_applies
                      )

                  if action && operation && string(operation) not in ops,
                    do:
                      fail(
                        "rule for action #{action} never applies to #{operation}",
                        :rule_never_applies
                      )

                  version = version(Map.get(entry, "version", 1))
                  definition = %{"version" => version, "test" => test}

                  definition =
                    if Map.has_key?(entry, "message") do
                      if not is_binary(entry["message"]),
                        do: fail("field rule message must be a string")

                      Map.put(definition, "message", %{"default" => entry["message"]})
                    else
                      definition
                    end

                  subject = %{"scope" => scope, "path" => [to_string(field)]}
                  subject = if action, do: Map.put(subject, "action", action), else: subject

                  binding = %{
                    "subject" => subject,
                    "operations" => ops,
                    "rule" => %{"id" => id, "version" => version},
                    "enforcement" => Map.get(entry, "enforcement", "required")
                  }

                  binding =
                    if id == prefix <> ".normalize" and has?(spec, :normalize),
                      do: Map.put(binding, "normalizer", %{"id" => id, "version" => 1}),
                      else: binding

                  binding =
                    if Map.has_key?(entry, "when"),
                      do: Map.put(binding, "condition", condition(entry["when"])),
                      else: binding

                  {r
                   |> put_in(["definitions", id], definition)
                   |> put_in(["bindings", id], binding),
                   o
                   |> Map.update!(:origins, &Map.put(&1, id, origin))
                   |> Map.update!(:locations, &Map.put(&1, id, location))}
                catch
                  {:field_rules, error} ->
                    {r,
                     Map.update(
                       o,
                       :errors,
                       [Map.put(error, :path, location)],
                       &[Map.put(error, :path, location) | &1]
                     )}
                end
              end)

            clean = Enum.reduce([:rules, :normalize, :validators], spec, &drop(&2, &1))
            {Map.put(out, field, clean), r, o}
          else
            {Map.put(out, field, spec), r, o}
          end
        catch
          {:field_rules, error} ->
            error = Map.put(error, :path, field_path)
            {Map.put(out, field, spec), r, Map.update(o, :errors, [error], &[error | &1])}
        end
      end
    )
  end

  defp locations(specs, kind, action, operation, r, o) when is_list(specs) do
    {lowered, r, o} = locations(registry(specs, kind == :inputs), kind, action, operation, r, o)
    {restore_registry(lowered, specs, kind == :inputs), r, o}
  end

  defp locations(specs, _, _, _, r, o), do: {specs, r, o}

  defp writable_operations(spec, :fields) do
    Enum.filter(~w(insert update upsert), fn
      "update" -> get(spec, :updatable, true) not in [false, "false"]
      _ -> get(spec, :insertable, true) not in [false, "false"]
    end)
  end

  defp writable_operations(_, _), do: ~w(insert update upsert delete)

  defp test(entry, depth, metadata) do
    if depth > 16, do: fail("field rule depth exceeds 16")
    entry = syntax(object(entry))
    checks = Enum.filter(@checks, &Map.has_key?(entry, &1))
    if length(checks) != 1, do: fail("a field rule must contain exactly one check")
    [check] = checks

    keys(
      entry,
      [check] ++
        if(metadata, do: @metadata, else: []) ++ if(check == "pattern", do: ["match"], else: [])
    )

    v = entry[check]

    ast =
      cond do
        Map.has_key?(@simple, check) ->
          {op, key} = @simple[check]
          if key == nil and v != true, do: fail("#{check} must be true")
          v = if check == "type" and v == "string", do: "text", else: v
          if key, do: %{"op" => op, key => v}, else: %{"op" => op}

        check == "between" ->
          v = object(v)
          keys(v, ~w(min max exclusive_min exclusive_max))

          for k <- ~w(exclusive_min exclusive_max),
              Map.has_key?(v, k),
              not is_boolean(v[k]),
              do: fail("exclusive bounds must be Boolean")

          %{
            "op" => "number.range",
            "min" => v["min"],
            "max" => v["max"],
            "include_min" => !v["exclusive_min"],
            "include_max" => !v["exclusive_max"]
          }

        check in ~w(length count sum) ->
          v = object(v)
          keys(v, ~w(min max is) ++ if(check == "sum", do: ["field"], else: []))

          ast =
            Map.new(Enum.filter(v, fn {k, _} -> k in ~w(min max is) end), fn {k, n} ->
              {if(k == "is", do: "exact", else: k),
               if(check == "sum", do: n, else: integer_bound(n))}
            end)

          ast =
            Map.put(
              ast,
              "op",
              if(check == "length", do: "text.length", else: "collection." <> check)
            )

          cond do
            check == "length" -> Map.put(ast, "unit", "unicode_scalar")
            check == "sum" -> Map.put(ast, "path", path(v["field"]))
            true -> ast
          end

        check == "pattern" ->
          %{
            "op" => "text.pattern",
            "pattern" => v,
            "profile" => "ascii_v1",
            "flags" => [],
            "match" => Map.get(entry, "match", "full")
          }

        check == "unique_by" ->
          if not is_list(v) or v == [],
            do: fail("unique_by must be a nonempty array of field references")

          %{"op" => "collection.unique_by", "paths" => Enum.map(v, &path/1)}

        check in ~w(equals_field compare_field) ->
          v = if check == "equals_field", do: %{"field" => v, "op" => "eq"}, else: object(v)
          keys(v, ~w(field op))
          %{"op" => "value.compare_path", "path" => path(v["field"]), "comparison" => v["op"]}

        check == "not" ->
          %{"op" => "not", "rule" => elem(test(v, depth + 1, false), 0)}

        true ->
          if not is_list(v) or v == [], do: fail("#{check} requires a nonempty array")
          %{"op" => check, "rules" => Enum.map(v, &elem(test(&1, depth + 1, false), 0))}
      end

    {ast, check}
  end

  defp condition(v) do
    v = syntax(object(v))

    ast =
      elem(test(Map.delete(v, "field"), if(Map.has_key?(v, "field"), do: 1, else: 0), false), 0)

    if Map.has_key?(v, "field"),
      do: %{"op" => "path.test", "path" => path(v["field"]), "test" => ast},
      else: ast
  end

  defp version(v) when is_integer(v) and v > 0 do
    if v <= 9_007_199_254_740_991, do: v, else: Integer.to_string(v)
  end

  defp version(v) when is_binary(v) and byte_size(v) <= 4096 do
    if not Regex.match?(~r/\A[1-9][0-9]*\z/, v),
      do:
        fail(
          "rule versions must be positive canonical integers or digit strings",
          :invalid_rule_version
        )

    if byte_size(v) < 16 or (byte_size(v) == 16 and v <= "9007199254740991"),
      do: String.to_integer(v),
      else: v
  end

  defp version(_),
    do:
      fail(
        "rule versions must be positive canonical integers or digit strings",
        :invalid_rule_version
      )

  defp integer_bound(n) when is_integer(n) and n >= 0 and n <= 9_007_199_254_740_991, do: n

  defp integer_bound(n) when is_binary(n) and byte_size(n) <= 4096 do
    if not Regex.match?(~r/\A(?:0|[1-9][0-9]*)(?:\.0+)?\z/, n),
      do: fail("length/count bounds must be nonnegative portable exact integers")

    integer_bound(n |> String.split(".") |> hd() |> String.to_integer())
  end

  defp integer_bound(_),
    do: fail("length/count bounds must be nonnegative portable exact integers")

  defp path(v) do
    v = if is_binary(v), do: [v], else: v

    if not is_list(v) or v == [] or Enum.any?(v, &(not is_binary(&1) or &1 == "")),
      do: fail("field reference must be a field name or a nonempty path array")

    v
  end

  defp steps(names) do
    if not is_list(names) or names == [], do: fail("normalize must be a nonempty array")

    Enum.map(names, fn name ->
      name = string(name)

      if name not in ~w(trim uppercase lowercase nfc line_endings empty_to_null),
        do:
          fail(
            "unknown normalizer; use trim, uppercase, lowercase, nfc, line_endings or empty_to_null"
          )

      step = %{"op" => "text." <> name}

      profile =
        %{
          "trim" => "ascii_whitespace_v1",
          "uppercase" => "ascii_v1",
          "lowercase" => "ascii_v1",
          "nfc" => "unicode_nfc_v1"
        }[name]

      if profile, do: Map.put(step, "profile", profile), else: step
    end)
  end

  defp aliases(entries) when is_list(entries) do
    Enum.flat_map(entries, fn entry ->
      {kind, v} =
        case entry do
          {k, v} -> {string(k), v}
          [k, v] -> {string(k), v}
          _ -> fail("unsupported validator; use field rules")
        end

      case kind do
        "number" ->
          Enum.map(pairs(v), fn {k, n} ->
            key =
              %{
                "greater_than" => "gt",
                "greater_than_or_equal_to" => "gte",
                "less_than" => "lt",
                "less_than_or_equal_to" => "lte"
              }[string(k)] || fail("unsupported number validator; use gt/gte/lt/lte")

            %{key => n}
          end)

        "length" ->
          p = pairs(v)

          if length(Enum.uniq_by(p, &elem(&1, 0))) != length(p),
            do: fail("duplicate length bound; use one length rule")

          [%{"length" => Map.new(p, fn {k, n} -> {string(k), n} end)}]

        "format" ->
          v =
            case v do
              %Regex{source: s, opts: o} -> %{"source" => s, "opts" => o}
              _ -> syntax(object(v))
            end

          keys(v, ~w(source opts))

          if Map.get(v, "opts", "") not in ["", []],
            do: fail("format flags are unsupported; use pattern with ascii_v1")

          [%{"pattern" => v["source"]}]

        k when k in ~w(inclusion exclusion) ->
          [%{if(k == "inclusion", do: "one_of", else: "not_one_of") => v}]

        k ->
          fail(
            "unsupported validator; use " <>
              Map.get(
                %{
                  "confirmation" => "equals_field",
                  "acceptance" => "eq true",
                  "required_if" => "when",
                  "conditional" => "when",
                  "forbidden_if" => "when with absent",
                  "compare" => "compare_field",
                  "module" => "supported field rules or authoritative evidence",
                  "validate_with" => "supported field rules or authoritative evidence"
                },
                k,
                "field rules"
              )
          )
      end
    end)
  end

  defp aliases(_), do: fail("validators must be an array; use rules")

  defp pairs(v) when is_list(v),
    do:
      Enum.map(v, fn
        {k, n} -> {k, n}
        [k, n] -> {k, n}
        _ -> fail("validator must use bound pairs; use rules")
      end)

  defp pairs(_), do: fail("validator must use bound pairs; use rules")

  defp refuse(writes) do
    if has?(writes, :validations),
      do: fail("writes.validations is not enforced; use field rules with when or compare_field")

    if has?(writes, :constraints) do
      c = get(writes, :constraints)

      if not is_map(c),
        do:
          fail(
            "list writes.constraints is not enforced; use field rules (count, unique_by, all/any)"
          )

      if Enum.any?(Map.keys(c), &(to_string(&1) not in ~w(foreign_keys optimistic_lock))),
        do:
          fail(
            "unenforced writes constraint; use field rules or constraints.foreign_keys/optimistic_lock"
          )

      if has?(c, :optimistic_lock) do
        lock = get(c, :optimistic_lock)
        rev = get(writes, :row_revision, %{})

        column =
          get(
            rev,
            :column,
            case get(rev, :columns, []) do
              [c] -> c
              _ -> nil
            end
          )

        if not is_map(lock) or get(lock, :field) != column or is_nil(column) or
             get(rev, :required) != true,
           do:
             fail(
               "constraints.optimistic_lock is not enforced alone; use required writes.row_revision on the same column"
             )
      end
    end
  end

  defp map_or_empty(v) when is_map(v), do: v
  defp map_or_empty(_), do: %{}
  defp registry(v, input_alias? \\ false)

  defp registry(v, false) when is_map(v), do: v

  defp registry(v, input_alias?) when is_map(v) or is_list(v) do
    Enum.reduce(v, %{}, fn entry, acc ->
      {id, spec} =
        case entry do
          {key, spec} -> {Selecto.Rule.Identity.normalize(key), spec}
          %{} = spec -> {Selecto.Rule.Identity.entry(spec, input_alias?), spec}
          _ -> fail("registry entries must be maps with ids")
        end

      if is_nil(id) or Map.has_key?(acc, id),
        do: fail("registry entries require unique non-empty string ids")

      Map.put(acc, id, spec)
    end)
  end

  defp registry(_, _), do: %{}

  defp restore_registry(map, original, input_alias? \\ false)

  defp restore_registry(map, original, input_alias?) when is_list(original) do
    Enum.map(original, fn
      {k, _} -> {k, Map.fetch!(map, Selecto.Rule.Identity.normalize(k))}
      spec -> Map.fetch!(map, Selecto.Rule.Identity.entry(spec, input_alias?))
    end)
  end

  defp restore_registry(map, _, _), do: map

  defp object(v) when is_map(v), do: v

  defp object(v) when is_list(v) do
    if not Keyword.keyword?(v), do: fail("field rule must be an object or keyword list")

    if length(Enum.uniq_by(v, &elem(&1, 0))) != length(v),
      do: fail("duplicate field rule option; use one value per option")

    v |> Map.new() |> syntax()
  end

  defp object(_), do: fail("field rule must be an object or keyword list")

  defp keys(v, allowed),
    do:
      if(Enum.any?(Map.keys(v), &(&1 not in allowed)),
        do: fail("unknown field rule option; use the documented field rules vocabulary")
      )

  defp syntax(%Regex{} = v), do: v

  defp syntax(v) when is_map(v) do
    pairs =
      Enum.map(v, fn {k, v} ->
        if not (is_binary(k) or (is_atom(k) and k not in [nil, true, false])),
          do: fail("field rule object keys and registry IDs must be strings")

        {string(k), syntax(v)}
      end)

    if length(Enum.uniq_by(pairs, &elem(&1, 0))) != length(pairs),
      do: fail("duplicate normalized field rule option")

    Map.new(pairs)
  end

  defp syntax(v) when is_list(v) do
    if v != [] and Keyword.keyword?(v), do: syntax(Map.new(v)), else: Enum.map(v, &syntax/1)
  end

  defp syntax(v) when is_atom(v) and v not in [true, false, nil], do: Atom.to_string(v)
  defp syntax(v), do: v
  defp get(map, key, default \\ nil)

  defp get(map, key, default) when is_map(map),
    do: Map.get(map, key, Map.get(map, to_string(key), default))

  defp get(_map, _key, default), do: default

  defp has?(map, key) when is_map(map),
    do: Map.has_key?(map, key) or Map.has_key?(map, to_string(key))

  defp has?(_, _), do: false

  defp put(map, key, value),
    do:
      Map.put(
        drop(map, key),
        if(Map.has_key?(map, to_string(key)), do: to_string(key), else: key),
        value
      )

  defp drop(map, key), do: map |> Map.delete(key) |> Map.delete(to_string(key))
  defp string(nil), do: nil
  defp string(v) when is_binary(v) or is_atom(v) or is_number(v), do: to_string(v)
  defp string(_), do: fail("rule identifiers must be scalar text")

  @spec fail(term()) :: no_return()
  @spec fail(term(), atom()) :: no_return()
  defp fail(message, code \\ :invalid_field_rules),
    do: throw({:field_rules, %{code: code, message: message, path: [:rules]}})
end
