defmodule Selecto.Domain.V3.Derived do
  @moduledoc """
  Domain v3 derived table checks (`query`, `values`, `entries`, `repeat`),
  dependency graph / cycle detection (`leans.go`), and column capability/visibility
  propagation.

  Exact port of `selecto-protocol/internal/domainv3/derived.go` and `leans.go`.
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Types
  alias Selecto.Domain.V3.Values

  @doc "Reports whether table `id` is a derived table (`query`, `values`, or `entries`)."
  @spec derived?(map(), String.t()) :: boolean()
  def derived?(d, id) do
    case Map.get(d.tables, id) do
      table when is_map(table) ->
        table["query"] != nil or table["values"] != nil or table["entries"] != nil

      _ ->
        false
    end
  end

  @doc "Returns the source table id that a derived table reads from, or `\"\"`."
  @spec from(map(), String.t()) :: String.t()
  def from(d, id) do
    table = Map.get(d.tables, id, %{})

    case Map.get(table, "entries") do
      entries when is_map(entries) -> text(Map.get(entries, "from"))
      _ -> text(Map.get(to_map(Map.get(table, "query")), "from"))
    end
  end

  @doc "Parses `select` entries into structured pick maps."
  @spec picks(term()) :: [map()]
  def picks(selected) do
    selected
    |> to_list()
    |> Enum.map(fn
      name when is_binary(name) ->
        %{name: name, field: name, aggregate: "", of: "", value: nil}

      entry when is_map(entry) ->
        val = Map.get(entry, "value")

        base = %{
          name: text(Map.get(entry, "as")),
          field: "",
          aggregate: text(Map.get(entry, "aggregate")),
          of: text(Map.get(entry, "field")),
          value: val
        }

        case val do
          ["field", path] when is_binary(path) ->
            if String.contains?(path, ".") do
              base
            else
              %{base | field: path, value: nil}
            end

          _ ->
            base
        end

      _ ->
        %{name: "", field: "", aggregate: "", of: "", value: nil}
    end)
  end

  @doc "Returns the column of `from` that `column` of derived table `id` passes on unchanged, or `\"\"`."
  @spec origin(map(), String.t(), String.t()) :: String.t()
  def origin(d, id, column) do
    table = Map.get(d.tables, id, %{})

    case Map.get(table, "entries") do
      entries when is_map(entries) ->
        if column == entries["value"] or column == entries["position"] or
             not Check.stored?(d, id, column) do
          ""
        else
          column
        end

      _ ->
        query = to_map(Map.get(table, "query"))
        field = passed_column(query, column)

        case Map.get(query, "repeat") do
          repeat when is_map(repeat) ->
            if passed_column(repeat, column) != field, do: "", else: field

          _ ->
            field
        end
    end
  end

  defp passed_column(query, column) do
    case Enum.find(picks(Map.get(query, "select")), fn one -> one.name == column end) do
      %{field: field} -> field
      nil -> ""
    end
  end

  @doc """
  Computes whose rows table `id` holds. For a derived table, scopes are inherited
  from its `from` table, mapping hidden/unpassed scopes to `\"\\x00\" <> col`.
  """
  @spec rows_of(map(), String.t(), [String.t()]) :: term()
  def rows_of(d, id, above \\ []) do
    if not derived?(d, id) do
      Map.get(Map.get(d.tables, id, %{}), "rows")
    else
      table = Map.get(d.tables, id, %{})

      if table["values"] != nil do
        "shared"
      else
        from_id = from(d, id)

        if Map.get(d.tables, from_id) == nil or from_id in above or from_id == id do
          nil
        else
          rows = rows_of(d, from_id, [id | above])

          if is_map(rows) and not is_struct(rows) do
            cols = table |> Map.get("columns", %{}) |> sorted_keys()

            Map.new(rows, fn {scope, col} ->
              col_text = text(col)

              mapped =
                Enum.reduce(cols, "\x00" <> col_text, fn name, acc ->
                  if origin(d, id, name) == col_text, do: name, else: acc
                end)

              {scope, mapped}
            end)
          else
            rows
          end
        end
      end
    end
  end

  @doc "Traces an owned key back through derived query tables to the base/entries table."
  @spec traced(map(), String.t(), map()) :: {String.t(), map()}
  def traced(d, id, on) do
    max_steps = map_size(d.tables) + 1
    do_traced(d, id, on, 0, max_steps)
  end

  defp do_traced(d, id, on, seen, max_steps) do
    table = Map.get(d.tables, id, %{})

    if derived?(d, id) and table["entries"] == nil and seen <= max_steps do
      before =
        Map.new(on, fn {left, right} ->
          {left, origin(d, id, text(right))}
        end)

      do_traced(d, from(d, id), before, seen + 1, max_steps)
    else
      {id, on}
    end
  end

  @doc "Validates all derived tables in the domain."
  @spec derived_tables(map()) :: map()
  def derived_tables(state) do
    state
    |> Check.ids()
    |> Enum.filter(&derived?(state, &1))
    |> Enum.reduce(state, fn id, d ->
      table = Map.get(d.tables, id, %{})
      at = Check.table_pointer(id)
      cols = to_map(Map.get(table, "columns"))

      d =
        cols
        |> sorted_keys()
        |> Enum.reduce(d, fn name, acc ->
          col = to_map(Map.get(cols, name))

          Enum.reduce(
            ~w(write required value_from default normalize rules transitions refers_to),
            acc,
            fn key, acc2 ->
              if Map.get(col, key) != nil do
                Check.add(
                  acc2,
                  "derived_table_read_only",
                  "#{at}/columns/#{name}/#{key}",
                  "nobody writes to #{id}: its rows are made by the domain"
                )
              else
                acc2
              end
            end
          )
        end)

      cond do
        table["values"] != nil ->
          fixed_rows(d, id, at)

        true ->
          part = if table["entries"] != nil, do: "/entries", else: "/query"
          from_id = from(d, id)

          cond do
            Map.get(d.tables, from_id) == nil ->
              Check.add(
                d,
                "association_target_not_found",
                at <> part <> "/from",
                "there is no schema #{from_id}"
              )

            leans_on_itself?(d, "table " <> id, ["where"]) ->
              Check.add(
                d,
                "derived_table_cycle",
                at <> part <> "/from",
                "#{id} would be made from itself"
              )

            table["entries"] != nil ->
              entries_of(d, id, at)

            true ->
              query_table(d, id, at)
          end
      end
    end)
  end

  defp fixed_rows(state, id, at) do
    table = Map.get(state.tables, id, %{})
    pk = Check.str_list(Map.get(table, "primary_key"))

    {d, _seen} =
      table
      |> Map.get("values")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce({state, MapSet.new()}, fn {row, i}, {d, seen} ->
        row_at = "#{at}/values/#{i}"
        row_obj = to_map(row)

        d =
          row_obj
          |> sorted_keys()
          |> Enum.reduce(d, fn name, acc ->
            if not Check.stored?(acc, id, name) do
              Check.add(
                acc,
                "derived_columns_differ",
                "#{row_at}/#{name}",
                "#{id} has no column #{name}"
              )
            else
              acc
            end
          end)

        {d, key_parts} =
          Enum.reduce(pk, {d, []}, fn name, {acc, kacc} ->
            val = Map.get(row_obj, name)
            col_type = Check.column_type(acc, id, name)

            val =
              if val != nil do
                case Values.written(col_type, val) do
                  {:ok, form} -> form
                  {:error, _} -> val
                end
              else
                nil
              end

            val =
              if is_binary(val) and col_type == "citext",
                do: String.downcase(val),
                else: val

            acc =
              if val == nil do
                Check.add(
                  acc,
                  "derived_key_not_unique",
                  row_at,
                  "the row has no #{name}, which is in the primary key"
                )
              else
                acc
              end

            {acc, kacc ++ [val]}
          end)

        d =
          if MapSet.member?(seen, key_parts) do
            Check.add(
              d,
              "derived_key_not_unique",
              row_at,
              "another row has the key #{inspect(key_parts)}"
            )
          else
            d
          end

        {d, MapSet.put(seen, key_parts)}
      end)

    d
  end

  defp entries_of(d, id, at) do
    table = Map.get(d.tables, id, %{})
    entries = to_map(Map.get(table, "entries"))
    from_id = from(d, id)
    field = text(Map.get(entries, "field"))
    value = text(Map.get(entries, "value"))
    position = text(Map.get(entries, "position"))

    {d, shown?} = Check.shows_in(d, from_id, field, at <> "/entries/field", "")

    d =
      if shown? do
        col = to_map(Map.get(to_map(Map.get(Map.get(d.tables, from_id, %{}), "columns")), field))

        d =
          cond do
            Map.get(col, "type") != "array" ->
              Check.add(
                d,
                "derived_columns_differ",
                at <> "/entries/field",
                "#{field} is of type #{Map.get(col, "type")}, and only an array has entries"
              )

            Check.stored?(d, id, value) and
                Check.column_type(d, id, value) != Map.get(col, "items") ->
              Check.add(
                d,
                "derived_columns_differ",
                at <> "/columns/" <> value,
                "the entries are of type #{Map.get(col, "items")}"
              )

            true ->
              d
          end

        carried(d, id, value, [field], true, at)
      else
        d
      end

    d =
      if value == position or not Check.stored?(d, id, value) do
        Check.add(
          d,
          "derived_columns_differ",
          at <> "/entries/value",
          "#{id} has no column #{value} for the entry alone"
        )
      else
        d
      end

    d =
      if not Check.stored?(d, id, position) or
           Types.key_kind(Check.column_type(d, id, position)) != "integer" do
        Check.add(
          d,
          "derived_columns_differ",
          at <> "/entries/position",
          "#{id} has no column #{position} of type integer or bigint"
        )
      else
        d
      end

    d =
      table
      |> Map.get("columns", %{})
      |> sorted_keys()
      |> Enum.reduce(d, fn name, acc ->
        if origin(acc, id, name) != "" do
          passes(acc, id, name, name, at <> "/columns/" <> name, at)
        else
          acc
        end
      end)

    pk = Check.str_list(Map.get(table, "primary_key"))
    from_pk = Check.str_list(Map.get(Map.get(d.tables, from_id, %{}), "primary_key"))

    if position not in pk or not keyed?(d, id, from_pk) do
      Check.add(
        d,
        "derived_key_not_unique",
        at <> "/primary_key",
        "an entry is known by the primary key of #{from_id} and #{position}"
      )
    else
      d
    end
  end

  defp query_table(d, id, whole) do
    table = Map.get(d.tables, id, %{})
    query = to_map(Map.get(table, "query"))
    from_id = from(d, id)
    groups = Check.str_list(Map.get(query, "group_by"))
    chosen = picks(Map.get(query, "select"))
    grouped? = groups != [] or Enum.any?(chosen, fn one -> one.aggregate != "" end)
    at = whole <> "/query"

    alone = fn acc, path, ptr ->
      if grouped? and path not in groups do
        Check.add(
          acc,
          "query_not_grouped",
          ptr,
          "#{path} is not in group_by, so a group has many values of it"
        )
      else
        acc
      end
    end

    {d, names} = selects(d, id, chosen, at <> "/select", whole, alone)

    d =
      table
      |> Map.get("columns", %{})
      |> sorted_keys()
      |> Enum.reduce(d, fn name, acc ->
        if Check.stored?(acc, id, name) and name not in names do
          Check.add(
            acc,
            "derived_columns_differ",
            whole <> "/columns/" <> name,
            "the query does not select #{name}"
          )
        else
          acc
        end
      end)

    d =
      query
      |> Map.get("where")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {filter, i}, acc ->
        Check.fixed_filter(acc, from_id, filter, "#{at}/where/#{i}")
      end)

    d =
      Enum.reduce(["group_by", "per"], d, fn key, acc ->
        query
        |> Map.get(key)
        |> Check.str_list()
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {name, i}, acc2 ->
          ptr = "#{at}/#{key}/#{i}"
          {acc2, ok?} = Check.shows_in(acc2, from_id, name, ptr, "group")
          if ok? and key == "per", do: alone.(acc2, name, ptr), else: acc2
        end)
      end)

    shows = fn acc, path, ptr, place ->
      if from_id == "source" do
        Check.shown(acc, path, ptr, place)
      else
        Check.shows_in(acc, from_id, path, ptr, place)
      end
    end

    d =
      query
      |> Map.get("order_by")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {entry, i}, acc ->
        ptr = "#{at}/order_by/#{i}"
        by = entry |> to_list() |> Enum.at(0)

        cond do
          is_list(by) ->
            acc =
              Check.call(acc, from_id, by, "order", ptr, ptr <> "/2", fn a, field, fptr ->
                {a, _} = shows.(a, field, fptr, "select")
                a
              end)

            if grouped? do
              Check.add(acc, "query_not_grouped", ptr, "a query with groups sorts by its columns")
            else
              acc
            end

          text(by) not in names ->
            {acc, ok?} = shows.(acc, text(by), ptr, "order")
            if ok?, do: alone.(acc, text(by), ptr), else: acc

          true ->
            kind = Types.kind_at(acc, id, text(by))

            if not Types.has_order?(kind),
              do: Types.unordered(acc, kind, text(by), ptr),
              else: acc
        end
      end)

    case Map.get(query, "repeat") do
      repeat when is_map(repeat) ->
        repeats(d, id, from_id, repeat, names, at <> "/repeat", whole)

      _ ->
        single? = Decode.exact_rat(Map.get(query, "limit")) == {1, 1}

        unique? =
          if grouped? do
            keyed?(d, id, groups)
          else
            from_pk = Check.str_list(Map.get(Map.get(d.tables, from_id, %{}), "primary_key"))
            keyed?(d, id, from_pk)
          end

        per_cols = Check.str_list(Map.get(query, "per"))

        if not unique? and not (single? and keyed?(d, id, per_cols)) do
          Check.add(
            d,
            "derived_key_not_unique",
            whole <> "/primary_key",
            "two rows of the query may have this key"
          )
        else
          d
        end
    end
  end

  defp selects(state, id, chosen, at, whole, alone) do
    from_id = from(state, id)

    {d, names_rev} =
      chosen
      |> Enum.with_index()
      |> Enum.reduce({state, []}, fn {one, i}, {d, names} ->
        ptr = "#{at}/#{i}"

        if one.name in names or not Check.stored?(d, id, one.name) do
          d =
            Check.add(
              d,
              "derived_columns_differ",
              ptr,
              "#{one.name} is selected twice, or #{id} has no such column"
            )

          {d, names}
        else
          names = [one.name | names]

          d =
            cond do
              one.field != "" ->
                d = alone.(d, one.field, ptr)
                passes(d, id, one.name, one.field, ptr, whole)

              one.aggregate != "" ->
                cond do
                  one.of != "" ->
                    {d, ok?} = Check.shows_in(d, from_id, one.of, ptr, "aggregate")

                    if ok? do
                      d = carried(d, id, one.name, [one.of], false, whole)

                      {d, kind} =
                        Types.type_of(d, from_id, id, [one.aggregate, ["field", one.of]], ptr)

                      holds(d, id, one.name, kind, whole)
                    else
                      d
                    end

                  one.aggregate != "count" ->
                    Check.add(
                      d,
                      "query_field_not_found",
                      ptr,
                      "#{one.aggregate} of which column?"
                    )

                  true ->
                    {d, kind} = Types.type_of(d, from_id, id, [one.aggregate], ptr)
                    holds(d, id, one.name, kind, whole)
                end

              true ->
                {d, fields_rev} =
                  Check.walk_value(
                    one.value,
                    {d, []},
                    fn {acc, fs}, path ->
                      acc = alone.(acc, path, ptr)
                      from_cols = to_map(Map.get(Map.get(acc.tables, from_id, %{}), "columns"))

                      case Map.get(from_cols, path) do
                        nil ->
                          {Check.add(
                             acc,
                             "query_field_not_found",
                             ptr,
                             "#{from_id} has no column #{path}"
                           ), fs}

                        col ->
                          if Check.unread?(col) do
                            {Check.add(acc, "hidden_field_used", ptr, "nobody reads #{path}"), fs}
                          else
                            {acc, [path | fs]}
                          end
                      end
                    end,
                    fn {acc, fs}, path, inner ->
                      acc = Check.exists_check(acc, from_id, path, inner, ptr)
                      acc = tells(acc, id, one.name, path, inner, ptr, whole)
                      {acc, fs}
                    end
                  )

                d = Check.no_values(d, from_id, one.value, ptr)
                d = Check.else_last(d, one.value, ptr)
                {d, kind} = Types.type_of(d, from_id, id, one.value, ptr)
                d = holds(d, id, one.name, kind, whole)
                carried(d, id, one.name, Enum.reverse(fields_rev), true, whole)
            end

          {d, names}
        end
      end)

    {d, Enum.reverse(names_rev)}
  end

  defp holds(d, id, name, kind, whole) do
    here = Types.kind_at(d, id, name)

    if Types.stands_for?(kind, here) do
      d
    else
      Check.add(
        d,
        "derived_columns_differ",
        whole <> "/columns/" <> name,
        "the value is of type #{kind}, and the column of type #{here}"
      )
    end
  end

  defp passes(d, id, name, field, at, whole) do
    from_id = from(d, id)
    {d, ok?} = Check.shows_in(d, from_id, field, at, "")

    if not ok? do
      d
    else
      there = to_map(Map.get(to_map(Map.get(Map.get(d.tables, from_id, %{}), "columns")), field))
      here = to_map(Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "columns")), name))

      d =
        Enum.reduce(["type", "items", "storage"], d, fn key, acc ->
          if not Decode.json_equal?(Map.get(there, key), Map.get(here, key)) do
            Check.add(
              acc,
              "derived_columns_differ",
              whole <> "/columns/" <> name,
              "#{id} says something else for #{key} than #{from_id} for #{field}"
            )
          else
            acc
          end
        end)

      carried(d, id, name, [field], true, whole)
    end
  end

  defp carried(d, id, name, fields, itself?, whole) do
    limited(d, id, name, from(d, id), fields, itself?, whole)
  end

  defp limited(d, id, name, from_id, fields, itself?, whole) do
    here = to_map(Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "columns")), name))
    from_cols = to_map(Map.get(Map.get(d.tables, from_id, %{}), "columns"))

    Enum.reduce(fields, d, fn field, acc ->
      there = to_map(Map.get(from_cols, field))

      acc =
        if Map.get(there, "capability") != nil and
             Map.get(there, "capability") != Map.get(here, "capability") do
          Check.add(
            acc,
            "column_limit_dropped",
            whole <> "/columns/" <> name,
            "#{field} needs the capability #{Map.get(there, "capability")}, and so does what is made from it"
          )
        else
          acc
        end

      if itself? and Map.get(there, "selectable") == false and
           Map.get(here, "selectable") != false do
        Check.add(
          acc,
          "column_limit_dropped",
          whole <> "/columns/" <> name,
          "#{field} is not selectable, and so is what is made from it"
        )
      else
        acc
      end
    end)
  end

  defp tells(d, id, name, path, inner, at, whole) do
    from_id = from(d, id)
    here = to_map(Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "columns")), name))
    do_tells(d, from_id, here, name, path, inner, at, whole)
  end

  defp do_tells(d, from_id, here, name, way, filter, at, whole) do
    if Check.closed?(d, from_id, way) do
      Check.add(d, "hidden_field_used", at, "an association on the way #{way} is hidden")
    else
      to = Check.end_table(d, from_id, way)

      field_cb = fn acc, path ->
        col = Check.resolve(acc, to, path)

        cond do
          Check.unread?(col) or Check.closed?(acc, to, Check.way_to(path)) or
              (from_id == "source" and Check.hidden_path?(acc, way, path)) ->
            Check.add(acc, "hidden_field_used", at, "nobody reads #{path}")

          col != nil and Map.get(col, "capability") != nil and
              Map.get(col, "capability") != Map.get(here, "capability") ->
            Check.add(
              acc,
              "column_limit_dropped",
              whole <> "/columns/" <> name,
              "#{path} needs the capability #{Map.get(col, "capability")}, and so does what is made from it"
            )

          true ->
            acc
        end
      end

      Check.walk_filter(
        filter,
        d,
        field_cb,
        Check.fields_only(field_cb),
        fn acc, next_path, next_inner ->
          do_tells(acc, from_id, here, name, way <> "." <> next_path, next_inner, at, whole)
        end
      )
    end
  end

  defp keyed?(d, id, columns) do
    held_scopes = Check.map_values(Check.scopes(d, from(d, id)))

    held_pk =
      d.tables
      |> Map.get(id, %{})
      |> Map.get("primary_key")
      |> Check.str_list()
      |> Enum.map(&origin(d, id, &1))

    held = MapSet.new(held_scopes ++ held_pk)
    Enum.all?(columns, &MapSet.member?(held, &1))
  end

  defp repeats(d, id, from_id, repeat, names, at, whole) do
    on = to_map(Map.get(repeat, "on"))

    d =
      on
      |> sorted_keys()
      |> Enum.reduce(d, fn left, acc ->
        right = text(Map.get(on, left))
        ptr = at <> "/on/" <> left
        acc = Check.key_check(acc, id, left, ptr)
        acc = Check.key_check(acc, from_id, right, ptr)

        if Check.column_type(acc, id, left) == "unknown" or
             Check.column_type(acc, from_id, right) == "unknown" do
          Check.add(
            acc,
            "unknown_type_compared",
            ptr,
            "nothing says how a column of type unknown compares"
          )
        else
          acc
        end
      end)

    chosen = picks(Map.get(repeat, "select"))
    {d, again} = selects(d, id, chosen, at <> "/select", whole, fn acc, _, _ -> acc end)

    d =
      Enum.reduce(names, d, fn name, acc ->
        if name not in again do
          Check.add(
            acc,
            "derived_columns_differ",
            at <> "/select",
            "the rows found later have no #{name}"
          )
        else
          acc
        end
      end)

    from_scopes = Check.scopes(d, from_id)
    query_picks = picks(Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "query")), "select"))

    d =
      from_scopes
      |> sorted_keys()
      |> Enum.reduce(d, fn scope, acc ->
        column = Map.get(from_scopes, scope)

        Enum.reduce(query_picks, acc, fn one, acc2 ->
          if one.field == column and origin(acc2, id, one.name) != column do
            Check.add(
              acc2,
              "derived_columns_differ",
              at <> "/select",
              "#{one.name} says whose the row is, so the rows found later pass #{column} on as well"
            )
          else
            acc2
          end
        end)
      end)

    d =
      chosen
      |> Enum.with_index()
      |> Enum.reduce(d, fn {one, i}, acc ->
        walk_previous(one.value, acc, fn acc2, name ->
          acc2 =
            if name not in names do
              Check.add(
                acc2,
                "query_field_not_found",
                "#{at}/select/#{i}",
                "the row before has no column #{name}"
              )
            else
              acc2
            end

          limited(acc2, id, one.name, id, [name], true, whole)
        end)
      end)

    repeat
    |> Map.get("where")
    |> to_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {filter, i}, acc ->
      Check.fixed_filter(acc, from_id, filter, "#{at}/where/#{i}")
    end)
  end

  defp walk_previous(value, acc, found) when is_list(value) and length(value) >= 2 do
    case Enum.at(value, 0) do
      op when op in ["literal", "field", "json_text"] ->
        acc

      "previous" ->
        found.(acc, text(Enum.at(value, 1)))

      "case" ->
        value
        |> Enum.drop(1)
        |> Enum.reduce(acc, fn branch, a ->
          walk_previous(Enum.at(to_list(branch), 1), a, found)
        end)

      _ ->
        value
        |> Enum.drop(1)
        |> Enum.reduce(acc, fn entry, a -> walk_previous(entry, a, found) end)
    end
  end

  defp walk_previous(_value, acc, _found), do: acc

  @doc "Ensures owned rows remain partitioned by their owner across derived query tables."
  @spec owner_kept(map(), String.t(), String.t(), String.t()) :: map()
  def owner_kept(d, id, column, at) do
    do_owner_kept(d, id, column, at, 0, map_size(d.tables) + 1)
  end

  defp do_owner_kept(d, id, column, at, seen, max_steps) do
    table = Map.get(d.tables, id, %{})

    if derived?(d, id) and table["entries"] == nil and seen <= max_steps do
      query = to_map(Map.get(table, "query"))
      field = origin(d, id, column)

      kept? =
        field != "" and
          (Map.get(query, "limit") == nil or field in Check.str_list(Map.get(query, "per")))

      kept? =
        case Map.get(query, "repeat") do
          repeat when is_map(repeat) ->
            kept? and Map.get(to_map(Map.get(repeat, "on")), column) == field

          _ ->
            kept?
        end

      if not kept? do
        Check.add(
          d,
          "owned_rows_without_owner",
          at,
          "the query of #{id} mixes the rows of several owners: select #{column} as it is, and name it in group_by, in per, and in on and select of repeat"
        )
      else
        do_owner_kept(d, from(d, id), field, at, seen + 1, max_steps)
      end
    else
      d
    end
  end

  # ------------------------------------------------------------------ Cycle detection (leans.go)

  @doc "Reports whether dependency node `start` transitively depends on itself."
  @spec leans_on_itself?(map(), String.t(), [String.t()]) :: boolean()
  def leans_on_itself?(d, start, without \\ []) do
    {found?, _seen} = visit_leans(d, start, start, without, MapSet.new([], & &1))
    found?
  end

  defp visit_leans(d, part, start, without, seen) do
    Enum.reduce_while(leans_on(d, part), {false, seen}, fn next, {_, acc_seen} ->
      {kind, _} = split_part(next)

      cond do
        kind in without or MapSet.member?(acc_seen, next) ->
          {:cont, {false, acc_seen}}

        next == start ->
          {:halt, {true, MapSet.put(acc_seen, next)}}

        true ->
          case visit_leans(d, next, start, without, MapSet.put(acc_seen, next)) do
            {true, s2} -> {:halt, {true, s2}}
            {false, s2} -> {:cont, {false, s2}}
          end
      end
    end)
  end

  @doc "Refuses any association whose `where` transitively needs the rows it leads to."
  @spec circles(map()) :: map()
  def circles(state) do
    state.tables
    |> sorted_keys()
    |> Enum.reduce(state, fn id, d ->
      d
      |> Check.standing(id)
      |> sorted_keys()
      |> Enum.reduce(d, fn name, acc ->
        place = id <> "/associations/" <> name

        Enum.reduce(["", "/through"], acc, fn part, acc2 ->
          if leans_on_itself?(acc2, "where " <> place <> part, []) do
            Check.add(
              acc2,
              "association_filter_cycle",
              Check.table_pointer(place) <> part <> "/where",
              "to know the rows of #{name}, a core would have to know them already"
            )
          else
            acc2
          end
        end)
      end)
    end)
  end

  @doc "Refuses a required filter that needs a number over the rows that it leaves."
  @spec limits_on_themselves(map()) :: map()
  def limits_on_themselves(d) do
    all = to_list(Map.get(d.raw, "required_filters"))
    src_cols = to_map(Map.get(Map.get(d.tables, "source", %{}), "columns"))

    {limits, counts} =
      all
      |> Enum.with_index()
      |> Enum.reduce({%{}, %{}}, fn {filter, i}, {lim_acc, cnt_acc} ->
        field_cb = fn {l, c}, path ->
          case String.split(path, ".", parts: 2) do
            [first, _rest] ->
              {MapSet.put(l, first), c}

            _ ->
              if Map.get(to_map(Map.get(src_cols, path)), "computed") != nil do
                {l, MapSet.union(c, aggregated(d, "column source." <> path))}
              else
                {l, c}
              end
          end
        end

        {l_set, c_set} =
          Check.walk_filter(
            filter,
            {MapSet.new(), MapSet.new()},
            field_cb,
            fn state, kind, name ->
              if kind == "field", do: field_cb.(state, name), else: state
            end,
            fn state, _path, _inner -> state end
          )

        {Map.put(lim_acc, i, l_set), Map.put(cnt_acc, i, c_set)}
      end)

    count_n = length(all)

    Enum.reduce(0..(count_n - 1)//1, d, fn start, acc ->
      {cycle?, _seen} =
        visit_limit_cycle(start, start, counts, limits, count_n, MapSet.new([], & &1))

      if cycle? do
        Check.add(
          acc,
          "computed_cycle",
          "/required_filters/#{start}",
          "it needs a number over rows, and which rows these are depends on it"
        )
      else
        acc
      end
    end)
  end

  defp visit_limit_cycle(i, start, counts, limits, count_n, seen) do
    c_set = Map.get(counts, i, MapSet.new())

    Enum.reduce_while(c_set, {false, seen}, fn name, {_, acc_seen} ->
      Enum.reduce_while(0..(count_n - 1)//1, {:cont, {false, acc_seen}}, fn next, {_, {_, s}} ->
        if MapSet.member?(Map.get(limits, next, MapSet.new()), name) and
             not MapSet.member?(s, next) do
          s = MapSet.put(s, next)

          if next == start do
            {:halt, {:halt, {true, s}}}
          else
            case visit_limit_cycle(next, start, counts, limits, count_n, s) do
              {true, s2} -> {:halt, {:halt, {true, s2}}}
              {false, s2} -> {:cont, {:cont, {false, s2}}}
            end
          end
        else
          {:cont, {:cont, {false, s}}}
        end
      end)
    end)
  end

  defp aggregated(d, part) do
    {found, _seen} = visit_aggregated(d, part, MapSet.new(), MapSet.new([part]))
    found
  end

  defp visit_aggregated(d, part, found, seen) do
    found =
      case split_part(part) do
        {"column", place} ->
          case String.split(place, ".", parts: 2) do
            ["source", name] ->
              computed =
                d.tables
                |> Map.get("source", %{})
                |> Map.get("columns")
                |> to_map()
                |> Map.get(name)
                |> to_map()
                |> Map.get("computed")
                |> to_map()

              if Map.get(computed, "kind") == "association_aggregate" do
                MapSet.put(found, text(Map.get(computed, "association")))
              else
                found
              end

            _ ->
              found
          end

        _ ->
          found
      end

    Enum.reduce(leans_on(d, part), {found, seen}, fn next, {f_acc, s_acc} ->
      if MapSet.member?(s_acc, next) do
        {f_acc, s_acc}
      else
        visit_aggregated(d, next, f_acc, MapSet.put(s_acc, next))
      end
    end)
  end

  @doc false
  def leans_on(d, part) do
    {kind, place} = split_part(part)

    case kind do
      "column" ->
        {table, col_name} = split_last_dot(place)

        computed =
          to_map(
            Map.get(
              to_map(
                Map.get(to_map(Map.get(Map.get(d.tables, table, %{}), "columns")), col_name)
              ),
              "computed"
            )
          )

        if Map.get(computed, "kind") == "association_aggregate" do
          {to, needs} = along(d, table, text(Map.get(computed, "association")), [])

          if to != "" do
            needs = lean_field(d, to, text(Map.get(computed, "field")), needs)
            lean_filters(d, to, to_list(Map.get(computed, "where")), needs)
          else
            needs
          end
        else
          Check.walk_computed(
            computed,
            [],
            fn needs, path -> lean_field(d, table, path, needs) end,
            fn needs, path, inner -> lean_exists(d, table, path, inner, needs) end
          )
        end

      "association" ->
        [holder, name] = String.split(place, "/associations/", parts: 2)
        a = to_map(Map.get(Check.standing(d, holder), name))
        needs = ["table " <> Check.schema(d, Check.leads_to(d, holder, name))]

        needs =
          a
          |> Map.get("on")
          |> to_map()
          |> Map.keys()
          |> Enum.reduce(needs, fn col, acc -> lean_field(d, holder, col, acc) end)

        needs =
          case Map.get(a, "through") do
            through when is_map(through) ->
              [
                "where " <> place <> "/through",
                "table " <> text(Map.get(through, "schema")) | needs
              ]

            _ ->
              needs
          end

        ["where " <> place | needs]

      "where" ->
        {at, through?} =
          if String.ends_with?(place, "/through") do
            {String.trim_trailing(place, "/through"), true}
          else
            {place, false}
          end

        [holder, name] = String.split(at, "/associations/", parts: 2)
        a = to_map(Map.get(Check.standing(d, holder), name))

        if through? do
          through = to_map(Map.get(a, "through"))

          lean_filters(
            d,
            text(Map.get(through, "schema")),
            to_list(Map.get(through, "where")),
            []
          )
        else
          lean_filters(d, Check.leads_to(d, holder, name), to_list(Map.get(a, "where")), [])
        end

      "table" ->
        from_id = from(d, place)

        if from_id == "" or Map.get(d.tables, from_id) == nil do
          []
        else
          needs = ["table " <> from_id]

          needs =
            if from_id == "source" do
              lean_filters(d, from_id, to_list(Map.get(d.raw, "required_filters")), needs)
            else
              needs
            end

          table = Map.get(d.tables, place, %{})

          needs =
            case Map.get(table, "entries") do
              entries when is_map(entries) ->
                needs = lean_field(d, from_id, text(Map.get(entries, "field")), needs)

                table
                |> Map.get("columns", %{})
                |> Map.keys()
                |> Enum.reduce(needs, fn col_name, acc ->
                  lean_field(d, from_id, origin(d, place, col_name), acc)
                end)

              _ ->
                needs
            end

          query = to_map(Map.get(table, "query"))

          needs =
            Enum.reduce([query, to_map(Map.get(query, "repeat"))], needs, fn part_q, acc ->
              acc =
                Enum.reduce(picks(Map.get(part_q, "select")), acc, fn one, acc2 ->
                  acc2 = lean_field(d, from_id, one.field, acc2)
                  acc2 = lean_field(d, from_id, one.of, acc2)

                  Check.walk_value(
                    one.value,
                    acc2,
                    fn a, path -> lean_field(d, from_id, path, a) end,
                    fn a, path, inner -> lean_exists(d, from_id, path, inner, a) end
                  )
                end)

              lean_filters(d, from_id, to_list(Map.get(part_q, "where")), acc)
            end)

          query_picks = picks(Map.get(query, "select"))

          needs =
            query
            |> Map.get("order_by")
            |> to_list()
            |> Enum.reduce(needs, fn entry, acc ->
              pair = to_list(entry)

              if pair == [] do
                acc
              else
                first = Enum.at(pair, 0)
                by = text(first)

                acc =
                  if not Enum.any?(query_picks, fn one -> one.name == by end) do
                    lean_field(d, from_id, by, acc)
                  else
                    acc
                  end

                Enum.reduce(Check.selectors(d, to_list(first)), acc, fn sel, acc2 ->
                  lean_field(d, from_id, sel, acc2)
                end)
              end
            end)

          group_and_per =
            Check.str_list(Map.get(query, "group_by")) ++ Check.str_list(Map.get(query, "per"))

          Enum.reduce(group_and_per, needs, fn name, acc -> lean_field(d, from_id, name, acc) end)
        end

      _ ->
        []
    end
  end

  defp along(d, table, path, needs) do
    Enum.reduce(String.split(path, "."), {table, needs}, fn name, {cur, acc} ->
      if name != "" and cur != "" do
        acc = ["association " <> Check.place(d, cur, name) | acc]
        {Check.leads_to(d, cur, name), acc}
      else
        {cur, acc}
      end
    end)
  end

  defp lean_field(d, table, path, needs) do
    if path == "" do
      needs
    else
      {target, needs} = along(d, table, Check.way_to(path), needs)
      to = Check.schema(d, target)

      if to != "" do
        col_name = last_segment(path)
        col = to_map(Map.get(to_map(Map.get(Map.get(d.tables, to, %{}), "columns")), col_name))

        if Map.get(col, "computed") != nil do
          ["column " <> to <> "." <> col_name | needs]
        else
          needs
        end
      else
        needs
      end
    end
  end

  defp lean_exists(d, table, path, inner, needs) do
    {to, needs} = along(d, table, path, needs)

    if inner != nil and to != "" do
      lean_filters(d, to, [inner], needs)
    else
      needs
    end
  end

  defp lean_filters(d, table, all, needs) do
    Enum.reduce(all, needs, fn one, acc ->
      field_cb = fn a, path -> lean_field(d, table, path, a) end

      Check.walk_filter(one, acc, field_cb, Check.fields_only(field_cb), fn a, path, inner ->
        lean_exists(d, table, path, inner, a)
      end)
    end)
  end

  defp split_part(part) do
    case String.split(part, " ", parts: 2) do
      [k, p] -> {k, p}
      [k] -> {k, ""}
    end
  end

  defp split_last_dot(str) do
    parts = String.split(str, ".")
    {Enum.slice(parts, 0..-2//1) |> Enum.join("."), List.last(parts)}
  end

  defp last_segment(path) do
    path |> String.split(".") |> List.last()
  end

  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
  defp sorted_keys(map), do: map |> Map.keys() |> Enum.sort()
end
