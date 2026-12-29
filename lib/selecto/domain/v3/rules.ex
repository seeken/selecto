defmodule Selecto.Domain.V3.Rules do
  @moduledoc """
  Domain v3 static Data Rules checks for both short column/input rules and full
  table `rules` contracts.

  Exact port of `selecto-protocol/internal/domainv3/rules.go`.
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode

  @setting ~w(insert update upsert)

  # Checks that ask only whether there is a value.
  @presence MapSet.new(~w(
    present not_null absent
    presence.required presence.non_null presence.absent
  ))

  # Checks that compare a decimal as text, or ask for a whole number via integer.
  @as_texts MapSet.new(
              ~w(eq neq one_of not_one_of integer) ++
                ["type integer"] ++
                ~w(value.eq value.neq membership.in membership.not_in number.integer)
            )

  # Words of a short rule that are not checks.
  @besides MapSet.new(~w(message id on stage enforcement version match))

  @doc "Normalizes a rule path (single string or list of strings) to a list of strings."
  @spec path_of(term()) :: [String.t()]
  def path_of(path) when is_binary(path), do: [path]
  def path_of(path), do: Check.str_list(path)

  @doc """
  Walks every check in a rule of either form (short or full Data Rules),
  threading `acc` through `visit.(acc, path, word, sum?)`.
  """
  @spec each_check(
          map() | nil,
          [String.t()],
          acc,
          (acc, [String.t()], String.t(), boolean() -> acc)
        ) :: acc
        when acc: term()
  def each_check(rule, _path, acc, _visit) when not is_map(rule) or is_struct(rule), do: acc

  def each_check(rule, path, acc, visit) do
    under = fn inner -> path ++ path_of(inner) end

    case text(Map.get(rule, "op")) do
      "" ->
        rule
        |> sorted_keys()
        |> Enum.reduce(acc, fn word, a ->
          value = Map.get(rule, word)

          case word do
            w when w in ["all", "any"] ->
              Enum.reduce(to_list(value), a, fn child, a2 ->
                each_check(to_map_or_nil(child), path, a2, visit)
              end)

            "not" ->
              each_check(to_map_or_nil(value), path, a, visit)

            "when" ->
              test = to_map(value)

              about =
                if Map.get(test, "field") != nil, do: path_of(Map.get(test, "field")), else: path

              each_check(test, about, a, visit)

            "field" ->
              a

            "equals_field" ->
              a
              |> visit.(path, word, false)
              |> visit.(path_of(value), word, false)

            "compare_field" ->
              a
              |> visit.(path, word, false)
              |> visit.(path_of(Map.get(to_map(value), "field")), word, false)

            "sum" ->
              a
              |> visit.(path, word, false)
              |> visit.(under.(Map.get(to_map(value), "field")), word, true)

            "unique_by" ->
              a = visit.(a, path, word, false)

              Enum.reduce(to_list(value), a, fn inner, a2 ->
                visit.(a2, under.(inner), word, true)
              end)

            "type" ->
              visit.(a, path, "type " <> text(value), false)

            _ ->
              if MapSet.member?(@besides, word) do
                a
              else
                visit.(a, path, word, false)
              end
          end
        end)

      word ->
        case word do
          w when w in ["all", "any"] ->
            rule
            |> Map.get("rules")
            |> to_list()
            |> Enum.reduce(acc, fn child, a ->
              each_check(to_map_or_nil(child), path, a, visit)
            end)

          "not" ->
            each_check(to_map_or_nil(Map.get(rule, "rule")), path, acc, visit)

          "path.test" ->
            each_check(
              to_map_or_nil(Map.get(rule, "test")),
              path_of(Map.get(rule, "path")),
              acc,
              visit
            )

          "value.compare_path" ->
            acc
            |> visit.(path, word, false)
            |> visit.(path_of(Map.get(rule, "path")), word, false)

          "collection.sum" ->
            acc
            |> visit.(path, word, false)
            |> visit.(under.(Map.get(rule, "path")), word, true)

          "collection.unique_by" ->
            acc = visit.(acc, path, word, false)

            rule
            |> Map.get("paths")
            |> to_list()
            |> Enum.reduce(acc, fn inner, a ->
              visit.(a, under.(inner), word, true)
            end)

          "type.is" ->
            visit.(acc, path, "type " <> text(Map.get(rule, "type")), false)

          _ ->
            visit.(acc, path, word, false)
        end
    end
  end

  @doc "Refuses a rule that asks something which is not there or which no value can meet."
  @spec askable(
          map(),
          map() | nil,
          [String.t()],
          ([String.t()], boolean() -> {String.t(), boolean()}),
          String.t()
        ) ::
          map()
  def askable(d, rule, path, root, at) do
    each_check(rule, path, d, fn acc, check_path, word, sum? ->
      called = Enum.join(check_path, ".")

      case root.(check_path, sum?) do
        {_kind, false} ->
          Check.add(acc, "invalid_rules", at, "#{called} names nothing that a check could read")

        {"float", true} ->
          if MapSet.member?(@presence, word) do
            acc
          else
            Check.add(
              acc,
              "invalid_rules",
              at,
              "#{called} is a float, and a check reads exact numbers only"
            )
          end

        {"decimal", true} ->
          if MapSet.member?(@as_texts, word) do
            Check.add(
              acc,
              "invalid_rules",
              at,
              "#{word} compares #{called} as a text, and 1.5 may be written as 1.50; between and multiple_of compare numbers"
            )
          else
            acc
          end

        _ ->
          acc
      end
    end)
  end

  @doc "Reports whether a rule reads all rows of an association together (including in a condition)."
  @spec below?(map(), String.t(), map() | nil, [String.t()]) :: boolean()
  def below?(d, id, rule, path) do
    root = row_root(d, id)

    each_check(rule, path, false, fn found?, check_path, _word, sum? ->
      {kind, _there?} = root.(check_path, sum?)
      found? or kind == "rows"
    end)
  end

  @doc "Root resolver for checks on rows of table `id`."
  @spec row_root(map(), String.t()) :: ([String.t()], boolean() -> {String.t(), boolean()})
  def row_root(d, id) do
    table = Map.get(d.tables, id, %{})
    assocs = to_map_or_nil(Map.get(table, "associations"))

    fn path, sum? ->
      case path do
        [] ->
          {"", false}

        [first | rest] ->
          if assocs != nil and Map.get(assocs, first) != nil do
            if sum? and length(rest) == 1 do
              to = Check.leads_to(d, id, first)
              col = hd(rest)
              {Check.column_type(d, to, col), Check.stored?(d, to, col)}
            else
              {"rows", rest == []}
            end
          else
            kind = Check.column_type(d, id, first)

            if rest != [] do
              {kind, kind == "json" or (sum? and kind == "array")}
            else
              {kind, Check.stored?(d, id, first)}
            end
          end
      end
    end
  end

  @doc "Root resolver for checks on action inputs (and list item inputs)."
  @spec given_root(map(), map(), map()) :: ([String.t()], boolean() -> {String.t(), boolean()})
  def given_root(d, inputs, goes) do
    goes = goes || %{}

    fn path, sum? ->
      case path do
        [] ->
          {"", false}

        [first | rest] ->
          case Map.get(inputs, first) do
            nil ->
              {"", false}

            raw_input ->
              input = to_map(raw_input)

              if length(rest) == 1 and Map.get(input, "item") != nil do
                entry = Map.get(to_map(Map.get(input, "item")), hd(rest))
                {text(Map.get(to_map(entry), "type")), sum? and entry != nil}
              else
                kind =
                  case text(Map.get(input, "type")) do
                    "" ->
                      case Map.get(goes, first) do
                        [col | _] -> Check.column_type(d, "source", col)
                        _ -> ""
                      end

                    explicit ->
                      explicit
                  end

                if rest != [] do
                  {kind,
                   kind == "" or kind == "json" or kind == "object" or
                     (sum? and kind == "collection")}
                else
                  {kind, true}
                end
              end
          end
      end
    end
  end

  @doc "Checks the short column rules, normalizers, and full `rules` contract of table `id`."
  @spec check_table_rules(map(), String.t()) :: map()
  def check_table_rules(d, id) do
    table = Map.get(d.tables, id, %{})
    at = Check.table_pointer(id)
    columns = to_map(Map.get(table, "columns"))

    d =
      columns
      |> sorted_keys()
      |> Enum.reduce(d, fn name, acc ->
        col = to_map(Map.get(columns, name))
        col_at = at <> "/columns/" <> Decode.escape_pointer(name)
        acc = pipelines(acc, [id], "candidate", "", name, Map.get(col, "normalize"), col_at)

        col
        |> Map.get("rules")
        |> to_list()
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {val, i}, a ->
          rule = to_map(val)
          r_at = "#{col_at}/rules/#{i}"
          a = askable(a, rule, [name], row_root(a, id), r_at)
          on = Check.str_list(Map.get(rule, "on"))

          cond do
            on == ["delete"] ->
              Check.add(
                a,
                "invalid_rules",
                r_at,
                "a delete writes no column, so nothing asks this rule"
              )

            "delete" in on and
                (Map.get(rule, "stage") == "input" or below?(a, id, rule, [name])) ->
              Check.add(
                a,
                "invalid_rules",
                r_at,
                "a delete sends no values and takes the rows below along, so this has nothing to check"
              )

            true ->
              a
          end
        end)
      end)

    case to_map_or_nil(Map.get(table, "rules")) do
      nil ->
        d

      rules ->
        rules_at = at <> "/rules"

        case Check.validate_data_rules_contract(rules) do
          {:error, msg} ->
            Check.add(d, "invalid_rules", rules_at, msg)

          :ok ->
            bindings = to_map(Map.get(rules, "bindings"))
            definitions = to_map(Map.get(rules, "definitions"))
            normalizers = to_map(Map.get(rules, "normalizers"))
            actions = to_map(Map.get(d.raw, "actions"))

            {d, _local_pipelines} =
              bindings
              |> sorted_keys()
              |> Enum.reduce({d, %{}}, fn name, {acc, local_pipes} ->
                b_at = rules_at <> "/bindings/" <> Decode.escape_pointer(name)
                binding = to_map(Map.get(bindings, name))
                subject = to_map(Map.get(binding, "subject"))
                scope = text(Map.get(subject, "scope"))
                action = text(Map.get(subject, "action"))
                path = Check.str_list(Map.get(subject, "path"))

                if scope == "action_input" and Map.get(actions, action) == nil do
                  {Check.add(
                     acc,
                     "invalid_rules",
                     b_at,
                     "#{name} is for the action #{action}, and there is none"
                   ), local_pipes}
                else
                  root =
                    if scope == "action_input" do
                      {inps, goes} = inputs_of(acc, action)
                      given_root(acc, inps, goes)
                    else
                      row_root(acc, id)
                    end

                  def_id = text(Map.get(to_map(Map.get(binding, "rule")), "id"))
                  test = to_map(Map.get(to_map(Map.get(definitions, def_id)), "test"))
                  condition = to_map_or_nil(Map.get(binding, "condition"))

                  acc = askable(acc, test, path, root, b_at)

                  acc =
                    if condition != nil, do: askable(acc, condition, path, root, b_at), else: acc

                  on = Check.str_list(Map.get(binding, "operations"))

                  is_below? =
                    if scope != "action_input" do
                      below?(acc, id, test, path) or
                        (condition != nil and below?(acc, id, condition, path))
                    else
                      false
                    end

                  acc =
                    if (is_below? or scope == "input") and (on == [] or "delete" in on) do
                      Check.add(
                        acc,
                        "invalid_rules",
                        b_at,
                        "#{name} holds for a delete too, which sends no values and takes the rows below along; operations names the others"
                      )
                    else
                      acc
                    end

                  norm_id = text(Map.get(to_map(Map.get(binding, "normalizer")), "id"))
                  normalizer = to_map_or_nil(Map.get(normalizers, norm_id))

                  if normalizer == nil do
                    {acc, local_pipes}
                  else
                    acc =
                      if scope == "input" do
                        Check.add(
                          acc,
                          "invalid_rules",
                          b_at,
                          "#{name} normalizes in the stage input, and nothing stores what comes out"
                        )
                      else
                        acc
                      end

                    where = scope <> "\n" <> action <> "\n" <> Enum.join(path, "\n")
                    line = long_norm(normalizer)

                    if scope == "action_input" do
                      acc =
                        case Map.fetch(acc.normalized, where) do
                          {:ok, other} when other != line ->
                            Check.add(
                              acc,
                              "invalid_rules",
                              b_at,
                              "#{name} and another normalizer change the same value in different ways"
                            )

                          _ ->
                            acc
                        end

                      {%{acc | normalized: Map.put(acc.normalized, where, line)}, local_pipes}
                    else
                      acc =
                        case Map.fetch(local_pipes, where) do
                          {:ok, other} when other != line ->
                            Check.add(
                              acc,
                              "invalid_rules",
                              b_at,
                              "#{name} and another normalizer change the same value in different ways"
                            )

                          _ ->
                            acc
                        end

                      {acc, Map.put(local_pipes, where, line)}
                    end
                  end
                end
              end)

            d
        end
    end
  end

  @doc "Compares short `normalize` on a column or input with full `rules` bindings across `tables`."
  @spec pipelines(map(), [String.t()], String.t(), String.t(), String.t(), term(), String.t()) ::
          map()
  def pipelines(d, _tables, _scope, _action, _name, nil, _at), do: d

  def pipelines(d, tables, scope, action, name, own, at) do
    own_line = short_norm(own)

    Enum.reduce(tables, d, fn id, acc ->
      rules = to_map(Map.get(Map.get(acc.tables, id, %{}), "rules"))
      bindings = to_map(Map.get(rules, "bindings"))
      normalizers = to_map(Map.get(rules, "normalizers"))

      bindings
      |> sorted_keys()
      |> Enum.reduce(acc, fn b_name, a ->
        binding = to_map(Map.get(bindings, b_name))
        subject = to_map(Map.get(binding, "subject"))
        norm_id = text(Map.get(to_map(Map.get(binding, "normalizer")), "id"))
        normalizer = to_map_or_nil(Map.get(normalizers, norm_id))

        if normalizer != nil and Map.get(subject, "scope") == scope and
             text(Map.get(subject, "action")) == action and
             Check.str_list(Map.get(subject, "path")) == [name] and
             own_line != long_norm(normalizer) do
          Check.add(
            a,
            "invalid_rules",
            at <> "/normalize",
            "rules normalizes #{name} in another way"
          )
        else
          a
        end
      end)
    end)
  end

  @doc "Returns `{inputs, goes}` for an action including all its cases."
  @spec inputs_of(map(), String.t()) :: {map(), map()}
  def inputs_of(d, name) do
    action = to_map(Map.get(to_map(Map.get(d.raw, "actions")), name))
    parts = [action | Enum.map(to_list(Map.get(action, "cases")), &to_map/1)]

    Enum.reduce(parts, {%{}, %{}}, fn one, {inputs, goes} ->
      inputs = Map.merge(inputs, to_map(Map.get(one, "inputs")))

      goes =
        Enum.reduce(@setting, goes, fn word, g ->
          writes = to_map(Map.get(one, word))

          writes
          |> sorted_keys()
          |> Enum.reduce(g, fn col, g2 ->
            case Check.str_list(Map.get(writes, col)) do
              ["input", inp_name] -> Map.update(g2, inp_name, [col], &(&1 ++ [col]))
              _ -> g2
            end
          end)
        end)

      {inputs, goes}
    end)
  end

  @doc "Checks short rules and normalizers on action inputs (and nested `item` inputs)."
  @spec input_rules(map(), String.t(), map(), map(), map() | nil, String.t(), String.t()) :: map()
  def input_rules(d, action, inputs, all, goes, operation, at) do
    inputs
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      input = to_map(Map.get(inputs, name))
      inp_at = at <> "/" <> Decode.escape_pointer(name)

      acc =
        if action != "" do
          pipelines(
            acc,
            Check.ids(acc),
            "action_input",
            action,
            name,
            Map.get(input, "normalize"),
            inp_at
          )
        else
          acc
        end

      acc =
        input
        |> Map.get("rules")
        |> to_list()
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {val, i}, a ->
          rule = to_map(val)
          r_at = "#{inp_at}/rules/#{i}"
          a = askable(a, rule, [name], given_root(a, all, goes), r_at)

          if Map.get(rule, "on") != nil and operation not in Check.str_list(Map.get(rule, "on")) do
            Check.add(
              a,
              "invalid_rules",
              r_at,
              "the action does none of the writes in on, so nothing asks this rule"
            )
          else
            a
          end
        end)

      case to_map_or_nil(Map.get(input, "item")) do
        nil -> acc
        item -> input_rules(acc, "", item, item, nil, operation, inp_at <> "/item")
      end
    end)
  end

  defp long_norm(normalizer) do
    normalizer
    |> Map.get("steps")
    |> to_list()
    |> Enum.map_join(" ", fn step -> text(Map.get(to_map(step), "op")) end)
  end

  defp short_norm(normalize) do
    normalize
    |> Check.str_list()
    |> Enum.map_join(" ", fn word -> "text." <> word end)
  end

  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_map_or_nil(v) when is_map(v) and not is_struct(v), do: v
  defp to_map_or_nil(_), do: nil
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
  defp sorted_keys(map), do: map |> Map.keys() |> Enum.sort()
end
