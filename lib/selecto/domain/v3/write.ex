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
  - Owned child association writes (`insert`, `update`, `delete`, or a full list
    under `all` where the association has `left_out`), one level deep, with the
    column words, rules, `cardinality`, `min_items`, `max_items`, `max_changes`,
    `unique_by`, `where` and the secondary scopes of the rows below
  - 2-phase owned delete guards across all owned associations (refusing parent
    delete when any held child row is undeletable, outside caller scopes/NULL,
    or withheld by `where`, respecting composite primary keys)
  - Host `value_from.context` injection, DB trigger visibility, and transactional
    `may_leave` / `required_filters` post-write verification

  The whole request is checked against the domain before the first statement. A
  name that the domain does not declare, or does not open for this write, is
  refused, and nothing that the caller sent is passed over.
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Derived
  alias Selecto.Domain.V3.Query
  alias Selecto.Domain.V3.SQL
  alias Selecto.Domain.V3.WriteRequest
  alias Selecto.Domain.V3.WriteRules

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
  - `:capabilities` - list of the capabilities that the caller has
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

    with :ok <- check_caller_scopes(d, caller),
         {:ok, operation} <- WriteRequest.operation(spec),
         :ok <- WriteRequest.check(d, caller, spec, operation),
         :ok <- check_returning(d, v3, caller, operation, returning) do
      SQL.refusing(fn ->
        in_transaction(adapter, connection, fn ->
          do_execute(adapter, connection, d, v3, caller, host_context, spec, operation, returning)
        end)
      end)
    end
  end

  defp check_caller_scopes(d, caller) do
    cond do
      SQL.all_tenants?(d) ->
        refuse("operation_forbidden", "a domain over all tenants is only read")

      SQL.scope_missing?(d, caller, "source") ->
        refuse("no_tenant", "tenant or scope is required")

      true ->
        :ok
    end
  end

  defp check_returning(_d, _v3, _caller, _operation, nil), do: :ok

  defp check_returning(d, v3, caller, operation, returning) do
    read_check =
      if is_list(returning) do
        columns = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

        if Enum.all?(returning, &WriteRequest.held?(caller, to_map(Map.get(columns, &1)))),
          do: Query.check_readable(d, "source", returning),
          else: refuse("not_read", "field is not readable")
      else
        :ok
      end

    with :ok <- read_check do
      declared =
        v3
        |> Map.get("writes")
        |> to_map()
        |> Map.get(operation)
        |> to_map()
        |> Map.get("returning")

      cond do
        declared == nil ->
          refuse("not_returned", "returning is not declared for this write")

        is_list(declared) and is_list(returning) and
            Enum.any?(returning, fn f -> f not in declared end) ->
          refuse("not_returned", "returning is not declared for this write")

        true ->
          :ok
      end
    end
  end

  defp do_execute(adapter, conn, d, v3, caller, host_context, spec, operation, returning) do
    {op, key_map, raw_values, again?} = classify_write(adapter, conn, d, caller, spec)
    rules = WriteRules.contract(d, "source")
    run = %{adapter: adapter, conn: conn, d: d, caller: caller, host: host_context}

    case op do
      :delete ->
        with {:ok, existing} <-
               fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map),
             :ok <- check_rules(rules, d, "source", existing, [], "delete"),
             :ok <- remove_row_recursive(run, "source", existing) do
          {:ok, %{row: nil}}
        end

      :update ->
        with {:ok, existing} <-
               fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map),
             {:ok, values} <-
               accepts(rules, d, "source", existing, raw_values, operation, again?),
             :ok <- check_fill_columns(d, "source", existing, values, again?),
             {:ok, set} <- row_to_set(d, "source", values, host_context),
             {:ok, row_after_scalar} <- update_row(run, "source", existing, set),
             written = Map.keys(values) ++ Map.keys(set),
             :ok <- check_rules(rules, d, "source", row_after_scalar, written, operation),
             :ok <-
               check_references(
                 adapter,
                 conn,
                 d,
                 caller,
                 host_context,
                 "source",
                 row_after_scalar,
                 values
               ),
             :ok <- apply_owned_children(run, row_after_scalar, values, false),
             {:ok, final_row} <- reload_row(adapter, conn, d, caller, "source", row_after_scalar),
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
          {:ok, %{row: format_returning(d, v3, caller, final_row, returning)}}
        end

      :insert ->
        with {:ok, values} <- accepts(rules, d, "source", %{}, raw_values, operation, false),
             {:ok, row} <- new_row(d, "source", caller, host_context, values),
             {:ok, inserted_row} <- insert_row(run, "source", row),
             written = Map.keys(row),
             :ok <- check_rules(rules, d, "source", inserted_row, written, operation),
             :ok <-
               check_references(
                 adapter,
                 conn,
                 d,
                 caller,
                 host_context,
                 "source",
                 inserted_row,
                 values
               ),
             :ok <- apply_owned_children(run, inserted_row, values, true),
             {:ok, final_row} <- reload_row(adapter, conn, d, caller, "source", inserted_row),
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
          {:ok, %{row: format_returning(d, v3, caller, final_row, returning)}}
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
            {:update, key, uvals, true}
        end

      Map.get(spec, "delete") != nil ->
        {:delete, to_map(Map.get(spec, "delete")), %{}, false}

      Map.get(spec, "update") != nil ->
        {:update, to_map(Map.get(spec, "update")), to_map(Map.get(spec, "values")), false}

      true ->
        {:insert, %{}, to_map(Map.get(spec, "insert")), false}
    end
  end

  # ------------------------------------------------------------------ Accepts, Normalize, Rules

  # What the columns of a table ask of the values of one row. `owner` names the columns that a
  # row below gets from the row above.
  defp accepts(rules, d, table_id, existing, values, operation, again?, owner \\ []) do
    cols = columns(d, table_id)
    scope_cols = d |> Check.scopes(table_id) |> Map.values() |> Enum.map(&to_string/1)

    # An upsert changes of a row that is there only what an update may change.
    kept? = fn name ->
      not again? or not Map.has_key?(cols, name) or
        Enum.any?(["update", "fill"], &(&1 in words(cols[name])))
    end

    cols
    |> sorted_keys()
    |> Enum.reduce_while({:ok, values}, fn name, {:ok, values} ->
      col = to_map(Map.get(cols, name))
      given? = Map.has_key?(values, name)

      case WriteRules.normalize(rules, name, Map.get(values, name)) do
        {:ok, value} ->
          filled_elsewhere? =
            not given? and
              (Map.has_key?(col, "default") or name in scope_cols or name in owner or
                 (operation != "update" and "insert" in Check.host_writes(col)))

          required_missing? =
            Map.get(col, "required") == true and value == nil and not filled_elsewhere? and
              (given? or operation != "update")

          steps = to_map_or_nil(Map.get(col, "transitions"))
          held = Map.get(existing, name)

          bad_step? =
            given? and steps != nil and (operation == "update" or (again? and kept?.(name))) and
              not scalar_same?(held, value) and not transition_allowed?(steps, held, value)

          cond do
            required_missing? ->
              {:halt, refuse("required", "required column is missing")}

            bad_step? ->
              {:halt, refuse("no_step", "transition is not declared")}

            given? ->
              {:cont, {:ok, Map.put(values, name, value)}}

            true ->
              {:cont, {:ok, values}}
          end

        {:error, _reason} ->
          {:halt, refuse("rule", "row violates data rule")}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Map.filter(values, fn {name, _value} -> kept?.(name) end)}
      refusal -> refusal
    end
  end

  defp transition_allowed?(steps, from_val, to_val) do
    from_key = if from_val == nil, do: "", else: to_string(from_val)

    case Map.get(steps, from_key) do
      allowed when is_list(allowed) ->
        Enum.any?(allowed, fn candidate -> scalar_same?(candidate, to_val) end)

      _ ->
        false
    end
  end

  defp check_rules(rules, d, table_id, row, written, operation) do
    if WriteRules.hold?(rules, d, table_id, row, MapSet.new(written), operation),
      do: :ok,
      else: refuse("rule", "row violates data rule")
  end

  # ------------------------------------------------------------------ Fill (Write-Once)

  defp check_fill_columns(d, table_id, existing, values, again?) do
    cols = columns(d, table_id)

    violation? =
      Enum.any?(values, fn {name, val} ->
        col = to_map(Map.get(cols, name))
        cur = Map.get(existing, name)
        fill? = "fill" in Check.str_list(Map.get(col, "write"))

        cur != nil and val != nil and fill? and
          (not again? or Map.get(col, "write_only") == true or not scalar_same?(cur, val))
      end)

    if violation? do
      refuse("filled", "write-once column is already set")
    else
      :ok
    end
  end

  # ------------------------------------------------------------------ Values of a Row

  # A new row: the defaults, the values of the caller, those of the host, and the trusted scopes
  # over all of them.
  defp new_row(d, table_id, caller, host_context, values, owner \\ %{}) do
    cols = columns(d, table_id)

    defaults =
      for {name, column} <- cols,
          is_map(column) and Map.has_key?(column, "default"),
          into: %{},
          do: {name, column["default"]}

    scopes =
      Map.new(Check.scopes(d, table_id), fn {scope, column} ->
        {to_string(column), SQL.scope_val(caller, scope)}
      end)

    with {:ok, host} <- host_values(cols, host_context, "insert") do
      given = Map.take(values, stored_column_names(d, table_id))
      {:ok, [defaults, given, host, scopes, owner] |> Enum.reduce(&Map.merge(&2, &1))}
    end
  end

  defp row_to_set(d, table_id, values, host_context) do
    with {:ok, host} <- host_values(columns(d, table_id), host_context, "update"),
         do: {:ok, values |> Map.take(stored_column_names(d, table_id)) |> Map.merge(host)}
  end

  # A value that the host leaves out stops the write, because nobody else may give it.
  defp host_values(cols, host_context, operation) do
    Enum.reduce_while(cols, {:ok, %{}}, fn {name, column}, {:ok, values} ->
      column = to_map(column)
      from = text(Map.get(to_map(Map.get(column, "value_from")), "context"))

      cond do
        from == "" or operation not in Check.host_writes(column) ->
          {:cont, {:ok, values}}

        Map.has_key?(host_context, from) ->
          {:cont, {:ok, Map.put(values, name, Map.get(host_context, from))}}

        true ->
          {:halt, refuse("missing_context", "the host leaves out a value that the write needs")}
      end
    end)
  end

  # ------------------------------------------------------------------ Reference Checks (including on_scopes & refers_to.where)

  defp check_references(adapter, conn, d, caller, host_context, table_id, row, values) do
    with :ok <- check_table_guards(adapter, conn, d, caller, host_context, table_id, row, values),
         :ok <-
           check_join_table_guards(adapter, conn, d, caller, host_context, table_id, row, values) do
      check_column_refers_to(adapter, conn, d, caller, host_context, table_id, row, values)
    end
  end

  defp check_table_guards(adapter, conn, d, caller, host_context, table_id, row, values) do
    {guards, by_kind} = split_by_kind(d, Check.guards(d, table_id))
    run = %{adapter: adapter, conn: conn, d: d, caller: caller, host: host_context}

    with :ok <- check_guards(guards, run, table_id, row, values) do
      Enum.reduce_while(by_kind, :ok, fn group, :ok ->
        case check_kind(run, group, row, values) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  # Where a column takes its row from one of several tables, and columns named by `this` say
  # from which, those columns are part of the reference.
  defp split_by_kind(d, guards) do
    groups =
      guards
      |> Enum.filter(&(kinds(&1.association) != [] and named_by(d, &1) != []))
      |> Enum.group_by(&named_by(d, &1))
      |> Enum.filter(&match?({_on, [_, _ | _]}, &1))

    {guards -- Enum.flat_map(groups, &elem(&1, 1)), groups}
  end

  # The columns that name the other row by its key, without the scopes.
  defp named_by(d, %{association: a}),
    do: d |> Check.key_part(to_map(a["on"]), text(a["to"])) |> to_map() |> sorted_keys()

  defp kinds(association) do
    if is_map(association["on"]) and not is_map(association["through"]),
      do: for(["eq", _, ["this", _]] = filter <- to_list(association["where"]), do: filter),
      else: []
  end

  defp check_kind(run, {on, group}, row, values) do
    named = for %{association: a} <- group, ["eq", _, ["this", column]] <- kinds(a), do: column
    given? = Enum.any?(on, &(values[&1] != nil)) or Enum.any?(named, &is_map_key(values, &1))

    if given? and Enum.all?(on, &(row[&1] != nil)) and
         not Enum.any?(group, &kind_there?(run, &1.association, row)),
       do: refuse("no_reference", "referenced row not found"),
       else: :ok
  end

  defp kind_there?(run, %{"on" => on, "to" => to} = association, row) do
    key = Map.new(on, fn {here, there} -> {text(there), row[here]} end)

    filters =
      for ["eq", field, ["this", column]] <- kinds(association), do: ["eq", field, row[column]]

    Enum.all?(filters, fn [_eq, _field, value] -> value != nil end) and
      case find_scoped_row(run.adapter, run.conn, run.d, run.caller, to, key) do
        nil ->
          false

        found ->
          row_meets_table_filters?(
            run.adapter,
            run.conn,
            run.d,
            run.caller,
            run.host,
            to,
            found,
            filters
          )
      end
  end

  defp check_guards(guards, run, table_id, row, values) do
    %{adapter: adapter, conn: conn, d: d, caller: caller, host: host_context} = run

    Enum.reduce_while(guards, :ok, fn g, :ok ->
      on = to_map(Map.get(g.association, "on"))
      to = text(Map.get(g.association, "to"))
      through_schema = text(Map.get(to_map(Map.get(g.association, "through")), "schema"))
      between_on = Check.between(d, table_id, g.association)

      with :ok <-
             check_reference_key(adapter, conn, d, caller, host_context, row, values, on, to, []),
           :ok <-
             check_reference_key(
               adapter,
               conn,
               d,
               caller,
               host_context,
               row,
               values,
               between_on,
               through_schema,
               []
             ) do
        {:cont, :ok}
      else
        err -> {:halt, err}
      end
    end)
  end

  defp check_join_table_guards(adapter, conn, d, caller, host_context, table_id, row, values) do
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

          with :ok <-
                 check_reference_key(
                   adapter,
                   conn,
                   d,
                   caller,
                   host_context,
                   row,
                   values,
                   through_to,
                   to,
                   []
                 ),
               :ok <-
                 check_reference_key(
                   adapter,
                   conn,
                   d,
                   caller,
                   host_context,
                   row,
                   values,
                   near,
                   holder,
                   []
                 ) do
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

  defp check_column_refers_to(adapter, conn, d, caller, host_context, table_id, row, values) do
    cols = to_map(Map.get(Map.get(d.tables, table_id, %{}), "columns"))

    cols
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      {target, limited} = Check.referred(Map.get(to_map(Map.get(cols, name)), "refers_to"))

      case Check.row_key(d, target) do
        [pk] when target != "" ->
          where_filters = if is_map(limited), do: to_list(Map.get(limited, "where")), else: []

          case check_reference_key(
                 adapter,
                 conn,
                 d,
                 caller,
                 host_context,
                 row,
                 values,
                 %{name => pk},
                 target,
                 where_filters
               ) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp check_reference_key(_adapter, _conn, _d, _caller, _ctx, _row, _values, nil, _to, _where),
    do: :ok

  defp check_reference_key(_adapter, _conn, _d, _caller, _ctx, _row, _values, _on, "", _where),
    do: :ok

  defp check_reference_key(
         adapter,
         conn,
         d,
         caller,
         host_context,
         row,
         values,
         on,
         to,
         where_filters
       )
       when is_map(on) do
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
            refuse("no_reference", "referenced row not found")

          found ->
            if where_filters == [] or
                 row_meets_table_filters?(
                   adapter,
                   conn,
                   d,
                   caller,
                   host_context,
                   to,
                   found,
                   where_filters
                 ) do
              :ok
            else
              refuse("no_reference", "referenced row not found")
            end
        end
      else
        :ok
      end
    end
  end

  defp row_meets_table_filters?(adapter, conn, d, caller, host_context, table_id, row, filters) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    alias_name = "__ref"

    {pk_conds, params} = row_conditions(adapter, d, caller, table_id, row, [], alias_name)

    empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

    {filter_conds, params, _seq} =
      SQL.all_hold(adapter, d, caller, filters, table_id, alias_name, empty_opts, params, 0)

    sql =
      "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
        Enum.join(pk_conds ++ filter_conds, " AND ") <> " LIMIT 1"

    rows!(adapter, conn, sql, params) != []
  end

  defp matches_table?(_d, "", _table_id), do: false
  defp matches_table?(_d, same, same), do: true

  defp matches_table?(d, through_schema, table_id) do
    src_a = text(Map.get(Map.get(d.tables, through_schema, %{}), "source_table"))
    src_b = text(Map.get(Map.get(d.tables, table_id, %{}), "source_table"))
    src_a != "" and src_b != "" and Check.same_table?(src_a, src_b)
  end

  # ------------------------------------------------------------------ Rows Below

  # Writes the rows below, and then asks the limits of every owned association: the write may have
  # reached its rows by another name. For a new row the limits hold also if the caller names no
  # row below.
  defp apply_owned_children(run, parent_row, values, new?) do
    associations = owned(run.d)
    changes = Map.take(values, Map.keys(associations))

    if changes == %{} and not new? do
      :ok
    else
      before = if new?, do: %{}, else: rows_below(run, associations, parent_row)

      _named =
        changes
        |> sorted_keys()
        |> Enum.reduce(MapSet.new(), fn name, named ->
          below = below(run, associations[name], parent_row)
          apply_owned_assoc(below, to_map(changes[name]), %{named: named, touched: 0}).named
        end)

      check_below_limits(run, associations, parent_row, before, new?)
    end
  end

  defp owned(d) do
    d.tables
    |> Map.get("source", %{})
    |> Map.get("associations")
    |> to_map()
    |> Map.filter(fn {_name, a} -> is_map(a) and a["owned"] == true end)
  end

  defp rows_below(run, associations, parent_row),
    do:
      Map.new(associations, fn {name, a} -> {name, fetch_shown_children(run, a, parent_row)} end)

  defp below(run, a, parent_row) do
    to = text(Map.get(a, "to"))

    Map.merge(run, %{
      a: a,
      to: to,
      parent: parent_row,
      rules: WriteRules.contract(run.d, to),
      key: WriteRequest.asked_key(run.d, to, Check.str_list(Map.get(a, "identity"))),
      owner: Map.new(to_map(a["on"]), fn {here, there} -> {text(there), parent_row[here]} end)
    })
  end

  # cardinality, max_items, min_items and unique_by are about what the write does: rows that
  # broke a limit before do not stop it.
  defp check_below_limits(run, associations, parent_row, before, new?) do
    after_write = rows_below(run, associations, parent_row)

    Enum.reduce_while(sorted_keys(associations), :ok, fn name, :ok ->
      a = associations[name]
      old = Map.get(before, name, [])
      count = length(after_write[name])

      too_many? =
        (a["cardinality"] == "one" and count > 1) or
          (is_integer(a["max_items"]) and count > a["max_items"])

      too_few? = is_integer(a["min_items"]) and count < a["min_items"]

      cond do
        (too_many? and count > length(old)) or (too_few? and (new? or count < length(old))) ->
          {:halt, too_many_below()}

        repeated?(run, a, parent_row, old, after_write[name]) ->
          {:halt, refuse("database_unique_violation", "another row below has the same values")}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp repeated?(run, a, parent_row, old, rows) do
    for group <- to_list(a["unique_by"]), row <- rows, reduce: false do
      true ->
        true

      false ->
        like = Map.take(row, Check.str_list(group))
        key = Map.take(row, Check.str_list(run.d.tables[a["to"]]["primary_key"]))

        # An empty value is the same as no other. The database compares, so its collation decides
        # what is the same.
        not Enum.any?(like, fn {_name, value} -> value == nil end) and
          not Enum.any?(old, &(row_matches_key?(&1, key) and row_matches_key?(&1, like))) and
          length(fetch_shown_children(run, a, parent_row, like)) > 1
    end
  end

  # `state` has the rows that entries name, and the number of rows that this association changed.
  defp apply_owned_assoc(below, changes, state) do
    inserts = to_list(changes["insert"])
    deletes = to_list(changes["delete"])

    # With cardinality one the count comes first: the new row may have the key of the row that is
    # there, and the database would answer with an error of its own.
    if inserts != [] and below.a["cardinality"] == "one" and
         length(shown(below)) - length(deletes) + length(inserts) > 1,
       do: throw({:refused, too_many_below()})

    state = Enum.reduce(inserts, state, &insert_below(below, &1, &2))

    state =
      Enum.reduce(to_list(changes["update"]), state, fn entry, state ->
        row = find_below!(below, entry)
        update_below(below, row, Map.drop(entry, below.key), take_name(below, row, state))
      end)

    state =
      Enum.reduce(deletes, state, fn entry, state ->
        remove_below(below, find_below!(below, entry), state)
      end)

    if Map.has_key?(changes, "all"), do: full_list(below, changes["all"], state), else: state
  end

  defp full_list(below, entries, state) do
    shown = shown(below)

    {state, kept} =
      Enum.reduce(entries, {state, []}, fn entry, {state, kept} ->
        case Enum.find(shown, &row_matches_key?(&1, key_of(below, entry))) do
          nil ->
            # A key that finds nothing is a new row only if an insert may set it.
            cols = columns(below.d, below.to)

            unless Enum.all?(below.key, &("insert" in words(cols[&1]))),
              do: throw({:refused, no_row_below()})

            unless "insert" in words(below.a), do: throw({:refused, not_writable_below()})
            {insert_below(below, entry, state), kept}

          row ->
            state = take_name(below, row, state)
            {update_below(below, row, Map.drop(entry, below.key), state), [row | kept]}
        end
      end)

    shown
    |> Enum.reject(&(&1 in kept))
    |> Enum.reduce(state, fn row, state ->
      case below.a["left_out"] do
        "keep" -> state
        "delete" -> remove_below(below, row, state)
        _refuse -> throw({:refused, refuse("left_out", "omitted child rows are not allowed")})
      end
    end)
  end

  defp insert_below(below, entry, state) do
    %{d: d, to: to, rules: rules, owner: owner} = below
    state = touch(below, state)
    ok!(WriteRequest.settable_below(d, below.caller, to, Map.keys(entry), ["insert"]))

    # A new row may itself need rows below, and this function writes only one level.
    deeper = d.tables |> Map.get(to, %{}) |> Map.get("associations") |> to_map() |> Map.values()

    if Enum.any?(deeper, &(&1["owned"] == true and (&1["min_items"] || 0) > 0)),
      do: throw({:refused, too_many_below()})

    values = ok!(accepts(rules, d, to, %{}, entry, "insert", false, Map.keys(owner)))
    row = ok!(new_row(d, to, below.caller, below.host, values, owner))
    ok!(check_references(below.adapter, below.conn, d, below.caller, below.host, to, row, values))
    stored = ok!(insert_row(below, to, row))
    check_admitted!(below, stored)
    ok!(check_rules(rules, d, to, stored, Map.keys(row), "insert"))
    take_name(below, stored, state)
  end

  defp update_below(_below, _row, values, state) when map_size(values) == 0, do: state

  defp update_below(below, row, values, state) do
    %{d: d, to: to, rules: rules} = below
    state = touch(below, state)
    unless "update" in words(below.a), do: throw({:refused, not_writable_below()})

    if WriteRequest.revision?(d, to),
      do: throw({:refused, refuse("row_revision_required", "the table requires a row revision")})

    names = Map.keys(values)
    ok!(WriteRequest.settable_below(d, below.caller, to, names, ["update", "fill"]))
    values = ok!(accepts(rules, d, to, row, values, "update", false))
    ok!(check_fill_columns(d, to, row, values, false))
    set = ok!(row_to_set(d, to, values, below.host))
    merged = Map.merge(row, set)

    ok!(
      check_references(below.adapter, below.conn, d, below.caller, below.host, to, merged, values)
    )

    stored = ok!(update_row(below, to, row, set))
    check_admitted!(below, stored)
    ok!(check_rules(rules, d, to, stored, Map.keys(set), "update"))
    state
  end

  defp remove_below(below, row, state) do
    if MapSet.member?(state.named, mark(below, row)), do: throw({:refused, named_twice()})
    state = touch(below, state)
    ok!(check_delete_rules(below.d, below.to, [row]))
    ok!(remove_row_recursive(below, below.to, row))
    state
  end

  # A row below has to meet the `where` of the association as the write leaves it, too.
  defp check_admitted!(below, row) do
    unless row_admitted_by_assoc?(
             below,
             "source",
             below.parent,
             below.a,
             row
           ),
           do: throw({:refused, refuse("left_filter", "row would leave required filter")})
  end

  defp shown(below), do: fetch_shown_children(below, below.a, below.parent)

  defp find_below!(below, entry) do
    key = key_of(below, entry)
    Enum.find(shown(below), &row_matches_key?(&1, key)) || throw({:refused, no_row_below()})
  end

  defp key_of(below, entry),
    do: Map.new(below.key, &{&1, ok!(WriteRules.normalize(below.rules, &1, entry[&1]))})

  # The same write may not name a row again, or delete it, also not by another association.
  defp take_name(below, row, state) do
    mark = mark(below, row)
    if MapSet.member?(state.named, mark), do: throw({:refused, named_twice()})
    %{state | named: MapSet.put(state.named, mark)}
  end

  defp mark(below, row) do
    table = below.d.tables[below.to]
    {table["source_table"], Enum.map(Check.str_list(table["primary_key"]), &to_string(row[&1]))}
  end

  defp touch(below, state) do
    touched = state.touched + 1
    most = below.a["max_changes"]
    if is_integer(most) and touched > most, do: throw({:refused, too_many_below()})
    %{state | touched: touched}
  end

  defp too_many_below, do: refuse("too_many_below", "too many or too few child rows")
  defp no_row_below, do: refuse("no_row_below", "child row not found")
  defp named_twice, do: refuse("invalid_write", "one write names a row below once")

  defp not_writable_below,
    do: refuse("not_writable_below", "child column is not writable on update")

  defp ok!(:ok), do: :ok
  defp ok!({:ok, value}), do: value
  defp ok!({:error, _reason} = refusal), do: throw({:refused, refusal})

  # ------------------------------------------------------------------ 2-Phase Owned Delete Guard

  defp remove_row_recursive(run, table_id, row) do
    %{adapter: adapter, conn: conn, d: d, caller: caller} = run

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
        to = text(Map.get(a, "to"))
        can_delete? = "delete" in Check.str_list(Map.get(a, "write"))

        blocked? =
          Enum.any?(held, fn child ->
            not can_delete? or
              not row_admitted_by_assoc?(run, table_id, row, a, child)
          end)

        if blocked? do
          {:halt, refuse("rows_below", "owned child rows prevent deletion")}
        else
          case check_delete_rules(d, to, held) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
        end
      end)

    with :ok <- phase1 do
      # Phase 2: recursively delete held children, then delete this row
      phase2 =
        Enum.reduce_while(owned_assocs, :ok, fn a, :ok ->
          to = text(Map.get(a, "to"))
          held = fetch_held_children(adapter, conn, d, a, row)

          Enum.reduce_while(held, :ok, fn child, :ok ->
            case remove_row_recursive(run, to, child) do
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
        delete_sql_row(adapter, conn, d, caller, table_id, row)
      end
    end
  end

  # A rule for deletes sees the row as it was.
  defp check_delete_rules(_d, _table_id, []), do: :ok

  defp check_delete_rules(d, table_id, rows) do
    rules = WriteRules.contract(d, table_id)

    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case check_rules(rules, d, table_id, row, [], "delete") do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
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
      refuse("left_filter", "row would leave required filter")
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
      tname = SQL.quote_table(adapter, Map.get(src, "source_table"))
      alias_name = "__chk"

      {pk_conds, params} = row_conditions(adapter, d, caller, "source", row, [], alias_name)

      empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

      {filter_conds, params, _seq} =
        SQL.all_hold(adapter, d, caller, filters, "source", alias_name, empty_opts, params, 0)

      sql =
        "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
          Enum.join(pk_conds ++ filter_conds, " AND ") <> " LIMIT 1"

      rows!(adapter, conn, sql, params) != []
    end
  end

  # ------------------------------------------------------------------ SQL Row Helpers

  defp fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map) do
    case find_scoped_row(adapter, conn, d, caller, "source", key_map) do
      nil ->
        refuse("no_row", "target row not found")

      row ->
        if row_meets_required_filters?(adapter, conn, d, v3, caller, host_context, row, fn _ ->
             false
           end) do
          {:ok, row}
        else
          refuse("no_row", "target row not found")
        end
    end
  end

  defp find_scoped_row(adapter, conn, d, caller, table_id, key_map) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, table_id)

    {where_parts, params} =
      key_map
      |> sorted_keys()
      |> Enum.reduce({[], []}, fn k, {acc, p} ->
        case Map.get(key_map, k) do
          nil ->
            {acc ++ ["1=0"], p}

          val ->
            {sql, p2} = SQL.equal(adapter, d, table_id, nil, k, val, p)
            {acc ++ [sql], p2}
        end
      end)

    {limits, params} = SQL.limits(adapter, d, caller, table_id, nil, params)
    where_parts = where_parts ++ limits

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))

    sql =
      "SELECT #{sel_sql} FROM #{tname}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        " LIMIT 1"

    case rows!(adapter, conn, sql, params) do
      [row | _] -> row_to_map(d, table_id, cols, row)
      [] -> nil
    end
  end

  # The conditions that name one stored row: its primary key, and the tenant and
  # the further scopes of the caller. Every statement about a stored row takes
  # them, so a key that repeats for each tenant reaches the caller's row only.
  defp row_conditions(adapter, d, caller, table_id, row, params, alias_name \\ nil) do
    {key, params} =
      d.tables
      |> Map.get(table_id, %{})
      |> Map.get("primary_key")
      |> Check.str_list()
      |> Enum.map_reduce(params, fn column, params ->
        {placeholder, params} = SQL.bind(adapter, Map.get(row, column), params)

        name =
          if alias_name,
            do: SQL.qualified(adapter, alias_name, column),
            else: SQL.quote_ident(adapter, column)

        {"#{name} = #{placeholder}", params}
      end)

    {limits, params} = SQL.limits(adapter, d, caller, table_id, alias_name, params)
    {key ++ limits, params}
  end

  defp reload_row(adapter, conn, d, caller, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, table_id)

    {where_parts, params} = row_conditions(adapter, d, caller, table_id, row, [])

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))

    sql =
      "SELECT #{sel_sql} FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ") <> " LIMIT 1"

    case rows!(adapter, conn, sql, params) do
      [vals | _] -> {:ok, row_to_map(d, table_id, cols, vals)}
      [] -> refuse("no_row", "target row not found")
    end
  end

  defp fetch_held_children(adapter, conn, d, a, parent_row, like \\ %{}) do
    to = text(Map.get(a, "to"))
    on = to_map(Map.get(a, "on"))
    tbl = Map.get(d.tables, to, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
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

    {where_parts, params} =
      Enum.reduce(like, {where_parts, params}, fn {name, value}, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, value, p)
        {acc ++ ["#{SQL.quote_ident(adapter, name)} = #{ph}"], p2}
      end)

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))
    sql = "SELECT #{sel_sql} FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ")

    adapter |> rows!(conn, sql, params) |> Enum.map(&row_to_map(d, to, cols, &1))
  end

  defp fetch_shown_children(run, a, parent_row, like \\ %{}) do
    run.adapter
    |> fetch_held_children(run.conn, run.d, a, parent_row, like)
    |> Enum.filter(&row_admitted_by_assoc?(run, "source", parent_row, a, &1))
  end

  # `this` is the row above, which the write has at hand. Without the column nothing is bound, and
  # the comparison is refused.
  defp with_this([op, [first | _] = filters], row) when op in ["and", "or"] and is_list(first),
    do: [op, Enum.map(filters, &with_this(&1, row))]

  defp with_this([op | filters], row) when op in ["and", "or"],
    do: [op | Enum.map(filters, &with_this(&1, row))]

  defp with_this(["not", filter], row), do: ["not", with_this(filter, row)]

  defp with_this(["exists" | _] = filter, _row), do: filter

  defp with_this([op, field | operands], row) do
    operands =
      Enum.map(operands, fn
        ["this", column] = this -> Map.get(row, column, this)
        operand -> operand
      end)

    [op, field | operands]
  end

  defp with_this(filter, _row), do: filter

  # fetch_held_children/6 finds what the database takes for a row below, under its collation. A
  # row that names the tenant `A` is none of a row of the tenant `a`.
  defp row_admitted_by_assoc?(run, from, parent_row, a, child_row) do
    %{adapter: adapter, conn: conn, d: d, caller: caller, host: host_context} = run
    to = text(Map.get(a, "to"))
    from_scopes = d |> Check.scopes(from) |> Map.values() |> Enum.map(&to_string/1)

    scopes_ok? =
      Enum.all?(Check.scopes(d, to), fn {sc, scol} ->
        val = Map.get(child_row, to_string(scol))
        expected = SQL.scope_val(caller, sc)
        val != nil and expected != nil and scalar_same?(val, expected)
      end) and
        Enum.all?(to_map(Map.get(a, "on")), fn {here, there} ->
          here not in from_scopes or
            scalar_same?(Map.get(parent_row, here), Map.get(child_row, text(there)))
        end)

    if not scopes_ok? do
      false
    else
      where_list = a |> Map.get("where") |> to_list() |> Enum.map(&with_this(&1, parent_row))

      if where_list == [] do
        true
      else
        tbl = Map.get(d.tables, to, %{})
        tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
        alias_name = "__adm"

        {pk_conds, params} = row_conditions(adapter, d, caller, to, child_row, [], alias_name)

        empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

        {w_conds, params, _seq} =
          SQL.all_hold(adapter, d, caller, where_list, to, alias_name, empty_opts, params, 0)

        sql =
          "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
            Enum.join(pk_conds ++ w_conds, " AND ") <> " LIMIT 1"

        rows!(adapter, conn, sql, params) != []
      end
    end
  end

  # Stores a row, and reads it again as the database holds it.
  defp insert_row(run, table_id, row) do
    %{adapter: adapter, conn: conn, d: d, caller: caller} = run
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    cols = d |> stored_column_names(table_id) |> Enum.filter(&Map.has_key?(row, &1))

    {phs, params} =
      Enum.map_reduce(cols, [], fn col, params -> SQL.bind(adapter, Map.get(row, col), params) end)

    col_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))
    sql = "INSERT INTO #{tname} (#{col_sql}) VALUES (" <> Enum.join(phs, ", ") <> ")"

    missing = tbl["primary_key"] |> Check.str_list() |> Enum.filter(&(Map.get(row, &1) == nil))

    with {:ok, key} <- insert_sql(adapter, conn, sql, params, missing),
         do: reload_row(adapter, conn, d, caller, table_id, Map.merge(row, key))
  end

  defp insert_sql(adapter, conn, sql, params, []) do
    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> {:ok, %{}}
      {:error, _reason} -> refuse("write_failed", "insert failed")
    end
  end

  # The database numbers the row. Without its key the row cannot be found again, and its limits
  # could not be asked.
  defp insert_sql(adapter, conn, sql, params, [column]) do
    answer =
      if Selecto.AdapterSupport.adapter_name(adapter) in [:mysql, :mariadb] do
        with {:ok, _} <- SQL.query(adapter, conn, sql, params),
             do: SQL.query(adapter, conn, "SELECT LAST_INSERT_ID()", [])
      else
        SQL.query(adapter, conn, sql <> " RETURNING " <> SQL.quote_ident(adapter, column), params)
      end

    case answer do
      {:ok, %{rows: [[key]]}} when key not in [nil, 0] -> {:ok, %{column => key}}
      {:ok, _} -> refuse("write_failed", "the database does not say which key the new row has")
      {:error, _reason} -> refuse("write_failed", "insert failed")
    end
  end

  defp insert_sql(_adapter, _conn, _sql, _params, _several),
    do: refuse("write_failed", "the database does not say which key the new row has")

  defp update_row(_run, _table_id, existing, set) when map_size(set) == 0, do: {:ok, existing}

  defp update_row(run, table_id, existing, set) do
    %{adapter: adapter, conn: conn, d: d, caller: caller} = run
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))

    {set_parts, params} =
      set
      |> sorted_keys()
      |> Enum.map_reduce([], fn col, params ->
        {ph, params} = SQL.bind(adapter, Map.get(set, col), params)
        {"#{SQL.quote_ident(adapter, col)} = #{ph}", params}
      end)

    {where_parts, params} = row_conditions(adapter, d, caller, table_id, existing, params)

    sql =
      "UPDATE #{tname} SET " <>
        Enum.join(set_parts, ", ") <> " WHERE " <> Enum.join(where_parts, " AND ")

    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> reload_row(adapter, conn, d, caller, table_id, Map.merge(existing, set))
      {:error, _reason} -> refuse("write_failed", "update failed")
    end
  end

  defp delete_sql_row(adapter, conn, d, caller, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))

    {where_parts, params} = row_conditions(adapter, d, caller, table_id, row, [])

    sql = "DELETE FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ")

    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> :ok
      {:error, _reason} -> refuse("write_failed", "delete failed")
    end
  end

  defp format_returning(_d, _v3, _caller, _row, nil), do: nil

  defp format_returning(d, v3, caller, row, "all") do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

    cols
    |> sorted_keys()
    |> Enum.filter(fn name ->
      col = to_map(Map.get(cols, name))

      Check.stored?(d, "source", name) and not Check.unread?(col) and
        Map.get(col, "selectable") != false and WriteRequest.held?(caller, col)
    end)
    |> Map.new(fn name -> {name, Map.get(row, name)} end)
  end

  defp format_returning(_d, _v3, _caller, row, fields) when is_list(fields) do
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
                  refuse("write_failed", "commit failed")
              end

            {:error, _} = err ->
              _ = SQL.query(adapter, conn, "ROLLBACK", [])
              err
          end
        rescue
          e ->
            _ = SQL.query(adapter, conn, "ROLLBACK", [])
            reraise e, __STACKTRACE__
        catch
          {:refused, err} ->
            _ = SQL.query(adapter, conn, "ROLLBACK", [])
            err
        end

      {:error, _} ->
        refuse("write_failed", "could not start transaction")
    end
  end

  # ------------------------------------------------------------------ Helpers

  # A question that the database does not answer stops the write: its answer is not "no row".
  defp rows!(adapter, conn, sql, params) do
    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: rows}} -> rows || []
      _error -> throw({:refused, refuse("write_failed", "the database did not answer")})
    end
  end

  defp columns(d, table_id), do: to_map(Map.get(Map.get(d.tables, table_id, %{}), "columns"))
  defp words(column), do: Check.str_list(Map.get(to_map(column), "write"))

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
      "scopes" => Keyword.get(opts, :scopes, %{}),
      "capabilities" => Keyword.get(opts, :capabilities, [])
    }
  end

  defp refuse(code, message), do: {:error, %{code: code, message: message}}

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
