defmodule Selecto.Domain.V3.Write do
  @moduledoc """
  SQL-backed transactional Domain v3 write runtime (`insert`, `update`, `upsert`,
  `delete`).

  Enforces every Domain v3 runtime write invariant inside a real SQL transaction
  (`BEGIN` / `COMMIT` / `ROLLBACK` on refusal):
  - `returning` read guard (`returning: "all"` excludes `write_only`/`hidden`/
    non-selectable columns; explicit `returning` refuses unread columns)
  - `fill` (write-once) semantics on update and upsert (including `write_only`
    fill idempotency refusal)
  - `refers_to` & guarding-association FK reference checks including `on_scopes`
  - Owned child association writes (`insert`, `delete`, `all` with `left_out:
    "refuse"|"delete"`, `cardinality: "one"`, `max_items`, secondary scopes)
  - 2-phase owned delete guards across all owned associations (refusing parent
    delete when any held child row is undeletable, outside caller scopes/NULL,
    or withheld by `where`, respecting composite primary keys)
  - Host `value_from.context` injection, DB trigger visibility, and transactional
    `may_leave` / `required_filters` post-write verification
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Derived
  alias Selecto.Domain.V3.Query
  alias Selecto.Domain.V3.SQL

  @type write_error :: %{code: String.t(), message: String.t()}

  @doc """
  Executes a Domain v3 write operation inside a real SQL transaction.

  `spec` is a map with one of:
  - `%{"insert" => values}`
  - `%{"update" => key_map, "values" => values}`
  - `%{"upsert" => values}`
  - `%{"delete" => key_map}`
  plus optional `"returning"` (`"all"` or list of column names) and `"context"`
  (host context values for `value_from.context`).

  Options:
  - `:tenant` - caller tenant value
  - `:scopes` - map of secondary caller scopes (e.g. `%{"site" => 1}`)
  - `:context` - host context map (merged with `spec["context"]`)
  """
  @spec execute(Selecto.t(), map(), keyword()) ::
          {:ok, %{row: map() | nil}} | {:error, write_error()}
  def execute(
        %Selecto{domain: domain, adapter: adapter, connection: connection},
        spec,
        opts \\ []
      ) do
    v3 = v3_document!(domain)
    d = v3 |> Check.new_state() |> Check.read()
    caller = build_caller(opts)
    host_context = Map.merge(Keyword.get(opts, :context, %{}), to_map(Map.get(spec, "context")))
    returning = Map.get(spec, "returning")

    with :ok <- check_returning(d, returning) do
      in_transaction(adapter, connection, fn ->
        do_execute(adapter, connection, d, v3, caller, host_context, spec, returning)
      end)
    end
  end

  defp check_returning(_d, nil), do: :ok
  defp check_returning(_d, "all"), do: :ok

  defp check_returning(d, returning) when is_list(returning) do
    Query.check_readable(d, "source", returning)
  end

  defp check_returning(_d, _), do: :ok

  defp do_execute(adapter, conn, d, v3, caller, host_context, spec, returning) do
    {op, key_map, values, again?} = classify_write(adapter, conn, d, caller, spec)

    case op do
      :delete ->
        with {:ok, existing} <-
               fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map),
             :ok <-
               remove_row_recursive(adapter, conn, d, caller, host_context, "source", existing) do
          {:ok, %{row: nil}}
        end

      :update ->
        with {:ok, existing} <-
               fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map),
             :ok <- check_fill_columns(v3, existing, values, again?),
             {:ok, row_after_scalar} <-
               apply_source_update(adapter, conn, d, v3, caller, host_context, existing, values),
             :ok <- check_references(adapter, conn, d, caller, "source", row_after_scalar, values),
             :ok <-
               apply_owned_children(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 row_after_scalar,
                 values
               ),
             {:ok, final_row} <- reload_row_by_pk(adapter, conn, d, "source", row_after_scalar),
             :ok <-
               check_post_write_filters(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 final_row,
                 values,
                 true,
                 again?
               ) do
          {:ok, %{row: format_returning(d, v3, final_row, returning)}}
        end

      :insert ->
        with {:ok, inserted_row} <-
               apply_source_insert(adapter, conn, d, v3, caller, host_context, values),
             :ok <- check_references(adapter, conn, d, caller, "source", inserted_row, values),
             :ok <-
               apply_owned_children(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 inserted_row,
                 values
               ),
             {:ok, final_row} <- reload_row_by_pk(adapter, conn, d, "source", inserted_row),
             :ok <-
               check_post_write_filters(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 final_row,
                 values,
                 false,
                 false
               ) do
          {:ok, %{row: format_returning(d, v3, final_row, returning)}}
        end
    end
  end

  defp classify_write(adapter, conn, d, caller, spec) do
    cond do
      Map.get(spec, "upsert") != nil ->
        uvals = to_map(Map.get(spec, "upsert"))
        pk_cols = Check.row_key(d, "source")
        key = Map.new(pk_cols, fn c -> {c, Map.get(uvals, c)} end)

        case find_scoped_row(adapter, conn, d, caller, "source", key) do
          nil ->
            {:insert, %{}, uvals, false}

          _existing ->
            update_vals = Map.drop(uvals, pk_cols)
            {:update, key, update_vals, true}
        end

      Map.get(spec, "delete") != nil ->
        {:delete, to_map(Map.get(spec, "delete")), %{}, false}

      Map.get(spec, "update") != nil ->
        {:update, to_map(Map.get(spec, "update")), to_map(Map.get(spec, "values")), false}

      true ->
        {:insert, %{}, to_map(Map.get(spec, "insert")), false}
    end
  end

  # ------------------------------------------------------------------ Fill (Write-Once)

  defp check_fill_columns(v3, existing, values, again?) do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

    violation? =
      Enum.any?(values, fn {name, val} ->
        col = to_map(Map.get(cols, name))
        cur = Map.get(existing, name)
        fill? = "fill" in Check.str_list(Map.get(col, "write"))

        cur != nil and val != nil and fill? and
          (not again? or Map.get(col, "write_only") == true or not scalar_same?(cur, val))
      end)

    if violation? do
      refuse("filled", :write_once_violation, "write-once column is already set")
    else
      :ok
    end
  end

  # ------------------------------------------------------------------ Source Insert & Update

  defp apply_source_insert(adapter, conn, d, v3, caller, host_context, values) do
    src = Map.get(d.tables, "source", %{})
    assocs = to_map(Map.get(src, "associations"))
    cols = to_map(Map.get(src, "columns"))

    row =
      cols
      |> Enum.reduce(%{}, fn {cname, cmeta}, acc ->
        cm = to_map(cmeta)

        if Map.has_key?(cm, "default") and not Map.has_key?(values, cname) do
          Map.put(acc, cname, Map.get(cm, "default"))
        else
          acc
        end
      end)

    row =
      Enum.reduce(values, row, fn {k, v}, acc ->
        if Map.has_key?(assocs, k), do: acc, else: Map.put(acc, k, v)
      end)

    row =
      Enum.reduce(Check.scopes(d, "source"), row, fn {sc, scol}, acc ->
        Map.put(acc, to_string(scol), SQL.scope_val(caller, sc))
      end)

    row = apply_host_values(v3, row, host_context, "insert")
    insert_sql_row(adapter, conn, d, "source", row)
  end

  defp apply_source_update(adapter, conn, d, v3, _caller, host_context, existing, values) do
    src = Map.get(d.tables, "source", %{})
    assocs = to_map(Map.get(src, "associations"))

    scalar_updates =
      Enum.reduce(values, %{}, fn {k, v}, acc ->
        if Map.has_key?(assocs, k), do: acc, else: Map.put(acc, k, v)
      end)

    scalar_updates = apply_host_values(v3, scalar_updates, host_context, "update")

    if map_size(scalar_updates) == 0 do
      {:ok, existing}
    else
      tname = SQL.quote_ident(adapter, Map.get(src, "source_table"))
      pk_cols = Check.str_list(Map.get(src, "primary_key"))

      {set_parts, params} =
        scalar_updates
        |> sorted_keys()
        |> Enum.reduce({[], []}, fn col, {acc, p} ->
          {ph, p2} = SQL.bind(adapter, Map.get(scalar_updates, col), p)
          {acc ++ ["#{SQL.quote_ident(adapter, col)} = #{ph}"], p2}
        end)

      {where_parts, params} =
        Enum.reduce(pk_cols, {[], params}, fn pk, {acc, p} ->
          {ph, p2} = SQL.bind(adapter, Map.get(existing, pk), p)
          {acc ++ ["#{SQL.quote_ident(adapter, pk)} = #{ph}"], p2}
        end)

      sql =
        "UPDATE #{tname} SET " <>
          Enum.join(set_parts, ", ") <> " WHERE " <> Enum.join(where_parts, " AND ")

      case SQL.query(adapter, conn, sql, params) do
        {:ok, _} ->
          reload_row_by_pk(adapter, conn, d, "source", Map.merge(existing, scalar_updates))

        {:error, _reason} ->
          refuse("write_failed", :execution_failed, "update failed")
      end
    end
  end

  defp apply_host_values(v3, target_map, host_context, op) do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

    Enum.reduce(cols, target_map, fn {name, cmeta}, acc ->
      cm = to_map(cmeta)
      from = text(Map.get(to_map(Map.get(cm, "value_from")), "context"))

      if from != "" and op in Check.host_writes(cm) do
        Map.put(acc, name, Map.get(host_context, from))
      else
        acc
      end
    end)
  end

  # ------------------------------------------------------------------ Reference Checks (including on_scopes)

  defp check_references(adapter, conn, d, caller, table_id, row, values) do
    with :ok <- check_table_guards(adapter, conn, d, caller, table_id, row, values),
         :ok <- check_join_table_guards(adapter, conn, d, caller, table_id, row, values) do
      check_column_refers_to(adapter, conn, d, caller, table_id, row, values)
    end
  end

  defp check_table_guards(adapter, conn, d, caller, table_id, row, values) do
    Enum.reduce_while(Check.guards(d, table_id), :ok, fn g, :ok ->
      on = to_map(Map.get(g.association, "on"))
      to = text(Map.get(g.association, "to"))
      through_schema = text(Map.get(to_map(Map.get(g.association, "through")), "schema"))
      between_on = Check.between(d, table_id, g.association)

      with :ok <- check_reference_key(adapter, conn, d, caller, row, values, on, to),
           :ok <-
             check_reference_key(
               adapter,
               conn,
               d,
               caller,
               row,
               values,
               between_on,
               through_schema
             ) do
        {:cont, :ok}
      else
        err -> {:halt, err}
      end
    end)
  end

  defp check_join_table_guards(adapter, conn, d, caller, table_id, row, values) do
    Enum.reduce_while(Check.ids(d), :ok, fn holder, :ok ->
      Enum.reduce_while(Check.guards(d, holder), :ok, fn g, :ok ->
        through = to_map(Map.get(g.association, "through"))
        through_schema = text(Map.get(through, "schema"))

        if matches_table?(d, through_schema, table_id) do
          to = text(Map.get(g.association, "to"))
          through_to = to_map(Map.get(through, "to"))
          from_map = to_map(Map.get(through, "from"))

          near =
            from_map
            |> sorted_keys()
            |> Enum.reduce(%{}, fn column, acc ->
              Map.put(acc, text(Map.get(from_map, column)), column)
            end)

          with :ok <- check_reference_key(adapter, conn, d, caller, row, values, through_to, to),
               :ok <- check_reference_key(adapter, conn, d, caller, row, values, near, holder) do
            {:cont, :ok}
          else
            err -> {:halt, err}
          end
        else
          {:cont, :ok}
        end
      end)
      |> case do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_column_refers_to(adapter, conn, d, caller, table_id, row, values) do
    cols = to_map(Map.get(Map.get(d.tables, table_id, %{}), "columns"))

    cols
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      {target, _limited} = Check.referred(Map.get(to_map(Map.get(cols, name)), "refers_to"))

      case Check.row_key(d, target) do
        [pk] when target != "" ->
          case check_reference_key(adapter, conn, d, caller, row, values, %{name => pk}, target) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp check_reference_key(_adapter, _conn, _d, _caller, _row, _values, nil, _to), do: :ok
  defp check_reference_key(_adapter, _conn, _d, _caller, _row, _values, _on, ""), do: :ok

  defp check_reference_key(adapter, conn, d, caller, row, values, on, to) when is_map(on) do
    if map_size(on) == 0 or Derived.derived?(d, to) do
      :ok
    else
      {key_map, set?} =
        Enum.reduce(on, {%{}, false}, fn {here, there}, {km, s?} ->
          {Map.put(km, text(there), Map.get(row, here)), s? or Map.get(values, here) != nil}
        end)

      if set? and Check.key_part(d, on, to) != nil do
        case find_scoped_row(adapter, conn, d, caller, to, key_map) do
          nil ->
            refuse("no_reference", :foreign_key_violation, "referenced row not found")

          _ ->
            :ok
        end
      else
        :ok
      end
    end
  end

  defp matches_table?(_d, "", _table_id), do: false
  defp matches_table?(_d, same, same), do: true

  defp matches_table?(d, through_schema, table_id) do
    src_a = text(Map.get(Map.get(d.tables, through_schema, %{}), "source_table"))
    src_b = text(Map.get(Map.get(d.tables, table_id, %{}), "source_table"))
    src_a != "" and src_b != "" and Check.same_table?(src_a, src_b)
  end

  # ------------------------------------------------------------------ Owned Child Writes

  defp apply_owned_children(adapter, conn, d, v3, caller, host_context, parent_row, values) do
    assocs = to_map(Map.get(Map.get(d.tables, "source", %{}), "associations"))

    values
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      case to_map_or_nil(Map.get(assocs, name)) do
        nil ->
          {:cont, :ok}

        a ->
          case apply_owned_assoc(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 a,
                 parent_row,
                 to_map(Map.get(values, name))
               ) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp apply_owned_assoc(adapter, conn, d, _v3, caller, host_context, a, parent_row, changes) do
    to = text(Map.get(a, "to"))
    on = to_map(Map.get(a, "on"))
    to_tbl = Map.get(d.tables, to, %{})
    to_cols = to_map(Map.get(to_tbl, "columns"))
    inserts = to_list(Map.get(changes, "insert"))

    # Pre-check cardinality "one" before inserting so PK conflicts (e.g. profiles.id = people.id)
    # report uniform `too_many_below` rather than a raw SQLite PK error.
    existing_shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)

    if Map.get(a, "cardinality") == "one" and length(existing_shown) + length(inserts) > 1 do
      refuse("too_many_below", :cardinality_exceeded, "too many child rows")
    else
      with :ok <-
             insert_owned_children(adapter, conn, d, caller, to, to_cols, on, parent_row, inserts),
           :ok <-
             delete_owned_children(
               adapter,
               conn,
               d,
               caller,
               host_context,
               a,
               to,
               parent_row,
               to_list(Map.get(changes, "delete"))
             ),
           :ok <-
             sync_all_owned_children(
               adapter,
               conn,
               d,
               caller,
               host_context,
               a,
               to,
               parent_row,
               Map.get(changes, "all")
             ) do
        after_shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)
        count = length(after_shown)
        max_items = Map.get(a, "max_items")

        if (Map.get(a, "cardinality") == "one" and count > 1) or
             (is_integer(max_items) and count > max_items) do
          refuse("too_many_below", :cardinality_exceeded, "too many child rows")
        else
          :ok
        end
      end
    end
  end

  defp insert_owned_children(adapter, conn, d, caller, to, to_cols, on, parent_row, inserts) do
    Enum.reduce_while(inserts, :ok, fn raw_item, :ok ->
      item = to_map(raw_item)

      added =
        Enum.reduce(to_cols, %{}, fn {cname, cmeta}, acc ->
          cm = to_map(cmeta)

          if Map.has_key?(cm, "default") and not Map.has_key?(item, cname),
            do: Map.put(acc, cname, Map.get(cm, "default")),
            else: acc
        end)
        |> Map.merge(item)

      added =
        Enum.reduce(Check.scopes(d, to), added, fn {sc, scol}, acc ->
          Map.put(acc, to_string(scol), SQL.scope_val(caller, sc))
        end)

      added =
        Enum.reduce(on, added, fn {here, there}, acc ->
          Map.put(acc, text(there), Map.get(parent_row, here))
        end)

      with :ok <- check_references(adapter, conn, d, caller, to, added, item),
           {:ok, _} <- insert_sql_row(adapter, conn, d, to, added) do
        {:cont, :ok}
      else
        err -> {:halt, err}
      end
    end)
  end

  defp delete_owned_children(adapter, conn, d, caller, host_context, a, to, parent_row, deletes) do
    Enum.reduce_while(deletes, :ok, fn raw_key, :ok ->
      key = to_map(raw_key)
      shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)

      case Enum.find(shown, fn one -> row_matches_key?(one, key) end) do
        nil ->
          {:halt, refuse("no_row_below", :child_missing, "child row not found")}

        found ->
          case delete_sql_row_by_pk(adapter, conn, d, to, found) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp sync_all_owned_children(
         _adapter,
         _conn,
         _d,
         _caller,
         _host_context,
         _a,
         _to,
         _parent_row,
         nil
       ),
       do: :ok

  defp sync_all_owned_children(
         adapter,
         conn,
         d,
         caller,
         host_context,
         a,
         to,
         parent_row,
         all_list
       )
       when is_list(all_list) do
    shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)

    Enum.reduce_while(shown, :ok, fn one, :ok ->
      kept? =
        Enum.any?(all_list, fn entry ->
          scalar_same?(Map.get(to_map(entry), "id"), Map.get(one, "id"))
        end)

      cond do
        kept? ->
          {:cont, :ok}

        Map.get(a, "left_out") == "refuse" ->
          {:halt, refuse("left_out", :omission_refused, "omitted child rows are not allowed")}

        true ->
          case delete_sql_row_by_pk(adapter, conn, d, to, one) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  # ------------------------------------------------------------------ 2-Phase Owned Delete Guard

  defp remove_row_recursive(adapter, conn, d, caller, host_context, table_id, row) do
    assocs = to_map(Map.get(Map.get(d.tables, table_id, %{}), "associations"))

    owned_assocs =
      assocs
      |> sorted_keys()
      |> Enum.map(&Map.fetch!(assocs, &1))
      |> Enum.filter(fn a -> is_map(a) and Map.get(a, "owned") == true end)

    # Phase 1: check EVERY owned association BEFORE deleting ANY row!
    phase1 =
      Enum.reduce_while(owned_assocs, :ok, fn a, :ok ->
        held = fetch_held_children(adapter, conn, d, a, row)
        can_delete? = "delete" in Check.str_list(Map.get(a, "write"))

        blocked? =
          Enum.any?(held, fn child ->
            not can_delete? or
              not row_admitted_by_assoc?(adapter, conn, d, caller, host_context, a, child)
          end)

        if blocked? do
          {:halt, refuse("rows_below", :owned_rows_exist, "owned child rows prevent deletion")}
        else
          {:cont, :ok}
        end
      end)

    with :ok <- phase1 do
      # Phase 2: recursively delete held children, then delete this row
      phase2 =
        Enum.reduce_while(owned_assocs, :ok, fn a, :ok ->
          to = text(Map.get(a, "to"))
          held = fetch_held_children(adapter, conn, d, a, row)

          Enum.reduce_while(held, :ok, fn child, :ok ->
            case remove_row_recursive(adapter, conn, d, caller, host_context, to, child) do
              :ok -> {:cont, :ok}
              err -> {:halt, err}
            end
          end)
          |> case do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
        end)

      with :ok <- phase2 do
        delete_sql_row_by_pk(adapter, conn, d, table_id, row)
      end
    end
  end

  # ------------------------------------------------------------------ Post-Write Required Filters + may_leave

  defp check_post_write_filters(
         adapter,
         conn,
         d,
         v3,
         caller,
         host_context,
         row,
         values,
         is_update?,
         again?
       ) do
    assocs = to_map(Map.get(Map.get(d.tables, "source", %{}), "associations"))

    lifts_fn =
      if is_update? and not again? do
        sets =
          Enum.reduce(values, Check.given_by(d, %{}), fn {name, _val}, acc ->
            case to_map_or_nil(Map.get(assocs, name)) do
              nil ->
                Map.update(acc, "source", [name], &(&1 ++ [name]))

              a ->
                Map.put(acc, text(Map.get(a, "to")), ["*"])
            end
          end)

        leaves =
          Check.str_list(
            Map.get(to_map(Map.get(to_map(Map.get(v3, "writes")), "update")), "may_leave")
          )

        fn filter -> Check.lifted?(d, filter, leaves, sets) end
      else
        fn _filter -> false end
      end

    if row_meets_required_filters?(adapter, conn, d, v3, caller, host_context, row, lifts_fn) do
      :ok
    else
      refuse("left_filter", :required_filter_violation, "row would leave required filter")
    end
  end

  defp row_meets_required_filters?(adapter, conn, d, v3, caller, host_context, row, lifts_fn) do
    filters =
      v3
      |> Map.get("required_filters")
      |> Check.apart()
      |> Enum.reject(lifts_fn)

    if filters == [] do
      true
    else
      src = Map.get(d.tables, "source", %{})
      tname = SQL.quote_ident(adapter, Map.get(src, "source_table"))
      pk_cols = Check.str_list(Map.get(src, "primary_key"))
      alias_name = "__chk"

      {pk_conds, params} =
        Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
          {ph, p2} = SQL.bind(adapter, Map.get(row, pk), p)
          {acc ++ [SQL.qualified(adapter, alias_name, pk) <> " = " <> ph], p2}
        end)

      empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

      {filter_conds, params, _seq} =
        Enum.reduce(filters, {[], params, 0}, fn f, {acc, p, s} ->
          {fsql, p2, s2} =
            SQL.compile_filter(adapter, d, caller, f, "source", alias_name, empty_opts, p, s)

          {acc ++ [SQL.truth_sql(fsql)], p2, s2}
        end)

      sql =
        "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
          Enum.join(pk_conds ++ filter_conds, " AND ") <> " LIMIT 1"

      case SQL.query(adapter, conn, sql, params) do
        {:ok, %{rows: [_ | _]}} -> true
        _ -> false
      end
    end
  end

  # ------------------------------------------------------------------ SQL Row Helpers

  defp fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map) do
    case find_scoped_row(adapter, conn, d, caller, "source", key_map) do
      nil ->
        refuse("no_row", :row_missing, "target row not found")

      row ->
        if row_meets_required_filters?(adapter, conn, d, v3, caller, host_context, row, fn _ ->
             false
           end) do
          {:ok, row}
        else
          refuse("no_row", :row_missing, "target row not found")
        end
    end
  end

  defp find_scoped_row(adapter, conn, d, caller, table_id, key_map) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_ident(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, table_id)

    {where_parts, params} =
      key_map
      |> sorted_keys()
      |> Enum.reduce({[], []}, fn k, {acc, p} ->
        case Map.get(key_map, k) do
          nil ->
            {acc ++ ["1=0"], p}

          val ->
            {ph, p2} = SQL.bind(adapter, val, p)
            {acc ++ ["#{SQL.quote_ident(adapter, k)} = #{ph}"], p2}
        end
      end)

    {where_parts, params} =
      Check.scopes(d, table_id)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({where_parts, params}, fn {sc, scol}, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, SQL.scope_val(caller, sc), p)
        {acc ++ ["#{SQL.quote_ident(adapter, to_string(scol))} = #{ph}"], p2}
      end)

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))

    sql =
      "SELECT #{sel_sql} FROM #{tname}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        " LIMIT 1"

    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: [row | _]}} -> row_to_map(d, table_id, cols, row)
      _ -> nil
    end
  end

  defp reload_row_by_pk(adapter, conn, d, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_ident(adapter, Map.get(tbl, "source_table"))
    pk_cols = Check.str_list(Map.get(tbl, "primary_key"))
    cols = stored_column_names(d, table_id)

    {where_parts, params} =
      Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(row, pk), p)
        {acc ++ ["#{SQL.quote_ident(adapter, pk)} = #{ph}"], p2}
      end)

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))

    sql =
      "SELECT #{sel_sql} FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ") <> " LIMIT 1"

    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: [vals | _]}} -> {:ok, row_to_map(d, table_id, cols, vals)}
      _ -> refuse("no_row", :row_missing, "written row not found")
    end
  end

  defp fetch_held_children(adapter, conn, d, a, parent_row) do
    to = text(Map.get(a, "to"))
    on = to_map(Map.get(a, "on"))
    tbl = Map.get(d.tables, to, %{})
    tname = SQL.quote_ident(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, to)

    {where_parts, params} =
      on
      |> sorted_keys()
      |> Enum.reduce({[], []}, fn here, {acc, p} ->
        there = text(Map.get(on, here))

        case Map.get(parent_row, here) do
          nil ->
            {acc ++ ["1=0"], p}

          val ->
            {ph, p2} = SQL.bind(adapter, val, p)
            {acc ++ ["#{SQL.quote_ident(adapter, there)} = #{ph}"], p2}
        end
      end)

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))
    sql = "SELECT #{sel_sql} FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ")

    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: rows}} -> Enum.map(rows, &row_to_map(d, to, cols, &1))
      _ -> []
    end
  end

  defp fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row) do
    fetch_held_children(adapter, conn, d, a, parent_row)
    |> Enum.filter(fn child ->
      row_admitted_by_assoc?(adapter, conn, d, caller, host_context, a, child)
    end)
  end

  defp row_admitted_by_assoc?(adapter, conn, d, caller, host_context, a, child_row) do
    to = text(Map.get(a, "to"))

    scopes_ok? =
      Enum.all?(Check.scopes(d, to), fn {sc, scol} ->
        val = Map.get(child_row, to_string(scol))
        expected = SQL.scope_val(caller, sc)
        val != nil and expected != nil and scalar_same?(val, expected)
      end)

    if not scopes_ok? do
      false
    else
      where_list = to_list(Map.get(a, "where"))

      if where_list == [] do
        true
      else
        tbl = Map.get(d.tables, to, %{})
        tname = SQL.quote_ident(adapter, Map.get(tbl, "source_table"))
        pk_cols = Check.str_list(Map.get(tbl, "primary_key"))
        alias_name = "__adm"

        {pk_conds, params} =
          Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
            {ph, p2} = SQL.bind(adapter, Map.get(child_row, pk), p)
            {acc ++ [SQL.qualified(adapter, alias_name, pk) <> " = " <> ph], p2}
          end)

        empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

        {w_conds, params, _seq} =
          Enum.reduce(where_list, {[], params, 0}, fn wf, {acc, p, s} ->
            {wsql, p2, s2} =
              SQL.compile_filter(adapter, d, caller, wf, to, alias_name, empty_opts, p, s)

            {acc ++ [SQL.truth_sql(wsql)], p2, s2}
          end)

        sql =
          "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
            Enum.join(pk_conds ++ w_conds, " AND ") <> " LIMIT 1"

        case SQL.query(adapter, conn, sql, params) do
          {:ok, %{rows: [_ | _]}} -> true
          _ -> false
        end
      end
    end
  end

  defp insert_sql_row(adapter, conn, d, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_ident(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, table_id)

    {phs, params} =
      Enum.reduce(cols, {[], []}, fn col, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(row, col), p)
        {acc ++ [ph], p2}
      end)

    col_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))
    sql = "INSERT INTO #{tname} (#{col_sql}) VALUES (" <> Enum.join(phs, ", ") <> ")"

    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> {:ok, row}
      {:error, _reason} -> refuse("write_failed", :execution_failed, "insert failed")
    end
  end

  defp delete_sql_row_by_pk(adapter, conn, d, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_ident(adapter, Map.get(tbl, "source_table"))
    pk_cols = Check.str_list(Map.get(tbl, "primary_key"))

    {where_parts, params} =
      Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(row, pk), p)
        {acc ++ ["#{SQL.quote_ident(adapter, pk)} = #{ph}"], p2}
      end)

    sql = "DELETE FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ")

    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> :ok
      {:error, _reason} -> refuse("write_failed", :execution_failed, "delete failed")
    end
  end

  defp format_returning(_d, _v3, _row, nil), do: nil

  defp format_returning(d, v3, row, "all") do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

    cols
    |> sorted_keys()
    |> Enum.filter(fn name ->
      col = to_map(Map.get(cols, name))

      Check.stored?(d, "source", name) and not Check.unread?(col) and
        Map.get(col, "selectable") != false
    end)
    |> Map.new(fn name -> {name, Map.get(row, name)} end)
  end

  defp format_returning(_d, _v3, row, fields) when is_list(fields) do
    Map.new(fields, fn name -> {name, Map.get(row, name)} end)
  end

  # ------------------------------------------------------------------ Transaction Wrapper

  defp in_transaction(adapter, conn, fun) do
    case SQL.query(adapter, conn, "BEGIN", []) do
      {:ok, _} ->
        try do
          case fun.() do
            {:ok, _} = ok ->
              case SQL.query(adapter, conn, "COMMIT", []) do
                {:ok, _} ->
                  ok

                {:error, _} ->
                  _ = SQL.query(adapter, conn, "ROLLBACK", [])
                  refuse("write_failed", :execution_failed, "commit failed")
              end

            {:error, _} = err ->
              _ = SQL.query(adapter, conn, "ROLLBACK", [])
              err
          end
        rescue
          e ->
            _ = SQL.query(adapter, conn, "ROLLBACK", [])
            reraise e, __STACKTRACE__
        end

      {:error, _} ->
        refuse("write_failed", :execution_failed, "could not start transaction")
    end
  end

  # ------------------------------------------------------------------ Helpers

  defp stored_column_names(d, table_id) do
    d.tables
    |> Map.get(table_id, %{})
    |> Map.get("columns", %{})
    |> sorted_keys()
    |> Enum.filter(&Check.stored?(d, table_id, &1))
  end

  defp row_to_map(d, table_id, cols, values) do
    cols
    |> Enum.zip(values)
    |> Map.new(fn {col, val} ->
      ctype = d |> Check.column_type(table_id, col) |> String.downcase()
      {col, decode_cell(val, ctype)}
    end)
  end

  defp decode_cell(nil, _ctype), do: nil

  defp decode_cell(val, "boolean") do
    case val do
      true -> true
      false -> false
      1 -> true
      0 -> false
      _ -> true
    end
  end

  defp decode_cell(val, ctype) when ctype in ["integer", "bigint"] do
    cond do
      is_integer(val) -> val
      is_binary(val) and Regex.match?(~r/\A-?[0-9]+\z/, val) -> String.to_integer(val)
      true -> val
    end
  end

  defp decode_cell(val, _ctype), do: val

  defp row_matches_key?(row, key) do
    Enum.all?(key, fn {k, v} -> scalar_same?(Map.get(row, k), v) end)
  end

  defp scalar_same?(a, b) when is_boolean(a) or is_boolean(b), do: a === b
  defp scalar_same?(nil, nil), do: true
  defp scalar_same?(nil, _), do: false
  defp scalar_same?(_, nil), do: false
  defp scalar_same?(a, b), do: to_string(a) == to_string(b)

  defp v3_document!(%{v3_document: doc}) when is_map(doc), do: doc
  defp v3_document!(doc) when is_map(doc), do: doc

  defp build_caller(opts) do
    %{
      "tenant" => Keyword.get(opts, :tenant),
      "scopes" => Keyword.get(opts, :scopes, %{})
    }
  end

  defp refuse(code, _error_code, message) do
    %{code: code, message: message}
    |> then(&{:error, &1})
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
