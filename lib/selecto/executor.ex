defmodule Selecto.Executor do
  @moduledoc false

  alias Selecto.Builder.CteSql
  alias Selecto.Builder.GeneratedName
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.RawCte
  alias Selecto.Builder.Sql
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Configuration.Provider
  alias Selecto.Domain.Relations
  alias Selecto.Output.Formats
  alias Selecto.Performance.ComplexityAnalyzer
  alias Selecto.Performance.ComplexityWarnings
  alias Selecto.Performance.Hooks
  alias Selecto.QueryMembers.Data
  alias Selecto.Runtime.Connections

  require Logger

  @query_execution_event [:selecto, :query, :execution]
  @max_filter_nodes 50_000

  # The names the statement compiled before prepare_read/1 names (see
  # put_emitted_names/1); kept in the query only while it prepares.
  @emitted_names :selecto_emitted_names
  @read_queries :selecto_read_queries

  @doc """
  Execute a query and return results with standardized error handling.

  ## Parameters

  - `selecto` - The Selecto struct containing connection and query info
  - `opts` - Execution options (currently unused but reserved for future use)

  ## Returns

  - `{:ok, {rows, columns, aliases}}` - Successful execution with results
  - `{:error, %Selecto.Error{}}` - Execution failure with detailed error

  ## Examples

      case Selecto.Executor.execute(selecto) do
        {:ok, {rows, columns, aliases}} ->
          # Process successful results
          handle_results(rows, columns, aliases)
        {:error, error} ->
          # Handle database error
          Logger.error("Query failed: \#{inspect(error)}")
      end
  """
  @spec execute(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          Selecto.Types.safe_execute_result()
  def execute(selecto, opts \\ []) do
    Selecto.Telemetry.operation(:execute, selecto, fn ->
      typed(fn ->
        Selecto.ReadClock.with_query_read(selecto, opts, fn prepared ->
          do_execute(prepared, opts)
        end)
      end)
    end)
  end

  # A compile refusal (Selecto.Builder.ScopeRefusal: a nested fragment's
  # placeholders ambiguous or miscounted, a scope compare that cannot be made
  # exact) raised from any execute entry point comes back as a typed error,
  # as each entry point's spec promises.
  defp typed(fun) do
    fun.()
  rescue
    refusal in Selecto.Builder.ScopeRefusal -> {:error, Selecto.Error.from_reason(refusal)}
  end

  defp do_execute(%Selecto{provider: provider} = selecto, opts) when not is_nil(provider) do
    Provider.invoke(selecto, :execute, [opts])
  end

  defp do_execute(selecto, opts),
    do: within_public_limit(selecto, opts, &do_execute_limited(selecto, &1))

  defp do_execute_limited(selecto, opts) do
    selecto = Selecto.ReadClock.resolve(selecto, opts[:clock])

    # Transaction reads must neither consume committed snapshots from the shared
    # cache nor publish rows that can still be rolled back. A read with no zone
    # set can hold values of its session's zone (an instant cast to text), which
    # the cache key does not name, whether or not it sampled that zone.
    opts =
      if opts[:cache] &&
           (Selecto.ReadClock.unresolved?(selecto) or Selecto.Transaction.active?(selecto)),
         do: Keyword.put(opts, :cache, false),
         else: opts

    query_telemetry? = Selecto.Telemetry.has_prefix_handlers?([:selecto, :query])
    start_time = System.monotonic_time(:millisecond)
    query_id = if query_telemetry?, do: query_id(), else: nil

    with {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
         :ok <- Selecto.Tenant.Prefix.execution(selecto, opts),
         :ok <- Selecto.Tenant.validate_scope(selecto, opts),
         {:ok, selecto, compile} <- prepare_read(selecto, execution_compile?(opts), false) do
      try do
        execute_safe(selecto, opts, query_id, start_time, compile)
      rescue
        refusal in Selecto.Builder.ScopeRefusal -> {:error, Selecto.Error.from_reason(refusal)}
      end
    else
      {:error, %Selecto.Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        {:error, Selecto.Error.from_reason(reason)}
    end
  end

  @doc false
  # Every statement Selecto's executor runs (execute, count, projection sum,
  # stream) reaches the adapter with `selecto_read: true`, so an adapter can
  # guard Selecto's own reads (the PostgreSQL session checks, items 56 and
  # 61; MySQL-family temporary shadows) without guarding SQL the host runs
  # through the same adapter.
  def selecto_read?(opts) when is_list(opts), do: Keyword.get(opts, :selecto_read) == true
  def selecto_read?(_opts), do: false

  # The adapter options of a Selecto read: the read mark, and the
  # schema-qualified relation names an adapter resolved in prepare_read/2
  # (PostgreSQL).
  defp read_opts(selecto, opts) do
    raw? = raw_sql?(selecto)
    set = Map.get(selecto, :set) || %{}

    opts =
      opts
      |> maybe_delete_key(:prefix)
      |> Keyword.put(:selecto_read, true)
      |> put_declared_functions(declared_functions(selecto))
      |> put_raw_mark(raw?)

    opts =
      if match?(
           %{runtime: %{metadata: %{read_clock_owned: val}}} when val not in [nil, false],
           selecto
         ),
         do: Keyword.put(opts, :selecto_read_clock_owned, true),
         else: maybe_delete_key(opts, :selecto_read_clock_owned)

    opts =
      case Map.get(set, :read_checkout_timeout) do
        nil -> maybe_delete_key(opts, :selecto_checkout_timeout)
        timeout -> Keyword.put(opts, :selecto_checkout_timeout, timeout)
      end

    case Map.get(set, :qualified_relations) do
      relations when is_map(relations) and map_size(relations) > 0 ->
        Keyword.put(opts, :selecto_qualified_relations, relations)

      _ ->
        opts
    end
  end

  defp maybe_delete_key(opts, key) do
    if Keyword.has_key?(opts, key), do: Keyword.delete(opts, key), else: opts
  end

  # An adapter treats a statement as Selecto's own only with this stamp: text
  # is hand-built unless the compile proved otherwise.
  defp put_raw_mark(opts, true) do
    opts |> maybe_delete_key(:selecto_generated) |> Keyword.put(:selecto_raw_sql, true)
  end

  defp put_raw_mark(opts, false) do
    opts |> maybe_delete_key(:selecto_raw_sql) |> Keyword.put(:selecto_generated, true)
  end

  # prepare_read/1 records it; a read that skipped it compiles to find out.
  defp raw_sql?(selecto) do
    case selecto |> Map.get(:set) |> Kernel.||(%{}) |> Map.fetch(:raw_sql_compiled) do
      {:ok, marked?} -> marked?
      :error -> selecto |> compile_provenance() |> elem(0)
    end
  end

  defp compile_provenance(selecto), do: selecto |> compile_read(false) |> provenance(selecto)

  # What a compile of `selecto` says about its text (Selecto.Builder.Provenance).
  # A statement that cannot compile counts as marked; its compile raises where
  # it always did.
  defp provenance({:ok, _compiled, _joins, marked?, nodes}, selecto) do
    {marked? or Provenance.config_text?(selecto), nodes}
  rescue
    _exception -> {true, 0}
  end

  defp provenance({:raised, _exception, _stacktrace}, _selecto), do: {true, 0}

  defp put_declared_functions(opts, []), do: maybe_delete_key(opts, :selecto_declared_functions)

  defp put_declared_functions(opts, functions),
    do: Keyword.put(opts, :selecto_declared_functions, functions)

  # The sql_names of the functions the domain declares (UDFs).
  defp declared_functions(%{config: config, domain: domain})
       when is_map(config) and is_map(domain) do
    case Map.get(config, :functions) || Map.get(domain, :functions) do
      functions when is_map(functions) and map_size(functions) > 0 ->
        extract_declared_functions(functions)

      _ ->
        []
    end
  end

  defp declared_functions(selecto) do
    case Selecto.UDF.functions(selecto) do
      functions when is_map(functions) and map_size(functions) > 0 ->
        extract_declared_functions(functions)

      _ ->
        []
    end
  end

  defp extract_declared_functions(functions) do
    functions
    |> Enum.flat_map(fn
      {_id, %{} = spec} -> List.wrap(Map.get(spec, :sql_name) || Map.get(spec, "sql_name"))
      _other -> []
    end)
    |> Enum.map(&to_string/1)
  end

  @doc false
  # A read's statement as it would execute: the adapter's prepare_read/2
  # applied, compiled, with the options the adapter's read path takes. For
  # entry points that run the statement another way (EXPLAIN).
  def read_statement(selecto, to_sql_opts, opts \\ []) do
    with {:ok, selecto, opts} <- read_context(selecto, opts) do
      {sql, params} = Selecto.to_sql(selecto, to_sql_opts)
      {:ok, sql, params, opts}
    end
  rescue
    refusal in Selecto.Builder.ScopeRefusal -> {:error, Selecto.Error.from_reason(refusal)}
  end

  @doc false
  # The query as prepare_read/2 leaves it, and the adapter options of a read
  # over it: for a caller that wraps the compiled statement (a count), then
  # runs it through the adapter's guarded read path.
  def read_context(selecto, opts \\ []) do
    with {:ok, selecto} <- Selecto.ReadClock.prepare(selecto, opts),
         :ok <- Selecto.Tenant.Prefix.execution(selecto, opts),
         {:ok, selecto} <- prepare_read(selecto) do
      {:ok, selecto, read_opts(selecto, opts)}
    end
  end

  @doc false
  # Every relation a read names: its domains' source and schema tables and
  # association bridges, the tables its ad-hoc joins name, across every query
  # the statement compiles, each without the names a CTE or VALUES list makes
  # visible at its own position (read_scopes/1).
  def domain_relations(selecto) do
    selecto
    |> read_scopes()
    |> Enum.flat_map(&scope_relations/1)
    |> Enum.uniq()
  end

  @doc false
  # The relations one query names itself, before the names visible at its
  # position are taken out: its domain's tables, those its joins generate, its
  # ad-hoc sources.
  def own_relations(query) do
    Relations.tables(query) ++
      generated_relations(query) ++ declared_sources(query) ++ dynamic_sources(query)
  end

  @doc false
  # The relations an adapter resolves for one read_scopes/1 entry: its own,
  # without a root read as a list (list_root/1) and the ad-hoc join sources
  # that name a visible list. prepare_read/1 refuses a statement where a name
  # it defines is any other relation it reads (read_relations/1), so nothing
  # else is left out here.
  def scope_relations(%{set_result: true}), do: []

  def scope_relations(%{query: query, visible: visible} = scope) do
    (List.delete(Relations.tables(query), list_root(scope)) ++
       Enum.reject(dynamic_sources(query), &(&1 in visible)) ++
       declared_sources(query) ++ generated_relations(query))
    |> Enum.filter(&emitted?(&1, Map.get(scope, :emitted, :all)))
  end

  @doc false
  # The queries one statement compiles, in read_scopes/1's order.
  def read_queries(%{set: %{@read_queries => queries}}) when is_list(queries), do: queries

  def read_queries(selecto),
    do: selecto |> scopes([], [], [], [], :query, []) |> Enum.map(& &1.query)

  @doc false
  # One entry per query the statement compiles: the read, its set operands, the
  # query each subquery join carries, and the queries its CTEs and LATERAL joins
  # build, with theirs. Each entry carries the names a CTE or VALUES list makes
  # visible at the query's own position (they hide a table of that name): its
  # own and its enclosing queries'; in a non-recursive WITH, a body sees only the
  # CTEs before it. It also carries the queries that enclose it, nearest first.
  # Set operation members and a retargeted query's origin are siblings, and
  # enclose nothing of each other. A builder that raises adds nothing here:
  # compiling raises too.
  #
  # A retargeted query's origin compiles inside the target's WHERE, under the
  # target's WITH: it is nested in the target. A name the target defines that
  # the origin's tables also name is listed as `forbidden`: the origin would
  # read the target's list for its own table (prepare_read/1 refuses it). Each
  # entry's `roots` are the queries whose declared `source_schema` its tables
  # take, nearest first: its own, then a retarget origin's (a target
  # declaring none takes its origin's), then its enclosing queries'.
  #
  # Each entry also carries its `kind` (:query, :member, :origin, :nested,
  # :cte_body, :recursive_part) and `outer`, the names visible from enclosing
  # queries where it sits.
  def read_scopes(selecto) do
    emitted = emitted_names(selecto)

    selecto
    |> scopes([], [], [], [], :query, [])
    |> Enum.map(&Map.put(&1, :emitted, emitted))
  end

  # A query the statement compiles is written in the statement's dialect: one
  # carried without an adapter (a subquery join's query, a set member) takes
  # its nearest enclosing query's.
  defp adopt_adapter(%{} = query, %{} = outer) do
    case {Map.get(query, :adapter), Map.get(outer, :adapter)} do
      {nil, adapter} when not is_nil(adapter) -> Map.put(query, :adapter, adapter)
      _ -> query
    end
  end

  defp adopt_adapter(query, _outer), do: query

  # A set operation's result is its left member plus the operations: each
  # member compiles on its own, with its own WITH (parenthesized, or a derived
  # table on SQLite), so the result defines and reads nothing of its own; its
  # members are listed. Each entry's `path` names the set members it sits in:
  # two lists in different members are private to each (cte_name_redefined
  # compares only lists whose paths are nested, prefix-wise).
  defp scopes(query, visible, enclosing, outer_roots, forbidden, kind, path) do
    query = adopt_adapter(query, List.first(enclosing))

    case set_operation_members(query) do
      [] ->
        query_scopes(query, visible, enclosing, outer_roots, forbidden, kind, path)

      members ->
        token = make_ref()

        siblings =
          members
          |> Enum.with_index()
          |> Enum.flat_map(fn {member, index} ->
            member
            |> adopt_adapter(query)
            |> scopes(visible, enclosing, outer_roots, [], :member, path ++ [{token, index}])
          end)

        [
          %{
            query: query,
            kind: kind,
            outer: visible,
            visible: visible,
            enclosing: enclosing,
            roots: [query | outer_roots],
            forbidden: forbidden,
            path: path,
            set_result: true
          }
          | siblings
        ]
    end
  end

  defp query_scopes(query, visible, enclosing, outer_roots, forbidden, kind, path) do
    set = Map.get(query, :set) || %{}
    ctes = List.wrap(Map.get(set, :ctes))
    own = statement_names(query)
    main = visible ++ own
    inside = [query | enclosing]
    roots = [query | origin_chain(query)] ++ outer_roots

    origins =
      query
      |> retarget_origins()
      |> Enum.flat_map(&scopes(&1, main, inside, roots, own, :origin, path))

    joined = subquery_reads(query) ++ lateral_reads(query)

    nested =
      Enum.flat_map(joined, &scopes(&1, main, inside, roots, [], :nested, path)) ++
        (query
         |> embedded_queries()
         |> Enum.reject(&(&1 in joined))
         |> Enum.flat_map(fn embedded ->
           [entry | rest] = scopes(embedded, main, inside, roots, [], :nested, path)
           [Map.put(entry, :embedded, true) | rest]
         end))

    # VALUES lists and join-generated CTEs are emitted before the user CTEs,
    # and the user CTEs in dependency order (Selecto.Builder.Sql.visible_ctes/2).
    bodies =
      if ctes == [] do
        []
      else
        before_user = visible ++ values_names(query) ++ generated_cte_names(query)

        Enum.flat_map(ctes, fn spec ->
          before = Sql.visible_ctes(query, spec)
          recursive_part? = match?(%{type: :recursive}, spec)
          # A recursive CTE's own name is visible to its recursive query.
          own_name = if recursive_part?, do: cte_names([spec]), else: []
          seen = before_user ++ cte_names(before) ++ own_name
          part = if recursive_part?, do: :recursive_part, else: :cte_body

          spec
          |> cte_queries()
          |> Enum.map(&Sql.own_ctes(&1, Sql.carried_ctes(query, spec)))
          |> Enum.flat_map(fn body ->
            [entry | rest] = scopes(body, seen, inside, roots, [], part, path)
            [Map.put(entry, :cte_spec, spec) | rest]
          end)
        end)
      end

    [
      %{
        query: query,
        kind: kind,
        outer: visible,
        visible: main,
        enclosing: enclosing,
        roots: roots,
        forbidden: forbidden,
        path: path
      }
      | origins ++ nested ++ bodies
    ]
  end

  # The queries a filter, a selection or any other part of a query embeds and
  # compiles inside it (`{:exists, query}`, `{field, {:subquery, :in, query}}`,
  # `{field, op, {:subquery, :any, query}}`, a scope or HAVING filter, a
  # select expression): every %Selecto{} in its set that read_scopes/1 does not
  # already list (set members, a retarget origin,
  # subquery and LATERAL joins, CTE bodies).
  defp embedded_queries(query) do
    case Map.get(query, :set) do
      %{} = set ->
        # Only the query's own set: a domain or configuration may hold queries
        # (query members) the query does not use.
        set
        |> Enum.reduce([], fn
          {key, _val}, acc
          when key in [:set_operations, :retarget_state, :ctes, :lateral_joins] ->
            acc

          {:dynamic_joins, joins}, acc when is_map(joins) ->
            Enum.reduce(joins, acc, fn {_id, join}, inner_acc ->
              find_dynamic_join_queries(join, inner_acc)
            end)

          {_key, value}, acc ->
            find_queries(value, acc)
        end)
        |> case do
          [] -> []
          found -> found |> Enum.reverse() |> Enum.uniq()
        end

      _ ->
        []
    end
  end

  defp find_dynamic_join_queries(%{} = join, acc) when not is_struct(join) do
    Enum.reduce(join, acc, fn
      {key, _val}, inner_acc when key in [:subquery_read, :subquery_query] -> inner_acc
      {_key, value}, inner_acc -> find_queries(value, inner_acc)
    end)
  end

  defp find_dynamic_join_queries(join, acc), do: find_queries(join, acc)

  defp find_queries(%Selecto{} = query, acc), do: [query | acc]

  defp find_queries(value, acc) when is_binary(value) or is_atom(value) or is_number(value),
    do: acc

  defp find_queries([], acc), do: acc

  # A CASE, window, pivot, JSON or array spec, or any other struct a builder
  # compiles, may carry a query of its own.
  defp find_queries(%_{} = struct, acc), do: struct |> Map.from_struct() |> find_queries(acc)

  defp find_queries(%{} = map, acc) when map_size(map) == 0, do: acc

  defp find_queries(%{} = map, acc) when not is_struct(map),
    do: Enum.reduce(map, acc, fn {_key, value}, acc -> find_queries(value, acc) end)

  defp find_queries(list, acc) when is_list(list), do: Enum.reduce(list, acc, &find_queries/2)

  defp find_queries({a, b}, acc), do: find_queries(b, find_queries(a, acc))
  defp find_queries({a, b, c}, acc), do: find_queries(c, find_queries(b, find_queries(a, acc)))

  defp find_queries(tuple, acc) when is_tuple(tuple),
    do: find_tuple_queries(tuple, tuple_size(tuple) - 1, acc)

  defp find_queries(_value, acc), do: acc

  defp find_tuple_queries(_tuple, index, acc) when index < 0, do: acc

  defp find_tuple_queries(tuple, index, acc) do
    find_tuple_queries(tuple, index - 1, find_queries(elem(tuple, index), acc))
  end

  @doc false
  # The names a CTE body defines for itself (its own CTEs and VALUES lists).
  def defined_names(query), do: statement_names(query) -- generated_cte_names(query)

  defp set_operation_members(query) do
    case Selecto.Builder.SetOperations.latest(query) do
      nil -> []
      operation -> [operation.left_query, operation.right_query]
    end
  end

  defp retarget_origins(query) do
    case (Map.get(query, :set) || %{}) |> Map.get(:retarget_state) do
      %{origin: %{} = origin} -> [origin]
      _ -> []
    end
  end

  defp origin_chain(query) do
    Enum.flat_map(retarget_origins(query), &[&1 | origin_chain(&1)])
  end

  defp subquery_reads(query) do
    query
    |> dynamic_joins()
    |> Enum.flat_map(fn
      {_id, %{subquery_query: %{} = subquery}} -> [subquery]
      {_id, %{subquery_read: %{} = subquery}} -> [subquery]
      _join -> []
    end)
  end

  defp lateral_reads(query) do
    set = Map.get(query, :set) || %{}
    Enum.flat_map(List.wrap(Map.get(set, :lateral_joins)), &lateral_query(&1, query))
  end

  defp cte_names(specs, dialect \\ :any), do: Enum.flat_map(specs, &list_name(&1, dialect))

  @doc false
  # A CTE spec's name; every name a raw CTE's text (`{:raw_cte, sql, params}`,
  # the host's own) defines as `dialect` lexes it (Selecto.Builder.RawCte);
  # [] for raw text that does not parse, which prepare_read/1 refuses
  # (`raw_cte_unparsed`).
  def list_name(spec, dialect \\ :any)
  def list_name(%{name: name}, _dialect) when not is_nil(name), do: [to_string(name)]

  def list_name({tag, sql, _params}, dialect) when tag in [:raw_cte, :raw_recursive_cte] do
    case RawCte.names(sql, dialect) do
      {:ok, names} -> names
      :error -> []
    end
  end

  def list_name(_spec, _dialect), do: []

  @doc false
  # The dialect raw CTE text of `query` is read in: its adapter's name.
  def dialect(query) do
    case Selecto.AdapterSupport.adapter_name(Map.get(query, :adapter)) do
      name when name in [:postgresql, :mysql, :mariadb, :sqlite, :duckdb] -> name
      _other -> :any
    end
  end

  @doc false
  # The queries of one CTE: its body, or both halves of a recursive one.
  def cte_bodies(spec), do: cte_queries(spec)

  defp cte_queries(%{type: :recursive, name: name, base_query: base, recursive_query: step})
       when is_function(base, 0) and is_function(step, 1) do
    reference = CteSql.create_cte_reference(to_string(name))
    built([fn -> base.() end, fn -> step.(reference) end])
  end

  defp cte_queries(%{query_builder: builder}) when is_function(builder, 0), do: built([builder])
  defp cte_queries(_spec), do: []

  defp lateral_query(%{subquery_builder: builder}, query) when is_function(builder, 1),
    do: built([fn -> builder.(query) end])

  defp lateral_query(_spec, _query), do: []

  defp built(builders) do
    Enum.flat_map(builders, fn builder ->
      try do
        case Selecto.ReadClock.builder(builder) do
          %{domain: domain} = inner when is_map(domain) -> [inner]
          _other -> []
        end
      rescue
        _exception -> []
      end
    end)
  end

  @doc false
  # The tables `Selecto.join/3` names with `source:`. A CTE or VALUES list the
  # statement defines is no table: the statement's own name shadows one.
  def dynamic_sources(selecto) do
    local = statement_names(selecto)

    selecto
    |> dynamic_joins()
    |> Enum.flat_map(fn
      {_id, %{join_type: :custom, source_kind: :cte}} ->
        []

      {_id, %{join_type: :custom, source: source}}
      when is_binary(source) or (is_atom(source) and not is_nil(source)) ->
        if to_string(source) in local, do: [], else: [to_string(source)]

      _join ->
        []
    end)
  end

  @doc false
  # The tables a domain's declared non-association joins (`non_assoc: true`,
  # join_type :custom) name with `source:`; an ad-hoc join (Selecto.join/3) is
  # registered there too and counts with dynamic_sources/1.
  def declared_sources(selecto) do
    ad_hoc = selecto |> dynamic_joins() |> Map.keys()

    selecto
    |> Map.get(:config)
    |> Kernel.||(%{})
    |> Map.get(:joins, %{})
    |> Enum.reject(fn {id, _join} -> id in ad_hoc end)
    |> Enum.flat_map(fn
      {_id, %{join_type: :custom, source_kind: :cte}} ->
        []

      {_id, %{join_type: :custom, is_custom: true, source: source}}
      when is_binary(source) or (is_atom(source) and not is_nil(source)) ->
        [to_string(source)]

      _join ->
        []
    end)
  end

  defp statement_names(selecto) do
    set = Map.get(selecto, :set) || %{}

    values_names(selecto) ++
      generated_cte_names(selecto) ++ cte_names(List.wrap(Map.get(set, :ctes)), dialect(selecto))
  end

  defp values_names(selecto) do
    set = Map.get(selecto, :set) || %{}

    for %{} = values <- List.wrap(Map.get(set, :values_clauses)),
        name = Map.get(values, :alias),
        not is_nil(name),
        do: to_string(name)
  end

  # The CTEs hierarchy joins emit (Selecto.Builder.Sql.Hierarchy).
  defp generated_cte_names(selecto) do
    selecto
    |> Map.get(:config)
    |> Kernel.||(%{})
    |> Map.get(:joins, %{})
    |> Enum.flat_map(fn
      {id, %{join_type: :hierarchical_adjacency} = join} ->
        [GeneratedName.hierarchy(id, join)]

      _join ->
        []
    end)
  end

  defp dynamic_joins(selecto) do
    case Map.get(selecto, :set) do
      %{} = set -> Map.get(set, :dynamic_joins) || %{}
      _none -> %{}
    end
  end

  # Relations a join's compile names beyond the domain's tables: the bridge
  # of a many-to-many association (its join_through table, read as a
  # `through` contract).
  defp generated_relations(selecto) do
    selecto
    |> Map.get(:config)
    |> Kernel.||(%{})
    |> Map.get(:joins, %{})
    |> Enum.flat_map(fn
      {_id, %{portable_association: %{through: %{table: table}}}}
      when is_binary(table) ->
        [table]

      _join ->
        []
    end)
  end

  @doc false
  # Every query compiled into this one: set operation operands and a
  # retarget origin, recursively.
  def set_operands(selecto) do
    # A retargeted query compiles its origin (the scope it narrows from)
    # into the same statement.
    Enum.flat_map(
      set_operation_members(selecto) ++ retarget_origins(selecto),
      &[&1 | set_operands(&1)]
    )
  end

  # An adapter may load what compiling a read needs from the database first
  # (`prepare_read/2`): MySQL and MariaDB load the storage types of the
  # domain's relations so TIMESTAMP scope comparisons compile
  # zone-independently (Selecto.Builder.ExactCompare.storage_kind/4).
  @doc false
  def prepare_read(selecto) do
    with {:ok, prepared, _compile} <- prepare_read(selecto, false), do: {:ok, prepared}
  end

  # A read is compiled, after the adapter's `prepare_read/2`, for what the
  # compile says of its text (provenance/2). With `execution?`, that compile
  # is also the statement the read runs, compiled inside its compile span
  # (compile_read/2): it is returned for compile_and_check/5 to reuse, so a
  # read compiles once. The relation names its text holds are compiled for
  # before the adapter runs only when they are needed then
  # (put_emitted_names/2).
  defp prepare_read(selecto, execution?, resolve_clock? \\ true) do
    Selecto.ReadClock.compile(selecto, fn ->
      do_prepare_read(selecto, execution?, resolve_clock?)
    end)
  end

  defp do_prepare_read(selecto, execution?, resolve_clock?) do
    selecto = if resolve_clock?, do: Selecto.ReadClock.resolve(selecto), else: selecto
    # A CUBE / GROUPING SETS refusal comes before the adapter's prepare_read/2,
    # which may read the catalog: a refused query sends no SQL.
    if Map.get(selecto.set, :group_by, []) != [] do
      :ok = Selecto.GroupingSets.check!(selecto)
    end

    # So does a RIGHT or FULL join the adapter does not have.
    :ok = Sql.check_outer_joins!(selecto)

    if flat_read_query?(selecto) do
      do_prepare_flat_read(selecto, execution?)
    else
      do_prepare_scoped_read(selecto, execution?)
    end
  end

  defp do_prepare_flat_read(selecto, execution?) do
    adapter = runtime_adapter(selecto)

    prepared_result =
      if read_preparation_adapter?(adapter) do
        named = put_flat_read_metadata(selecto)

        with {:ok, prepared} <- invoke_adapter_prepare_read(adapter, named) do
          {:ok, drop_emitted_names(prepared)}
        end
      else
        {:ok, selecto}
      end

    with {:ok, prepared} <- prepared_result do
      compile = compile_read(prepared, execution?)
      {marked?, nodes} = provenance(compile, prepared)
      prepared_read_result(prepared, execution?, compile, marked?, nodes)
    end
  end

  defp put_flat_read_metadata(%{set: set} = selecto) do
    set =
      if only_root_flat?(selecto) do
        Map.put(set, @read_queries, [selecto])
      else
        set |> Map.put(@emitted_names, :unscanned) |> Map.put(@read_queries, [selecto])
      end

    %{selecto | set: set}
  end

  defp flat_read_query?(%{set: set} = selecto) when is_map(set) do
    is_nil(Selecto.Tenant.Prefix.attached(selecto)) and
      Map.get(set, :set_operations) in [nil, []] and
      is_nil(Map.get(set, :retarget_state)) and
      Map.get(set, :ctes) in [nil, []] and
      Map.get(set, :values_clauses) in [nil, []] and
      Map.get(set, :lateral_joins) in [nil, []] and
      Map.get(set, :dynamic_joins) in [nil, %{}] and
      no_hierarchy_joins?(selecto) and
      no_embedded_queries?(set)
  end

  defp no_hierarchy_joins?(%{config: %{joins: joins}})
       when is_map(joins) and map_size(joins) > 0 do
    no_hierarchy_joins_iter?(:maps.next(:maps.iterator(joins)))
  end

  defp no_hierarchy_joins?(_selecto), do: true

  defp no_hierarchy_joins_iter?(:none), do: true
  defp no_hierarchy_joins_iter?({_id, %{join_type: :hierarchical_adjacency}, _next}), do: false

  defp no_hierarchy_joins_iter?({_id, _join, next}),
    do: no_hierarchy_joins_iter?(:maps.next(next))

  defp no_embedded_queries?(set) when is_map(set),
    do: no_embedded_map_iter?(:maps.next(:maps.iterator(set)))

  defp no_embedded_map_iter?(:none), do: true

  defp no_embedded_map_iter?({key, _val, next})
       when key in [:set_operations, :retarget_state, :ctes, :lateral_joins, :dynamic_joins],
       do: no_embedded_map_iter?(:maps.next(next))

  defp no_embedded_map_iter?({_key, value, next}),
    do: no_embedded_value?(value) and no_embedded_map_iter?(:maps.next(next))

  defp no_embedded_value?(%Selecto{}), do: false

  defp no_embedded_value?(value)
       when is_binary(value) or is_atom(value) or is_number(value),
       do: true

  defp no_embedded_value?([]), do: true

  defp no_embedded_value?([head | tail]),
    do: no_embedded_value?(head) and no_embedded_value?(tail)

  defp no_embedded_value?({a, b})
       when (is_binary(a) or is_atom(a) or is_number(a)) and
              (is_binary(b) or is_atom(b) or is_number(b)),
       do: true

  defp no_embedded_value?({a, b}),
    do: no_embedded_value?(a) and no_embedded_value?(b)

  defp no_embedded_value?({a, b, c}),
    do: no_embedded_value?(a) and no_embedded_value?(b) and no_embedded_value?(c)

  defp no_embedded_value?(tuple) when is_tuple(tuple),
    do: no_embedded_tuple?(tuple, tuple_size(tuple) - 1)

  defp no_embedded_value?(%_{} = struct),
    do: struct |> Map.from_struct() |> no_embedded_plain_map?()

  defp no_embedded_value?(map) when is_map(map) and map_size(map) == 0, do: true
  defp no_embedded_value?(map) when is_map(map), do: no_embedded_plain_map?(map)
  defp no_embedded_value?(_value), do: true

  defp no_embedded_plain_map?(map),
    do: no_embedded_plain_iter?(:maps.next(:maps.iterator(map)))

  defp no_embedded_plain_iter?(:none), do: true

  defp no_embedded_plain_iter?({_key, value, next}),
    do: no_embedded_value?(value) and no_embedded_plain_iter?(:maps.next(next))

  defp no_embedded_tuple?(_tuple, index) when index < 0, do: true

  defp no_embedded_tuple?(tuple, index),
    do: no_embedded_value?(elem(tuple, index)) and no_embedded_tuple?(tuple, index - 1)

  defp only_root_flat?(query) do
    source = (Map.get(query, :domain) || %{}) |> Map.get(:source) || %{}
    root = Map.get(source, :source_table) || Map.get(source, "source_table")
    root_str = to_string(root)

    all_tables_equal?(Relations.tables(query), root_str) and
      joins_only_root?(query, root_str)
  end

  defp all_tables_equal?([], _root), do: true

  defp all_tables_equal?([table | rest], root) when table == root,
    do: all_tables_equal?(rest, root)

  defp all_tables_equal?(_, _root), do: false

  defp joins_only_root?(%{config: %{joins: joins}}, root_str)
       when is_map(joins) and map_size(joins) > 0 do
    joins_only_root_iter?(:maps.next(:maps.iterator(joins)), root_str)
  end

  defp joins_only_root?(_query, _root_str), do: true

  defp joins_only_root_iter?(:none, _root_str), do: true

  defp joins_only_root_iter?({_id, %{join_type: :custom, source_kind: :cte}, next}, root_str),
    do: joins_only_root_iter?(:maps.next(next), root_str)

  defp joins_only_root_iter?(
         {_id, %{join_type: :custom, is_custom: true, source: source}, next},
         root_str
       )
       when is_binary(source) or (is_atom(source) and not is_nil(source)) do
    to_string(source) == root_str and joins_only_root_iter?(:maps.next(next), root_str)
  end

  defp joins_only_root_iter?(
         {_id, %{portable_association: %{through: %{table: table}}}, next},
         root_str
       )
       when is_binary(table) do
    table == root_str and joins_only_root_iter?(:maps.next(next), root_str)
  end

  defp joins_only_root_iter?({_id, _join, next}, root_str),
    do: joins_only_root_iter?(:maps.next(next), root_str)

  defp do_prepare_scoped_read(selecto, execution?) do
    scopes = scopes(selecto, [], [], [], [], :query, [])
    queries = Enum.map(scopes, & &1.query)
    named = selecto |> put_emitted_names(scopes) |> put_read_queries(queries)
    emitted = scanned_names(named)

    with :ok <- Connections.check(selecto, queries),
         :ok <- Selecto.Tenant.Prefix.read(selecto, queries),
         :ok <- check_scope_collision(scopes, emitted),
         {:ok, prepared} <- prepare_adapter_read(named) do
      prepared = drop_emitted_names(prepared)
      compile = compile_read(prepared, execution?)
      {marked?, nodes} = provenance(compile, prepared)

      with :ok <-
             Selecto.Tenant.Prefix.generated(
               prepared,
               marked? and not match?({:raised, _, _}, compile)
             ) do
        prepared_read_result(prepared, execution?, compile, marked?, nodes)
      end
    end
  end

  # Whether execute/2 runs the statement prepare_read/2 compiles: its options
  # reach the compiler empty, and the complexity check, which compiles before
  # the performance hooks run, is on.
  defp execution_compile?(opts),
    do: opts[:analyze_complexity] != false and gen_sql_opts(opts) == []

  # One compile of `selecto` with no options, as
  # `{:ok, compiled, joins_in_order, marked?, filter_nodes}`, or
  # `{:raised, exception, stacktrace}`. The compile of the statement a read
  # runs (`execution?`) is the one compile/2 would run: inside the compile
  # span, with the tenant check (Selecto.gen_sql_with_joins/2).
  defp compile_read(selecto, execution?) do
    started_at = System.monotonic_time(:millisecond)

    {{sql, aliases, params, joins_in_order}, marked?, nodes} =
      cond do
        not execution? ->
          capture_read(selecto, fn ->
            Selecto.Tenant.Prefix.build(selecto, fn -> Sql.build_with_joins(selecto, []) end)
          end)

        not Selecto.Telemetry.Runtime.enabled?() and
            not Selecto.Telemetry.has_span_handlers?([:selecto, :telemetry, :compile]) ->
          capture_execution_read(selecto)

        Selecto.ReadClock.unresolved?(selecto) ->
          # A compile dropped for want of a clock is not the read's compile: its
          # span opens, from when the work began, once the outcome is known.
          Selecto.ReadClock.observe(
            &Selecto.Telemetry.deferred_span([:compile], %{}, &1),
            fn -> capture_execution_read(selecto) end
          )

        true ->
          Selecto.ReadClock.observe(
            &Selecto.Telemetry.span([:compile], %{}, &1),
            fn -> capture_execution_read(selecto) end
          )
      end

    compiled = %{
      sql: sql,
      aliases: aliases,
      params: params,
      started_at: started_at,
      built_at: System.monotonic_time(:millisecond)
    }

    {:ok, compiled, joins_in_order, marked?, nodes}
  rescue
    exception -> {:raised, exception, __STACKTRACE__}
  end

  defp check_scope_collision([%{query: query, kind: :query, visible: []}], _emitted) do
    set = Map.get(query, :set) || %{}

    if List.wrap(Map.get(set, :ctes)) == [] and
         List.wrap(Map.get(set, :values_clauses)) == [] and
         dynamic_joins(query) == %{} and
         generated_cte_names(query) == [] do
      :ok
    else
      no_scope_collision([%{query: query, kind: :query, visible: [], emitted: :all}])
    end
  end

  defp check_scope_collision(scopes, emitted) do
    no_scope_collision(Enum.map(scopes, &Map.put(&1, :emitted, emitted)))
  end

  defp no_scope_collision(scopes) do
    with :ok <- raw_ctes_parse(scopes),
         :ok <- raw_ctes_params_bind(scopes),
         :ok <- list_roots_quotable(scopes),
         :ok <- no_nested_recursive_with(scopes),
         :ok <- no_redefined_name(scopes),
         :ok <- no_name_collision(scopes) do
      embedded_tenant_scopes(scopes)
    end
  end

  # A raw CTE's text must be plain definitions whose names can be read
  # (Selecto.Builder.RawCte): otherwise which names it defines is unknown.
  defp raw_ctes_parse(scopes) do
    scopes
    |> Enum.flat_map(fn %{query: query} ->
      for list <- List.wrap(Map.get(Map.get(query, :set) || %{}, :ctes)),
          do: {list, dialect(query)}
    end)
    |> Enum.filter(fn
      {{tag, sql, _params}, dialect} when tag in [:raw_cte, :raw_recursive_cte] ->
        RawCte.names(sql, dialect) == :error

      _spec ->
        false
    end)
    |> case do
      [] ->
        :ok

      _unparsed ->
        {:error,
         %Selecto.Error{
           type: :query_enforcement,
           message:
             "A raw CTE's text is not plain `name [(columns)] AS (...)` definitions; " <>
               "Selecto cannot tell which names it defines",
           details: %{code: :query_rule_not_evaluable, reason: :raw_cte_unparsed}
         }}
    end
  end

  # A raw CTE's params must bind exactly the placeholders of its text, in the
  # statement's dialect (Selecto.Builder.RawCte.params_match?/3): otherwise a
  # placeholder would bind a value of the statement around it, or the compile
  # would raise. Refused typed.
  defp raw_ctes_params_bind(scopes) do
    scopes
    |> Enum.flat_map(fn %{query: query} ->
      for list <- List.wrap(Map.get(Map.get(query, :set) || %{}, :ctes)),
          do: {list, dialect(query)}
    end)
    |> Enum.reject(fn
      {{tag, sql, params}, dialect} when tag in [:raw_cte, :raw_recursive_cte] ->
        RawCte.params_match?(sql, List.wrap(params), dialect)

      _spec ->
        true
    end)
    |> case do
      [] ->
        :ok

      _unbound ->
        {:error,
         %Selecto.Error{
           type: :query_enforcement,
           message: "A raw CTE's params do not match the placeholders in its text",
           details: %{code: :query_rule_not_evaluable, reason: :raw_cte_params_mismatch}
         }}
    end
  end

  # A root read as a list, and an ad-hoc join's source, is named in the SQL like
  # any table: a name an identifier cannot hold refuses typed rather than raise
  # while compiling.
  defp list_roots_quotable(scopes) do
    scopes
    |> Enum.flat_map(fn scope -> [list_root(scope) | dynamic_join_sources(scope.query)] end)
    |> Enum.reject(&(is_nil(&1) or Helpers.valid_identifier?(&1)))
    |> case do
      [] ->
        :ok

      names ->
        {:error,
         %Selecto.Error{
           type: :query_enforcement,
           message:
             "A CTE or VALUES list or a joined relation has a name an identifier cannot hold",
           details: %{
             code: :query_rule_not_evaluable,
             reason: :invalid_identifier,
             relations: Enum.uniq(names)
           }
         }}
    end
  end

  defp dynamic_join_sources(query) do
    for {_id, %{join_type: :custom, source: source}} <- dynamic_joins(query),
        is_binary(source) or (is_atom(source) and not is_nil(source)),
        do: to_string(source)
  end

  # A query a filter or selection embeds compiles on its own (Selecto.to_sql/2),
  # so its tenant scope is checked as its own: a missing, mismatched or
  # ambiguous one refuses typed here rather than raise while compiling.
  defp embedded_tenant_scopes(scopes) do
    Enum.reduce_while(scopes, :ok, fn
      %{embedded: true, query: query}, :ok ->
        case Selecto.Tenant.validate_scope(query, []) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end

      _scope, :ok ->
        {:cont, :ok}
    end)
  end

  # One rule on every adapter, whatever each dialect shows a body: a CTE or
  # VALUES name defined anywhere in the statement (a user's, or one Selecto
  # generates) that names a relation read anywhere in it refuses
  # (`cte_name_collision`). Every query counts: CTE bodies at any depth,
  # subquery and LATERAL joins, set members, recursive bases and steps, a
  # retarget origin, and the relations a join's generated CTE reads.
  defp no_name_collision(scopes) do
    case scopes |> Enum.flat_map(&scope_definitions/1) |> Enum.map(&elem(&1, 0)) do
      [] -> :ok
      names -> no_name_collision(scopes, MapSet.new(names, &String.downcase/1))
    end
  end

  defp no_name_collision(scopes, folded) do
    scopes
    |> Enum.flat_map(&read_relations/1)
    |> Enum.filter(&MapSet.member?(folded, String.downcase(&1)))
    |> Enum.uniq()
    |> case do
      [] ->
        :ok

      relations ->
        {:error,
         %Selecto.Error{
           type: :query_enforcement,
           message:
             "A CTE or VALUES list is named like a relation the statement reads; " <>
               "rename the list",
           details: %{
             code: :query_rule_not_evaluable,
             reason: :cte_name_collision,
             relations: relations
           }
         }}
    end
  end

  # The same CTE or VALUES name defined at two places with different
  # definitions: which one a query reads would depend on the database's
  # scoping (MariaDB lets an enclosing name win over a body's own; SQLite and
  # MariaDB under WITH RECURSIVE show a body a later one). Identical copies are
  # one list. Lists in different members of one set operation are private to
  # each: every adapter compiles a member with its own WITH, parenthesized or
  # (SQLite) as a derived table, and no member sees another's.
  defp no_redefined_name(scopes) do
    scopes
    |> Enum.flat_map(fn scope ->
      for {name, definition} <- scope_definitions(scope), do: {name, {definition, scope.path}}
    end)
    |> Enum.group_by(&String.downcase(elem(&1, 0)), &elem(&1, 1))
    |> Enum.filter(fn {_name, placed} -> conflicting?(placed) end)
    |> Enum.map(&elem(&1, 0))
    |> case do
      [] ->
        :ok

      names ->
        {:error,
         %Selecto.Error{
           type: :query_enforcement,
           message:
             "A CTE or VALUES name is defined twice in the statement with different " <>
               "definitions; rename one",
           details: %{
             code: :query_rule_not_evaluable,
             reason: :cte_name_redefined,
             relations: Enum.sort(names)
           }
         }}
    end
  end

  defp conflicting?(placed) do
    Enum.any?(placed, fn {definition, path} ->
      Enum.any?(placed, fn {other, other_path} ->
        other != definition and
          (List.starts_with?(path, other_path) or
             List.starts_with?(other_path, path))
      end)
    end)
  end

  # A set operation's result defines nothing of its own: its members do.
  defp scope_definitions(%{set_result: true}), do: []
  defp scope_definitions(%{query: query}), do: definitions(query)

  # What a CTE holds: its settings and the SQL its body compiles to under the
  # query that defines it (which scopes it), so two builder closures that build
  # one body define one list. A body that does not compile is compared by its
  # spec; compiling the statement raises for it anyway.
  defp cte_definition(spec, holder) do
    settings =
      Map.drop(spec, [:id, :validated, :query_builder, :query, :base_query, :recursive_query])

    bodies =
      try do
        spec
        |> cte_queries()
        |> Enum.map(fn body ->
          body |> Data.scope_member(holder) |> Selecto.to_sql()
        end)
      rescue
        _exception -> {:spec, Map.drop(spec, [:id, :validated])}
      end

    {settings, bodies}
  end

  @doc false
  # The names one query defines, each with what it holds: its user CTEs, its
  # VALUES lists, the CTEs its hierarchy joins generate (named by their
  # definition). A list's per-call id and validation mark are no part of what
  # it holds: two with_cte calls whose builders build one body define one list.
  def definitions(query) do
    set = Map.get(query, :set) || %{}

    ctes =
      for %{name: name} = spec <- List.wrap(Map.get(set, :ctes)),
          not is_nil(name),
          do: {to_string(name), {:cte, cte_definition(spec, query)}}

    values =
      for %{} = values <- List.wrap(Map.get(set, :values_clauses)),
          name = Map.get(values, :alias),
          not is_nil(name),
          do: {to_string(name), {:values, Map.drop(values, [:id, :validated])}}

    generated = for name <- generated_cte_names(query), do: {name, {:generated, name}}

    raw =
      for {tag, sql, params} = list <- List.wrap(Map.get(set, :ctes)),
          tag in [:raw_cte, :raw_recursive_cte],
          name <- list_name(list, dialect(query)),
          do: {name, {:raw, sql, params}}

    ctes ++ values ++ generated ++ raw
  end

  @doc false
  # The relations one read_scopes/1 entry reads as tables, every name not a
  # reference to a CTE or VALUES list: its domain's relations, but for a root
  # read as a list (list_root/1); each ad-hoc join's source, unless it names a
  # list visible where it sits (a retarget origin never takes its target's);
  # each declared non-association join's source, and the tables its joins
  # generate (a closure or junction table), always.
  def read_relations(%{set_result: true}), do: []

  def read_relations(%{query: query, visible: visible, forbidden: forbidden} = scope) do
    references = visible -- forbidden

    (List.delete(Relations.tables(query), list_root(scope)) ++
       Enum.reject(dynamic_sources(query), &(&1 in references)) ++
       declared_sources(query) ++ generated_relations(query))
    |> Enum.filter(&emitted?(&1, Map.get(scope, :emitted, :all)))
  end

  @doc false
  # The list a read_scopes/1 entry's root reads, or nil: its domain's own
  # source_table, when the domain declares no source_schema and the name is a
  # CTE or VALUES list the query defines itself (a domain over a CTE), or, for
  # a CTE body, one visible where the body sits. Joined schemas, through tables
  # and anything a schema is declared for stay tables.
  def list_root(%{set_result: true}), do: nil

  def list_root(%{query: query, kind: kind, visible: visible, forbidden: forbidden}) do
    source = (Map.get(query, :domain) || %{}) |> Map.get(:source) || %{}
    root = Map.get(source, :source_table) || Map.get(source, "source_table")
    declared = Map.get(source, :source_schema) || Map.get(source, "source_schema")

    lists =
      if kind in [:cte_body, :recursive_part],
        do: visible -- forbidden,
        else: statement_names(query) -- forbidden

    cond do
      is_nil(root) or declared not in [nil, ""] -> nil
      to_string(root) in lists -> to_string(root)
      true -> nil
    end
  end

  def list_root(_scope), do: nil

  @doc false
  # Each list root's name with the identifier the SQL names it by (unquoted when
  # plain, as Selecto.Builder.Sql.Helpers.relation_identifier/2 writes it;
  # "double quoted" otherwise, or where a raw CTE's text quotes it): what an
  # adapter that resolves relations looks the name up as.
  def list_root_identifiers(selecto) do
    scopes = read_scopes(selecto)

    raw =
      for %{query: query} <- scopes,
          {tag, sql, _params} <- List.wrap(Map.get(Map.get(query, :set) || %{}, :ctes)),
          tag in [:raw_cte, :raw_recursive_cte],
          {:ok, entries} <- [RawCte.entries(sql, dialect(query))],
          entry <- entries,
          do: entry

    adapter = Map.get(selecto, :adapter)

    scopes
    |> Enum.map(&list_root/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.map(fn name ->
      identifier =
        cond do
          {name, true} in raw ->
            "\"" <> String.replace(name, "\"", "\"\"") <> "\""

          {name, false} in raw ->
            Helpers.raw_identifier(adapter, name)

          true ->
            Helpers.list_identifier(adapter, name)
        end

      {name, identifier}
    end)
  end

  @doc false
  # The names the statement's roots read as lists (list_root/1): an adapter
  # that resolves relations refuses one that also names a relation it can see.
  def list_roots(selecto),
    do:
      selecto |> read_scopes() |> Enum.map(&list_root/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

  # A recursive CTE's base or step that defines its own CTE or VALUES list: the
  # nested WITH would scope over the whole UNION, or follow UNION ALL, which no
  # dialect parses. Refused on every adapter.
  defp no_nested_recursive_with(scopes) do
    scopes
    |> Enum.filter(&(&1.kind == :recursive_part))
    |> Enum.flat_map(&defined_names(&1.query))
    |> case do
      [] ->
        :ok

      names ->
        {:error,
         %Selecto.Error{
           type: :query_enforcement,
           message:
             "A recursive CTE's base or recursive query cannot define its own CTE or " <>
               "VALUES list",
           details: %{
             code: :query_rule_not_evaluable,
             reason: :recursive_cte_nested_with,
             relations: Enum.uniq(names)
           }
         }}
    end
  end

  # A domain names relations its read may never touch: the tables of declared
  # joins, through and closure tables the query does not use. Only those the
  # statement compiles to name are resolved and checked (scope_relations/1,
  # read_relations/1): the read is compiled once first, the definitions of the
  # lists it defines (`name [(columns)] AS [[NOT] MATERIALIZED] (`) are taken
  # out of its text, and a relation whose name the rest holds as a word, in any
  # case, is kept. Text holding a name it does not read (a column, an alias, a
  # literal, a reference to a list) only keeps the relation in. A statement that
  # does not compile keeps every relation.
  #
  # A statement that defines no list is not checked for a name collision, so
  # it is compiled for its names only when something asks which relations it
  # names (read_scopes/1, for an adapter that resolves them).
  defp put_emitted_names(%{set: set} = selecto, scopes) do
    # A statement whose queries name no relation but their roots has nothing
    # to leave out: it is not compiled for its names.
    with false <- Enum.all?(scopes, &only_root?/1),
         {:ok, lists} <- list_names(scopes),
         names when names != :all <-
           if(lists == [], do: :unscanned, else: text_names(selecto, lists)) do
      %{selecto | set: Map.put(set, @emitted_names, names)}
    else
      _all -> selecto
    end
  end

  defp text_names(selecto, lists) do
    case compile_read(selecto, false) do
      {:ok, %{sql: sql}, _joins, _marked?, _nodes} -> compiled_names(sql, lists)
      {:raised, _exception, _stacktrace} -> :all
    end
  catch
    _kind, _reason -> :all
  end

  defp put_read_queries(%{set: set} = selecto, queries),
    do: %{selecto | set: Map.put(set, @read_queries, queries)}

  defp drop_emitted_names(%{set: set} = selecto) when is_map(set),
    do: %{selecto | set: Map.drop(set, [@emitted_names, @read_queries])}

  defp drop_emitted_names(selecto), do: selecto

  defp emitted_names(selecto) do
    case selecto |> Map.get(:set) |> Kernel.||(%{}) |> Map.get(@emitted_names) do
      {:names, %MapSet{}, text} = names when is_binary(text) -> names
      :unscanned -> selecto |> drop_emitted_names() |> text_names([])
      _none -> :all
    end
  end

  # emitted_names/1 without scanning text not scanned yet: for
  # no_scope_collision/1, which reads the names only of a statement that
  # defines a list, and that one is scanned when it is compiled.
  defp scanned_names(selecto) do
    case selecto |> Map.get(:set) |> Kernel.||(%{}) |> Map.get(@emitted_names) do
      {:names, %MapSet{}, text} = names when is_binary(text) -> names
      _none -> :all
    end
  end

  @word ~r/[a-z_\x80-\xff][a-z0-9_$\x80-\xff]*/

  # A function, not an attribute: Elixir 1.18 on OTP 28 cannot escape a regex
  # nested inside an attribute's list or tuple.
  defp quoted_patterns do
    [{~r/"((?:[^"]|"")*)"/, ~s(""), ~s(")}, {~r/`((?:[^`]|``)*)`/, "``", "`"}]
  end

  # The compiled text, its list definitions taken out, and its words and
  # quoted identifiers, lower case.
  defp only_root?(%{set_result: true}), do: true

  defp only_root?(%{query: query}) do
    domain = Map.get(query, :domain)
    source = (domain || %{}) |> Map.get(:source) || %{}
    root = Map.get(source, :source_table) || Map.get(source, "source_table")

    (Relations.tables(query) ++
       dynamic_sources(query) ++ declared_sources(query) ++ generated_relations(query))
    |> Enum.uniq()
    |> Kernel.--([to_string(root)])
    |> Enum.empty?()
  end

  defp compiled_names(sql, lists) do
    text = without_definitions(String.downcase(sql), lists)

    quoted =
      for {pattern, doubled, quote} <- quoted_patterns(),
          [_all, name] <- Regex.scan(pattern, text),
          do: String.replace(name, doubled, quote)

    words = for [word] <- Regex.scan(@word, text), do: word
    {:names, MapSet.new(words ++ quoted), text}
  rescue
    _exception -> :all
  catch
    _kind, _reason -> :all
  end

  # The names of the lists the statement defines, lower case.
  defp list_names(scopes) do
    {:ok,
     scopes
     |> Enum.flat_map(&statement_names(&1.query))
     |> Enum.map(&String.downcase/1)
     |> Enum.uniq()}
  rescue
    _exception -> :all
  catch
    _kind, _reason -> :all
  end

  defp without_definitions(text, []), do: text

  defp without_definitions(text, lists) do
    names = lists |> Enum.flat_map(&spellings/1) |> Enum.map_join("|", &Regex.escape/1)

    Regex.replace(
      ~r/(?<![a-z0-9_$\x80-\xff])(?:#{names})(?![a-z0-9_$\x80-\xff])(?:\s*\([^()]*\))?\s+as\s*(?:not\s+materialized\s*|materialized\s*)?\(/,
      text,
      " ("
    )
  end

  # A name as a statement may write it: bare, or in double quotes, backticks
  # or brackets, its quote doubled.
  defp spellings(name) do
    [
      name,
      ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s("),
      "`" <> String.replace(name, "`", "``") <> "`",
      "[" <> String.replace(name, "]", "]]") <> "]"
    ]
  end

  # Whether the compiled text, its list definitions taken out, names a
  # relation (or, schema-qualified, its last segment): as a word or quoted
  # identifier, or, for a name with other characters, anywhere in the text.
  defp emitted?(_name, :all), do: true

  defp emitted?(name, {:names, names, text}) do
    name = String.downcase(to_string(name))

    Enum.any?([name, name |> String.split(".") |> List.last()], fn name ->
      name in names or
        (not Regex.match?(~r/\A[a-z_\x80-\xff][a-z0-9_$\x80-\xff]*\z/, name) and
           String.contains?(text, name))
    end)
  end

  defp record_mark(%{set: set} = selecto, marked?) when is_map(set),
    do: %{selecto | set: Map.put(set, :raw_sql_compiled, marked?)}

  defp record_mark(selecto, _marked?), do: selecto

  defp prepare_adapter_read(selecto) do
    adapter = runtime_adapter(selecto)

    if read_preparation_adapter?(adapter) do
      invoke_adapter_prepare_read(adapter, selecto)
    else
      {:ok, selecto}
    end
  end

  defp invoke_adapter_prepare_read(adapter, selecto) do
    case adapter.prepare_read(selecto, runtime_connection(selecto)) do
      {:ok, %Selecto{} = prepared} -> {:ok, prepared}
      {:ok, prepared} when is_map(prepared) -> {:ok, prepared}
      {:error, %Selecto.Error{}} = error -> error
      {:error, reason} -> {:error, Selecto.Error.from_reason(reason)}
    end
  end

  defp read_preparation_adapter?(adapter) when is_atom(adapter) and not is_nil(adapter) do
    function_exported?(adapter, :prepare_read, 2) or
      (not :erlang.module_loaded(adapter) and Code.ensure_loaded?(adapter) and
         function_exported?(adapter, :prepare_read, 2))
  end

  defp read_preparation_adapter?(_adapter), do: false

  defp query_id do
    case Selecto.Telemetry.Context.current_operation() do
      %{operation_id: operation_id} -> operation_id
      _ -> :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    end
  end

  # The complexity check and task timeout of execute/2, for the other
  # execution entry points (metadata, count and projection sum).
  defp guarded(selecto, opts, work) do
    start_time = System.monotonic_time(:millisecond)
    query_id = query_id()

    with :ok <- check_query_complexity(selecto, opts, query_id) do
      if transaction_engine?(selecto) or adapter_enforces_timeout?(runtime_adapter(selecto)) do
        with_adapter_timeout(opts, query_id, start_time, fn deadline ->
          with_execution_deadline(deadline, work)
        end)
      else
        with_timeout_protection(
          selecto,
          opts,
          query_id,
          start_time,
          Hooks.snapshot_hooks(),
          work
        )
      end
    end
  end

  defp execute_safe(selecto, opts, query_id, start_time, compile) do
    hook_options = hook_options(opts)

    with {:ok, compiled} <- compile_and_check(selecto, opts, query_id, hook_options, compile) do
      hook_options =
        if compiled, do: Keyword.put(hook_options, :compiled, compiled), else: hook_options

      work = fn deadline ->
        execute_with_hooks(selecto, hook_options, query_id, start_time, deadline, opts)
      end

      result =
        if run_in_caller?(selecto, opts) do
          with_adapter_timeout(opts, query_id, start_time, work)
        else
          hook_snapshot = Hooks.snapshot_hooks()

          with_timeout_protection(selecto, opts, query_id, start_time, hook_snapshot, fn ->
            work.(nil)
          end)
        end

      # Apply output format transformation if specified
      transform_output_result(result, opts)
    end
  end

  # The complexity check needs the joins the query resolves, which compiling
  # the query resolves anyway. So the query is compiled once, here, and the
  # check reads the compile's joins; execution reuses the compiled SQL rather
  # than compiling again. The compile is prepare_read/2's when that compiled
  # the statement to run (`prepared`). Without the check
  # (`analyze_complexity: false`) nothing is compiled here and execution
  # compiles as before.
  defp compile_and_check(selecto, opts, query_id, hook_options, prepared) do
    if opts[:analyze_complexity] == false do
      {:ok, nil}
    else
      check_compiled_query(selecto, hook_options, prepared, opts, query_id)
    end
  end

  # The compile prepare_read/2 ran, in its span (compile_read/2).
  defp compile(_selecto, [], {:ok, compiled, joins_in_order, _marked?, _nodes}),
    do: {:ok, compiled, joins_in_order}

  defp compile(_selecto, [], {:raised, _exception, _stacktrace} = raised), do: raised

  defp compile(selecto, gen_sql_opts, nil) do
    started_at = System.monotonic_time(:millisecond)

    {sql, aliases, params, joins_in_order} =
      Selecto.Telemetry.span([:compile], %{}, fn ->
        Selecto.gen_sql_with_joins(selecto, gen_sql_opts)
      end)

    compiled = %{
      sql: sql,
      aliases: aliases,
      params: params,
      started_at: started_at,
      built_at: System.monotonic_time(:millisecond)
    }

    {:ok, compiled, joins_in_order}
  rescue
    exception -> {:raised, exception, __STACKTRACE__}
  end

  defp check_query_complexity(selecto, opts, query_id) do
    if opts[:analyze_complexity] == false do
      :ok
    else
      analyze_query_complexity(selecto, opts, query_id, nil)
    end
  end

  defp analyze_query_complexity(selecto, opts, query_id, sql) do
    selecto
    |> ComplexityAnalyzer.analyze(opts)
    |> complexity_outcome(query_id, sql)
  end

  # `sql` names the query shape when it is known, so that a warning is
  # logged once per shape (see Selecto.Performance.ComplexityWarnings).
  defp complexity_outcome({:ok, %{warnings: []}}, nil, _sql), do: :ok

  defp complexity_outcome(analysis_result, query_id, sql) do
    case analysis_result do
      {:ok, analysis} ->
        if analysis.warnings != [] do
          Enum.each(analysis.warnings, fn warning ->
            log_complexity_warning(sql, warning)
          end)
        end

        if query_id != nil or
             Selecto.Telemetry.has_exact_handlers?([[:selecto, :query, :complexity_analyzed]]) do
          :telemetry.execute(
            [:selecto, :query, :complexity_analyzed],
            %{complexity_score: analysis.score},
            %{query_id: query_id || query_id(), warning_count: length(analysis.warnings)}
          )
        end

        :ok

      {:error, :too_complex, analysis} ->
        Logger.error("[Selecto] Query rejected due to high complexity",
          score: analysis.score,
          issues: analysis.blocking_issues
        )

        :telemetry.execute(
          [:selecto, :query, :complexity_rejected],
          %{complexity_score: analysis.score},
          %{
            query_id: query_id || query_id(),
            issue_count: length(analysis.blocking_issues)
          }
        )

        {:error,
         Selecto.Error.validation_error("Query too complex to execute safely", %{
           complexity_score: analysis.score,
           max_score: analysis.details.max_score,
           issues: analysis.blocking_issues,
           recommendations: analysis.recommendations,
           details: analysis.details
         })}
    end
  end

  # Default 30 seconds, at most 5 minutes.
  @default_timeout 30_000
  @max_timeout 300_000
  @task_deadline :selecto_executor_task_deadline

  # A read for a public caller ends at the time limit that the host, or else the adapter,
  # sets for them. A `:timeout` of the read itself counts instead. Whichever ends it, the
  # caller gets one code.
  defp within_public_limit(selecto, opts, read) do
    case public_read_timeout(selecto) do
      0 ->
        within_timeout(opts, read)

      timeout ->
        opts = if is_nil(opts[:timeout]), do: Keyword.put(opts, :timeout, timeout), else: opts
        opts |> within_timeout(read) |> public_timeout()
    end
  end

  # A caller's `:timeout` is the limit of the whole call, so it starts before the
  # statements that an adapter sends to prepare the read.
  defp within_timeout(opts, read) do
    start_time = System.monotonic_time(:millisecond)

    with_call_limit(opts, fn ->
      case typed(fn -> read.(opts) end) do
        {:error, %Selecto.Error{type: :timeout_error}} = error ->
          error

        {:error, _reason} = error ->
          if out_of_time?(),
            do: timeout_result(effective_timeout(opts), nil, start_time),
            else: error

        result ->
          result
      end
    end)
  end

  @doc false
  # Runs one call of a caller whose `:timeout` limits all of it. Without a `:timeout`
  # each statement has the limit of its own.
  def with_call_limit(opts, work) do
    if is_integer(opts[:timeout]) do
      deadline = {System.monotonic_time(:millisecond) + effective_timeout(opts), :caller}

      case Process.get(@task_deadline) do
        {outer, _source} when outer <= elem(deadline, 0) -> work.()
        _ -> with_execution_deadline(deadline, work)
      end
    else
      work.()
    end
  end

  @doc false
  # The options of a statement that Selecto or an adapter sends for itself: what is left
  # of the caller's `:timeout`, or nothing, and then the driver's default holds.
  def call_limit_options do
    case Process.get(@task_deadline) do
      {_deadline, :caller} = deadline -> deadline_options(deadline)
      _default_or_none -> []
    end
  end

  @doc false
  def out_of_time? do
    case Process.get(@task_deadline) do
      {deadline, :caller} -> System.monotonic_time(:millisecond) >= deadline
      _default_or_none -> false
    end
  end

  @doc false
  # Hands a write what is left of the call. The adapter enforces it from there.
  def with_time_left(opts, write) do
    cond do
      not is_integer(opts[:timeout]) ->
        write.(opts)

      out_of_time?() ->
        {:error, call_timeout(opts)}

      true ->
        opts = Keyword.merge(opts, call_limit_options())
        previous = Process.delete(@task_deadline)

        try do
          write.(opts)
        after
          if previous, do: Process.put(@task_deadline, previous)
        end
    end
  end

  @doc false
  def call_timeout(opts) do
    timeout = effective_timeout(opts)

    Selecto.Error.timeout_error("The call exceeded its timeout of #{timeout}ms", %{
      timeout: timeout
    })
  end

  defp public_read_timeout(%{public_read: true} = selecto) do
    adapter = runtime_adapter(selecto)

    case selecto.config do
      %{public_read_timeout: timeout} ->
        timeout

      _adapter_decides ->
        if Selecto.AdapterSupport.callback_available?(adapter, :public_read_timeout, 0),
          do: adapter.public_read_timeout(),
          else: 0
    end
  end

  defp public_read_timeout(_selecto), do: 0

  defp public_timeout({:error, %Selecto.Error{} = error}), do: {:error, timed_out(error)}

  defp public_timeout(result), do: result

  defp timed_out(%Selecto.Error{type: type, details: details})
       when type == :timeout_error
       when :erlang.map_get(:category, details) == :query_canceled,
       do:
         Selecto.Error.new(:timeout_error, "Query timed out",
           code: :query_timeout,
           details: Map.take(details, [:timeout, :duration])
         )

  defp timed_out(error), do: error

  defp effective_timeout(opts), do: min(opts[:timeout] || @default_timeout, @max_timeout)

  # Whether the caller asked for this deadline (`:timeout`) or it is the
  # default above. An adapter that enforces the deadline itself is told
  # (`selecto_default_timeout: true`), so it can keep a server-side deadline
  # for the reads that asked for one.
  defp timeout_source(opts), do: if(is_nil(opts[:timeout]), do: :default, else: :caller)

  # Time an adapter that enforces the deadline itself has to end a read and undo
  # it before its task is shut down.
  @adapter_grace 5_000

  # Run the execution work with timeout protection: in a supervised task that
  # is abandoned (shut down) when the timeout elapses. A task killed in a read
  # abandons the read's reply and transaction state on a connection the host may
  # hold, so an adapter that enforces the deadline (`supports?(:execute_timeout)`)
  # gets it and ends the read itself; the shutdown is left for a server that
  # never answers.
  defp with_timeout_protection(selecto, opts, query_id, start_time, hook_snapshot, work) do
    timeout = effective_timeout(opts)
    restore_hooks? = not Hooks.empty_snapshot?(hook_snapshot)
    started_at = System.monotonic_time(:millisecond)
    adapter_deadline? = timeout > 0 and adapter_enforces_timeout?(runtime_adapter(selecto))

    # Wrap execution in Task.async for timeout enforcement
    task =
      Selecto.TaskSupervisor.async(fn ->
        if adapter_deadline?,
          do: Process.put(@task_deadline, {started_at + timeout, timeout_source(opts)})

        if restore_hooks? do
          Hooks.restore_hooks(hook_snapshot)

          try do
            work.()
          after
            Hooks.restore_hooks(%{})
          end
        else
          work.()
        end
      end)

    wait = if adapter_deadline?, do: timeout + @adapter_grace, else: timeout

    # Wait for task with timeout
    case Task.yield(task, wait) || Task.shutdown(task) do
      {:ok, result} ->
        if adapter_deadline? and System.monotonic_time(:millisecond) - started_at >= timeout,
          do: timeout_result(timeout, query_id, start_time),
          else: result

      {:exit, reason} ->
        exited_result(reason, query_id, start_time)

      nil ->
        # Task was killed due to timeout
        timeout_result(timeout, query_id, start_time)
    end
  end

  # Run execution in the calling process for transaction ownership, or when
  # the adapter enforces the timeout itself (`supports?(:execute_timeout)`).
  # Cooperative adapter/driver deadlines bound blocking work; the elapsed-time check normalizes
  # the result after it returns. The outcome matches with_timeout_protection/6: work
  # that does not finish within the timeout yields the same timeout error
  # however it ends, an exit or throw the same connection error, and an
  # exception is raised again.
  @doc false
  # Streaming's producer owns its documented stream/receive budgets.
  def with_read_timeout(opts, work) do
    if opts[:read_clock_stream] do
      work.()
    else
      do_with_read_timeout(opts, work)
    end
  end

  defp do_with_read_timeout(opts, work) do
    with_adapter_timeout(opts, query_id(), System.monotonic_time(:millisecond), fn deadline ->
      with_execution_deadline(deadline, work)
    end)
  end

  @doc false
  def clock_sample_options do
    case Process.get(@task_deadline) do
      nil -> []
      deadline -> [selecto_read: true] ++ deadline_options(deadline)
    end
  end

  defp with_adapter_timeout(opts, query_id, start_time, work) do
    timeout = effective_timeout(opts)
    started_at = System.monotonic_time(:millisecond)
    deadline = {started_at + timeout, timeout_source(opts)}

    deadline =
      case Process.get(@task_deadline) do
        {outer, _source} = inherited when outer < elem(deadline, 0) -> inherited
        _ -> deadline
      end

    outcome =
      if timeout == 0 or elem(deadline, 0) <= started_at do
        :not_started
      else
        try do
          {:done, work.(deadline)}
        catch
          :exit, reason -> {:exited, reason}
          :throw, value -> {:exited, {{:nocatch, value}, __STACKTRACE__}}
          :error, reason -> {:raised, reason, __STACKTRACE__}
        end
      end

    # The deadline is a millisecond tick, and an adapter's timer can end the
    # work within that tick: reaching it counts as timing out.
    if outcome == :not_started or System.monotonic_time(:millisecond) >= elem(deadline, 0) do
      timeout_result(timeout, query_id, start_time)
    else
      case outcome do
        {:done, result} -> result
        {:exited, reason} -> exited_result(reason, query_id, start_time)
        {:raised, reason, stacktrace} -> :erlang.raise(:error, reason, stacktrace)
      end
    end
  end

  defp run_in_caller?(selecto, _opts) do
    transaction_engine?(selecto) or adapter_enforces_timeout?(runtime_adapter(selecto))
  end

  # Transaction engines and their hooks belong to the callback process. A
  # timeout task cannot borrow that ownership, even when the adapter normally
  # uses the task path. Keep passing the remaining deadline to the adapter.
  defp transaction_engine?(selecto),
    do: match?(%{metadata: %{transaction_scope: _}}, selecto.runtime)

  defp with_execution_deadline(deadline, work) do
    previous = Process.put(@task_deadline, deadline)

    try do
      work.()
    after
      if is_nil(previous),
        do: Process.delete(@task_deadline),
        else: Process.put(@task_deadline, previous)
    end
  end

  defp adapter_enforces_timeout?(adapter) when is_atom(adapter) and not is_nil(adapter) do
    (function_exported?(adapter, :supports?, 1) or
       (not :erlang.module_loaded(adapter) and
          Selecto.AdapterSupport.callback_available?(adapter, :supports?, 1))) and
      adapter.supports?(:execute_timeout) == true
  rescue
    _ -> false
  end

  defp adapter_enforces_timeout?(_adapter), do: false

  defp exited_result({%_{} = error, stacktrace}, _query_id, _start_time)
       when is_list(stacktrace) do
    reraise error, stacktrace
  end

  defp exited_result(reason, query_id, start_time) do
    duration = System.monotonic_time(:millisecond) - start_time

    :telemetry.execute(
      [:selecto, :query, :error],
      %{count: 1},
      %{
        query_id: query_id || query_id(),
        error_type: infer_error_type(reason),
        duration: duration
      }
    )

    {:error,
     Selecto.Error.connection_error(
       "Database execution process exited",
       Selecto.Error.exit_details(reason)
     )}
  end

  defp timeout_result(timeout, query_id, start_time) do
    duration = System.monotonic_time(:millisecond) - start_time

    Logger.error("[Selecto] Query timeout after #{timeout}ms")

    # Emit timeout telemetry
    :telemetry.execute(
      [:selecto, :query, :timeout],
      %{duration: duration, timeout: timeout},
      %{query_id: query_id || query_id()}
    )

    {:error,
     Selecto.Error.timeout_error(
       "Query exceeded timeout of #{timeout}ms",
       %{timeout: timeout, duration: duration}
     )}
  end

  @doc """
  Execute a query and return results with metadata including SQL, params, and execution time.

  ## Parameters

  - `selecto` - The Selecto struct containing connection and query info
  - `opts` - Execution options

  ## Returns

  - `{:ok, result, metadata}` - Successful execution with results and metadata
  - `{:error, error}` - Execution failure with detailed error

  The metadata map includes:
  - `:sql` - The generated SQL query string
  - `:params` - The query parameters
  - `:execution_time` - Query execution time in milliseconds

  As in `execute/2`, the query passes the complexity check
  (`analyze_complexity: false` skips it) and runs under the `:timeout`
  option (default 30 seconds, at most 5 minutes). The count and projection
  sum variants apply the same guards.

  ## Examples

      case Selecto.Executor.execute_with_metadata(selecto) do
        {:ok, {rows, columns, aliases}, _meta} ->
          # Process successful results with metadata
          handle_results(rows, columns, aliases)
        {:error, error} ->
          # Handle database error
          Logger.error("Query failed: \#{inspect(error)}")
      end
  """
  @spec execute_with_metadata(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          {:ok, Selecto.Types.execute_result(), map()} | {:error, Selecto.Error.t()}
  def execute_with_metadata(selecto, opts \\ [])

  def execute_with_metadata(%Selecto{provider: provider} = selecto, opts)
      when not is_nil(provider),
      do: Provider.invoke(selecto, :execute_with_metadata, [opts])

  def execute_with_metadata(selecto, opts) do
    Selecto.Telemetry.operation(:execute_with_metadata, selecto, fn ->
      typed(fn ->
        Selecto.ReadClock.with_query_read(selecto, opts, fn prepared ->
          do_execute_with_metadata(prepared, opts)
        end)
      end)
    end)
  end

  defp do_execute_with_metadata(selecto, opts),
    do: within_public_limit(selecto, opts, &do_execute_with_metadata_limited(selecto, &1))

  defp do_execute_with_metadata_limited(selecto, opts) do
    selecto = Selecto.ReadClock.resolve(selecto, opts[:clock])

    Selecto.RowRevision.read(selecto, opts, &do_execute_with_metadata_without_revisions/2)
  end

  defp do_execute_with_metadata_without_revisions(selecto, opts) do
    with {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
         :ok <- Selecto.Tenant.Prefix.execution(selecto, opts),
         :ok <- Selecto.Tenant.validate_scope(selecto, opts),
         {:ok, selecto, compile} <- prepare_read(selecto, execution_compile?(opts)) do
      execute_metadata_safe(selecto, opts, compile)
    else
      {:error, %Selecto.Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        {:error, Selecto.Error.from_reason(reason)}
    end
  end

  defp execute_metadata_safe(selecto, opts, compile) do
    start_time = System.monotonic_time(:millisecond)
    query_id = query_id()

    with {:ok, compiled} <- compile_and_check_metadata(selecto, opts, query_id, compile) do
      work = fn -> execute_with_metadata_work(selecto, opts, compiled) end

      if transaction_engine?(selecto) or adapter_enforces_timeout?(runtime_adapter(selecto)) do
        with_adapter_timeout(opts, query_id, start_time, fn deadline ->
          with_execution_deadline(deadline, work)
        end)
      else
        with_timeout_protection(
          selecto,
          opts,
          query_id,
          start_time,
          Hooks.snapshot_hooks(),
          work
        )
      end
    end
  end

  defp compile_and_check_metadata(selecto, opts, query_id, prepared) do
    if opts[:analyze_complexity] == false do
      {:ok, nil}
    else
      case compile(selecto, gen_sql_opts(opts), prepared) do
        {:ok, compiled, nil} ->
          with :ok <- analyze_query_complexity(selecto, opts, query_id, compiled.sql) do
            {:ok, compiled}
          end

        {:ok, compiled, joins_in_order} ->
          analysis = ComplexityAnalyzer.analyze_resolved(selecto, joins_in_order, opts)

          with :ok <- complexity_outcome(analysis, query_id, compiled.sql) do
            {:ok, compiled}
          end

        {:raised, %Selecto.Builder.ScopeRefusal{} = refusal, _stacktrace} ->
          {:error, Selecto.Error.from_reason(refusal)}

        {:raised, exception, _stacktrace} ->
          with :ok <- analyze_query_complexity(selecto, opts, query_id, nil) do
            {:error, Selecto.Error.from_reason(exception)}
          end
      end
    end
  end

  defp execute_with_metadata_work(selecto, opts, compiled) do
    start_time = System.monotonic_time(:millisecond)

    try do
      {query, aliases, params} =
        case compiled do
          %{sql: sql, aliases: aliases, params: params} -> {sql, aliases, params}
          nil -> Selecto.gen_sql(selecto, opts)
        end

      # Track the SQL and params for metadata
      sql_metadata = %{
        sql: query,
        params: params
      }

      # Handle different execution contexts: adapters, repos, or direct connections
      result =
        execute_for_context(
          selecto,
          query,
          params,
          aliases,
          Keyword.take(opts, [:selecto_db_context])
        )

      # Calculate execution time
      duration = System.monotonic_time(:millisecond) - start_time

      # Apply output format transformation if specified and add metadata
      case result do
        {:ok, {rows, columns, aliases}} ->
          format = Keyword.get(opts, :format, :raw)
          format_options = Keyword.get(opts, :format_options, [])

          transformed_result =
            case Selecto.Telemetry.span([:transform], %{}, fn ->
                   Formats.transform(
                     {rows, columns, aliases},
                     format,
                     format_options
                   )
                 end) do
              {:ok, transformed} -> transformed
              {:error, _transform_error} -> {rows, columns, aliases}
            end

          metadata = Map.put(sql_metadata, :execution_time, duration)
          {:ok, transformed_result, metadata}

        error_result ->
          error_result
      end
    rescue
      error ->
        error_result = {:error, Selecto.Error.from_reason(error)}
        error_result
    catch
      :exit, reason ->
        error_result =
          {:error,
           Selecto.Error.connection_error(
             "Database connection failed",
             Selecto.Error.exit_details(reason)
           )}

        error_result
    end
  end

  @doc """
  Execute an exact count of the rows produced by an unpaginated Selecto query.

  The compiled query is wrapped as a derived table so Detail, Aggregate, and
  grouped queries all share the same count semantics. The returned metadata
  contains the wrapped SQL, bound parameters, and execution time.
  """
  @spec execute_count_with_metadata(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          {:ok, non_neg_integer(), map()} | {:error, Selecto.Error.t()}
  def execute_count_with_metadata(selecto, opts \\ [])

  def execute_count_with_metadata(%Selecto{provider: provider} = selecto, opts)
      when not is_nil(provider),
      do: Provider.invoke(selecto, :execute_count_with_metadata, [opts])

  def execute_count_with_metadata(selecto, opts) do
    Selecto.Telemetry.operation(:count, selecto, fn ->
      typed(fn ->
        Selecto.ReadClock.with_query_read(selecto, opts, fn prepared ->
          within_public_limit(prepared, opts, &do_execute_count_with_metadata(prepared, &1))
        end)
      end)
    end)
  end

  @doc """
  Execute one database-side sum over a named numeric projection of a governed
  Selecto query. The input query retains its own filters and pagination. This
  is intended for totals over per-root correlated contributions; no root rows
  are returned to the caller. Adapters must advertise `:projection_sum`.
  """
  @spec execute_projection_sum_with_metadata(
          Selecto.Types.t(),
          binary(),
          Selecto.Types.execute_options()
        ) :: {:ok, term(), map()} | {:error, Selecto.Error.t()}
  def execute_projection_sum_with_metadata(selecto, column, opts \\ [])

  def execute_projection_sum_with_metadata(%Selecto{provider: provider} = selecto, column, opts)
      when not is_nil(provider),
      do:
        Provider.invoke(selecto, :execute_projection_sum_with_metadata, [
          column,
          opts
        ])

  def execute_projection_sum_with_metadata(selecto, column, opts) do
    Selecto.Telemetry.operation(:projection_sum, selecto, fn ->
      typed(fn ->
        Selecto.ReadClock.with_query_read(selecto, opts, fn prepared ->
          within_public_limit(
            prepared,
            opts,
            &do_execute_projection_sum_with_metadata(prepared, column, &1)
          )
        end)
      end)
    end)
  end

  defp do_execute_projection_sum_with_metadata(selecto, column, opts) do
    selecto = Selecto.ReadClock.resolve(selecto, opts[:clock])

    adapter = runtime_adapter(selecto)

    cond do
      not is_binary(column) or not String.match?(column, ~r/\A[A-Za-z][A-Za-z0-9_]*\z/) ->
        {:error, Selecto.Error.query_error("Projection sum column is invalid", "", [], %{})}

      not Selecto.AdapterSupport.callback_available?(adapter, :supports?, 1) or
        not adapter.supports?(:projection_sum) or
          not Selecto.AdapterSupport.callback_available?(adapter, :quote_identifier, 1) ->
        {:error, Selecto.Error.query_error("Projection sum is unavailable", "", [], %{})}

      true ->
        execute_projection_sum_query(selecto, adapter, column, opts)
    end
  end

  defp execute_projection_sum_query(selecto, adapter, column, opts) do
    start_time = System.monotonic_time(:millisecond)

    with {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
         :ok <- Selecto.Tenant.Prefix.execution(selecto, opts),
         :ok <- Selecto.Tenant.validate_scope(selecto, opts),
         {:ok, selecto} <- prepare_read(selecto) do
      guarded(selecto, opts, fn ->
        try do
          {query, aliases, params} = derived_source_sql(selecto, opts)

          subselect_aliases =
            Enum.map(Map.get(selecto.set, :subselected, []), fn config ->
              Map.get(config, :alias)
            end)

          source_column =
            case Enum.find_index(aliases, &(is_binary(&1) and &1 == column)) do
              nil ->
                if Enum.any?(subselect_aliases, &(is_binary(&1) and &1 == column)),
                  do: column

              index ->
                Sql.projection_alias(index + 1)
            end

          if source_column do
            quoted_column = Selecto.SqlName.name(adapter, source_column)

            sum_query =
              "SELECT COALESCE(SUM(selecto_projection_source.#{quoted_column}), 0) " <>
                "AS selecto_projection_sum FROM (" <>
                String.trim_trailing(query, ";") <> ") AS selecto_projection_source"

            result =
              execute_for_context(
                selecto,
                sum_query,
                params,
                ["selecto_projection_sum"],
                Keyword.take(opts, [:selecto_db_context])
              )

            duration = System.monotonic_time(:millisecond) - start_time
            metadata = %{sql: sum_query, params: params, execution_time: duration}

            case result do
              {:ok, {[[value]], _columns, _aliases}} when not is_nil(value) ->
                {:ok, value, metadata}

              {:ok, _other} ->
                {:error, Selecto.Error.query_error("Projection sum returned an invalid result")}

              error ->
                error
            end
          else
            {:error, Selecto.Error.query_error("Projection sum column is not selected")}
          end
        rescue
          error -> {:error, Selecto.Error.from_reason(error)}
        catch
          :exit, reason ->
            {:error,
             Selecto.Error.connection_error(
               "Database projection sum execution failed",
               Selecto.Error.exit_details(reason)
             )}
        end
      end)
    end
  end

  # Compile the governed query for use as a COUNT or SUM derived table. Every
  # selected column gets a unique positional alias because MySQL, MariaDB and
  # SQL Server reject derived tables whose columns share a name (for example
  # `name` and `category.name`) or have no name. Aliases never change rows.
  defp derived_source_sql(selecto, opts) do
    Selecto.gen_sql(
      unordered_source(selecto),
      Keyword.put(opts, :unique_projection_aliases, true)
    )
  end

  # A derived table used only for COUNT or SUM does not need its ORDER BY,
  # and SQL Server rejects ORDER BY in a derived table without TOP/OFFSET.
  # Keep the ordering when LIMIT/OFFSET select which rows are aggregated.
  defp unordered_source(%{set: set} = selecto) when is_map(set) do
    if is_nil(Map.get(set, :limit)) and is_nil(Map.get(set, :offset)) and
         Map.has_key?(set, :order_by) do
      put_in(selecto.set.order_by, [])
    else
      selecto
    end
  end

  defp unordered_source(selecto), do: selecto

  defp do_execute_count_with_metadata(selecto, opts) do
    selecto = Selecto.ReadClock.resolve(selecto, opts[:clock])

    start_time = System.monotonic_time(:millisecond)

    with {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
         :ok <- Selecto.Tenant.Prefix.execution(selecto, opts),
         :ok <- Selecto.Tenant.validate_scope(selecto, opts),
         {:ok, selecto} <- prepare_read(selecto) do
      guarded(selecto, opts, fn ->
        try do
          {query, _aliases, params} = derived_source_sql(selecto, opts)

          count_query =
            "SELECT COUNT(*) AS selecto_total_count FROM (" <>
              String.trim_trailing(query, ";") <> ") AS selecto_count_source"

          result =
            execute_for_context(
              selecto,
              count_query,
              params,
              ["selecto_total_count"],
              Keyword.take(opts, [:selecto_db_context])
            )

          duration = System.monotonic_time(:millisecond) - start_time
          metadata = %{sql: count_query, params: params, execution_time: duration}

          case result do
            {:ok, {[[count]], _columns, _aliases}} when is_integer(count) and count >= 0 ->
              {:ok, count, metadata}

            {:ok, _other} ->
              {:error, Selecto.Error.query_error("Count query returned an invalid result")}

            error ->
              error
          end
        rescue
          error -> {:error, Selecto.Error.from_reason(error)}
        catch
          :exit, reason ->
            {:error,
             Selecto.Error.connection_error(
               "Database count execution failed",
               Selecto.Error.exit_details(reason)
             )}
        end
      end)
    else
      {:error, %Selecto.Error{} = error} -> {:error, error}
      {:error, reason} -> {:error, Selecto.Error.from_reason(reason)}
    end
  end

  @doc """
  Execute a query as a stream of `{row, columns, aliases}` tuples.

  Streaming is available only when the configured adapter advertises stream
  support and implements `stream/4`. The query passes the complexity check
  before the stream opens; row delivery is bounded by the adapter's stream
  options, not by `:timeout`.
  """
  @spec execute_stream(Selecto.Types.t(), keyword()) :: Selecto.Types.safe_execute_stream_result()
  def execute_stream(selecto, opts \\ [])

  def execute_stream(%Selecto{provider: provider} = selecto, opts) when not is_nil(provider),
    do: Provider.invoke(selecto, :execute_stream, [opts])

  def execute_stream(selecto, opts) do
    Selecto.Telemetry.operation(:stream_open, selecto, fn ->
      typed(fn ->
        scope = stream_scope(selecto)

        if ((opts[:db_context] && scope != :caller) || scope == :producer) &&
             not match?(%{metadata: %{transaction_scope: _}}, selecto.runtime) do
          with :ok <- validate_stream(selecto, opts),
               do: Selecto.ReadClockStream.new(selecto, opts, &do_execute_stream(&1, opts))
        else
          if match?(%{metadata: %{transaction_scope: _}}, selecto.runtime) do
            Selecto.ReadClock.with_query_read(selecto, opts, &do_execute_stream(&1, opts))
          else
            Selecto.ReadClock.with_prepared_read(selecto, opts, &do_execute_stream(&1, opts))
          end
        end
      end)
    end)
  end

  @default_stream_batch_rows 500

  @doc """
  Execute a query as a stream of `{rows, columns, aliases}` batches.

  The same read as `execute_stream/2`. An adapter declaring
  `supports?(:stream_batches)` yields its driver batches whole; any other
  stream (an adapter without it, or a provider) is batched from its rows.
  Each batch holds at most `:max_rows` rows (default `500`) and none is empty.
  """
  @spec stream_batches(Selecto.Types.t(), keyword()) ::
          Selecto.Types.safe_execute_stream_result()
  def stream_batches(selecto, opts \\ []) do
    size = Keyword.get(opts, :max_rows, @default_stream_batch_rows)
    opts = Keyword.put(opts, :max_rows, size)

    case selecto do
      %Selecto{provider: provider} when not is_nil(provider) ->
        with {:ok, stream} <- execute_stream(selecto, opts),
             do: {:ok, rebatch_rows(stream, size)}

      _ ->
        execute_stream(selecto, Keyword.put(opts, :selecto_stream_batches, true))
    end
  end

  # Batches of `size` from a row stream: an element is `{row, columns,
  # aliases}` (execute_stream/2) whose row may itself be `{row, columns}`.
  defp rebatch_rows(stream, size) do
    stream
    |> Stream.chunk_every(size)
    |> Stream.map(fn [first | _] = items ->
      {_row, columns, aliases} = stream_element(first)

      {rows, columns} =
        Enum.map_reduce(items, columns, fn item, columns ->
          {row, item_columns, _aliases} = stream_element(item)
          {row, if(item_columns == [], do: columns, else: item_columns)}
        end)

      {rows, columns, aliases}
    end)
  end

  defp stream_element({{row, columns}, _columns, aliases}) when is_list(row) and is_list(columns),
    do: {row, columns, aliases}

  defp stream_element({row, columns, aliases}), do: {row, columns, aliases}

  @doc false
  def validate_stream(selecto, opts) do
    typed(fn ->
      with {:ok, preview} <- Selecto.ReadClock.preview_stream(selecto, opts),
           {:ok, _stream} <- do_execute_stream(preview, Keyword.put(opts, :validate_stream, true)),
           do: :ok
    end)
  end

  defp stream_scope(selecto) do
    adapter = runtime_adapter(selecto)

    if Selecto.AdapterSupport.callback_available?(adapter, :stream_scope, 1),
      do: adapter.stream_scope(runtime_connection(selecto)),
      else: :unknown
  end

  # A stream is checked for complexity before it opens. Its rows are read
  # lazily by the caller, so the task timeout of execute/2 cannot bound it;
  # adapters bound row delivery (for example `:receive_timeout`).
  defp do_execute_stream(selecto, opts),
    do: within_public_limit(selecto, opts, &do_execute_stream_limited(selecto, &1))

  defp do_execute_stream_limited(selecto, opts) do
    selecto = Selecto.ReadClock.resolve(selecto, opts[:clock])

    with {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
         :ok <- Selecto.Tenant.Prefix.execution(selecto, opts),
         :ok <- Selecto.Tenant.validate_scope(selecto, opts),
         {:ok, selecto} <- prepare_read(selecto),
         :ok <- check_query_complexity(selecto, opts, query_id()) do
      try do
        stream_sql_opts =
          Keyword.drop(opts, [
            :max_rows,
            :receive_timeout,
            :queue_timeout,
            :stream_timeout,
            :stream_producer,
            :validate_stream,
            :selecto_stream_batches
          ])

        {query, aliases, params} = Selecto.gen_sql(selecto, stream_sql_opts)

        case execute_stream_for_context(selecto, query, params, aliases, opts) do
          {:ok, stream} ->
            unit = if opts[:selecto_stream_batches] == true, do: :batch, else: :row
            {:ok, Selecto.Telemetry.Stream.wrap(stream, unit)}

          {:error, error} ->
            {:error, error}
        end
      rescue
        error ->
          {:error, Selecto.Error.from_reason(error)}
      catch
        :exit, reason ->
          {:error,
           Selecto.Error.connection_error(
             "Database stream execution failed",
             Selecto.Error.exit_details(reason)
           )}
      end
    else
      {:error, %Selecto.Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        {:error, Selecto.Error.from_reason(reason)}
    end
  end

  @doc """
  Execute a query expecting exactly one row, returning {:ok, row} or {:error, reason}.

  Useful for queries that should return a single record (e.g., with LIMIT 1 or aggregate functions).
  Returns an error if zero rows or multiple rows are returned.

  ## Examples

      case Selecto.Executor.execute_one(selecto) do
        {:ok, row} ->
          # Handle single row result
          process_single_result(row)
        {:error, :no_results} ->
          # Handle case where no rows were found
        {:error, :multiple_results} ->
          # Handle case where multiple rows were found
        {:error, error} ->
          # Handle database or other errors
      end
  """
  @spec execute_one(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          Selecto.Types.safe_execute_one_result()
  def execute_one(selecto, opts \\ []) do
    Selecto.Telemetry.operation(:execute_one, selecto, fn ->
      typed(fn ->
        Selecto.ReadClock.with_query_read(selecto, opts, fn prepared ->
          do_execute_one(prepared, opts)
        end)
      end)
    end)
  end

  defp do_execute_one(selecto, opts) do
    case do_execute(selecto, opts) do
      {:ok, {[], _columns, _aliases}} ->
        {:error, Selecto.Error.no_results_error()}

      {:ok, {[single_row], _columns, aliases}} ->
        {:ok, {single_row, aliases}}

      {:ok, {_multiple_rows, _columns, _aliases}} ->
        {:error, Selecto.Error.multiple_results_error()}

      {:error, %Selecto.Error{} = error} ->
        {:error, error}
    end
  end

  @doc """
  Execute query using a database adapter.

  This function delegates to the adapter's execute/4 function, allowing
  for different database types like SQLite, MySQL, etc.

  Adapter and driver failures are returned as `Selecto.Error.from_driver/2`
  errors: they never carry the SQL, parameters, connection, or the
  database's own message and detail.
  """
  def execute_with_adapter(adapter, connection, query, params, aliases, opts \\ []) do
    adapter_result =
      if function_exported?(adapter, :execute_query, 4),
        do: adapter.execute_query(connection, query, params, opts),
        else: adapter.execute(connection, query, params, opts)

    case adapter_result do
      {:ok, result} ->
        case Selecto.AdapterSupport.normalize_result(adapter, result) do
          {:ok, normalized} ->
            {:ok, {Map.get(normalized, :rows, []), Map.get(normalized, :columns, []), aliases}}

          {:error, reason} ->
            {:error, driver_error(adapter, reason)}
        end

      {:error, reason} ->
        {:error, driver_error(adapter, reason)}
    end
  rescue
    error -> {:error, Selecto.Error.adapter_raised(adapter, error)}
  catch
    :exit, reason ->
      {:error,
       Selecto.Error.connection_error(
         "Adapter connection failed",
         Map.put(Selecto.Error.exit_details(reason), :adapter, adapter)
       )}
  end

  defp driver_error(adapter, reason),
    do: Selecto.Error.from_driver(reason, Selecto.AdapterSupport.normalize_error(adapter, reason))

  @doc """
  Execute query using connection pool.
  """
  def execute_with_connection_pool(pool_ref, query, params, aliases) do
    case Selecto.ConnectionPool.execute(pool_ref, query, params, prepared: true) do
      {:ok, result} ->
        rows = Map.get(result, :rows, [])
        columns = Map.get(result, :columns, [])
        {:ok, {rows, columns, aliases}}

      {:error, reason} ->
        {:error, Selecto.Error.from_driver(reason, Selecto.Error.from_reason(reason))}
    end
  end

  @doc """
  Validate connection before executing query.

  Returns `:ok` if connection is valid, `{:error, reason}` otherwise.
  """
  def validate_connection(selecto) do
    adapter = runtime_adapter(selecto)
    connection = runtime_connection(selecto)

    if Selecto.AdapterSupport.callback_available?(adapter, :validate_connection, 1) do
      Kernel.apply(adapter, :validate_connection, [connection])
    else
      {:error, "Invalid connection configuration"}
    end
  end

  @doc """
  Get connection statistics for monitoring.

  Returns information about the current connection state.
  """
  def connection_info(selecto) do
    adapter = runtime_adapter(selecto)
    connection = runtime_connection(selecto)

    if Selecto.AdapterSupport.callback_available?(adapter, :connection_info, 1) do
      Kernel.apply(adapter, :connection_info, [connection])
    else
      %{
        type: :unknown,
        value: connection,
        status: :invalid
      }
    end
  end

  defp runtime_connection(selecto), do: Selecto.Runtime.Context.connection(selecto)
  defp runtime_adapter(selecto), do: Selecto.Runtime.Context.adapter(selecto)

  # `deadline` (`{monotonic milliseconds, :caller | :default}`) is set when the
  # adapter enforces the timeout itself; it then receives the time remaining as
  # `:timeout`, with `selecto_default_timeout: true` when the caller gave none.
  defp execute_with_hooks(selecto, hook_options, query_id, start_time, deadline, opts) do
    Hooks.with_hooks(
      selecto,
      fn _selecto, sql, params, context ->
        aliases = Map.get(context, :aliases, [])

        adapter_opts =
          case opts[:selecto_db_context] do
            nil -> deadline_options(deadline)
            db_ctx -> [{:selecto_db_context, db_ctx} | deadline_options(deadline)]
          end

        if query_id != nil or :telemetry.list_handlers(@query_execution_event) != [] do
          qid = query_id || query_id()

          :telemetry.span(@query_execution_event, %{query_id: qid}, fn ->
            result = execute_for_context(selecto, sql, params, aliases, adapter_opts)
            duration = System.monotonic_time(:millisecond) - start_time

            stop_metadata =
              telemetry_stop_metadata(result, qid)
              |> Map.put(:execution_time, duration)

            {result, stop_metadata}
          end)
        else
          execute_for_context(selecto, sql, params, aliases, adapter_opts)
        end
      end,
      hook_options
    )
  end

  defp task_deadline_options(adapter_opts) do
    case Process.get(@task_deadline) do
      nil -> adapter_opts
      deadline -> Keyword.merge(deadline_options(deadline), adapter_opts)
    end
  end

  defp deadline_options(nil), do: []

  defp deadline_options({deadline, :default}),
    do: deadline_options({deadline, :caller}) ++ [selecto_default_timeout: true]

  defp deadline_options({deadline, :caller}),
    do: [timeout: max(deadline - System.monotonic_time(:millisecond), 1)]

  defp hook_options([]),
    do: [
      cache: false,
      cache_ttl: nil,
      cache_namespace: nil,
      include_aliases: true,
      gen_sql_opts: []
    ]

  defp hook_options(opts) do
    [
      cache: Keyword.get(opts, :cache, false),
      cache_ttl: Keyword.get(opts, :cache_ttl),
      cache_namespace: Keyword.get(opts, :cache_namespace),
      include_aliases: true,
      gen_sql_opts: gen_sql_opts(opts)
    ]
  end

  # The execute options that reach the compiler.
  defp gen_sql_opts([]), do: []

  defp gen_sql_opts(opts) do
    Keyword.drop(opts, [
      :clock,
      :default_timezone,
      :timezones,
      :db_context,
      :selecto_db_context,
      :timeout,
      :analyze_complexity,
      :format,
      :format_options,
      :cache,
      :cache_ttl,
      :cache_namespace
    ])
  end

  defp execute_for_context(selecto, query, params, aliases, adapter_opts) do
    adapter = runtime_adapter(selecto)
    adapter_opts = task_deadline_options(adapter_opts)

    Selecto.Telemetry.adapter_query(selecto, query, fn ->
      Selecto.Telemetry.span([:adapter], %{adapter: adapter}, fn ->
        execute_with_adapter(
          adapter,
          runtime_connection(selecto),
          query,
          params,
          aliases,
          read_opts(selecto, adapter_opts)
        )
      end)
    end)
  end

  defp execute_stream_for_context(selecto, query, params, aliases, opts) do
    opts =
      if get_in(selecto.runtime.metadata, [:read_clock_stream_owned]),
        do: Keyword.put(opts, :selecto_read_stream, true),
        else: opts

    # An adapter takes `:timeout` as the limit of the statement only then: the rows of
    # any other stream are bounded by its stream options.
    opts =
      if public_read_timeout(selecto) > 0,
        do:
          opts |> Keyword.merge(call_limit_options()) |> Keyword.put(:selecto_public_read, true),
        else: opts

    execute_with_adapter_stream(
      runtime_adapter(selecto),
      runtime_connection(selecto),
      query,
      params,
      aliases,
      read_opts(selecto, opts)
    )
  end

  defp execute_with_adapter_stream(adapter, connection, query, params, aliases, opts) do
    cond do
      not adapter_supports_stream?(adapter) ->
        {:error,
         Selecto.Error.validation_error(
           "Streaming requires adapter.supports?(:stream) capability",
           %{
             adapter: adapter,
             stream_context: :adapter,
             adapter_contract: :supports_stream,
             unsupported_feature: :stream
           }
         )}

      not Selecto.AdapterSupport.callback_available?(adapter, :stream, 4) ->
        {:error,
         Selecto.Error.validation_error(
           "Adapter declares stream support but does not implement stream/4",
           %{adapter: adapter, stream_context: :adapter, adapter_contract: :stream_callback}
         )}

      opts[:validate_stream] ->
        {:ok, []}

      true ->
        # Batches are handed over whole only by an adapter that declares
        # them; any other adapter streams rows, batched here.
        batches = stream_batches_mode(adapter, opts)

        adapter_opts =
          if batches == :adapter,
            do: opts,
            else: Keyword.delete(opts, :selecto_stream_batches)

        try do
          case adapter.stream(connection, query, params, adapter_opts) do
            {:ok, stream, columns} ->
              {:ok, adapter_stream(stream, List.wrap(columns), aliases, batches, opts)}

            {:ok, stream} ->
              {:ok, adapter_stream(stream, [], aliases, batches, opts)}

            {:error, {:invalid_stream_pool, details}} ->
              {:error,
               Selecto.Error.validation_error(
                 "Streaming requires a valid adapter pool connection reference",
                 details
               )}

            {:error, {:invalid_connection, _connection}} ->
              {:error,
               Selecto.Error.validation_error(
                 "Streaming requires adapter stream support for this connection",
                 %{adapter: adapter}
               )}

            # Normalized as the non-stream path normalizes the same failure.
            {:error, reason} ->
              {:error, Selecto.Error.stream_failure(adapter, reason)}
          end
        rescue
          FunctionClauseError ->
            {:error,
             Selecto.Error.validation_error(
               "Streaming requires adapter stream support for this connection",
               %{adapter: adapter}
             )}

          UndefinedFunctionError ->
            {:error,
             Selecto.Error.validation_error(
               "Adapter stream callback is unavailable",
               %{adapter: adapter, stream_context: :adapter, adapter_contract: :stream_callback}
             )}

          # Raised while the stream opens (a parameter the driver cannot
          # encode): returned as the non-stream path returns it.
          error ->
            {:error, Selecto.Error.adapter_raised(adapter, error)}
        end
    end
  end

  defp stream_batches_mode(adapter, opts) do
    cond do
      opts[:selecto_stream_batches] != true -> :none
      adapter_supports?(adapter, :stream_batches) -> :adapter
      true -> :rebatch
    end
  end

  defp adapter_stream(stream, columns, aliases, :none, _opts),
    do: Stream.map(stream, &{&1, columns, aliases})

  # A driver batch is `{rows, columns}`; an empty one is skipped.
  defp adapter_stream(stream, columns, aliases, :adapter, _opts) do
    stream
    |> Stream.reject(&match?({[], _batch_columns}, &1))
    |> Stream.map(fn {rows, batch_columns} -> {rows, batch_columns || columns, aliases} end)
  end

  defp adapter_stream(stream, columns, aliases, :rebatch, opts) do
    stream
    |> Stream.map(&{&1, columns, aliases})
    |> rebatch_rows(Keyword.get(opts, :max_rows, @default_stream_batch_rows))
  end

  defp adapter_supports?(adapter, feature) do
    Selecto.AdapterSupport.callback_available?(adapter, :supports?, 1) and
      adapter.supports?(feature) == true
  rescue
    _ -> false
  end

  defp adapter_supports_stream?(adapter) do
    Selecto.AdapterSupport.callback_available?(adapter, :supports?, 1) and
      adapter.supports?(:stream)
  rescue
    _ -> false
  end

  defp result_row_count({:ok, {rows, _columns, _aliases}}) when is_list(rows), do: length(rows)
  defp result_row_count(_), do: 0

  defp telemetry_stop_metadata(result, query_id) do
    %{
      query_id: query_id,
      row_count: result_row_count(result),
      status: telemetry_result_status(result)
    }
    |> maybe_put_error_type(result)
  end

  defp telemetry_result_status({:ok, _result}), do: :ok
  defp telemetry_result_status({:error, _reason}), do: :error
  defp telemetry_result_status(_), do: :unknown

  defp maybe_put_error_type(metadata, {:error, %Selecto.Error{type: type}}),
    do: Map.put(metadata, :error_type, type)

  defp maybe_put_error_type(metadata, {:error, reason}),
    do: Map.put(metadata, :error_type, infer_error_type(reason))

  defp maybe_put_error_type(metadata, _), do: metadata

  defp infer_error_type(reason) when is_exception(reason), do: reason.__struct__
  defp infer_error_type(reason) when is_atom(reason), do: reason
  defp infer_error_type(_reason), do: :unknown

  defp prepared_read_result(prepared, execution?, compile, marked?, nodes) do
    if nodes > @max_filter_nodes do
      {:error,
       Selecto.Error.validation_error("Filters are beyond the size Selecto will compile", %{
         reason: :filter_too_large,
         limit: @max_filter_nodes
       })}
    else
      {:ok, record_mark(prepared, marked?), if(execution?, do: compile)}
    end
  end

  defp transform_output_result({:ok, {rows, columns, aliases}} = result, []) do
    if not Selecto.Telemetry.Runtime.enabled?() and
         not Selecto.Telemetry.has_span_handlers?([:selecto, :telemetry, :transform]) do
      result
    else
      transform_rows(rows, columns, aliases, :raw, [])
    end
  end

  defp transform_output_result({:ok, {rows, columns, aliases}} = result, opts) do
    format = Keyword.get(opts, :format, :raw)
    format_options = Keyword.get(opts, :format_options, [])

    if format == :raw and format_options == [] and
         not Selecto.Telemetry.Runtime.enabled?() and
         not Selecto.Telemetry.has_span_handlers?([:selecto, :telemetry, :transform]) do
      result
    else
      transform_rows(rows, columns, aliases, format, format_options)
    end
  end

  defp transform_output_result(error_result, _opts), do: error_result

  defp check_compiled_query(selecto, hook_options, prepared, opts, query_id) do
    case compile(selecto, Keyword.fetch!(hook_options, :gen_sql_opts), prepared) do
      {:ok, compiled, nil} ->
        # Set operations do not resolve joins while compiling.
        with :ok <- analyze_query_complexity(selecto, opts, query_id, compiled.sql) do
          {:ok, compiled}
        end

      {:ok, compiled, joins_in_order} ->
        analysis =
          ComplexityAnalyzer.analyze_resolved(
            selecto,
            joins_in_order,
            opts
          )

        with :ok <- complexity_outcome(analysis, query_id, compiled.sql) do
          {:ok, compiled}
        end

      {:raised, %Selecto.Builder.ScopeRefusal{} = refusal, _stacktrace} ->
        # A scope comparison the adapter's storage cannot make exact is a
        # typed refusal, never a raise.
        {:error, Selecto.Error.from_reason(refusal)}

      {:raised, exception, stacktrace} ->
        # A query the check rejects is rejected even when it cannot compile,
        # as when the check ran before compiling; otherwise the compile
        # error is raised as before.
        with :ok <- analyze_query_complexity(selecto, opts, query_id, nil) do
          reraise exception, stacktrace
        end
    end
  end

  defp log_complexity_warning(sql, warning) do
    if ComplexityWarnings.log?(sql, warning) do
      Logger.warning("[Selecto] Query complexity: #{warning}")
    end
  end

  defp capture_execution_read(selecto),
    do: capture_read(selecto, fn -> Selecto.gen_sql_with_joins(selecto, []) end)

  # Host SQL text says nothing about what it reads, so it keeps its sample.
  defp capture_read(selecto, build) do
    {_statement, marked?, _nodes} = captured = Provenance.capture(build)

    if Selecto.ReadClock.unresolved?(selecto) and
         (marked? or Provenance.config_text?(selecto)),
       do: Selecto.ReadClock.require_clock!()

    captured
  end

  defp transform_rows(rows, columns, aliases, format, format_options) do
    case Selecto.Telemetry.span([:transform], %{}, fn ->
           Formats.transform(
             {rows, columns, aliases},
             format,
             format_options
           )
         end) do
      {:ok, transformed_result} ->
        {:ok, transformed_result}

      {:error, transform_error} ->
        {:error,
         Selecto.Error.transformation_error("Output format transformation failed", %{
           format: format,
           options: format_options,
           error: transform_error
         })}
    end
  end
end
