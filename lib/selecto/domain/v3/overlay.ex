defmodule Selecto.Domain.V3.Overlay do
  @moduledoc """
  Domain v3 overlay composition (RFC 7386 JSON Merge Patch with v3 guardrails).

  Exact port of `selecto-protocol/internal/domainv3/overlay.go`.
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode

  @setting ~w(insert update upsert)

  compile_places = fn patterns ->
    whole =
      patterns
      |> Enum.join("|")
      |> String.replace("*", "[^/]+")
      |> String.replace("T", "(source|schemas/[^/]+)((/associations/[^/]+)+/to)*")
      |> String.replace("A", "associations/[^/]+(/associations/[^/]+)*")

    Regex.compile!("\\A/(" <> whole <> ")\\z")
  end

  @entries compile_places.([
             "schemas",
             "T/(columns|associations)",
             "T/A/associations",
             "path_aliases",
             "writes",
             "actions",
             "capabilities",
             "filters",
             "functions",
             "query_library",
             "query_library/*",
             "ratio_measures",
             "retarget/targets",
             "events",
             "published_views"
           ])

  @optional compile_places.([
              "schemas",
              "T/(associations|lookup)",
              "T/A/associations",
              "path_aliases",
              "writes",
              "actions",
              "capabilities",
              "filters",
              "functions",
              "query_library",
              "ratio_measures",
              "events",
              "published_views",
              "imports"
            ])

  @open compile_places.([
          "source",
          "T/A/to",
          "T/rules",
          "T/rules/(definitions|normalizers|bindings)",
          "actions/*/inputs",
          "actions/*/inputs/*",
          "retarget",
          "pagination",
          "extensions"
        ])

  @words compile_places.([
           "label",
           "description",
           "synonyms",
           "domain_version",
           "default_selected",
           "json_schemas",
           "annotations",
           "T/(label|description|synonyms|field_order|label_field)",
           "T/columns/*/(label|description|synonyms|format|text_case|choices|value_tones|value_order|link|default_aggregate|default_grouping|picker_hidden)",
           "T/A/(label|description|synonyms)",
           "actions/*/(label|description|form)",
           "actions/*/inputs/*/(label|description|placeholder|control)",
           "(capabilities|filters|functions|ratio_measures)/*/(label|description)",
           "(filters|ratio_measures)/*/synonyms",
           "query_library/(segments|projections|orderings|views)/*/(label|description|synonyms)",
           "query_library/segment_picker_groups",
           "retarget/targets/*/(label|default_selected)",
           "pagination/default_limit"
         ])

  @grows compile_places.(["required_filters", "T/A/where", "hidden_paths", "database_extensions"])

  @permits compile_places.([
             "T/(columns|associations)/*/write",
             "writes/update/may_leave",
             "actions/*/may_leave"
           ])

  @shortens compile_places.([
              "T/columns/*/(aggregate_functions|comparators)",
              "filters/*/comparators",
              "functions/*/allowed_in"
            ])

  @lifts compile_places.([
           "tenants",
           "writes/update/may_leave",
           "writes/*/(bulk|expected_cardinality)",
           "T/columns/*/computed",
           "actions/*/(insert|update|upsert|may_leave|targets|cases|collection_patches|groups)",
           "functions/*/(args|overloads)"
         ])

  @lifts_below compile_places.(["T/A/(left_out|identity)"])

  @of_write compile_places.(["T/A/(left_out|min_items|max_items|max_changes|identity)"])

  @type finding :: Check.finding()

  @doc """
  Applies `overlays` in order over `base` and validates the resulting Domain v3
  document. Returns `{:ok, result}` or `{:error, findings}`.
  """
  @spec compose(map(), [map()]) :: {:ok, map()} | {:error, [finding()]}
  def compose(base, overlays) when is_map(base) and is_list(overlays) do
    lists = gather(%{}, base)

    {result, lists} =
      Enum.reduce(overlays, {base, lists}, fn overlay, {cur, acc_lists} ->
        next = lay(cur, to_map(overlay), "")
        {next, gather(acc_lists, next)}
      end)

    d =
      base
      |> Check.new_state()
      |> stands(base, result, "")
      |> check_lists(lists, result)
      |> unguarded(base, result)
      |> unprotected(base, result)

    if d.findings != [] do
      {:error, Check.tidy(d.findings)}
    else
      case Check.check(result) do
        [] ->
          d2 = base |> Check.new_state() |> loosened(base, result)

          if d2.findings != [] do
            {:error, Check.tidy(d2.findings)}
          else
            {:ok, result}
          end

        findings ->
          {:error, findings}
      end
    end
  end

  defp lay(base, overlay, at) do
    base = to_map(base)

    overlay
    |> sorted_keys()
    |> Enum.reduce(base, fn key, acc ->
      value = Map.get(overlay, key)
      ptr = at <> "/" <> Decode.escape_pointer(key)

      cond do
        Regex.match?(@grows, ptr) and is_list(value) ->
          existing = to_list(Map.get(acc, key))

          whole =
            Enum.reduce(value, existing, fn item, list ->
              if holds?(list, item), do: list, else: list ++ [item]
            end)

          Map.put(acc, key, whole)

        value == nil ->
          Map.delete(acc, key)

        is_plain_map?(value) ->
          Map.put(acc, key, lay(Map.get(acc, key), value, ptr))

        true ->
          Map.put(acc, key, value)
      end
    end)
  end

  defp growing(document) do
    found =
      Enum.reduce(["required_filters", "hidden_paths", "database_extensions"], %{}, fn key, acc ->
        Map.put(acc, "/" <> key, to_list(Map.get(document, key)))
      end)

    found =
      gather_filters(
        found,
        Map.get(to_map(Map.get(document, "source")), "associations"),
        "/source"
      )

    document
    |> Map.get("schemas")
    |> to_map()
    |> Enum.reduce(found, fn {id, table}, acc ->
      gather_filters(
        acc,
        Map.get(to_map(table), "associations"),
        "/schemas/" <> Decode.escape_pointer(id)
      )
    end)
  end

  defp gather_filters(found, associations, at) do
    associations
    |> to_map()
    |> Enum.reduce(found, fn {name, one}, acc ->
      if is_plain_map?(one) do
        a_at = at <> "/associations/" <> Decode.escape_pointer(name)

        acc
        |> Map.put(a_at <> "/where", to_list(Map.get(one, "where")))
        |> gather_filters(Map.get(one, "associations"), a_at)
        |> gather_filters(Map.get(to_map(Map.get(one, "to")), "associations"), a_at <> "/to")
      else
        acc
      end
    end)
  end

  defp gather(lists, document) do
    Enum.reduce(growing(document), lists, fn {at, items}, acc ->
      existing = Map.get(acc, at, [])

      updated =
        Enum.reduce(items, existing, fn item, list ->
          if holds?(list, item), do: list, else: list ++ [item]
        end)

      Map.put(acc, at, updated)
    end)
  end

  defp check_lists(d, lists, result) do
    Enum.reduce(growing(result), d, fn {at, items}, acc ->
      Enum.reduce(Map.get(lists, at, []), acc, fn item, a ->
        if not holds?(items, item) do
          Check.add(
            a,
            "overlay_changes_base",
            at,
            "the base or an earlier overlay has #{Check.brief(item)} here"
          )
        else
          a
        end
      end)
    end)
  end

  defp stands(d, base, result, place) do
    named? = Regex.match?(@entries, place)

    d =
      base
      |> sorted_keys()
      |> Enum.reduce(d, fn key, acc ->
        at = place <> "/" <> Decode.escape_pointer(key)
        before = Map.get(base, key)
        there? = Map.has_key?(result, key)
        after_val = Map.get(result, key)
        is_obj = is_plain_map?(before)
        stays_obj = is_plain_map?(after_val)

        cond do
          key == "label_field" and Map.get(base, "lookup") != nil and
            Map.get(to_map(Map.get(base, "lookup")), "domain") == nil and
            Map.get(result, "lookup") != nil and not Decode.json_equal?(before, after_val) ->
            Check.add(acc, "overlay_changes_base", at, "the lookup of the base shows this column")

          Regex.match?(@words, at) ->
            acc

          Regex.match?(@grows, at) ->
            if not is_list(before) do
              Check.add(
                acc,
                "overlay_changes_base",
                at,
                "the base says #{Check.brief(before)} here"
              )
            else
              acc
            end

          not there? and (named? or Regex.match?(@optional, at) or Regex.match?(@permits, at)) ->
            acc

          not there? and Regex.match?(@of_write, at) and Map.get(base, "write") != nil and
              Map.get(result, "write") == nil ->
            acc

          not there? and key == "left_out" and Regex.match?(@of_write, at) and before == "delete" and
              "delete" not in Check.str_list(Map.get(result, "write")) ->
            acc

          at == "/retarget/targets" and is_obj and map_size(before) > 0 and stays_obj and
              map_size(after_val) == 0 ->
            Check.add(
              acc,
              "overlay_changes_base",
              at,
              "the last target limits where a query may start, and does not go"
            )

          not there? ->
            Check.add(
              acc,
              "overlay_changes_base",
              at,
              "the base says this, and an overlay does not take it away"
            )

          Regex.match?(@permits, at) or Regex.match?(@shortens, at) ->
            acc =
              if not is_list(before) or not is_list(after_val) do
                Check.add(
                  acc,
                  "overlay_changes_base",
                  at,
                  "the base says #{Check.brief(before)} here"
                )
              else
                acc
              end

            Enum.reduce(to_list(after_val), acc, fn item, a ->
              if not holds?(to_list(before), item) and
                   (item != "fill" or key != "write" or not holds?(to_list(before), "update")) do
                Check.add(a, "overlay_changes_base", at, "the base does not list #{item}")
              else
                a
              end
            end)

          is_obj and stays_obj and
              (named? or Regex.match?(@entries, at) or Regex.match?(@open, at)) ->
            stands(acc, before, after_val, at)

          not Decode.json_equal?(before, after_val) ->
            Check.add(
              acc,
              "overlay_changes_base",
              at,
              "the base says #{Check.brief(before)}, and an overlay does not change it"
            )

          true ->
            acc
        end
      end)

    result
    |> sorted_keys()
    |> Enum.reduce(d, fn key, acc ->
      at = place <> "/" <> Decode.escape_pointer(key)

      if Map.has_key?(base, key) do
        acc
      else
        if Regex.match?(@lifts, at) or
             (Regex.match?(@lifts_below, at) and Map.get(base, "write") != nil) do
          Check.add(
            acc,
            "overlay_changes_base",
            at,
            "the base leaves this out, and to add it would permit more than the base does"
          )
        else
          acc
        end
      end
    end)
  end

  defp unguarded(d, base, result) do
    after_state = result |> Check.new_state() |> Check.read()
    before_state = base |> Check.new_state() |> Check.read()

    before_tables =
      Enum.reduce(after_state.tables, before_state.tables, fn {id, table}, acc ->
        whole = Map.get(acc, id) || %{}
        table = table || %{}

        whole =
          Enum.reduce(~w(rows primary_key query values entries), whole, fn key, w ->
            if Map.get(w, key) == nil and Map.get(table, key) != nil do
              Map.put(w, key, Map.get(table, key))
            else
              w
            end
          end)

        Map.put(acc, id, whole)
      end)

    before_state = %{before_state | tables: before_tables}

    kept =
      after_state
      |> checked_keys()
      |> MapSet.new(& &1.says)

    Enum.reduce(checked_keys(before_state), d, fn one, acc ->
      if MapSet.member?(kept, one.says) or one.name == "" do
        acc
      else
        after_assoc =
          after_state.tables
          |> Map.get(one.holder, %{})
          |> Map.get("associations")
          |> to_map()
          |> Map.get(one.name)

        if is_plain_map?(after_assoc) do
          if Map.get(after_assoc, "owned") == true and
               Enum.any?(one.columns, fn name -> set_by?(before_state, one.table, name) end) do
            Check.add(
              acc,
              "overlay_changes_base",
              Check.table_pointer(one.holder) <>
                "/associations/" <> Decode.escape_pointer(one.name),
              "a write of the base checks #{Enum.join(one.columns, ", ")} by this association, and what a row owns is not checked"
            )
          else
            acc
          end
        else
          if Enum.any?(one.columns, fn name -> set_by?(after_state, one.table, name) end) do
            Check.add(
              acc,
              "overlay_changes_base",
              Check.table_pointer(one.holder) <>
                "/associations/" <> Decode.escape_pointer(one.name),
              "a write checks #{Enum.join(one.columns, ", ")} by this association; take the columns away as well, or keep the check with refers_to"
            )
          else
            acc
          end
        end
      end
    end)
  end

  defp set_by?(d, table, name) do
    col = Map.get(to_map(Map.get(Map.get(d.tables, table, %{}), "columns")), name)

    cond do
      col == nil ->
        false

      Map.get(col, "write") != nil or Map.get(col, "value_from") != nil or
          Map.get(col, "default") != nil ->
        true

      table != "source" ->
        false

      true ->
        d.raw
        |> Map.get("actions")
        |> to_map()
        |> Map.values()
        |> Enum.any?(fn action ->
          a = to_map(action)
          parts = [a | Enum.map(to_list(Map.get(a, "cases")), &to_map/1)]

          Enum.any?(parts, fn one ->
            Enum.any?(@setting, fn kind -> Map.has_key?(to_map(Map.get(one, kind)), name) end)
          end)
        end)
    end
  end

  defp checked_keys(d) do
    add_key = fn acc, table, target, holder, name, on ->
      if Check.key_part(d, on, target) != nil do
        says = {table, target, on}

        acc ++
          [
            %{
              table: table,
              says: says,
              holder: holder,
              name: name,
              columns: sorted_keys(to_map(on))
            }
          ]
      else
        acc
      end
    end

    Enum.reduce(Check.ids(d), [], fn id, acc ->
      acc =
        Enum.reduce(Check.guards(d, id), acc, fn %{name: gname, association: a}, a_acc ->
          to = text(Map.get(a, "to"))
          through = to_map(Map.get(a, "through"))
          through_schema = text(Map.get(through, "schema"))
          from_map = to_map(Map.get(through, "from"))

          near =
            from_map
            |> sorted_keys()
            |> Enum.reduce(%{}, fn column, n_acc ->
              Map.put(n_acc, text(Map.get(from_map, column)), column)
            end)

          a_acc
          |> then(&add_key.(&1, id, to, id, gname, to_map(Map.get(a, "on"))))
          |> then(
            &add_key.(
              &1,
              through_schema,
              to,
              id,
              gname,
              to_map(Map.get(through, "to"))
            )
          )
          |> then(
            &add_key.(
              &1,
              id,
              through_schema,
              id,
              gname,
              Check.between(d, id, a)
            )
          )
          |> then(&add_key.(&1, through_schema, id, id, gname, near))
        end)

      cols = to_map(Map.get(Map.get(d.tables, id, %{}), "columns"))

      cols
      |> sorted_keys()
      |> Enum.reduce(acc, fn name, a_acc ->
        {target, _} = Check.referred(Map.get(to_map(Map.get(cols, name)), "refers_to"))

        case Check.row_key(d, target) do
          [pk] when target != "" ->
            add_key.(a_acc, id, target, id, "", %{name => pk})

          _ ->
            a_acc
        end
      end)
    end)
  end

  defp holds?(list, item), do: Enum.any?(list, &Decode.json_equal?(&1, item))

  defp unprotected(d, base, result) do
    before = base |> Check.new_state() |> Check.read()
    after_d = result |> Check.new_state() |> Check.read()

    before.tables
    |> sorted_keys()
    |> Enum.reduce(d, fn id, acc ->
      if Map.get(after_d.tables, id) == nil do
        acc
      else
        before_standing = Check.standing(before, id)
        after_standing = Check.standing(after_d, id)

        before_standing
        |> sorted_keys()
        |> Enum.reduce(acc, fn name, a ->
          said = to_map(Map.get(before_standing, name))
          says_raw = Map.get(after_standing, name)
          says = to_map(says_raw)
          at = Check.table_pointer(id <> "/associations/" <> Decode.escape_pointer(name))

          a =
            if Map.get(said, "min_items") != nil and Map.get(says, "write") == nil and
                 opens?(before, id, "insert") and opens?(after_d, id, "insert") do
              Check.add(
                a,
                "overlay_changes_base",
                at,
                "the base wants rows here for each new row above; take that write away as well"
              )
            else
              a
            end

          if Map.get(said, "owned") == true and says_raw == nil and
               opens?(before, id, "delete") and opens?(after_d, id, "delete") do
            Check.add(
              a,
              "overlay_changes_base",
              at,
              "rows here keep the row above from being deleted; take that write away as well"
            )
          else
            a
          end
        end)
      end
    end)
  end

  defp loosened(d, base, result) do
    before = base |> Check.new_state() |> Check.read()
    after_d = result |> Check.new_state() |> Check.read()
    asked = asked_to_miss(after_d, before)

    before.tables
    |> sorted_keys()
    |> Enum.reduce(d, fn id, acc ->
      before_standing = Check.standing(before, id)
      after_standing = Check.standing(after_d, id)

      before_standing
      |> sorted_keys()
      |> Enum.reduce(acc, fn name, a ->
        place = id <> "/associations/" <> name
        said = to_map(Map.get(before_standing, name))
        says = to_map(Map.get(after_standing, name))

        if MapSet.member?(asked, place) and
             length(to_list(Map.get(says, "where"))) > length(to_list(Map.get(said, "where"))) do
          Check.add(
            a,
            "overlay_changes_base",
            Check.table_pointer(place) <> "/where",
            "a limit of the base asks that something is not here, and with fewer rows it lets more through"
          )
        else
          a
        end
      end)
    end)
  end

  defp opens?(d, table, word) do
    source_opens? =
      if table == "source" do
        writes = to_map(Map.get(d.raw, "writes"))

        Map.get(writes, word) != nil or
          (word == "insert" and Map.get(writes, "upsert") != nil) or
          Enum.any?(to_map(Map.get(d.raw, "actions")), fn {_name, action} ->
            a = to_map(action)
            parts = [a | Enum.map(to_list(Map.get(a, "cases")), &to_map/1)]

            Enum.any?(parts, fn one ->
              Map.get(one, word) != nil or (word == "insert" and Map.get(one, "upsert") != nil)
            end)
          end)
      else
        false
      end

    source_opens? or
      Enum.any?(d.tables, fn {id, _tbl} ->
        Enum.any?(Check.standing(d, id), fn {name, one} ->
          Check.schema(d, Check.leads_to(d, id, name)) == table and
            word in str_list(Map.get(to_map(one), "write"))
        end)
      end)
  end

  defp asked_to_miss(d, base) do
    stood = fn acc, table, all, before_list ->
      before_items = to_list(before_list)

      Enum.reduce(to_list(all), acc, fn one, f ->
        if Enum.any?(before_items, &Decode.json_equal?(&1, one)) do
          miss_filter(d, table, one, false, f)
        else
          f
        end
      end)
    end

    found =
      stood.(
        MapSet.new(),
        "source",
        Map.get(d.raw, "required_filters"),
        Map.get(base.raw, "required_filters")
      )

    found =
      Enum.reduce(d.tables, found, fn {id, _tbl}, acc ->
        base_standing = Check.standing(base, id)

        Enum.reduce(Check.standing(d, id), acc, fn {name, a}, acc2 ->
          stood.(
            acc2,
            Check.leads_to(d, id, name),
            Map.get(to_map(a), "where"),
            Map.get(to_map(Map.get(base_standing, name)), "where")
          )
        end)
      end)

    base_actions = to_map(Map.get(base.raw, "actions"))

    Enum.reduce(to_map(Map.get(d.raw, "actions")), found, fn {name, action}, acc ->
      stood.(
        acc,
        "source",
        Map.get(to_map(action), "if"),
        Map.get(to_map(Map.get(base_actions, name)), "if")
      )
    end)
  end

  defp miss_along(d, table, path, found) do
    path
    |> String.split(".")
    |> Enum.reduce({table, found}, fn name, {cur, acc} ->
      if name != "" and cur != "" do
        {Check.leads_to(d, cur, name), MapSet.put(acc, Check.place(d, cur, name))}
      else
        {cur, acc}
      end
    end)
    |> elem(1)
  end

  defp miss_needed(d, table, path, found) do
    name =
      case String.split(path, ".") do
        [] -> ""
        parts -> List.last(parts)
      end

    to = Check.schema(d, Check.reach(d, table, Check.way_to(path)))

    computed =
      d.tables
      |> Map.get(to, %{})
      |> Map.get("columns")
      |> to_map()
      |> Map.get(name)
      |> to_map()
      |> Map.get("computed")

    if computed == nil do
      found
    else
      {found, _seen} =
        visit_miss_needed(d, "column " <> to <> "." <> name, found, MapSet.new([], & &1))

      found
    end
  end

  defp visit_miss_needed(d, part, found, seen) do
    found =
      case String.split(part, " ", parts: 2) do
        ["association", place] -> MapSet.put(found, place)
        _ -> found
      end

    Enum.reduce(Selecto.Domain.V3.Derived.leans_on(d, part), {found, seen}, fn next,
                                                                               {f_acc, s_acc} ->
      if MapSet.member?(s_acc, next) do
        {f_acc, s_acc}
      else
        visit_miss_needed(d, next, f_acc, MapSet.put(s_acc, next))
      end
    end)
  end

  defp miss_filter(d, table, one, neg?, found) when is_list(one) and length(one) >= 2 do
    case Enum.at(one, 0) do
      word when word in ["and", "or"] ->
        Enum.reduce(to_list(Enum.at(one, 1)), found, fn child, acc ->
          miss_filter(d, table, child, neg?, acc)
        end)

      "not" ->
        miss_filter(d, table, Enum.at(one, 1), not neg?, found)

      "exists" ->
        path = text(Enum.at(one, 1))
        found = if neg?, do: miss_along(d, table, path, found), else: found
        to = Check.reach(d, table, path)

        if to != "" and length(one) == 3 do
          miss_filter(d, to, Enum.at(one, 2), neg?, found)
        else
          found
        end

      word ->
        field_cb = fn acc, path -> miss_needed(d, table, path, acc) end

        found =
          Check.walk_filter(
            one,
            found,
            field_cb,
            fn acc, kind, name ->
              if kind == "field", do: field_cb.(acc, name), else: acc
            end,
            fn acc, _p, _inner -> acc end
          )

        if (word == "is_null" and not neg?) or (word == "not_null" and neg?) do
          miss_along(d, table, Check.way_to(text(Enum.at(one, 1))), found)
        else
          found
        end
    end
  end

  defp miss_filter(_d, _table, _one, _neg?, found), do: found

  defp str_list(v) when is_list(v), do: Enum.filter(v, &is_binary/1)
  defp str_list(_), do: []

  defp is_plain_map?(v), do: is_map(v) and not is_struct(v)
  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
  defp sorted_keys(map), do: map |> Map.keys() |> Enum.sort()
end
