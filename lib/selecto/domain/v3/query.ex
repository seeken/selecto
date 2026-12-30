defmodule Selecto.Domain.V3.Query do
  @moduledoc """
  SQL-backed Domain v3 query execution and Explorer `features` projection.

  Enforces:
  - `write_only` / `hidden` / hidden-association / `hidden_paths` read refusal
    across `select`, `filters`, `group_by`, and `order_by`
  - `required_order_by` precedence (all 6 directions with explicit SQL NULLS
    ordering identical across SQLite and PostgreSQL)
  - `query_library` orderings & views, `group_by`, `rollup` (SQL `UNION ALL`
    rollup levels with exact subtotal ordering), and `retarget`
  - Explorer `features.required_order_by` filtering
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.SQL

  @type query_error :: %{code: String.t(), message: String.t()}

  @doc """
  Computes the Explorer `features` map for a Domain v3 document or configured
  `%Selecto{}` for the given `caller` (`%{"capabilities" => [...]}`).
  """
  @spec features(Selecto.t() | map(), map()) :: map()
  def features(selecto_or_doc, caller \\ %{}) do
    v3 = v3_document!(selecto_or_doc)
    d = v3 |> Check.new_state() |> Check.read()
    caps = Check.str_list(Map.get(caller, "capabilities"))

    req_order =
      v3
      |> Map.get("required_order_by")
      |> to_list()
      |> Enum.flat_map(fn entry ->
        parts = Check.str_list(entry)
        field = Enum.at(parts, 0, "")
        raw_dir = Enum.at(parts, 1, "asc")
        col = Check.resolve(d, "source", field)
        cap = if is_map(col), do: Map.get(col, "capability"), else: nil

        hidden? =
          col == nil or
            Check.unread?(col) or
            (cap != nil and cap not in caps) or
            Check.closed?(d, "source", Check.way_to(field)) or
            Check.hidden_path?(d, "", field) or
            Check.many?(d, "source", field) or
            dot_count(field) > 1

        if hidden? do
          []
        else
          dir = raw_dir |> String.split("_", parts: 2) |> hd()
          [%{"field" => field, "direction" => dir}]
        end
      end)

    %{"required_order_by" => req_order}
  end

  @doc """
  Executes a Domain v3 Explorer-style query against a configured `%Selecto{}`
  using real parameterized SQL.

  Options:
  - `:tenant` - caller tenant value
  - `:scopes` - map of secondary caller scopes
  - `:capabilities` - list of caller capability strings
  - `:context` - map of host context values for `["context", name]` filters
  """
  @spec execute(Selecto.t(), map(), keyword()) ::
          {:ok, %{rows: [[term()]]}} | {:error, query_error()}
  def execute(%Selecto{domain: domain, adapter: adapter, connection: connection}, ask, opts \\ []) do
    v3 = v3_document!(domain)
    d = v3 |> Check.new_state() |> Check.read()
    caller = build_caller(opts)
    context = Keyword.get(opts, :context, %{})

    with :ok <- check_readable(d, "source", ask),
         :ok <- check_caller_fields(d, v3, caller, ask),
         {:ok, ask} <- prepare_and_validate_ask(d, v3, caller, ask) do
      run_query_sql(adapter, connection, d, v3, caller, context, ask)
    end
  end

  defp prepare_and_validate_ask(d, v3, caller, ask) do
    all_tenants? = Map.get(v3, "tenants") == "all"
    src_scopes = Check.scopes(d, "source")

    missing_scope? =
      not all_tenants? and
        Enum.any?(src_scopes, fn {sc, _col} ->
          SQL.scope_val(caller, sc) in [nil, ""]
        end)

    if missing_scope? do
      {:error, %{code: "no_tenant", message: "tenant or scope is required"}}
    else
      caps = Check.str_list(Map.get(caller, "capabilities"))

      lacks? = fn field ->
        col = Check.resolve(d, "source", field)
        cap = if is_map(col), do: Map.get(col, "capability"), else: nil
        cap != nil and cap not in caps
      end

      with {:ok, ask} <- resolve_ask_select(d, v3, ask, lacks?),
           :ok <- check_ask_groups_and_orders(d, v3, ask, lacks?) do
        {:ok, ask}
      end
    end
  end

  defp resolve_ask_select(d, v3, ask, lacks?) do
    proj_name =
      case text(Map.get(ask, "projection")) do
        "" ->
          if Map.get(ask, "select") == nil do
            vname = text(Map.get(ask, "view"))

            v3
            |> Map.get("query_library")
            |> to_map()
            |> Map.get("views")
            |> to_map()
            |> Map.get(vname)
            |> to_map()
            |> Map.get("projection")
            |> text()
          else
            ""
          end

        name ->
          name
      end

    cond do
      proj_name != "" ->
        sel = projected_fields(v3, proj_name)

        with :ok <- check_readable(d, "source", sel) do
          if Enum.any?(sel, fn entry ->
               f = extract_select_field(entry)
               f != "" and lacks?.(f)
             end) do
            {:error, %{code: "not_allowed", message: "caller lacks required capability"}}
          else
            {:ok, Map.put(ask, "select", sel)}
          end
        end

      Map.get(ask, "select") == nil ->
        case Map.get(v3, "default_selected") do
          nil ->
            {:error, %{code: "no_field", message: "query names no fields"}}

          defaults ->
            shown =
              defaults
              |> to_list()
              |> Enum.reject(fn entry ->
                f = extract_select_field(entry)
                f != "" and lacks?.(f)
              end)

            {:ok, Map.put(ask, "select", shown)}
        end

      true ->
        selects = to_list(Map.get(ask, "select"))

        if Enum.any?(selects, fn entry ->
             f = extract_select_field(entry)
             f != "" and lacks?.(f)
           end) do
          {:error, %{code: "not_allowed", message: "caller lacks required capability"}}
        else
          {:ok, ask}
        end
    end
  end

  defp check_ask_groups_and_orders(d, v3, ask, lacks?) do
    groups = Check.str_list(Map.get(ask, "group_by"))
    target = text(Map.get(ask, "retarget"))
    selects = to_list(Map.get(ask, "select"))

    active_req_groups =
      v3
      |> Map.get("required_group_by")
      |> Check.str_list()
      |> Enum.filter(fn f -> target == "" or String.starts_with?(f, target <> ".") end)

    active_req_selected =
      v3
      |> Map.get("required_selected")
      |> Check.str_list()
      |> Enum.filter(fn f -> target == "" or String.starts_with?(f, target <> ".") end)

    active_req_order_fields =
      v3
      |> Map.get("required_order_by")
      |> to_list()
      |> Enum.map(fn entry -> entry |> Check.str_list() |> Enum.at(0, "") end)
      |> Enum.filter(fn f ->
        f != "" and (target == "" or String.starts_with?(f, target <> "."))
      end)

    order_fields =
      (ask |> Map.get("order_by") |> to_list() |> Enum.map(&text(Map.get(to_map(&1), "field")))) ++
        active_req_order_fields

    cond do
      Enum.any?(groups, fn field ->
        Map.get(Check.resolve(d, "source", field) || %{}, "selectable") == false
      end) ->
        {:error, %{code: "group_not_selectable", message: "cannot group by non-selectable field"}}

      Enum.any?(groups, lacks?) ->
        {:error, %{code: "not_allowed", message: "caller lacks required capability"}}

      Enum.any?(active_req_groups, lacks?) ->
        {:error,
         %{code: "required_group_withheld", message: "caller lacks capability for required group"}}

      groups != [] and Enum.any?(active_req_selected, fn f -> f not in groups end) ->
        {:error, %{code: "no_group", message: "grouped query must group by required_selected"}}

      groups == [] and
          Enum.any?(order_fields, fn field ->
            Check.many?(d, "source", field) and
                not Enum.any?(selects, fn sel ->
                  sf = extract_select_field(sel)
                  sf != "" and Check.way_to(sf) == Check.way_to(field)
                end)
          end) ->
        {:error,
         %{code: "order_many", message: "cannot order by many association without selecting it"}}

      true ->
        :ok
    end
  end

  defp projected_fields(v3, name) do
    do_projected_fields(v3, name) |> Enum.uniq()
  end

  defp do_projected_fields(v3, name) do
    projs =
      v3
      |> Map.get("query_library")
      |> to_map()
      |> Map.get("projections")
      |> to_map()

    proj = to_map(Map.get(projs, name))
    own = to_list(Map.get(proj, "fields"))

    included =
      proj
      |> Map.get("projections")
      |> Check.str_list()
      |> Enum.flat_map(&do_projected_fields(v3, &1))

    own ++ included
  end

  defp extract_select_field(entry) when is_binary(entry), do: entry
  defp extract_select_field(%{"field" => f}) when is_binary(f), do: f
  defp extract_select_field(_), do: ""

  @doc "Verifies that no field path anywhere in `value` names a `hidden` or `write_only` column or hidden association."
  @spec check_readable(map(), String.t(), term()) :: :ok | {:error, query_error()}
  def check_readable(d, table_id, value) do
    case find_unreadable(d, table_id, value) do
      nil ->
        :ok

      :not_read ->
        {:error, %{code: "not_read", message: "field is not readable"}}
    end
  end

  defp find_unreadable(d, table_id, value) when is_map(value) and not is_struct(value) do
    Enum.find_value(value, fn
      {"field", path} when is_binary(path) ->
        check_field_readable(d, table_id, path)

      {key, _one} when key in ["value", "values"] ->
        nil

      {_key, one} ->
        find_unreadable(d, table_id, one)
    end)
  end

  defp find_unreadable(d, table_id, value) when is_list(value) do
    Enum.find_value(value, fn one ->
      if is_binary(one) do
        check_field_readable(d, table_id, one)
      else
        find_unreadable(d, table_id, one)
      end
    end)
  end

  defp find_unreadable(_d, _table_id, _value), do: nil

  defp check_field_readable(d, table_id, path) do
    col = Check.resolve(d, table_id, path)

    if Check.unread?(col) or Check.closed?(d, table_id, Check.way_to(path)) or
         Check.hidden_path?(d, "", path) do
      :not_read
    else
      nil
    end
  end

  # Refuses a request whose filters or orders name a field that this caller may not read:
  # either would tell its value. What the author of the domain wrote is not looked at.
  # A named ordering is like a projection: the caller asks for what it names.
  defp check_caller_fields(d, v3, caller, ask) do
    caps = Check.str_list(Map.get(caller, "capabilities"))

    filtered = ask |> Map.get("filters") |> to_list() |> Enum.flat_map(&filter_paths(&1, ""))

    ordered =
      ask |> Map.get("order_by") |> to_list() |> Enum.map(&text(Map.get(to_map(&1), "field")))

    library = v3 |> Map.get("query_library") |> to_map()

    view =
      library |> Map.get("views") |> to_map() |> Map.get(text(Map.get(ask, "view"))) |> to_map()

    named =
      for name <- [text(Map.get(ask, "ordering")), text(Map.get(view, "ordering"))],
          ordering = library |> Map.get("orderings") |> to_map() |> Map.get(name) |> to_map(),
          entry <- to_list(Map.get(ordering, "order_by")),
          [field | _] <- [Check.str_list(entry)],
          do: field

    Enum.find_value(filtered ++ ordered ++ named, :ok, &caller_field_error(d, caps, &1))
  end

  defp caller_field_error(d, caps, path) do
    way = Check.way_to(path)
    steps = if way == "", do: [], else: String.split(way, ".")
    table = Enum.reduce(steps, "source", &Check.leads_to(d, &2, &1))
    name = path |> String.split(".") |> List.last()

    col =
      d.tables |> Map.get(table) |> to_map() |> Map.get("columns") |> to_map() |> Map.get(name)

    capability = if is_map(col), do: Map.get(col, "capability")

    # A name without a path may be one that the request gives to an aggregate.
    unknown? = if name == "", do: table == "", else: col == nil and way != ""

    cond do
      unknown? or Check.unread?(col) or Check.closed?(d, "source", way) or
          Check.hidden_path?(d, "", path) ->
        {:error, %{code: "not_read", message: "field is not readable"}}

      capability != nil and capability not in caps ->
        {:error, %{code: "not_allowed", message: "caller lacks required capability"}}

      true ->
        nil
    end
  end

  # The fields that a filter names, each with its full path from the source. Inside an
  # `exists` the names start at the table that it leads to. The associations that an
  # `exists` follows are there too, with a dot at the end.
  defp filter_paths([op, [first | _] = items], at) when op in ["and", "or"] and is_list(first),
    do: Enum.flat_map(items, &filter_paths(&1, at))

  defp filter_paths([op | items], at) when op in ["and", "or", "not"],
    do: Enum.flat_map(items, &filter_paths(&1, at))

  defp filter_paths(["exists", path | inner], at) do
    way = at <> text(path) <> "."
    [way | Enum.flat_map(Enum.take(inner, 1), &filter_paths(&1, way))]
  end

  defp filter_paths([op, path, ["field", other]], at)
       when op not in ["in", "not_in"] and is_binary(other),
       do: [at <> text(path), at <> other]

  defp filter_paths([_op, path | _rest], at), do: [at <> text(path)]
  defp filter_paths(_other, _at), do: []

  # ------------------------------------------------------------------ SQL Compilation & Execution

  defp run_query_sql(adapter, connection, d, v3, caller, context, ask) do
    groups = Check.str_list(Map.get(ask, "group_by"))
    target = text(Map.get(ask, "retarget"))
    rollup? = Map.get(ask, "rollup") == true
    selects = to_list(Map.get(ask, "select"))
    limit = Map.get(ask, "limit")

    orders = build_effective_orders(v3, ask, groups, target, rollup?)

    {sql, params, col_types} =
      cond do
        target != "" ->
          build_retarget_sql(adapter, d, v3, caller, context, ask, target, selects, orders, limit)

        groups != [] and rollup? ->
          build_rollup_sql(adapter, d, v3, caller, context, ask, groups, selects, orders, limit)

        groups != [] ->
          build_grouped_sql(adapter, d, v3, caller, context, ask, groups, selects, orders, limit)

        true ->
          build_flat_sql(adapter, d, v3, caller, context, ask, selects, orders, limit)
      end

    case SQL.query(adapter, connection, sql, params) do
      {:ok, %{rows: rows}} ->
        normalized =
          Enum.map(rows, fn row ->
            row
            |> Enum.zip(col_types)
            |> Enum.map(fn {val, ctype} -> normalize_cell(val, ctype) end)
          end)

        {:ok, %{rows: normalized}}

      {:error, reason} ->
        {:error, %{code: "query_failed", message: "query failed: #{inspect(reason)}"}}
    end
  end

  defp build_effective_orders(v3, ask, groups, target, rollup?) do
    req =
      v3
      |> Map.get("required_order_by")
      |> to_list()
      |> Enum.map(&Check.str_list/1)
      |> Enum.filter(fn
        [field, _dir] ->
          (groups == [] or field in groups) and
            (target == "" or String.starts_with?(field, target <> "."))

        _ ->
          false
      end)
      |> Enum.map(fn [field, dir] -> {field, dir} end)

    if rollup? do
      Enum.map(groups, fn g ->
        case Enum.find(req, fn {f, _d} -> f == g end) do
          {^g, dir} -> {g, dir}
          nil -> {g, "asc"}
        end
      end)
    else
      add = fn acc, field, dir ->
        if Enum.any?(acc, fn {f, _} -> f == field end), do: acc, else: acc ++ [{field, dir}]
      end

      orders =
        ask
        |> Map.get("order_by")
        |> to_list()
        |> Enum.reduce(req, fn o, acc ->
          om = to_map(o)
          add.(acc, text(Map.get(om, "field")), text(Map.get(om, "direction")))
        end)

      library = to_map(Map.get(v3, "query_library"))
      view = to_map(Map.get(to_map(Map.get(library, "views")), text(Map.get(ask, "view"))))
      orderings = to_map(Map.get(library, "orderings"))

      orders =
        [text(Map.get(ask, "ordering")), text(Map.get(view, "ordering"))]
        |> Enum.reject(&(&1 == ""))
        |> Enum.reduce(orders, fn oname, acc ->
          orderings
          |> Map.get(oname)
          |> to_map()
          |> Map.get("order_by")
          |> to_list()
          |> Enum.reduce(acc, fn entry, a ->
            case Check.str_list(entry) do
              [f, dir] -> add.(a, f, dir)
              _ -> a
            end
          end)
        end)

      orders =
        Enum.reduce(groups, orders, fn g, acc -> add.(acc, g, "asc") end)

      if groups == [] do
        key = if target != "", do: target <> ".id", else: "id"
        add.(orders, key, "asc")
      else
        orders
      end
    end
  end

  defp build_flat_sql(adapter, d, v3, caller, context, ask, selects, orders, limit) do
    src_assocs =
      d.tables |> Map.get("source", %{}) |> Map.get("associations") |> to_map()

    used_assocs = used_root_associations(selects, orders, src_assocs)

    needs_sql_joins? =
      Enum.any?(used_assocs, fn name ->
        Map.get(to_map(Map.get(src_assocs, name)), "join", "left") in ["inner", "right", "full"]
      end)

    if needs_sql_joins? do
      build_joined_flat_sql(
        adapter,
        d,
        v3,
        caller,
        context,
        ask,
        selects,
        orders,
        limit,
        used_assocs,
        src_assocs
      )
    else
      build_simple_flat_sql(adapter, d, v3, caller, context, ask, selects, orders, limit)
    end
  end

  defp used_root_associations(selects, orders, src_assocs) do
    fields =
      Enum.flat_map(selects, fn
        s when is_binary(s) -> [s]
        %{"field" => f} when is_binary(f) -> [f]
        _ -> []
      end) ++ Enum.map(orders, fn {f, _dir} -> f end)

    fields
    |> Enum.flat_map(fn f ->
      case String.split(f, ".", parts: 2) do
        [assoc, _col] when is_map_key(src_assocs, assoc) -> [assoc]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Join order independence (domain-v3.md): evaluate all INNER joins first, then
  # LEFT joins, then RIGHT / FULL OUTER joins, over the already-filtered source
  # rows so association order never changes the result.
  defp build_joined_flat_sql(
         adapter,
         d,
         v3,
         caller,
         context,
         ask,
         selects,
         orders,
         limit,
         used_assocs,
         src_assocs
       ) do
    src_inner_alias = "__qs"
    root_alias = "__q"
    src_tbl = SQL.quote_ident(adapter, Map.get(Map.get(d.tables, "source", %{}), "source_table"))

    {where_parts, params, seq} =
      build_source_where(adapter, d, v3, caller, context, ask, src_inner_alias, [], 0)

    from_source =
      "(SELECT * FROM #{src_tbl} AS #{SQL.quote_ident(adapter, src_inner_alias)}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        ") AS #{SQL.quote_ident(adapter, root_alias)}"

    join_rank = %{"inner" => 0, "left" => 1, "right" => 2, "full" => 3}

    ordered_assocs =
      Enum.sort_by(used_assocs, fn name ->
        kind = Map.get(to_map(Map.get(src_assocs, name)), "join", "left")
        {Map.get(join_rank, kind, 1), name}
      end)

    join_aliases = Map.new(ordered_assocs, fn name -> {name, "__j_" <> name} end)

    {join_clauses, params, seq} =
      Enum.reduce(ordered_assocs, {[], params, seq}, fn name, {j_acc, p, s} ->
        a = to_map(Map.get(src_assocs, name))
        join_kind = Map.get(a, "join", "left")
        j_alias = Map.fetch!(join_aliases, name)
        target_id = Check.leads_to(d, "source", name)
        target_tbl_name = Map.get(Map.get(d.tables, target_id, %{}), "source_table")
        target_tbl = SQL.quote_ident(adapter, target_tbl_name)
        t_inner_alias = "__jt_#{s}"
        s = s + 1

        {target_where, p, s} =
          build_joined_target_where(
            adapter,
            d,
            v3,
            caller,
            context,
            a,
            target_id,
            t_inner_alias,
            p,
            s
          )

        target_source =
          if target_where == [] do
            "#{target_tbl} AS #{SQL.quote_ident(adapter, j_alias)}"
          else
            "(SELECT * FROM #{target_tbl} AS #{SQL.quote_ident(adapter, t_inner_alias)} WHERE " <>
              Enum.join(target_where, " AND ") <>
              ") AS #{SQL.quote_ident(adapter, j_alias)}"
          end

        on_conds =
          a
          |> Map.get("on")
          |> to_map()
          |> Map.keys()
          |> Enum.sort()
          |> Enum.map(fn src_col ->
            tgt_col = text(Map.get(to_map(Map.get(a, "on")), src_col))

            SQL.qualified(adapter, root_alias, src_col) <>
              " = " <> SQL.qualified(adapter, j_alias, tgt_col)
          end)

        on_sql = if on_conds == [], do: "1=1", else: Enum.join(on_conds, " AND ")

        join_kw =
          case join_kind do
            "inner" -> "INNER JOIN"
            "right" -> "RIGHT OUTER JOIN"
            "full" -> "FULL OUTER JOIN"
            _ -> "LEFT JOIN"
          end

        {j_acc ++ ["#{join_kw} #{target_source} ON #{on_sql}"], p, s}
      end)

    {sel_exprs, col_types, params, seq} =
      Enum.reduce(selects, {[], [], params, seq}, fn entry, {s_acc, t_acc, p, s} ->
        {expr_sql, ctype, p2, s2} =
          compile_joined_select_entry(
            adapter,
            d,
            caller,
            context,
            entry,
            root_alias,
            join_aliases,
            p,
            s
          )

        {s_acc ++ [expr_sql], t_acc ++ [ctype], p2, s2}
      end)

    {order_exprs, params, _seq} =
      Enum.reduce(orders, {[], params, seq}, fn {field, dir}, {o_acc, p, s} ->
        {f_sql, p2, s2} =
          compile_joined_field_ref(
            adapter,
            d,
            caller,
            context,
            field,
            root_alias,
            join_aliases,
            p,
            s
          )

        {o_acc ++ ["#{f_sql} #{SQL.order_direction_sql(dir)}"], p2, s2}
      end)

    sql =
      "SELECT " <>
        Enum.join(sel_exprs, ", ") <>
        " FROM " <>
        from_source <>
        " " <>
        Enum.join(join_clauses, " ") <>
        if(order_exprs == [], do: "", else: " ORDER BY " <> Enum.join(order_exprs, ", ")) <>
        limit_clause(limit)

    {sql, params, col_types}
  end

  defp build_joined_target_where(
         adapter,
         d,
         v3,
         caller,
         context,
         assoc,
         target_id,
         t_alias,
         params,
         seq
       ) do
    all_tenants? = Map.get(v3, "tenants") == "all"
    tgt_scopes = Check.scopes(d, target_id)

    {scope_conds, params} =
      if all_tenants? do
        {[], params}
      else
        tgt_scopes
        |> Map.keys()
        |> Enum.sort()
        |> Enum.reduce({[], params}, fn sc, {acc, p} ->
          scol = text(Map.get(tgt_scopes, sc))
          {ph, p2} = SQL.bind(adapter, SQL.scope_val(caller, sc), p)
          {acc ++ [SQL.qualified(adapter, t_alias, scol) <> " = " <> ph], p2}
        end)
      end

    empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: context]

    assoc
    |> Map.get("where")
    |> to_list()
    |> Enum.reduce({scope_conds, params, seq}, fn f, {w_acc, p, s} ->
      {fsql, p2, s2} =
        SQL.compile_filter(adapter, d, caller, f, target_id, t_alias, empty_opts, p, s)

      {w_acc ++ [SQL.truth_sql(fsql)], p2, s2}
    end)
  end

  defp compile_joined_select_entry(
         adapter,
         d,
         caller,
         context,
         entry,
         root_alias,
         join_aliases,
         params,
         seq
       )
       when is_binary(entry) do
    {sql, params, seq} =
      compile_joined_field_ref(
        adapter,
        d,
        caller,
        context,
        entry,
        root_alias,
        join_aliases,
        params,
        seq
      )

    {sql, field_type(d, "source", entry), params, seq}
  end

  defp compile_joined_select_entry(
         adapter,
         d,
         caller,
         context,
         entry,
         root_alias,
         _join_aliases,
         params,
         seq
       ) do
    compile_select_entry(adapter, d, caller, context, entry, "source", root_alias, params, seq)
  end

  defp compile_joined_field_ref(
         adapter,
         d,
         caller,
         context,
         field,
         root_alias,
         join_aliases,
         params,
         seq
       ) do
    case String.split(field, ".", parts: 2) do
      [assoc, col] when is_map_key(join_aliases, assoc) ->
        target_id = Check.leads_to(d, "source", assoc)
        j_alias = Map.fetch!(join_aliases, assoc)

        SQL.compile_field_ref(
          adapter,
          d,
          caller,
          col,
          target_id,
          j_alias,
          %{column: "", path: "", where: []},
          "",
          context,
          params,
          seq
        )

      _ ->
        SQL.compile_field_ref(
          adapter,
          d,
          caller,
          field,
          "source",
          root_alias,
          %{column: "", path: "", where: []},
          "",
          context,
          params,
          seq
        )
    end
  end

  defp build_simple_flat_sql(adapter, d, v3, caller, context, ask, selects, orders, limit) do
    alias_name = "__q"
    src_tbl = SQL.quote_ident(adapter, Map.get(Map.get(d.tables, "source", %{}), "source_table"))

    {where_parts, params, seq} =
      build_source_where(adapter, d, v3, caller, context, ask, alias_name, [], 0)

    {sel_exprs, col_types, params, seq} =
      Enum.reduce(selects, {[], [], params, seq}, fn entry, {s_acc, t_acc, p, s} ->
        {expr_sql, ctype, p2, s2} =
          compile_select_entry(adapter, d, caller, context, entry, "source", alias_name, p, s)

        {s_acc ++ [expr_sql], t_acc ++ [ctype], p2, s2}
      end)

    {order_exprs, params, _seq} =
      Enum.reduce(orders, {[], params, seq}, fn {field, dir}, {o_acc, p, s} ->
        {f_sql, p2, s2} =
          SQL.compile_field_ref(
            adapter,
            d,
            caller,
            field,
            "source",
            alias_name,
            %{column: "", path: "", where: []},
            "",
            context,
            p,
            s
          )

        {o_acc ++ ["#{f_sql} #{SQL.order_direction_sql(dir)}"], p2, s2}
      end)

    sql =
      "SELECT " <>
        Enum.join(sel_exprs, ", ") <>
        " FROM #{src_tbl} AS #{SQL.quote_ident(adapter, alias_name)}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        if(order_exprs == [], do: "", else: " ORDER BY " <> Enum.join(order_exprs, ", ")) <>
        limit_clause(limit)

    {sql, params, col_types}
  end

  defp build_retarget_sql(adapter, d, v3, caller, context, ask, target, selects, orders, limit) do
    # Deduplicate target rows reached by matching source rows via EXISTS on source
    target_id = Check.reach(d, "source", target)

    target_tbl =
      SQL.quote_ident(adapter, Map.get(Map.get(d.tables, target_id, %{}), "source_table"))

    t_alias = "__qt"
    s_alias = "__qs"
    src_tbl = SQL.quote_ident(adapter, Map.get(Map.get(d.tables, "source", %{}), "source_table"))
    a = d.tables |> Map.get("source", %{}) |> Map.get("associations", %{}) |> Map.get(target, %{})

    {src_where, params, seq} =
      build_source_where(adapter, d, v3, caller, context, ask, s_alias, [], 0)

    on_conds =
      a
      |> Map.get("on", %{})
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {here, there} ->
        SQL.qualified(adapter, s_alias, here) <>
          " = " <> SQL.qualified(adapter, t_alias, to_string(there))
      end)

    {tgt_scope_conds, params} =
      Check.scopes(d, target_id)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({[], params}, fn {sc, scol}, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, SQL.scope_val(caller, sc), p)
        {acc ++ [SQL.qualified(adapter, t_alias, to_string(scol)) <> " = " <> ph], p2}
      end)

    exists_sql =
      "EXISTS (SELECT 1 FROM #{src_tbl} AS #{SQL.quote_ident(adapter, s_alias)} WHERE " <>
        Enum.join(on_conds ++ src_where, " AND ") <> ")"

    where_parts = tgt_scope_conds ++ [exists_sql]
    strip = fn f -> String.replace_prefix(f, target <> ".", "") end

    {sel_exprs, col_types, params, seq} =
      Enum.reduce(selects, {[], [], params, seq}, fn entry, {s_acc, t_acc, p, s} ->
        stripped =
          cond do
            is_binary(entry) ->
              strip.(entry)

            is_map(entry) and is_binary(entry["field"]) ->
              Map.put(entry, "field", strip.(entry["field"]))

            true ->
              entry
          end

        {expr_sql, ctype, p2, s2} =
          compile_select_entry(adapter, d, caller, context, stripped, target_id, t_alias, p, s)

        {s_acc ++ [expr_sql], t_acc ++ [ctype], p2, s2}
      end)

    {order_exprs, params, _seq} =
      Enum.reduce(orders, {[], params, seq}, fn {field, dir}, {o_acc, p, s} ->
        {f_sql, p2, s2} =
          SQL.compile_field_ref(
            adapter,
            d,
            caller,
            strip.(field),
            target_id,
            t_alias,
            %{column: "", path: "", where: []},
            "",
            context,
            p,
            s
          )

        {o_acc ++ ["#{f_sql} #{SQL.order_direction_sql(dir)}"], p2, s2}
      end)

    sql =
      "SELECT " <>
        Enum.join(sel_exprs, ", ") <>
        " FROM #{target_tbl} AS #{SQL.quote_ident(adapter, t_alias)}" <>
        " WHERE " <>
        Enum.join(where_parts, " AND ") <>
        if(order_exprs == [], do: "", else: " ORDER BY " <> Enum.join(order_exprs, ", ")) <>
        limit_clause(limit)

    {sql, params, col_types}
  end

  defp build_grouped_sql(adapter, d, v3, caller, context, ask, groups, selects, orders, limit) do
    alias_name = "__q"
    src_tbl = SQL.quote_ident(adapter, Map.get(Map.get(d.tables, "source", %{}), "source_table"))

    {where_parts, params, seq} =
      build_source_where(adapter, d, v3, caller, context, ask, alias_name, [], 0)

    {group_exprs, group_map, params, seq} =
      Enum.reduce(groups, {[], %{}, params, seq}, fn g, {g_acc, gm, p, s} ->
        {gsql, p2, s2} =
          SQL.compile_field_ref(
            adapter,
            d,
            caller,
            g,
            "source",
            alias_name,
            %{column: "", path: "", where: []},
            "",
            context,
            p,
            s
          )

        {g_acc ++ [gsql], Map.put(gm, g, gsql), p2, s2}
      end)

    {sel_exprs, col_types, alias_map, params, seq} =
      Enum.reduce(selects, {[], [], %{}, params, seq}, fn entry, {s_acc, t_acc, am, p, s} ->
        {expr_sql, ctype, alias_key, p2, s2} =
          compile_grouped_select_entry(
            adapter,
            d,
            caller,
            context,
            entry,
            group_map,
            alias_name,
            p,
            s
          )

        am = if alias_key != "", do: Map.put(am, alias_key, expr_sql), else: am
        {s_acc ++ [expr_sql], t_acc ++ [ctype], am, p2, s2}
      end)

    {order_exprs, params, _seq} =
      Enum.reduce(orders, {[], params, seq}, fn {field, dir}, {o_acc, p, s} ->
        cond do
          Map.has_key?(alias_map, field) ->
            {o_acc ++ ["#{Map.fetch!(alias_map, field)} #{SQL.order_direction_sql(dir)}"], p, s}

          Map.has_key?(group_map, field) ->
            {o_acc ++ ["#{Map.fetch!(group_map, field)} #{SQL.order_direction_sql(dir)}"], p, s}

          true ->
            {f_sql, p2, s2} =
              SQL.compile_field_ref(
                adapter,
                d,
                caller,
                field,
                "source",
                alias_name,
                %{column: "", path: "", where: []},
                "",
                context,
                p,
                s
              )

            {o_acc ++ ["#{f_sql} #{SQL.order_direction_sql(dir)}"], p2, s2}
        end
      end)

    sql =
      "SELECT " <>
        Enum.join(sel_exprs, ", ") <>
        " FROM #{src_tbl} AS #{SQL.quote_ident(adapter, alias_name)}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        " GROUP BY " <>
        Enum.join(group_exprs, ", ") <>
        if(order_exprs == [], do: "", else: " ORDER BY " <> Enum.join(order_exprs, ", ")) <>
        limit_clause(limit)

    {sql, params, col_types}
  end

  defp build_rollup_sql(adapter, d, v3, caller, context, ask, groups, selects, orders, limit) do
    # Execute portable SQL rollup via CTE + UNION ALL across levels k..0, tagging each
    # group column i with __sub_i = 0 (detail/present) vs 1 (subtotal/rolled-up) so
    # ORDER BY (__sub_0 ASC, __g_0 <dir_0>, __sub_1 ASC, __g_1 <dir_1>, ...) places
    # every subtotal immediately after its own rows (even when a real row has NULL!).
    alias_name = "__q"
    src_tbl = SQL.quote_ident(adapter, Map.get(Map.get(d.tables, "source", %{}), "source_table"))

    {where_parts, params, seq} =
      build_source_where(adapter, d, v3, caller, context, ask, alias_name, [], 0)

    k = length(groups)

    {base_group_cols, params, _seq} =
      groups
      |> Enum.with_index()
      |> Enum.reduce({[], params, seq}, fn {g, i}, {acc, p, s} ->
        {gsql, p2, s2} =
          SQL.compile_field_ref(
            adapter,
            d,
            caller,
            g,
            "source",
            alias_name,
            %{column: "", path: "", where: []},
            "",
            context,
            p,
            s
          )

        {acc ++ ["#{gsql} AS \"__g#{i}\""], p2, s2}
      end)

    cte_sql =
      "WITH \"__base\" AS (SELECT " <>
        Enum.join(base_group_cols, ", ") <>
        " FROM #{src_tbl} AS #{SQL.quote_ident(adapter, alias_name)}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        ")"

    group_idx = groups |> Enum.with_index() |> Map.new()

    level_selects =
      for level <- k..0//-1 do
        g_cols =
          for i <- 0..(k - 1) do
            if i < level, do: "\"__g#{i}\" AS \"__g#{i}\"", else: "NULL AS \"__g#{i}\""
          end

        sub_flags =
          for i <- 0..(k - 1) do
            flag = if i < level, do: 0, else: 1
            "#{flag} AS \"__sub#{i}\""
          end

        agg_cols =
          selects
          |> Enum.with_index()
          |> Enum.flat_map(fn
            {entry, idx} when is_map(entry) ->
              agg_sql = compile_rollup_agg(entry)
              ["#{agg_sql} AS \"__a#{idx}\""]

            _ ->
              []
          end)

        grp_by =
          if level == 0 do
            ""
          else
            " GROUP BY " <> Enum.map_join(0..(level - 1), ", ", &"\"__g#{&1}\"")
          end

        "SELECT " <>
          Enum.join(g_cols ++ sub_flags ++ agg_cols, ", ") <> " FROM \"__base\"" <> grp_by
      end

    {outer_sels, col_types} =
      selects
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {entry, idx}, {s_acc, t_acc} ->
        cond do
          is_binary(entry) ->
            gi = Map.fetch!(group_idx, entry)
            ctype = field_type(d, "source", entry)
            {s_acc ++ ["\"__r\".\"__g#{gi}\""], t_acc ++ [ctype]}

          is_map(entry) ->
            {s_acc ++ ["\"__r\".\"__a#{idx}\""], t_acc ++ ["integer"]}
        end
      end)

    order_terms =
      orders
      |> Enum.with_index()
      |> Enum.flat_map(fn {{_field, dir}, i} ->
        ["\"__r\".\"__sub#{i}\" ASC", "\"__r\".\"__g#{i}\" #{SQL.order_direction_sql(dir)}"]
      end)

    sql =
      cte_sql <>
        " SELECT " <>
        Enum.join(outer_sels, ", ") <>
        " FROM (" <>
        Enum.join(level_selects, " UNION ALL ") <>
        ") AS \"__r\" ORDER BY " <>
        Enum.join(order_terms, ", ") <>
        limit_clause(limit)

    {sql, params, col_types}
  end

  defp compile_rollup_agg(entry) do
    fn_name = text(Map.get(entry, "fn") || Map.get(entry, "aggregate"))

    case fn_name do
      "count" -> "COUNT(*)"
      other -> raise ArgumentError, "unsupported rollup aggregate #{other}"
    end
  end

  defp build_source_where(adapter, d, v3, caller, context, ask, alias_name, params, seq) do
    all_tenants? = Map.get(v3, "tenants") == "all"
    src_scopes = Check.scopes(d, "source")

    {scope_conds, params} =
      if all_tenants? do
        {[], params}
      else
        src_scopes
        |> Map.keys()
        |> Enum.sort()
        |> Enum.reduce({[], params}, fn sc, {acc, p} ->
          scol = text(Map.get(src_scopes, sc))
          {ph, p2} = SQL.bind(adapter, SQL.scope_val(caller, sc), p)
          {acc ++ [SQL.qualified(adapter, alias_name, scol) <> " = " <> ph], p2}
        end)
      end

    empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: context]

    all_filters =
      Check.apart(Map.get(v3, "required_filters")) ++
        to_list(Map.get(ask, "filters"))

    Enum.reduce(all_filters, {scope_conds, params, seq}, fn f, {w_acc, p, s} ->
      {fsql, p2, s2} =
        SQL.compile_filter(adapter, d, caller, f, "source", alias_name, empty_opts, p, s)

      {w_acc ++ [SQL.truth_sql(fsql)], p2, s2}
    end)
  end

  defp compile_select_entry(adapter, d, caller, context, entry, table_id, alias_name, params, seq)
       when is_binary(entry) do
    {sql, params, seq} =
      SQL.compile_field_ref(
        adapter,
        d,
        caller,
        entry,
        table_id,
        alias_name,
        %{column: "", path: "", where: []},
        "",
        context,
        params,
        seq
      )

    {sql, field_type(d, table_id, entry), params, seq}
  end

  defp compile_select_entry(adapter, d, caller, context, entry, table_id, alias_name, params, seq)
       when is_map(entry) do
    fn_name = text(Map.get(entry, "fn") || Map.get(entry, "aggregate"))
    field = text(Map.get(entry, "field"))

    case {fn_name, field} do
      {"count", ""} ->
        {"COUNT(*)", "integer", params, seq}

      {agg, f} when agg in ["count", "sum", "min", "max", "avg"] ->
        {f_sql, params, seq} =
          SQL.compile_field_ref(
            adapter,
            d,
            caller,
            f,
            table_id,
            alias_name,
            %{column: "", path: "", where: []},
            "",
            context,
            params,
            seq
          )

        ctype = if agg == "count", do: "integer", else: field_type(d, table_id, f)
        {"#{String.upcase(agg)}(#{f_sql})", ctype, params, seq}
    end
  end

  defp compile_grouped_select_entry(
         _adapter,
         d,
         _caller,
         _context,
         entry,
         group_map,
         _alias_name,
         params,
         seq
       )
       when is_binary(entry) do
    {Map.fetch!(group_map, entry), field_type(d, "source", entry), entry, params, seq}
  end

  defp compile_grouped_select_entry(
         adapter,
         d,
         caller,
         context,
         entry,
         _group_map,
         alias_name,
         params,
         seq
       )
       when is_map(entry) do
    {sql, ctype, params, seq} =
      compile_select_entry(adapter, d, caller, context, entry, "source", alias_name, params, seq)

    alias_key = text(Map.get(entry, "alias"))
    {sql, ctype, alias_key, params, seq}
  end

  defp limit_clause(n) when is_integer(n) and n >= 0, do: " LIMIT #{n}"
  defp limit_clause(_), do: ""

  defp field_type(d, table_id, path) do
    case Check.resolve(d, table_id, path) do
      %{"type" => t} when is_binary(t) -> String.downcase(t)
      _ -> "string"
    end
  end

  defp normalize_cell(nil, _ctype), do: nil

  defp normalize_cell(val, ctype) when ctype in ["integer", "bigint"] do
    cond do
      is_integer(val) -> val
      is_binary(val) and Regex.match?(~r/\A-?[0-9]+\z/, val) -> String.to_integer(val)
      true -> val
    end
  end

  defp normalize_cell(val, "boolean") do
    case val do
      true -> true
      false -> false
      1 -> true
      0 -> false
      _ -> true
    end
  end

  defp normalize_cell(val, _ctype), do: val

  defp v3_document!(%Selecto{domain: domain}), do: v3_document!(domain)
  defp v3_document!(%{v3_document: doc}) when is_map(doc), do: doc
  defp v3_document!(doc) when is_map(doc), do: doc

  defp build_caller(opts) do
    %{
      "tenant" => Keyword.get(opts, :tenant),
      "scopes" => Keyword.get(opts, :scopes, %{}),
      "capabilities" => Keyword.get(opts, :capabilities, [])
    }
  end

  defp dot_count(str), do: str |> String.graphemes() |> Enum.count(&(&1 == "."))
  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
end
