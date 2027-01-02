defmodule Selecto.Domain.V3.Query do
  @moduledoc """
  SQL-backed Domain v3 query execution and Explorer `features` projection.

  Enforces:
  - `write_only` / `hidden` / hidden-association / `hidden_paths` read refusal
    across `select`, `filters`, `group_by`, and `order_by`
  - `required_order_by` precedence (all 6 directions with explicit SQL NULLS
    ordering identical across SQLite and PostgreSQL)
  - only columns that the domain declares and opens, by their full path
  - `query_library` orderings & views, `group_by`, `rollup` (SQL `UNION ALL`
    rollup levels with exact subtotal ordering), and `retarget`
  - `required_selected` and `required_group_by` in every query, and `pagination`

  A query that shows a field along an association with `cardinality` `many` has a row for each of
  its rows. A filter on such a field asks whether there is one. Groups and aggregates of such a
  field are refused with `unsupported_feature`.

  The associations are joined as the domain says, whatever a query does with their fields: an
  order without a customer is in no list and no count that uses an `inner` customer. A `right` or
  `full` join behind another association, or a second `right` one, is refused with
  `unsupported_feature`.

  Each row has the values of `select`, or of its projection or the default fields, and then those
  of `required_selected` that are not among them, in the order of the domain.
  - Explorer `features.required_order_by` filtering
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.QueryRequest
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
         :ok <- QueryRequest.check(d, v3, caller, ask),
         {:ok, ask} <- prepare_and_validate_ask(d, v3, caller, ask),
         :ok <- QueryRequest.check_shown(v3, ask) do
      SQL.refusing(fn -> run_query_sql(adapter, connection, d, v3, caller, context, ask) end)
    end
  end

  defp prepare_and_validate_ask(d, v3, caller, ask) do
    cond do
      SQL.all_tenants?(d) and Map.get(caller, "tenant") != nil ->
        {:error,
         %{code: "operation_forbidden", message: "a report over all tenants takes no tenant"}}

      SQL.scope_missing?(d, caller, "source") ->
        {:error, %{code: "no_tenant", message: "tenant or scope is required"}}

      true ->
        caps = Check.str_list(Map.get(caller, "capabilities"))

        lacks? = fn field ->
          col = Check.resolve(d, "source", field)
          cap = if is_map(col), do: Map.get(col, "capability"), else: nil
          cap != nil and cap not in caps
        end

        with {:ok, ask} <- resolve_ask_select(d, v3, ask, lacks?),
             ask = add_required(v3, ask, lacks?),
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
        case default_selected(v3, text(Map.get(ask, "retarget"))) do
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

  # What the domain adds to every query: its groups come before those of the caller, and its fields
  # after what the query shows by itself. The caller did not ask for a field that they may not see.
  defp add_required(v3, ask, lacks?) do
    shown = to_list(Map.get(ask, "select"))
    groups = QueryRequest.groups(v3, ask)

    required =
      v3
      |> QueryRequest.required("required_selected", ask)
      |> Enum.reject(&(&1 in shown or lacks?.(extract_select_field(&1))))

    Map.merge(ask, %{"select" => shown ++ required, "group_by" => groups})
  end

  # A target names the fields of its own default from there.
  defp default_selected(v3, ""), do: Map.get(v3, "default_selected")

  defp default_selected(v3, target) do
    with fields when is_list(fields) <-
           v3
           |> Map.get("retarget")
           |> to_map()
           |> Map.get("targets")
           |> to_map()
           |> Map.get(target)
           |> to_map()
           |> Map.get("default_selected"),
         do: Enum.map(fields, &if(is_binary(&1), do: target <> "." <> &1, else: &1))
  end

  defp check_ask_groups_and_orders(d, v3, ask, lacks?) do
    groups = Check.str_list(Map.get(ask, "group_by"))
    target = text(Map.get(ask, "retarget"))
    selects = to_list(Map.get(ask, "select"))

    active_req_groups = QueryRequest.required(v3, "required_group_by", ask)
    active_req_selected = QueryRequest.required(v3, "required_selected", ask)
    grouped? = groups != [] or Enum.any?(selects, &is_map/1)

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
        active_req_order_fields ++ QueryRequest.named_order(v3, ask)

    cond do
      Enum.any?(groups, fn field ->
        Map.get(Check.resolve(d, "source", field) || %{}, "selectable") == false
      end) ->
        {:error, %{code: "group_not_selectable", message: "cannot group by non-selectable field"}}

      Enum.any?(active_req_groups, lacks?) ->
        {:error,
         %{code: "required_group_withheld", message: "caller lacks capability for required group"}}

      Enum.any?(groups, lacks?) ->
        {:error, %{code: "not_allowed", message: "caller lacks required capability"}}

      grouped? and Enum.any?(active_req_selected, fn f -> f not in groups end) ->
        {:error, %{code: "no_group", message: "grouped query must group by required_selected"}}

      not grouped? and target == "" and
          Enum.any?(order_fields, &(not SQL.among_rows?(d, "source", &1, selects))) ->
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

  # ------------------------------------------------------------------ SQL Compilation & Execution

  defp run_query_sql(adapter, connection, d, v3, caller, context, ask) do
    groups = Check.str_list(Map.get(ask, "group_by"))
    target = text(Map.get(ask, "retarget"))
    rollup? = Map.get(ask, "rollup") == true
    selects = to_list(Map.get(ask, "select"))
    limit = Map.get(ask, "limit") || default_limit(v3)

    # Aggregates without a group are one row, which has no order.
    orders =
      if groups == [] and Enum.all?(selects, &is_map/1),
        do: [],
        else: build_effective_orders(d, v3, ask, groups, target, rollup?)

    q = %{
      adapter: adapter,
      d: d,
      caller: caller,
      context: context,
      required: to_list(Map.get(v3, "required_filters")),
      filters: to_list(Map.get(ask, "filters")),
      groups: groups,
      selects: selects,
      orders: orders,
      limit: limit
    }

    {sql, params, col_types} =
      cond do
        target != "" -> build_retarget_sql(q, target)
        groups != [] and rollup? -> build_rollup_sql(q)
        groups != [] -> build_grouped_sql(q)
        true -> build_flat_sql(q)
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

  # A request that says no limit has that of the domain. QueryRequest refuses a larger one.
  defp default_limit(v3) do
    page = v3 |> Map.get("pagination") |> to_map()
    Map.get(page, "default_limit") || Map.get(page, "max_limit")
  end

  defp build_effective_orders(d, v3, ask, groups, target, rollup?) do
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
          add.(acc, text(Map.get(om, "field")), Map.get(om, "direction") || "asc")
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
        way = if target == "", do: "", else: target <> "."

        d
        |> Check.row_key(Check.reach(d, "source", target))
        |> Enum.reduce(orders, &add.(&2, way <> &1, "asc"))
      else
        orders
      end
    end
  end

  defp build_flat_sql(q) do
    {from, where, way, joined, params, seq} = build_from(q)

    # Each row of an association with `cardinality` `many` is a row of the answer, and a `right`
    # or `full` join adds rows without a source.
    keys =
      for {name, association} <- joined,
          association["cardinality"] == "many" or adds_rows?(association),
          key <- Check.row_key(q.d, Check.leads_to(q.d, "source", name)),
          field = name <> "." <> key,
          q.orders != [] and not List.keymember?(q.orders, field, 0),
          do: {field, "asc"}

    row = {"source", "__q", way}
    {shown, types, params, seq} = compile_selects(q, q.selects, row, params, seq)
    {orders, params, _seq} = compile_orders(q, q.orders ++ keys, row, params, seq)

    {"SELECT " <>
       Enum.join(shown, ", ") <> from <> where <> order_by(orders) <> limit_clause(q.limit),
     params, types}
  end

  # The rows of the source, and what the query joins to them, as
  # `{from, where, way, joined, params, seq}`. The order of the associations never changes the
  # result: `inner` stands first, then `left`, then `right` and `full`.
  defp build_from(q) do
    %{d: d, adapter: adapter} = q
    associations = d.tables |> Map.get("source", %{}) |> Map.get("associations") |> to_map()
    {plain, calls} = Enum.split_with(q.selects, &is_binary/1)
    sorted = for {field, _dir} <- q.orders, Check.resolve(d, "source", field), do: field
    shown = plain ++ Enum.map(calls, &extract_select_field/1) ++ q.groups ++ sorted
    used = Enum.uniq(SQL.field_ways(shown) ++ SQL.filter_ways(q.required ++ q.filters))
    joined = joined_associations(q, associations, used, plain ++ sorted, shown)

    way = %{column: "", path: "", where: [], used: used, joined: Map.keys(joined)}
    source = SQL.quote_table(adapter, d.tables["source"]["source_table"])

    if joined == %{} do
      {conds, params, seq} = source_holds(q, q.required, q.filters, "__q", way, [], 0)
      from = " FROM #{source} AS #{SQL.quote_ident(adapter, "__q")}"
      {from, where(conds), way, joined, params, seq}
    else
      build_joins(q, source, joined, way)
    end
  end

  # An association is joined if its rows are rows of the answer, or decide which rows come. A
  # filter alone asks whether there is a row, see SQL.all_hold/9.
  defp joined_associations(q, associations, used, fields, shown) do
    for [_first | further] = steps <- used, count <- 1..length(further)//1 do
      holder = Check.reach(q.d, "source", steps |> Enum.take(count) |> Enum.join("."))
      association = q.d.tables[holder]["associations"][Enum.at(steps, count)]

      if adds_rows?(association),
        do: unsupported("this function builds no right or full join behind another association")
    end

    names = fn fields -> fields |> SQL.field_ways() |> Enum.map(&hd/1) end
    grouped? = q.groups != []
    used = used |> Enum.map(&hd/1) |> Map.new(&{&1, associations[&1]})

    # A table that this function does not build is refused for that.
    for {name, association} <- used,
        do: SQL.table(q.adapter, q.d, Check.leads_to(q.d, "source", name), association)

    rows = if grouped?, do: [], else: names.(fields)
    {many, one} = Map.split_with(used, fn {_name, a} -> a["cardinality"] == "many" end)
    several = Map.take(many, rows)
    shown = Map.take(one, names.(shown))

    if many |> Map.drop(rows) |> Map.values() |> Enum.any?(&adds_rows?/1),
      do: unsupported("a right or full join over several rows needs a query that shows them")

    if Enum.count(Map.values(used), &(&1["join"] == "right")) > 1,
      do: unsupported("this function builds one right join in a query")

    needed =
      Map.merge(
        Map.filter(one, fn {_name, a} -> adds_rows?(a) end),
        Map.filter(shown, fn {_name, a} -> a["join"] == "inner" end)
      )

    if needed == %{} and several == %{},
      do: %{},
      else: needed |> Map.merge(several) |> Map.merge(shown)
  end

  defp adds_rows?(association), do: association["join"] in ["right", "full"]

  # A name for the mark of a row that is there, which no column of these tables has.
  defp free_name(d, tables) do
    taken =
      for id <- tables,
          {column, _} <- to_map(d.tables[id]["columns"]),
          into: MapSet.new(),
          do: String.downcase(column)

    "__here" |> Stream.iterate(&(&1 <> "_")) |> Enum.find(&(&1 not in taken))
  end

  defp build_joins(q, source, joined, way) do
    %{d: d, adapter: adapter} = q
    name = &SQL.quote_ident(adapter, &1)
    here = free_name(d, ["source" | Enum.map(Map.keys(joined), &Check.leads_to(d, "source", &1))])
    present = &(SQL.qualified(adapter, &1, here) <> " IS NOT NULL")
    # It stands first, so that no column of the table that the domain does not know hides it.
    mark = "1 AS #{name.(here)}, "
    adds? = Enum.any?(joined, fn {_name, association} -> adds_rows?(association) end)

    # A filter of the caller holds for the rows that the joins give. So a row that they add has no
    # source in the domain, and not only none that the caller asks for.
    {conds, params, seq} =
      source_holds(q, q.required, if(adds?, do: [], else: q.filters), "__qs", way, [], 0)

    from =
      " FROM (SELECT #{if adds?, do: mark}#{name.("__qs")}.* FROM #{source}" <>
        " AS #{name.("__qs")}#{where(conds)})" <>
        " AS #{name.("__q")}"

    rank = %{"inner" => 0, "left" => 1, "right" => 2, "full" => 3}

    words = %{
      "inner" => "INNER",
      "left" => "LEFT",
      "right" => "RIGHT OUTER",
      "full" => "FULL OUTER"
    }

    root = %{[] => {"source", "__q", if(adds?, do: present.("__q"))}}

    {from, rows, params, seq} =
      joined
      |> Enum.sort_by(fn {step, association} -> {rank[association["join"]], step} end)
      |> Enum.reduce({from, root, params, seq}, fn {step, association}, {from, rows, p, s} ->
        to = Check.leads_to(d, "source", step)
        {al, inner} = {"__j_" <> step, "__jt_#{s}"}
        below = SQL.below(way.used, [step])

        # A join that adds rows has none of this association for them.
        empty? =
          association["join"] in ["left", "full"] or
            Enum.any?(joined, fn {other, a} -> other != step and adds_rows?(a) end)

        target = SQL.table(adapter, d, to, association)

        {conds, p, s} =
          SQL.counted(adapter, d, q.caller, association, {to, inner}, below, [], q.context, p, s)

        table =
          "(SELECT #{if empty?, do: mark}#{name.(inner)}.* FROM #{target}" <>
            " AS #{name.(inner)}#{where(conds)}) AS #{name.(al)}"

        on = SQL.on(adapter, d, association, {"source", "__q"}, {to, al})
        on = if on == [], do: "1=1", else: Enum.join(on, " AND ")

        {from <> " #{words[association["join"]]} JOIN #{table} ON #{on}",
         Map.put(rows, [step], {to, al, if(empty?, do: present.(al))}), p, s}
      end)

    several? =
      Enum.any?(joined, fn {_name, association} -> association["cardinality"] == "many" end)

    way = Map.merge(way, %{rows: rows, joined: :all})

    # What the query shows of an association with several rows meets the required filters. A filter
    # of the caller only chooses rows of the source, and leaves nothing out below them.
    {held, params, seq} =
      if adds? or several?,
        do: hold(q, q.required, "__q", way, params, seq),
        else: {[], params, seq}

    # Where there is no row of the source, both hold for the row that the join adds.
    {asked, params, seq} =
      if adds? and q.filters != [] do
        alone = Map.put(way, :rows, root)
        {met, params, seq} = source_filters(q, q.required, q.filters, "__q", alone, params, seq)
        {added, params, seq} = hold(q, q.filters, "__q", way, params, seq)
        there = present.("__q")

        {[
           "((#{Enum.join([there | met], " AND ")}) OR (#{Enum.join(["NOT (#{there})" | added], " AND ")}))"
         ], params, seq}
      else
        {[], params, seq}
      end

    {from, where(held ++ asked), way, joined, params, seq}
  end

  # The limits of the source, and the filters in one list: a row below that the caller means
  # meets the required filters too.
  defp source_holds(q, required, filters, alias_name, way, params, seq) do
    {limits, params} = SQL.limits(q.adapter, q.d, q.caller, "source", alias_name, params)
    {conds, params, seq} = source_filters(q, required, filters, alias_name, way, params, seq)
    {limits ++ conds, params, seq}
  end

  defp source_filters(q, required, filters, alias_name, way, params, seq) do
    kept = required |> SQL.required(filters, alias_name) |> Map.put(:used, way.used)
    hold(q, required ++ filters, alias_name, Map.put(way, :required, kept), params, seq)
  end

  defp hold(q, filters, alias_name, way, params, seq) do
    opts = [way: way, context: q.context]
    SQL.all_hold(q.adapter, q.d, q.caller, filters, "source", alias_name, opts, params, seq)
  end

  defp where([]), do: ""
  defp where(conds), do: " WHERE " <> Enum.join(conds, " AND ")

  defp order_by([]), do: ""
  defp order_by(orders), do: " ORDER BY " <> Enum.join(orders, ", ")

  # `row` is the row that the fields begin at: `{table, alias, way}`.
  defp compile_field(q, field, {table_id, alias_name, way}, params, seq) do
    SQL.compile_field_ref(
      q.adapter,
      q.d,
      q.caller,
      field,
      table_id,
      alias_name,
      Map.delete(way, :required),
      "",
      q.context,
      params,
      seq
    )
  end

  defp compile_selects(q, selects, row, params, seq) do
    Enum.reduce(selects, {[], [], params, seq}, fn entry, {shown, types, p, s} ->
      {sql, type, p, s} = compile_select_entry(q, entry, row, p, s)
      {shown ++ [sql], types ++ [type], p, s}
    end)
  end

  defp compile_orders(q, orders, row, params, seq) do
    Enum.reduce(orders, {[], params, seq}, fn {field, dir}, {acc, p, s} ->
      {sql, p, s} = compile_field(q, field, row, p, s)
      {acc ++ ["#{sql} #{SQL.order_direction_sql(dir)}"], p, s}
    end)
  end

  # Each row of the target once, if a row of the source leads to it by the whole path.
  defp build_retarget_sql(q, target) do
    %{d: d, adapter: adapter} = q
    path = String.split(target, ".")
    shown = Enum.map(q.selects, &extract_select_field/1) ++ Enum.map(q.orders, &elem(&1, 0))
    used = Enum.uniq(SQL.field_ways(shown) ++ SQL.filter_ways(q.required ++ q.filters))
    way = %{column: "", path: "", where: [], used: used, joined: Enum.take(path, 1)}
    source = SQL.quote_table(adapter, d.tables["source"]["source_table"])

    {conds, params, seq} = source_holds(q, q.required, q.filters, "__qs", way, [], 0)

    first = {["#{source} AS #{SQL.quote_ident(adapter, "__qs")}"], conds, %{}, {"source", "__qs"}}

    {{from, conds, rows, _last}, params, seq} =
      Enum.reduce(1..length(path), {first, params, seq}, fn count,
                                                            {{from, conds, rows, row}, p, s} ->
        {steps, rest} = Enum.split(path, count)
        al = if rest == [], do: "__qt", else: "__lw#{s + 1}"
        {step, next, below} = {List.last(steps), Enum.take(rest, 1), SQL.below(used, steps)}

        {table, own, p, s} =
          SQL.step_to(adapter, d, q.caller, step, row, al, below, next, q.context, p, s + 1)

        to = Check.leads_to(d, elem(row, 0), step)
        from = if rest == [], do: from, else: from ++ [table]
        {{from, conds ++ own, Map.put(rows, steps, {to, al, nil}), {to, al}}, p, s}
      end)

    # What a required filter says of an association on this path holds for the rows that lead
    # to the target, and for the target.
    {held, params, seq} =
      SQL.hold_for(
        adapter,
        d,
        q.caller,
        q.required,
        {"source", "__qs"},
        Map.keys(rows),
        %{rows: rows, used: used},
        q.context,
        params,
        seq
      )

    strip = &String.replace_prefix(&1, target <> ".", "")

    selects =
      Enum.map(q.selects, fn
        %{"field" => field} = entry when is_binary(field) -> %{entry | "field" => strip.(field)}
        field when is_binary(field) -> strip.(field)
        entry -> entry
      end)

    orders = Enum.map(q.orders, fn {field, dir} -> {strip.(field), dir} end)
    target_id = Check.reach(d, "source", target)
    row = {target_id, "__qt", %{column: "", path: "", where: [], used: SQL.below(used, path)}}
    {shown, types, params, seq} = compile_selects(q, selects, row, params, seq)
    {orders, params, _seq} = compile_orders(q, orders, row, params, seq)

    sql =
      "SELECT #{Enum.join(shown, ", ")} FROM #{SQL.table(adapter, d, target_id, %{})}" <>
        " AS #{SQL.quote_ident(adapter, "__qt")} WHERE EXISTS (SELECT 1 FROM " <>
        Enum.join(from, " CROSS JOIN ") <>
        where(conds ++ held) <> ")" <> order_by(orders) <> limit_clause(q.limit)

    {sql, params, types}
  end

  defp build_grouped_sql(q) do
    {from, where, way, _joined, params, seq} = build_from(q)
    row = {"source", "__q", way}

    {groups, params, seq} =
      Enum.reduce(q.groups, {%{}, params, seq}, fn field, {groups, p, s} ->
        {sql, p, s} = compile_field(q, field, row, p, s)
        {Map.put(groups, field, sql), p, s}
      end)

    {shown, types, params, seq} =
      Enum.reduce(q.selects, {[], [], params, seq}, fn
        field, {shown, types, p, s} when is_binary(field) ->
          {shown ++ [Map.fetch!(groups, field)], types ++ [field_type(q.d, "source", field)], p,
           s}

        entry, {shown, types, p, s} ->
          {sql, type, p, s} = compile_select_entry(q, entry, row, p, s)
          {shown ++ [sql], types ++ [type], p, s}
      end)

    # A group comes before an aggregate that has its name: the domain may sort by the group.
    named =
      for {entry, sql} <- Enum.zip(q.selects, shown),
          is_map(entry),
          name = text(Map.get(entry, "alias")),
          name != "",
          into: %{},
          do: {name, sql}

    sorted = Map.merge(named, groups)

    {orders, params, _seq} =
      Enum.reduce(q.orders, {[], params, seq}, fn {field, dir}, {acc, p, s} ->
        {sql, p, s} =
          if is_map_key(sorted, field),
            do: {sorted[field], p, s},
            else: compile_field(q, field, row, p, s)

        {acc ++ ["#{sql} #{SQL.order_direction_sql(dir)}"], p, s}
      end)

    sql =
      "SELECT " <>
        Enum.join(shown, ", ") <>
        from <>
        where <>
        " GROUP BY " <>
        Enum.map_join(q.groups, ", ", &Map.fetch!(groups, &1)) <>
        order_by(orders) <> limit_clause(q.limit)

    {sql, params, types}
  end

  defp build_rollup_sql(q) do
    # Execute portable SQL rollup via CTE + UNION ALL across levels k..0, tagging each
    # group column i with __sub_i = 0 (detail/present) vs 1 (subtotal/rolled-up) so
    # ORDER BY (__sub_0 ASC, __g_0 <dir_0>, __sub_1 ASC, __g_1 <dir_1>, ...) places
    # every subtotal immediately after its own rows (even when a real row has NULL!).
    %{d: d, groups: groups, selects: selects, orders: orders} = q
    {from, where, way, _joined, params, seq} = build_from(q)
    name = &SQL.quote_ident(q.adapter, &1)
    k = length(groups)

    {base_group_cols, params, _seq} =
      groups
      |> Enum.with_index()
      |> Enum.reduce({[], params, seq}, fn {g, i}, {acc, p, s} ->
        {sql, p, s} = compile_field(q, g, {"source", "__q", way}, p, s)
        {acc ++ ["#{sql} AS #{name.("__g#{i}")}"], p, s}
      end)

    cte_sql =
      "WITH #{name.("__base")} AS (SELECT #{Enum.join(base_group_cols, ", ")}#{from}#{where})"

    group_idx = groups |> Enum.with_index() |> Map.new()

    level_selects =
      for level <- k..0//-1 do
        g_cols =
          for i <- 0..(k - 1) do
            if i < level,
              do: "#{name.("__g#{i}")} AS #{name.("__g#{i}")}",
              else: "NULL AS #{name.("__g#{i}")}"
          end

        sub_flags =
          for i <- 0..(k - 1) do
            flag = if i < level, do: 0, else: 1
            "#{flag} AS #{name.("__sub#{i}")}"
          end

        agg_cols =
          selects
          |> Enum.with_index()
          |> Enum.flat_map(fn
            {entry, idx} when is_map(entry) ->
              agg_sql = compile_rollup_agg(entry)
              ["#{agg_sql} AS #{name.("__a#{idx}")}"]

            _ ->
              []
          end)

        grp_by =
          if level == 0 do
            ""
          else
            " GROUP BY " <> Enum.map_join(0..(level - 1), ", ", &"#{name.("__g#{&1}")}")
          end

        "SELECT " <>
          Enum.join(g_cols ++ sub_flags ++ agg_cols, ", ") <> " FROM #{name.("__base")}" <> grp_by
      end

    {outer_sels, col_types} =
      selects
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {entry, idx}, {s_acc, t_acc} ->
        cond do
          is_binary(entry) ->
            gi = Map.fetch!(group_idx, entry)
            ctype = field_type(d, "source", entry)
            {s_acc ++ ["#{name.("__r")}.#{name.("__g#{gi}")}"], t_acc ++ [ctype]}

          is_map(entry) ->
            {s_acc ++ ["#{name.("__r")}.#{name.("__a#{idx}")}"], t_acc ++ ["integer"]}
        end
      end)

    order_terms =
      orders
      |> Enum.with_index()
      |> Enum.flat_map(fn {{_field, dir}, i} ->
        [
          "#{name.("__r")}.#{name.("__sub#{i}")} ASC",
          "#{name.("__r")}.#{name.("__g#{i}")} #{SQL.order_direction_sql(dir)}"
        ]
      end)

    sql =
      cte_sql <>
        " SELECT " <>
        Enum.join(outer_sels, ", ") <>
        " FROM (" <>
        Enum.join(level_selects, " UNION ALL ") <>
        ") AS #{name.("__r")} ORDER BY " <>
        Enum.join(order_terms, ", ") <>
        limit_clause(q.limit)

    {sql, params, col_types}
  end

  defp compile_rollup_agg(entry) do
    fn_name = text(Map.get(entry, "fn") || Map.get(entry, "aggregate"))

    case fn_name do
      "count" -> "COUNT(*)"
      other -> raise ArgumentError, "unsupported rollup aggregate #{other}"
    end
  end

  defp compile_select_entry(q, field, {table_id, _alias, _way} = row, params, seq)
       when is_binary(field) do
    {sql, params, seq} = compile_field(q, field, row, params, seq)
    {sql, field_type(q.d, table_id, field), params, seq}
  end

  defp compile_select_entry(q, entry, {table_id, _alias, _way} = row, params, seq) do
    case {text(Map.get(entry, "fn") || Map.get(entry, "aggregate")),
          text(Map.get(entry, "field"))} do
      {"count", ""} ->
        {"COUNT(*)", "integer", params, seq}

      {name, field} when name in ["count", "sum", "min", "max", "avg"] ->
        {sql, params, seq} = compile_field(q, field, row, params, seq)
        type = if name == "count", do: "integer", else: field_type(q.d, table_id, field)
        {"#{String.upcase(name)}(#{SQL.with_type(q.adapter, sql)})", type, params, seq}
    end
  end

  @spec unsupported(String.t()) :: no_return()
  defp unsupported(reason),
    do: raise(Selecto.Error.new(:configuration_error, reason, code: :unsupported_feature))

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
