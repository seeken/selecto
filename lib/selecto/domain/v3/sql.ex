defmodule Selecto.Domain.V3.SQL do
  @moduledoc """
  Shared parameterized SQL compilation helpers for Domain v3 runtime modules
  (`Lookup`, `Query`, `Write`). Works across SQLite, PostgreSQL, and any
  `Selecto.DB.Adapter`.
  """

  alias Selecto.Builder.ExactCompare
  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Derived

  @no_way %{column: "", path: "", where: []}

  # The PostgreSQL types of fixed values that say their type.
  @constant_types %{
    "integer" => "integer",
    "bigint" => "bigint",
    "decimal" => "numeric",
    "float" => "double precision",
    "boolean" => "boolean",
    "string" => "text",
    "date" => "date",
    "uuid" => "uuid"
  }

  @cmp_ops %{
    "eq" => "=",
    "ne" => "<>",
    "neq" => "<>",
    "lt" => "<",
    "lte" => "<=",
    "gt" => ">",
    "gte" => ">="
  }

  @doc "Quotes a SQL identifier using the adapter."
  @spec quote_ident(module(), String.t()) :: String.t()
  def quote_ident(adapter, name) do
    # No database has such a name, and bind/3 marks the values with it.
    if String.contains?(to_string(name), "\0"),
      do: refuse!(:unsupported_feature, "a name has a NUL character")

    if function_exported?(adapter, :quote_identifier, 1) do
      adapter.quote_identifier(name)
    else
      escaped = name |> to_string() |> String.replace("\"", "\"\"")
      "\"#{escaped}\""
    end
  end

  @doc "Quotes the name of a table, each part of `schema.table` by itself."
  @spec quote_table(module(), String.t()) :: String.t()
  def quote_table(adapter, name), do: Selecto.SqlName.parts(name, &quote_ident(adapter, &1))

  @doc """
  Quotes the table that the entry `id` of the domain reads, for a step by `association`.

  A derived table (`query`, `values` or `entries`) has none: the domain says how its rows are
  made, and nothing here makes them. It raises a `Selecto.Error` with `:unsupported_feature`,
  which `refusing/2` returns. A table with the name of the entry is another one.

  An association with a join table (`through`) is refused as well. Nothing here reads the join
  table, and without it the rows are linked or not.
  """
  @spec table(module(), map(), String.t(), map()) :: String.t()
  def table(adapter, d, id, association) do
    reason =
      cond do
        Derived.derived?(d, id) ->
          "#{id} is a derived table, which this function does not build"

        Map.get(association, "through") != nil ->
          "the association to #{id} goes through a join table, which this function does not read"

        true ->
          nil
      end

    if reason, do: refuse!(:unsupported_feature, reason)

    quote_table(adapter, d.tables |> Map.fetch!(id) |> Map.fetch!("source_table"))
  end

  @refusals [:unsupported_feature, :no_tenant, :missing_context]

  # Stops a statement that cannot keep a limit, or cannot say what the domain or the caller asks.
  @spec refuse!(atom(), String.t()) :: no_return()
  defp refuse!(code, reason),
    do: raise(Selecto.Error.new(:configuration_error, reason, code: code))

  @doc """
  Runs `fun`, and returns the refusal that building a statement raises, with `more` beside it.
  It is `unsupported_feature`, `no_tenant` or `missing_context`.
  """
  @spec refusing(map(), (-> result)) :: result | {:error, map()} when result: term()
  def refusing(more \\ %{}, fun) do
    fun.()
  rescue
    error in Selecto.Error ->
      if error.code in @refusals,
        do: {:error, Map.merge(more, %{code: to_string(error.code), message: error.message})},
        else: reraise(error, __STACKTRACE__)
  end

  @doc "Builds a qualified `\"alias\".\"column\"` SQL reference."
  @spec qualified(module(), String.t(), String.t()) :: String.t()
  def qualified(adapter, alias_name, col) do
    quote_ident(adapter, alias_name) <> "." <> quote_ident(adapter, col)
  end

  @doc """
  Appends a parameter value (converting booleans for SQLite) and returns `{mark, params}`.

  The mark is the adapter's placeholder if that has a number. Otherwise it stands for the
  value until `query/4` knows its place in the statement.
  """
  @spec bind(module(), term(), [term()]) :: {String.t(), [term()]}
  def bind(adapter, value, params) do
    encoded = encode_param(adapter, value)
    next_params = params ++ [encoded]
    index = length(next_params)
    mark = if numbered?(adapter), do: placeholder(adapter, index), else: "\0#{index}\0"
    {mark, next_params}
  end

  @doc "Encodes a scalar Elixir value for binding on `adapter`."
  @spec encode_param(module(), term()) :: term()
  def encode_param(adapter, value) when is_boolean(value) do
    if postgres?(adapter), do: value, else: if(value, do: 1, else: 0)
  end

  def encode_param(_adapter, value), do: value

  @doc "Returns the positional placeholder for `index` (1-based) on `adapter`."
  @spec placeholder(module(), pos_integer()) :: String.t()
  def placeholder(adapter, index) do
    if function_exported?(adapter, :placeholder, 1) do
      index |> adapter.placeholder() |> IO.iodata_to_binary()
    else
      "?"
    end
  end

  @doc "Builds a case-insensitive LIKE comparison SQL expression."
  @spec like_ci(module(), String.t(), String.t()) :: String.t()
  def like_ci(adapter, lhs, ph) do
    if postgres?(adapter) do
      "(#{lhs} ILIKE #{ph} ESCAPE '!')"
    else
      "(LOWER(#{lhs}) LIKE LOWER(#{ph}) ESCAPE '!')"
    end
  end

  @doc "Escapes LIKE metacharacters (`!`, `%`, `_`) using `!` escape."
  @spec escape_like(String.t()) :: String.t()
  def escape_like(word) do
    word
    |> String.replace("!", "!!")
    |> String.replace("%", "!%")
    |> String.replace("_", "!_")
  end

  @doc """
  Maps Domain v3 direction names to explicit SQL `ORDER BY` direction + NULLS clause,
  matching `domain-v3.md` / `results_test.go` identically across SQLite and PostgreSQL:
  - `asc` -> `ASC NULLS FIRST`
  - `asc_nulls_first` -> `ASC NULLS FIRST`
  - `asc_nulls_last` -> `ASC NULLS LAST`
  - `desc` -> `DESC NULLS LAST`
  - `desc_nulls_first` -> `DESC NULLS FIRST`
  - `desc_nulls_last` -> `DESC NULLS LAST`
  """
  @spec order_direction_sql(String.t()) :: String.t()
  def order_direction_sql("asc"), do: "ASC NULLS FIRST"
  def order_direction_sql("asc_nulls_first"), do: "ASC NULLS FIRST"
  def order_direction_sql("asc_nulls_last"), do: "ASC NULLS LAST"
  def order_direction_sql("desc"), do: "DESC NULLS LAST"
  def order_direction_sql("desc_nulls_first"), do: "DESC NULLS FIRST"
  def order_direction_sql("desc_nulls_last"), do: "DESC NULLS LAST"

  def order_direction_sql(other),
    do: refuse!(:unsupported_feature, "there is no direction #{inspect(other)}")

  @doc "Wraps a SQL condition in strict 2-valued truth `(CASE WHEN (cond) THEN 1 ELSE 0 END = 1)`."
  @spec truth_sql(String.t()) :: String.t()
  def truth_sql(cond_sql), do: "(CASE WHEN (#{cond_sql}) THEN 1 ELSE 0 END = 1)"

  @doc "Fetches caller scope value by scope name (`\"tenant\"` or secondary scope)."
  @spec scope_val(map(), String.t()) :: term()
  def scope_val(caller, "tenant"), do: Map.get(caller, "tenant")

  def scope_val(caller, name) do
    case Map.get(caller, "scopes") do
      scopes when is_map(scopes) ->
        if Map.has_key?(scopes, name), do: Map.get(scopes, name), else: Map.get(caller, name)

      _ ->
        Map.get(caller, name)
    end
  end

  @doc """
  The conditions that keep the rows of `table_id` to the caller's tenant and further scopes,
  as `{conditions, params}`.

  A value is compared by its bytes too, as in the ordinary engine: the collation of a column
  may find the tenants `a` and `A` equal. Without an alias the columns stand alone.
  A report over all tenants has the further scopes only.

  A limit that the caller gives no value for is refused with `no_tenant`, for every table that a
  statement reads: without it `not` of an `exists` would hold.
  """
  @spec limits(module(), map(), map(), String.t(), String.t() | nil, [term()]) ::
          {[String.t()], [term()]}
  def limits(adapter, d, caller, table_id, alias_name, params) do
    if scope_missing?(d, caller, table_id),
      do: refuse!(:no_tenant, "the rows of #{table_id} need a tenant or a further scope")

    d
    |> asked_scopes(table_id)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_reduce(params, fn {scope, column}, params ->
      equal(adapter, d, table_id, alias_name, to_string(column), scope_val(caller, scope), params)
    end)
  end

  @doc """
  The condition that `column` of `table_id` has `value`, as `{condition, params}`.

  The tenant and the further scopes of the table compare by their bytes too. Any other column
  compares as the database does it. Without an alias the column stands alone.
  """
  @spec equal(module(), map(), String.t(), String.t() | nil, String.t(), term(), [term()]) ::
          {String.t(), [term()]}
  def equal(adapter, d, table_id, alias_name, column, value, params) do
    name =
      if alias_name,
        do: qualified(adapter, alias_name, column),
        else: quote_ident(adapter, column)

    scopes = d |> Check.scopes(table_id) |> Map.values() |> Enum.map(&to_string/1)

    mode =
      column in scopes and
        ExactCompare.field_mode(%{adapter: adapter}, Map.get(d.tables, table_id), column)

    {sql, params} =
      name |> ExactCompare.eq({:param, value}, mode) |> bind_all(adapter, params)

    {IO.iodata_to_binary(sql), params}
  end

  @doc """
  The conditions that join the rows of an association to the row that they belong to.

  A pair with the tenant, or a further scope, of either side compares by its bytes too. In a
  domain over all tenants the tenants of both are such a pair, whether or not `on` names it. No
  other limit keeps the joined rows to one tenant there.
  """
  @spec on(module(), map(), map(), {String.t(), String.t()}, {String.t(), String.t()}) ::
          [String.t()]
  def on(adapter, d, association, {from_id, from_alias}, {to_id, to_alias}) do
    from = Check.scopes(d, from_id)
    to = Check.scopes(d, to_id)
    pairs = association |> Map.get("on", %{}) |> Enum.map(fn {a, b} -> {a, to_string(b)} end)

    tenants =
      if all_tenants?(d) && from["tenant"] && to["tenant"],
        do: [{from["tenant"], to["tenant"]}],
        else: []

    for {here, there} <- Enum.uniq(Enum.sort(pairs) ++ tenants) do
      mode =
        (here in Map.values(from) or there in Map.values(to)) and
          ExactCompare.pair?(
            %{adapter: adapter},
            {Map.get(d.tables, from_id), here},
            {Map.get(d.tables, to_id), there}
          )

      adapter
      |> qualified(from_alias, here)
      |> ExactCompare.eq(qualified(adapter, to_alias, there), mode)
      |> IO.iodata_to_binary()
    end
  end

  @doc "Whether the domain is a report over all tenants."
  @spec all_tenants?(map()) :: boolean()
  def all_tenants?(d), do: Map.get(d.raw, "tenants") == "all"

  @doc """
  Whether the caller lacks the tenant, or a further scope, that the rows of `table_id` have.
  A report over all tenants asks for no tenant.
  """
  @spec scope_missing?(map(), map(), String.t()) :: boolean()
  def scope_missing?(d, caller, table_id),
    do: Enum.any?(asked_scopes(d, table_id), &(scope_val(caller, elem(&1, 0)) in [nil, ""]))

  defp asked_scopes(d, table_id) do
    scopes = Check.scopes(d, table_id)
    if all_tenants?(d), do: Map.delete(scopes, "tenant"), else: scopes
  end

  defp bind_all({:param, value}, adapter, params), do: bind(adapter, value, params)

  defp bind_all(parts, adapter, params) when is_list(parts),
    do: Enum.map_reduce(parts, params, &bind_all(&1, adapter, &2))

  defp bind_all(text, _adapter, params), do: {text, params}

  @doc """
  Executes a statement with the values that `bind/3` collected for it.

  The parts of a statement are not built in the order in which they stand in it, and a
  part may stand in it twice. A database whose placeholders have no number takes the values
  in the order of the text, so they are put into that order here.
  """
  @spec query(module(), term(), String.t(), [term()]) :: {:ok, map()} | {:error, term()}
  def query(adapter, connection, sql, params) do
    {sql, params} = if numbered?(adapter), do: {sql, params}, else: in_order(adapter, sql, params)
    adapter.execute(connection, sql, params, [])
  end

  defp in_order(adapter, sql, params) do
    values = List.to_tuple(params)

    {parts, ordered} =
      ~r/\0(\d+)\0/
      |> Regex.split(sql, include_captures: true)
      |> Enum.map_reduce([], fn
        <<0, rest::binary>>, ordered ->
          {index, <<0>>} = Integer.parse(rest)
          {placeholder(adapter, length(ordered) + 1), [elem(values, index - 1) | ordered]}

        text, ordered ->
          {text, ordered}
      end)

    {IO.iodata_to_binary(parts), Enum.reverse(ordered)}
  end

  defp numbered?(adapter), do: placeholder(adapter, 1) != placeholder(adapter, 2)

  @doc """
  The conditions under which all of `filters` hold for the row `alias_name` of `table_id`, as
  `{conditions, params, seq}`. An `and` at the top says the same as its parts.

  A field along an association with `cardinality` `many` asks whether there is such a row.
  Filters of one list that name the same association mean the same row of it.

  A field of an association uses it. So a row without one there does not count, if the
  association has `join` `inner` or `right`. The same holds further on, for the rows there.

  `opts` has `:context`, for `["context", name]`, and `:way`. Beside the way of a lookup it may say:
  - `:rows` - the associations that the statement has a row of already, as
    `%{["lines"] => {table, alias, present}}`. `present` is the condition that there is one, or nil
  - `:used` - the steps to all associations that the statement uses, and not only these filters
  - `:joined` - the associations of this table that the statement joins, or `:all`
  - `:required` - see `required/3`
  """
  @spec all_hold(
          module(),
          map(),
          map(),
          term(),
          String.t(),
          String.t(),
          keyword(),
          [term()],
          non_neg_integer()
        ) :: {[String.t()], [term()], non_neg_integer()}
  def all_hold(adapter, d, caller, filters, table_id, alias_name, opts, params, seq) do
    way = Keyword.get(opts, :way, @no_way)
    context = Keyword.get(opts, :context, %{})

    filters =
      if(is_list(filters), do: filters, else: []) |> Enum.map(&in_lists/1) |> Check.apart()

    way = Map.put_new_lazy(way, :used, fn -> filter_ways(filters, way) end)
    row = {table_id, alias_name}

    {met, params, seq} =
      cond do
        way[:path] in [nil, ""] ->
          skip = joined(way) || sure_steps(filters, way)
          meets(adapter, d, caller, way.used, row, skip, context, params, seq)

        from_offered?(d, filters, way) ->
          compile_way_guards(adapter, d, caller, table_id, alias_name, way, context, params, seq)

        true ->
          {[], params, seq}
      end

    {along, plain} = Enum.split_with(filters, &(unbound(d, &1, table_id, way) != []))

    {conds, params, seq} =
      Enum.reduce(plain, {met, params, seq}, fn filter, {acc, p, s} ->
        opts = Keyword.put(opts, :way, for_filter(way, filter))
        {sql, p, s} = compile_filter(adapter, d, caller, filter, table_id, alias_name, opts, p, s)
        {acc ++ [truth_sql(sql)], p, s}
      end)

    if along == [] do
      {conds, params, seq}
    else
      opts = Keyword.put(opts, :way, way)

      {sql, params, seq} =
        some_row(adapter, d, caller, along, table_id, alias_name, opts, params, seq)

      {conds ++ [sql], params, seq}
    end
  end

  @doc "The steps to the association of each of `fields`, without those of the table itself."
  @spec field_ways([String.t()]) :: [[String.t()]]
  def field_ways(fields) do
    fields
    |> Enum.map(&(&1 |> Check.way_to() |> String.split(".", trim: true)))
    |> Enum.reject(&(&1 == []))
    |> Enum.uniq()
  end

  @doc "The steps to the associations that `filters` name fields of. An `exists` begins anew."
  @spec filter_ways([term()]) :: [[String.t()]]
  def filter_ways(filters), do: filters |> Enum.flat_map(&filter_fields/1) |> field_ways()

  defp filter_ways(filters, way) do
    filters
    |> Enum.flat_map(&filter_fields/1)
    |> Enum.reject(&(&1 == way[:column]))
    |> Enum.map(&from_here(&1, way))
    |> field_ways()
  end

  defp filter_fields(filter) do
    filter
    |> in_lists()
    |> Check.walk_filter(
      [],
      fn fields, field -> [field | fields] end,
      fn fields, kind, name -> if kind == "field", do: [name | fields], else: fields end,
      fn fields, _path, _inner -> fields end
    )
    |> Enum.filter(&is_binary/1)
  end

  @doc """
  The conditions that the row `{table, alias}` meets a row by every association with `join`
  `inner` or `right` that `used` names, except those in `skip` (or `:all`). The rows there have
  their own limits, and meet those further on in the same way.
  """
  @spec meets(
          module(),
          map(),
          map(),
          [[String.t()]],
          {String.t(), String.t()},
          [String.t()] | :all,
          map(),
          [term()],
          non_neg_integer()
        ) :: {[String.t()], [term()], non_neg_integer()}
  def meets(_adapter, _d, _caller, _used, _row, :all, _context, params, seq),
    do: {[], params, seq}

  def meets(adapter, d, caller, used, {table_id, alias_name}, skip, context, params, seq) do
    used
    |> Enum.map(&hd/1)
    |> Enum.uniq()
    |> Enum.filter(&(&1 not in skip and needs_row?(association(d, table_id, &1))))
    |> Enum.sort()
    |> Enum.reduce({[], params, seq}, fn step, {acc, p, s} ->
      to_alias = "__lm#{s + 1}"
      from = {table_id, alias_name}

      {source, conds, p, s} =
        step_to(adapter, d, caller, step, from, to_alias, below(used, [step]), [], context, p, s)

      {acc ++ ["EXISTS (SELECT 1 FROM #{source} WHERE #{all_sql(conds)})"], p, s}
    end)
  end

  @doc """
  The rows that the row `{table, alias}` leads to by the association `step`, as
  `{"table AS alias", conditions, params, seq}`: its keys, its `where`, the limits of the table,
  and what these rows have to meet themselves. `used` begins at that table.
  """
  @spec step_to(
          module(),
          map(),
          map(),
          String.t(),
          {String.t(), String.t()},
          String.t(),
          [[String.t()]],
          [String.t()],
          map(),
          [term()],
          non_neg_integer()
        ) :: {String.t(), [String.t()], [term()], non_neg_integer()}
  def step_to(adapter, d, caller, step, {from, _} = row, to_alias, used, skip, context, p, s) do
    association = association(d, from, step)
    to = Check.leads_to(d, from, step)
    source = "#{table(adapter, d, to, association)} AS #{quote_ident(adapter, to_alias)}"
    on = on(adapter, d, association, row, {to, to_alias})

    {conds, p, s} =
      counted(adapter, d, caller, association, {to, to_alias}, used, skip, context, p, s)

    {source, on ++ conds, p, s}
  end

  @doc "The conditions of `step_to/11` without the keys, for a statement that joins by them."
  @spec counted(
          module(),
          map(),
          map(),
          map(),
          {String.t(), String.t()},
          [[String.t()]],
          [String.t()],
          map(),
          [term()],
          non_neg_integer()
        ) :: {[String.t()], [term()], non_neg_integer()}
  def counted(adapter, d, caller, association, {to, to_alias} = row, used, skip, context, p, s) do
    {limits, p} = limits(adapter, d, caller, to, to_alias, p)
    where = Map.get(association, "where")

    {where, p, s} =
      all_hold(adapter, d, caller, where, to, to_alias, [context: context], p, s + 1)

    {met, p, s} = meets(adapter, d, caller, used, row, skip, context, p, s)
    {limits ++ where ++ met, p, s}
  end

  defp needs_row?(association), do: association["join"] in ["inner", "right"]

  @doc "The rest of those of `used` that begin with `steps`."
  @spec below([[String.t()]], [String.t()]) :: [[String.t()]]
  def below(used, steps) do
    count = length(steps)

    for way <- used,
        Enum.take(way, count) == steps,
        rest = Enum.drop(way, count),
        rest != [],
        do: rest
  end

  defp joined(%{joined: joined}), do: joined
  defp joined(_way), do: nil

  # A comparison with an empty value never holds. So where one names an association, its row is
  # there anyway.
  defp sure_steps(filters, way) do
    filters |> Enum.filter(&compares?/1) |> filter_ways(way) |> Enum.map(&hd/1)
  end

  # Whether the filter never holds with an empty value. `not_in` of an empty list does, and only
  # the host knows a list of its own.
  defp compares?(["not_in", _field, values]),
    do: is_list(values) and values != [] and hd(values) != "context"

  defp compares?([op | _rest]), do: op not in ["and", "or", "not", "exists", "is_null"]
  defp compares?(_filter), do: false

  # In a lookup the row `alias_name` is the one that is offered, and it stands behind the
  # association `way.path` of the source. With `join` `inner` the source counts only with it.
  defp from_offered?(d, filters, way) do
    step = way.path |> String.split(".", trim: true) |> hd()

    needs_row?(association(d, "source", step)) and
      Enum.any?(filters, fn filter ->
        filter
        |> in_lists()
        |> Check.walk_filter(
          [],
          fn paths, field -> [field | paths] end,
          Check.fields_only(fn paths, field -> [field | paths] end),
          fn paths, path, _inner -> [path <> "." | paths] end
        )
        |> Enum.any?(&String.starts_with?(&1, way.path))
      end)
  end

  @doc """
  What the filters of a caller have to keep beyond those that stand beside them: what the
  `filters` that the domain requires say of an association with several rows holds for each row
  of it that an `exists` of the caller means. The `exists` of the domain only chooses rows.
  """
  @spec required([term()], [term()], String.t()) :: map()
  def required(filters, asked, root_alias) do
    asked = asked |> Enum.map(&in_lists/1) |> Check.apart()
    used = filter_ways(filters ++ asked)
    %{filters: filters, asked: asked, root: root_alias, rows: %{}, at: [], used: used}
  end

  @doc """
  The same for a lookup, whose statement has the row `{table, alias}` at the end of `steps` and
  none of the source. So `filters` are only those that speak of nothing but the rows there.
  """
  @spec required([term()], [term()], [String.t()], {String.t(), String.t()}) :: map()
  def required(filters, asked, [], {_table_id, alias_name}),
    do: required(filters, asked, alias_name)

  def required(filters, asked, steps, {table_id, alias_name}) do
    kept = required(filters, asked, alias_name)
    %{kept | at: steps, rows: %{steps => {table_id, alias_name, nil}}}
  end

  defp for_filter(%{required: %{at: [], asked: asked}} = way, filter),
    do: if(filter in asked, do: way, else: Map.delete(way, :required))

  defp for_filter(way, _filter), do: way

  # The required filters that speak of the rows at `steps`, which an `exists` of the caller has.
  defp keep_required(adapter, d, caller, required, steps, context, params, seq) do
    way = %{rows: required.rows, used: required.used}
    {root, filters} = {required.root, required.filters}
    hold_for(adapter, d, caller, filters, {"source", root}, steps, way, context, params, seq)
  end

  @doc """
  The conditions of those of `filters` that speak of several rows, where `way.rows` has the one
  that is meant. `steps` are the associations to look for.
  """
  @spec hold_for(
          module(),
          map(),
          map(),
          [term()],
          {String.t(), String.t()},
          [[String.t()]],
          map(),
          map(),
          [term()],
          non_neg_integer()
        ) :: {[String.t()], [term()], non_neg_integer()}
  def hold_for(adapter, d, caller, filters, {table_id, al}, steps, way, context, params, seq) do
    several = Enum.filter(steps, &several?(d, table_id, &1))

    filters =
      filters
      |> Enum.map(&in_lists/1)
      |> Check.apart()
      |> Enum.filter(&(several -- ways_to_rows(d, &1, table_id, @no_way) != several))

    way = @no_way |> Map.merge(way) |> Map.put(:joined, :all)
    opts = [way: way, context: context]
    all_hold(adapter, d, caller, filters, table_id, al, opts, params, seq)
  end

  defp several?(_d, _table_id, []), do: false

  defp several?(d, table_id, steps) do
    holder = Check.reach(d, table_id, steps |> Enum.drop(-1) |> Enum.join("."))
    association(d, holder, List.last(steps))["cardinality"] == "many"
  end

  # Whether the associations of `filters` have rows, one of each, for which all of them hold.
  # There may be none, unless a filter needs one: then its fields are empty, as in a join.
  defp some_row(adapter, d, caller, filters, table_id, alias_name, opts, params, seq) do
    way = Keyword.get(opts, :way, @no_way)
    context = Keyword.get(opts, :context, %{})
    bound = Map.get(way, :rows, %{})
    used = Map.get_lazy(way, :used, fn -> filter_ways(filters, way) end)
    asked = Enum.map(filters, &{&1, unbound(d, &1, table_id, way)})
    steps = asked |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort_by(&{length(&1), &1})
    sure = for {filter, ways} <- asked, compares?(filter), one <- ways, do: one

    {rows, from, joins, conds, params, seq} =
      Enum.reduce(steps, {bound, [], [], [], params, seq}, fn one,
                                                              {rows, from, joins, acc, p, s} ->
        {parent, parent_alias} =
          case Map.get(rows, Enum.drop(one, -1)) do
            nil -> {table_id, alias_name}
            {table, al, _present} -> {table, al}
          end

        to_alias = "__lr#{s + 1}"
        to = Check.leads_to(d, parent, List.last(one))
        skip = for way <- sure, Enum.drop(way, -1) == one, do: List.last(way)
        {step, row} = {List.last(one), {parent, parent_alias}}

        {source, own, p, s} =
          step_to(adapter, d, caller, step, row, to_alias, below(used, one), skip, context, p, s)

        # The keys of both are equal, so none of them is empty.
        key = association(d, parent, step) |> Map.get("on", %{}) |> Map.values() |> Enum.at(0)

        present =
          if one not in sure and key,
            do: qualified(adapter, to_alias, to_string(key)) <> " IS NOT NULL"

        rows = Map.put(rows, one, {to, to_alias, present})
        {kept, p, s} = kept_row(adapter, d, caller, way[:required], one, rows, context, p, s)
        own = own ++ kept

        if one in sure,
          do: {rows, from ++ [source], joins, acc ++ own, p, s},
          else: {rows, from, joins ++ [" LEFT JOIN #{source} ON " <> all_sql(own)], acc, p, s}
      end)

    from =
      if from == [],
        do: "(SELECT 1 AS #{quote_ident(adapter, "one")}) AS #{quote_ident(adapter, "__l0")}",
        else: Enum.join(from, " CROSS JOIN ")

    way = Map.merge(way, %{rows: rows, used: used, joined: :all})
    opts = Keyword.put(opts, :way, way)

    {held, params, seq} =
      all_hold(adapter, d, caller, filters, table_id, alias_name, opts, params, seq)

    {"EXISTS (SELECT 1 FROM #{from}#{joins} WHERE #{all_sql(conds ++ held)})", params, seq}
  end

  # Beside the required filters themselves one list says it. Inside an `exists` they are not there.
  defp kept_row(adapter, d, caller, %{at: [_ | _] = at} = required, one, rows, context, p, s) do
    there = for {steps, row} <- rows, into: required.rows, do: {at ++ steps, row}
    required = %{required | rows: there}
    keep_required(adapter, d, caller, required, [at ++ one], context, p, s)
  end

  defp kept_row(_adapter, _d, _caller, _required, _one, _rows, _context, p, s), do: {[], p, s}

  defp all_sql([]), do: "1=1"
  defp all_sql(conds), do: Enum.join(conds, " AND ")

  # The associations, each with the steps to it, of which a filter means one row, and which have
  # no row yet. Inside an `exists` the paths begin anew.
  defp unbound(d, filter, table_id, way),
    do: ways_to_rows(d, filter, table_id, way) -- Map.keys(Map.get(way, :rows, %{}))

  defp ways_to_rows(d, filter, table_id, way) do
    filter
    |> filter_fields()
    |> Enum.reject(&(&1 == way[:column]))
    |> Enum.flat_map(&(d |> many_way(table_id, from_here(&1, way)) |> beginnings()))
    |> Enum.uniq()
  end

  # `["and", F, F]` is taken for `["and", [F, F]]`.
  defp in_lists([op, [first | _] = filters])
       when op in ["and", "or"] and is_list(first),
       do: [op, Enum.map(filters, &in_lists/1)]

  defp in_lists([op, [_ | _] | _] = filter) when op in ["and", "or"],
    do: [op, filter |> tl() |> Enum.map(&in_lists/1)]

  defp in_lists(filter), do: filter

  defp from_here(field, way) do
    path = Map.get(way, :path) || ""
    if path == "", do: field, else: String.replace_prefix(field, path, "")
  end

  # The steps of `field` as far as the last association that may have several rows.
  defp many_way(d, table_id, field) do
    {_table, _steps, many} =
      field
      |> Check.way_to()
      |> String.split(".", trim: true)
      |> Enum.reduce({table_id, [], []}, fn step, {table, steps, many} ->
        steps = steps ++ [step]
        several? = association(d, table, step)["cardinality"] == "many"
        {Check.leads_to(d, table, step), steps, if(several?, do: steps, else: many)}
      end)

    many
  end

  @doc """
  Whether a query that shows `fields` has one value of `field` in each row: it shows a field of
  each association with several rows on the way.
  """
  @spec among_rows?(map(), String.t(), String.t(), [term()]) :: boolean()
  def among_rows?(d, table_id, field, fields) do
    steps = many_way(d, table_id, field)
    shown = fields |> Enum.filter(&is_binary/1) |> field_ways()
    steps == [] or Enum.any?(shown, &(Enum.take(&1, length(steps)) == steps))
  end

  defp beginnings(steps), do: for(count <- 1..length(steps)//1, do: Enum.take(steps, count))

  defp association(d, table_id, step) do
    d.tables
    |> Map.get(table_id, %{})
    |> Map.get("associations")
    |> Kernel.||(%{})
    |> Map.get(step) ||
      %{}
  end

  @doc """
  Compiles a Domain v3 filter AST node into `{sql, params, seq}` over `table_id`
  aliased as `alias_name`.

  Options:
  - `:way` - optional lookup way map `%{column: ..., path: ..., where: [...]}`, see `all_hold/9`
  - `:key_col` - primary key column name when `way.column` maps to `alias.key_col`
  - `:context` - optional map for `["context", name]` operands
  """
  @spec compile_filter(
          module(),
          map(),
          map(),
          term(),
          String.t(),
          String.t(),
          keyword(),
          [term()],
          non_neg_integer()
        ) :: {String.t(), [term()], non_neg_integer()}
  def compile_filter(adapter, d, caller, node, table_id, alias_name, opts, params, seq)
      when is_list(node) and length(node) >= 1 do
    way = Keyword.get(opts, :way, %{column: "", path: "", where: []})
    key_col = Keyword.get(opts, :key_col, "")
    context = Keyword.get(opts, :context, %{})
    op = Enum.at(node, 0)

    cond do
      op == "not" and ways_to_rows(d, node, table_id, way) != [] ->
        refuse!(:unsupported_feature, "a filter over several rows has no clear opposite")

      unbound(d, node, table_id, way) != [] ->
        some_row(adapter, d, caller, [node], table_id, alias_name, opts, params, seq)

      # Two comparisons, so an empty end leaves the answer to the other one.
      op == "between" and length(node) == 4 ->
        [_op, field, low, high] = node
        both = ["and", [["gte", field, low], ["lte", field, high]]]
        compile_filter(adapter, d, caller, both, table_id, alias_name, opts, params, seq)

      op in ["and", "or"] ->
        items =
          case node do
            [_, list] when is_list(list) ->
              if list == [] or is_list(hd(list)), do: list, else: Enum.drop(node, 1)

            _ ->
              Enum.drop(node, 1)
          end

        if items == [] do
          {if(op == "and", do: "1=1", else: "1=0"), params, seq}
        else
          {parts, params, seq} =
            Enum.reduce(items, {[], params, seq}, fn item, {acc, p, s} ->
              {sql, p2, s2} =
                compile_filter(adapter, d, caller, item, table_id, alias_name, opts, p, s)

              {acc ++ [sql], p2, s2}
            end)

          joiner = if op == "and", do: " AND ", else: " OR "
          {"(" <> Enum.join(parts, joiner) <> ")", params, seq}
        end

      op == "not" ->
        {inner_sql, params, seq} =
          compile_filter(
            adapter,
            d,
            caller,
            Enum.at(node, 1),
            table_id,
            alias_name,
            opts,
            params,
            seq
          )

        {"(NOT (#{inner_sql}))", params, seq}

      op == "exists" ->
        compile_exists_node(
          adapter,
          d,
          caller,
          node,
          table_id,
          alias_name,
          way,
          context,
          params,
          seq
        )

      true ->
        {lhs, bound, seq} =
          compile_field_ref(
            adapter,
            d,
            caller,
            to_string(Enum.at(node, 1)),
            table_id,
            alias_name,
            way,
            key_col,
            context,
            params,
            seq
          )

        # Nothing is compared with an empty list, so the values of the field have no place.
        params = if empty_list?(node, context), do: params, else: bound

        compile_predicate_op(
          adapter,
          d,
          caller,
          op,
          lhs,
          node,
          table_id,
          alias_name,
          way,
          key_col,
          context,
          params,
          seq
        )
    end
  end

  def compile_filter(_adapter, _d, _caller, node, _table_id, _alias_name, _opts, _params, _seq),
    do: refuse!(:unsupported_feature, "#{inspect(node)} is no filter")

  defp empty_list?(["in", _field, ["context", name]], context), do: handed!(context, name) == []
  defp empty_list?([op, _field, []], _context), do: op in ["in", "not_in"]
  defp empty_list?(_node, _context), do: false

  defp compile_predicate_op(
         adapter,
         _d,
         _caller,
         "is_null",
         lhs,
         _node,
         _tid,
         _al,
         _way,
         _kc,
         _ctx,
         params,
         seq
       ) do
    {"(#{with_type(adapter, lhs)} IS NULL)", params, seq}
  end

  defp compile_predicate_op(
         adapter,
         _d,
         _caller,
         "not_null",
         lhs,
         _node,
         _tid,
         _al,
         _way,
         _kc,
         _ctx,
         params,
         seq
       ) do
    {"(#{with_type(adapter, lhs)} IS NOT NULL)", params, seq}
  end

  defp compile_predicate_op(
         adapter,
         _d,
         _caller,
         op,
         lhs,
         node,
         _tid,
         _al,
         _way,
         _kc,
         ctx,
         params,
         seq
       )
       when op in ["in", "not_in"] do
    vals =
      case Enum.at(node, 2) do
        ["context", name] -> handed!(ctx, name)
        list -> list
      end

    if not is_list(vals) or Enum.any?(vals, &(is_list(&1) or (is_map(&1) and not is_struct(&1)))),
      do: refuse!(:unsupported_feature, "#{op} takes a list of values")

    if vals == [] do
      case node do
        ["not_in", _field, ["context", _name]] ->
          {"(#{with_type(adapter, lhs)} IS NOT NULL)", params, seq}

        [op | _] ->
          {if(op == "in", do: "(1=0)", else: "(1=1)"), params, seq}
      end
    else
      {phs, params} =
        Enum.reduce(vals, {[], params}, fn v, {acc, p} ->
          {ph, p2} = bind(adapter, v, p)
          {acc ++ [ph], p2}
        end)

      kw = if op == "in", do: "IN", else: "NOT IN"
      {"(#{lhs} #{kw} (" <> Enum.join(phs, ", ") <> "))", params, seq}
    end
  end

  defp compile_predicate_op(
         adapter,
         d,
         caller,
         op,
         lhs,
         node,
         table_id,
         alias_name,
         way,
         key_col,
         context,
         params,
         seq
       )
       when is_map_key(@cmp_ops, op) do
    sql_op = Map.fetch!(@cmp_ops, op)
    rhs_raw = Enum.at(node, 2)

    {rhs, params, seq} =
      case rhs_raw do
        ["field", fname] when is_binary(fname) ->
          compile_field_ref(
            adapter,
            d,
            caller,
            fname,
            table_id,
            alias_name,
            way,
            key_col,
            context,
            params,
            seq
          )

        ["context", cname] when is_binary(cname) ->
          {ph, p2} = bind(adapter, handed!(context, cname), params)
          {ph, p2, seq}

        [kind | _] ->
          refuse!(:unsupported_feature, "this function does not build a comparison with #{kind}")

        val ->
          {ph, p2} = bind(adapter, val, params)
          {ph, p2, seq}
      end

    {"(#{lhs} #{sql_op} #{rhs})", params, seq}
  end

  defp compile_predicate_op(
         adapter,
         _d,
         _caller,
         op,
         lhs,
         node,
         _tid,
         _al,
         _way,
         _kc,
         _ctx,
         params,
         seq
       )
       when op in [
              "text_contains_ci",
              "ilike",
              "like",
              "starts_with",
              "ends_with",
              "starts_with_ci",
              "ends_with_ci",
              "text_contains"
            ] do
    # A comparison with an empty value never holds.
    raw = Enum.at(node, 2)

    if raw != nil and not is_binary(raw),
      do: refuse!(:unsupported_feature, "#{op} takes a text")

    {pattern, ci?} = if raw == nil, do: {nil, false}, else: pattern(op, raw)
    {ph, params} = bind(adapter, pattern, params)

    sql =
      if ci? do
        like_ci(adapter, lhs, ph)
      else
        "(#{lhs} LIKE #{ph} ESCAPE '!')"
      end

    {sql, params, seq}
  end

  defp compile_predicate_op(
         _adapter,
         _d,
         _caller,
         op,
         _lhs,
         _node,
         _tid,
         _al,
         _way,
         _kc,
         _ctx,
         _params,
         _seq
       ) do
    refuse!(:unsupported_feature, "Unsupported v3 filter operator #{op}")
  end

  defp pattern("text_contains_ci", raw), do: {"%" <> escape_like(raw) <> "%", true}
  defp pattern("text_contains", raw), do: {"%" <> escape_like(raw) <> "%", false}
  defp pattern("starts_with_ci", raw), do: {escape_like(raw) <> "%", true}
  defp pattern("starts_with", raw), do: {escape_like(raw) <> "%", false}
  defp pattern("ends_with_ci", raw), do: {"%" <> escape_like(raw), true}
  defp pattern("ends_with", raw), do: {"%" <> escape_like(raw), false}
  defp pattern("ilike", raw), do: {raw, true}
  defp pattern("like", raw), do: {raw, false}

  # A value that the host gives for a limit of the domain. Without it nobody knows the limit.
  defp handed!(context, name) do
    case Map.fetch(context, name) do
      {:ok, value} when value != nil -> value
      _missing -> refuse!(:missing_context, "the host leaves out a value that the query needs")
    end
  end

  defp compile_exists_node(
         adapter,
         d,
         caller,
         node,
         table_id,
         alias_name,
         way,
         context,
         params,
         seq
       ) do
    epath = to_string(Enum.at(node, 1) || "")
    inner = if length(node) > 2, do: Enum.at(node, 2), else: nil
    way_path = Map.get(way, :path, "")
    rel = epath <> "."

    rel =
      if way_path != "" and String.starts_with?(rel, way_path) do
        String.replace_prefix(rel, way_path, "")
      else
        rel
      end
      |> String.trim_trailing(".")

    {guards, params, seq} =
      if way_path != "" do
        compile_way_guards(adapter, d, caller, table_id, alias_name, way, context, params, seq)
      else
        {[], params, seq}
      end

    empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: context]

    if epath == "", do: refuse!(:unsupported_feature, "exists names no association")

    if rel == "" do
      empty_opts =
        if way[:required],
          do: Keyword.put(empty_opts, :way, Map.put(@no_way, :required, way.required)),
          else: empty_opts

      {conds, params, seq} =
        if inner != nil do
          {held, p2, s2} =
            all_hold(
              adapter,
              d,
              caller,
              [inner],
              table_id,
              alias_name,
              empty_opts,
              params,
              seq
            )

          {guards ++ held, p2, s2}
        else
          {guards, params, seq}
        end

      sql = if conds == [], do: "(1=1)", else: "(" <> Enum.join(conds, " AND ") <> ")"
      {sql, params, seq}
    else
      steps = rel |> String.split(".") |> Enum.reject(&(&1 == ""))

      {ex_sql, params, seq} =
        compile_exists_chain(
          adapter,
          d,
          caller,
          table_id,
          alias_name,
          steps,
          inner,
          way[:required],
          context,
          params,
          seq
        )

      sql =
        if guards == [],
          do: ex_sql,
          else: "(" <> Enum.join(guards ++ [ex_sql], " AND ") <> ")"

      {sql, params, seq}
    end
  end

  defp compile_exists_chain(
         adapter,
         d,
         caller,
         cur_tbl,
         cur_alias,
         [step | rest],
         inner,
         required,
         context,
         params,
         seq
       ) do
    next_al = "__lx#{seq + 1}"
    next_tbl = Check.leads_to(d, cur_tbl, step)
    row = {cur_tbl, cur_alias}

    {source, conds, params, seq} =
      step_to(adapter, d, caller, step, row, next_al, [], [], context, params, seq + 1)

    required =
      with %{at: at, rows: rows} <- required do
        at = at ++ [step]
        %{required | at: at, rows: Map.put(rows, at, {next_tbl, next_al, nil})}
      end

    {tail, params, seq} =
      cond do
        rest != [] ->
          {sql, params, seq} =
            compile_exists_chain(
              adapter,
              d,
              caller,
              next_tbl,
              next_al,
              rest,
              inner,
              required,
              context,
              params,
              seq
            )

          {[sql], params, seq}

        inner != nil ->
          way = if required, do: Map.put(@no_way, :required, required), else: @no_way
          opts = [way: way, context: context]
          all_hold(adapter, d, caller, [inner], next_tbl, next_al, opts, params, seq)

        true ->
          {[], params, seq}
      end

    {kept, params, seq} =
      if rest == [] and required,
        do:
          keep_required(
            adapter,
            d,
            caller,
            required,
            Map.keys(required.rows),
            context,
            params,
            seq
          ),
        else: {[], params, seq}

    {"EXISTS (SELECT 1 FROM #{source} WHERE #{all_sql(conds ++ tail ++ kept)})", params, seq}
  end

  @doc "Compiles a field reference (including dotted 1-to-1 paths, computed predicates, and lookup way guards)."
  @spec compile_field_ref(
          module(),
          map(),
          map(),
          String.t(),
          String.t(),
          String.t(),
          map(),
          String.t(),
          map(),
          [term()],
          non_neg_integer()
        ) :: {String.t(), [term()], non_neg_integer()}
  def compile_field_ref(
        adapter,
        d,
        caller,
        fld,
        table_id,
        alias_name,
        way,
        key_col,
        context,
        params,
        seq
      ) do
    way_col = Map.get(way, :column, "")
    way_path = Map.get(way, :path, "")

    if way_col != "" and fld == way_col do
      {qualified(adapter, alias_name, key_col), params, seq}
    else
      rel =
        if way_path != "" and String.starts_with?(fld, way_path) do
          String.replace_prefix(fld, way_path, "")
        else
          fld
        end

      {way_guards, params, seq} =
        if way_path != "" do
          compile_way_guards(adapter, d, caller, table_id, alias_name, way, context, params, seq)
        else
          {[], params, seq}
        end

      {rel, table_id, alias_name, present, taken} = in_row(way, rel, table_id, alias_name)

      if many_way(d, table_id, rel) != [],
        do: refuse!(:unsupported_feature, "#{fld} may have several values, and here stands one")

      if not String.contains?(rel, ".") do
        cmeta = d.tables |> Map.get(table_id, %{}) |> Map.get("columns", %{}) |> Map.get(rel)

        {col_sql, params, seq} =
          if is_map(cmeta) and is_map(Map.get(cmeta, "computed")) do
            compile_computed_column(
              adapter,
              d,
              caller,
              cmeta["computed"],
              table_id,
              alias_name,
              context,
              params,
              seq
            )
          else
            {qualified(adapter, alias_name, rel), params, seq}
          end

        # Without a row its fields are empty, also those that are computed.
        computed? = is_map(cmeta) and is_map(Map.get(cmeta, "computed"))
        guards = way_guards ++ if(computed? and present, do: [present], else: [])

        sql =
          if guards == [] do
            col_sql
          else
            "(CASE WHEN (" <> Enum.join(guards, " AND ") <> ") THEN #{col_sql} ELSE NULL END)"
          end

        {sql, params, seq}
      else
        parts = String.split(rel, ".")
        leaf = List.last(parts)
        hops = Enum.slice(parts, 0..-2//1)
        used = Map.get(way, :used, [])

        {from_parts, where_parts, cur_tbl, cur_alias, _taken, params, seq} =
          Enum.reduce(
            hops,
            {[], way_guards, table_id, alias_name, taken, params, seq},
            fn step, {from, conds, table, al, taken, p, s} ->
              next_al = "__ls#{s + 1}"
              taken = taken ++ [step]
              next = hops |> Enum.drop(length(from) + 1) |> Enum.take(1)
              below = below(used, taken)

              {source, own, p, s} =
                step_to(
                  adapter,
                  d,
                  caller,
                  step,
                  {table, al},
                  next_al,
                  below,
                  next,
                  context,
                  p,
                  s + 1
                )

              to = Check.leads_to(d, table, step)

              if from == [],
                do: {[source], conds ++ own, to, next_al, taken, p, s},
                else:
                  {from ++ ["INNER JOIN #{source} ON " <> all_sql(own)], conds, to, next_al,
                   taken, p, s}
            end
          )

        {leaf_sql, params, seq} =
          compile_field_ref(
            adapter,
            d,
            caller,
            leaf,
            cur_tbl,
            cur_alias,
            %{column: "", path: "", where: []},
            "",
            context,
            params,
            seq
          )

        sub =
          "SELECT #{leaf_sql} FROM " <>
            Enum.join(from_parts, " ") <>
            if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
            " LIMIT 1"

        {"(#{sub})", params, seq}
      end
    end
  end

  defp compile_computed_column(
         adapter,
         d,
         caller,
         %{"kind" => "predicate", "expression" => expr},
         table_id,
         alias_name,
         context,
         params,
         seq
       ) do
    empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: context]

    {pred, params, seq} =
      compile_filter(adapter, d, caller, expr, table_id, alias_name, empty_opts, params, seq)

    {"(#{pred})", params, seq}
  end

  defp compile_computed_column(
         adapter,
         d,
         caller,
         %{"kind" => "expression", "expression" => expr},
         table_id,
         alias_name,
         context,
         params,
         seq
       ) do
    compile_value_expr(adapter, d, caller, expr, table_id, alias_name, context, params, seq)
  end

  defp compile_computed_column(
         _adapter,
         _d,
         _caller,
         computed,
         _table_id,
         _alias_name,
         _context,
         _params,
         _seq
       ) do
    refuse!(:unsupported_feature, "this function computes no #{computed["kind"]}")
  end

  defp compile_value_expr(
         adapter,
         _d,
         _caller,
         ["literal", val | kind],
         _tid,
         _al,
         _ctx,
         params,
         seq
       ) do
    {mark, params} = bind(adapter, val, params)
    {typed(adapter, mark, val, List.first(kind)), params, seq}
  end

  defp compile_value_expr(
         adapter,
         d,
         caller,
         ["field", path],
         table_id,
         alias_name,
         context,
         params,
         seq
       ) do
    compile_field_ref(
      adapter,
      d,
      caller,
      path,
      table_id,
      alias_name,
      %{column: "", path: "", where: []},
      "",
      context,
      params,
      seq
    )
  end

  defp compile_value_expr(
         adapter,
         d,
         caller,
         ["lower", arg],
         table_id,
         alias_name,
         context,
         params,
         seq
       ) do
    {inner, params, seq} =
      compile_value_expr(adapter, d, caller, arg, table_id, alias_name, context, params, seq)

    {"LOWER(#{inner})", params, seq}
  end

  defp compile_value_expr(
         adapter,
         d,
         caller,
         ["upper", arg],
         table_id,
         alias_name,
         context,
         params,
         seq
       ) do
    {inner, params, seq} =
      compile_value_expr(adapter, d, caller, arg, table_id, alias_name, context, params, seq)

    {"UPPER(#{inner})", params, seq}
  end

  defp compile_value_expr(
         adapter,
         d,
         caller,
         ["concat" | args],
         table_id,
         alias_name,
         context,
         params,
         seq
       ) do
    {parts, params, seq} =
      Enum.reduce(args, {[], params, seq}, fn arg, {acc, p, s} ->
        {sql, p2, s2} =
          compile_value_expr(adapter, d, caller, arg, table_id, alias_name, context, p, s)

        {acc ++ [sql], p2, s2}
      end)

    {"(" <> Enum.join(parts, " || ") <> ")", params, seq}
  end

  defp compile_value_expr(
         adapter,
         d,
         caller,
         ["round", val_arg, places],
         table_id,
         alias_name,
         context,
         params,
         seq
       )
       when is_integer(places) do
    {val_sql, params, seq} =
      compile_value_expr(adapter, d, caller, val_arg, table_id, alias_name, context, params, seq)

    {"ROUND((#{val_sql}), #{places})", params, seq}
  end

  defp compile_value_expr(
         adapter,
         d,
         caller,
         [arith | args],
         table_id,
         alias_name,
         context,
         params,
         seq
       )
       when arith in ["add", "subtract", "multiply", "divide"] do
    op = %{"add" => " + ", "subtract" => " - ", "multiply" => " * ", "divide" => " / "}[arith]

    {parts, params, seq} =
      Enum.reduce(args, {[], params, seq}, fn arg, {acc, p, s} ->
        {sql, p2, s2} =
          compile_value_expr(adapter, d, caller, arg, table_id, alias_name, context, p, s)

        {acc ++ [sql], p2, s2}
      end)

    {"(" <> Enum.join(parts, op) <> ")", params, seq}
  end

  defp compile_value_expr(
         adapter,
         d,
         caller,
         ["case" | branches],
         table_id,
         alias_name,
         context,
         params,
         seq
       ) do
    empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: context]

    {parts, params, seq} =
      Enum.reduce(branches, {[], params, seq}, fn [cond_part, val_part], {acc, p, s} ->
        if cond_part == "else" do
          {vsql, p2, s2} =
            compile_value_expr(adapter, d, caller, val_part, table_id, alias_name, context, p, s)

          {acc ++ ["ELSE #{vsql}"], p2, s2}
        else
          {csql, p2, s2} =
            compile_filter(adapter, d, caller, cond_part, table_id, alias_name, empty_opts, p, s)

          {vsql, p3, s3} =
            compile_value_expr(
              adapter,
              d,
              caller,
              val_part,
              table_id,
              alias_name,
              context,
              p2,
              s2
            )

          {acc ++ ["WHEN (#{csql}) THEN #{vsql}"], p3, s3}
        end
      end)

    {"(CASE " <> Enum.join(parts, " ") <> " END)", params, seq}
  end

  defp compile_value_expr(_adapter, _d, _caller, other, _tid, _al, _ctx, _params, _seq),
    do: refuse!(:unsupported_feature, "this function does not compute #{inspect(other)}")

  @doc """
  `sql` for a place that takes a value of every type. PostgreSQL has to know the type of a
  parameter there, and one that says none, see `typed/4`, is text.
  """
  @spec with_type(module(), String.t()) :: String.t()
  def with_type(adapter, sql) do
    if postgres?(adapter) and sql =~ ~r/\A\$\d+\z/, do: "CAST(#{sql} AS text)", else: sql
  end

  # PostgreSQL takes the type of a parameter from what stands around it, and for text if that says
  # nothing. So a number or a boolean says its type, which is that of a constant in a statement.
  # A value that the domain gives a type has that one, and `"0.5"` is the text of a number then.
  defp typed(adapter, mark, value, kind) do
    declared = @constant_types[kind]

    cond do
      not postgres?(adapter) or value == nil -> mark
      declared && is_binary(value) -> "CAST(CAST(#{mark} AS text) AS #{declared})"
      declared -> "CAST(#{mark} AS #{declared})"
      type = constant_type(value) -> "CAST(#{mark} AS #{type})"
      true -> mark
    end
  end

  defp constant_type(value) when is_boolean(value), do: "boolean"

  defp constant_type(value) when is_integer(value),
    do: if(value in -2_147_483_648..2_147_483_647, do: "integer", else: "bigint")

  defp constant_type(_value), do: nil

  defp compile_way_guards(adapter, d, caller, table_id, alias_name, way, context, params, seq) do
    {where, used} = {Map.get(way, :where), Map.get(way, :used, [])}
    opts = [context: context]

    {where, params, seq} =
      all_hold(adapter, d, caller, where, table_id, alias_name, opts, params, seq)

    {met, params, seq} =
      meets(adapter, d, caller, used, {table_id, alias_name}, [], context, params, seq)

    {where ++ met, params, seq}
  end

  # The row that the statement has for an association on the way of a field, as
  # `{rest of the field, table, alias, present, steps}`.
  defp in_row(way, field, table_id, alias_name) do
    rows = Map.get(way, :rows, %{})
    steps = field |> Check.way_to() |> String.split(".", trim: true)
    found = steps |> beginnings() |> Enum.reverse() |> Enum.find([], &is_map_key(rows, &1))
    {to, to_alias, present} = Map.get(rows, found, {table_id, alias_name, nil})
    rest = field |> String.split(".") |> Enum.drop(length(found)) |> Enum.join(".")
    {rest, to, to_alias, present, found}
  end

  defp postgres?(adapter) do
    function_exported?(adapter, :name, 0) and adapter.name() == :postgresql
  end
end
