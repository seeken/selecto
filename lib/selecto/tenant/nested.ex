defmodule Selecto.Tenant.Nested do
  @moduledoc false

  # A query limited to a tenant may embed another query: IN, ANY/ALL, EXISTS, a
  # CTE body, a subquery join, a LATERAL body or a set operand. A nested query
  # that reads a relation declaring a tenant field must itself be bound to that
  # tenant; it is never given the outer one. The rule is checked when a nested
  # query is added (`ensure!/2`) and again when the statement is compiled
  # (`compile/3`), so a tenant attached to the outer query afterwards is covered
  # too.
  #
  # A nested query on a shared table (its root declares no tenant field) is
  # accepted while everything it reads is shared. Where it reaches a tenant
  # relation, `Selecto.Builder.Association.carried_tenant/3` has no tenant to
  # carry there and calls `ensure_no_relation!/3`. A query with a tenant of its
  # own is held to it on each relation it reaches by `ensure_reach!/4`, which also
  # refuses a relation that declares no tenant field but has a field called like
  # the outer tenant's: nothing says whether that is the tenant.
  #
  # A query the host limited with a required filter although its root declares
  # no tenant field (`Selecto.Tenant.tenant_limits/1`) reads shared tables only:
  # the domain does not say which column the tenant is, so it is never inferred.
  #
  # Queries the core builds from a declared association (`declared?`) pair their
  # own tenant columns and are not checked here; what they embed is.
  #
  # A domain never leads from a shared table to a tenant's. A query member that a domain
  # with a shared root declares in Elixir (`mark_member/2`) is therefore refused when it is
  # compiled in a statement, if it or a query in it reads a tenant's table, whatever it is
  # limited to. The same member as data does not load.
  #
  # Limits also reach the other way. Once the statement is compiled, every query
  # that it nests is held to what the host limited any other one to, at every depth
  # and in every set operand (`check_statement!/0`), and so are the tenant relations
  # that its outer query and its operands join. Their own tables are not: a query
  # without a tenant may nest a limited one.
  #
  # The scope lives in the process dictionary because a nested query is also
  # compiled by adapters, through the public `Selecto.to_sql/2`. Host callbacks
  # and the reads they run are not part of the statement: `apart/1` clears it.

  # `Selecto.Tenant.Scope.verdict/2` holds the rule itself.

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.SetOperations
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Runtime.Connections
  alias Selecto.Tenant
  alias Selecto.Tenant.NestedRows
  alias Selecto.Tenant.Prefix
  alias Selecto.Tenant.Scope

  # What is being compiled: the query, the frame around it, and the query that
  # host code wrote, which is the `reader` of whatever its parts reach. The
  # scopes in `enclosing` limit the reader, and those in `limits` what the query
  # embeds. Most statements embed nothing, so the latter, like the reader's own
  # `scope`, are worked out when first needed. The scopes in `outside` are those of
  # `enclosing` that are not of operands combined with the reader. `root` tells the
  # outer query, or the set operand of it, that the query is or is nested in; it is
  # nil in a compile that is no part of a statement. `member` is the name of the query member
  # of a shared root that the query is, or is nested in.
  defstruct [
    :query,
    :around,
    :reader,
    :scope,
    :limits,
    :root,
    :member,
    nested?: false,
    shared_only?: false,
    public?: false,
    enclosing: [],
    outside: []
  ]

  @frame {__MODULE__, :frame}
  @parts {__MODULE__, :parts}
  @rows {__MODULE__, :rows}
  @built {__MODULE__, :built}
  @tenant_codes [:missing_tenant_scope, :tenant_scope_mismatch]

  @doc """
  Refuses a query inside `term` that is not bound to the outer query's tenant.
  A function is called for the term only when the outer query has a tenant, or was
  moved to another connection. A query on another connection than the outer one is
  refused too (`Selecto.Runtime.Connections`).
  """
  @spec ensure!(Selecto.t(), term()) :: :ok
  def ensure!(outer, builder) when is_function(builder, 0) do
    if own_limits(outer) == [] and not Connections.moved?(outer),
      do: :ok,
      else: ensure!(outer, builder.())
  end

  def ensure!(outer, term) do
    queries = queries(term)
    :ok = Connections.ensure!(outer, queries)

    case Enum.reject(queries, &own_part?/1) do
      [] -> :ok
      queries -> ensure_queries!(queries, own_limits(outer))
    end
  end

  defp ensure_queries!(_queries, []), do: :ok

  defp ensure_queries!(queries, limits) do
    Enum.each(queries, fn query ->
      check!(query, limits)
      Enum.each(operands(query), &check_relations!(&1, limits))
    end)
  end

  @doc """
  Refuses a query inside `term`, added to a query that was moved to another
  connection, which the compiled statement no longer tells from the first one.
  """
  @spec ensure_connection!(Selecto.t(), term()) :: :ok
  def ensure_connection!(outer, term) do
    if Connections.moved?(outer), do: Connections.ensure!(outer, queries(term)), else: :ok
  end

  @doc "Compiles `query` with `builder`, holding what it embeds to its tenant."
  @spec compile(Selecto.t(), boolean(), (-> result)) :: result when result: term()
  def compile(query, declared?, builder) do
    case Process.get(@frame) do
      nil -> statement(limits_of(query), fn -> compile_in(nil, query, declared?, builder) end)
      frame -> compile_in(frame, query, declared?, builder)
    end
  end

  defp compile_in(around, query, declared?, builder) do
    with_frame(enter(around, query, declared?), fn ->
      check_subquery_joins!(query)
      result = builder.()
      around = readers(Process.get(@frame).around)
      Process.put(@rows, [{query, around} | Process.get(@rows, [])])
      result
    end)
  end

  @doc """
  Keeps `query`, which the builder of a CTE or LATERAL gave to the statement being
  compiled, for `built/1`, so that no check of the statement runs host code again.
  """
  @spec keep(query, term()) :: query when query: term()
  def keep(query, key) do
    if built = Process.get(@built), do: Process.put(@built, [{key, query} | built])
    query
  end

  @doc "The queries that the statement being compiled built for `key`."
  @spec built(term()) :: [term()]
  def built(key), do: for({built, query} <- Process.get(@built, []), built === key, do: query)

  # The queries around the one being compiled, the nearest first.
  defp readers(%{query: %Selecto{} = query} = frame), do: [query | readers(frame.around)]
  defp readers(_none), do: []

  # A public read without a tenant accepts a query on a tenant's table for any filter
  # on its tenant column (`ensure_shared_root!/1`), so there each of them is a limit
  # that the others are held to.
  defp limits_of(query), do: if(Tenant.shared_only?(query), do: :all, else: :host)

  # A builder may run a statement of its own while this one is compiled.
  defp statement(kind, compile) do
    around = for key <- [@parts, @rows, @built], do: {key, Process.delete(key)}
    Process.put(@built, [])

    try do
      result = compile.()
      check_statement!(Process.get(@parts, []), kind)
      # Last, so that a query that is refused for its limits is refused for these.
      for {query, readers} <- Enum.reverse(Process.get(@rows, [])),
          do: :ok = NestedRows.hold!(query, readers)

      result
    after
      for {key, value} <- around,
          do: if(value, do: Process.put(key, value), else: Process.delete(key))
    end
  end

  defp enter(nil, query, _declared?) do
    shared_only? = Tenant.shared_only?(query)
    if shared_only?, do: ensure_shared_root!(query)

    %__MODULE__{
      query: query,
      reader: query,
      root: 0,
      shared_only?: shared_only?,
      public?: query.public_read
    }
  end

  defp enter(around, query, declared?) do
    :ok = Connections.ensure_part!(around.query, query)
    member = around.member || (around.root && query.set[:shared_root_member])
    ensure_shared_member!(member, query, Tenant.domain_tenant_field(query))

    if declared? or own_part?(query) do
      ensure_own_part!(query, around)
      %{around | query: query, around: around, limits: nil}
    else
      ensure_valid!(query)
      if around.shared_only?, do: ensure_shared_root!(query)
      enclosing = limits()
      operand? = not is_nil(SetOperations.latest(around.query))

      # Operands were compared with each other when they were combined, and with
      # what is around them when the combined query was entered.
      scope = if not operand?, do: check!(query, enclosing)
      frame = place(around, operand?)
      if is_nil(SetOperations.latest(query)), do: record(frame, {:query, query, scope})

      %{
        frame
        | query: query,
          around: Process.get(@frame),
          reader: query,
          member: member,
          scope: scope,
          shared_only?: around.shared_only?,
          public?: around.public? or query.public_read,
          enclosing: enclosing,
          outside: if(operand?, do: around.outside, else: enclosing)
      }
    end
  end

  defp place(%{root: nil}, _operand?), do: %__MODULE__{}

  defp place(%{nested?: false}, true),
    do: %__MODULE__{root: :erlang.unique_integer([:positive])}

  defp place(around, _operand?), do: %__MODULE__{root: around.root, nested?: true}

  defp record(%{root: nil}, _part), do: :ok

  defp record(frame, part) do
    Process.put(@parts, [{part, frame.root, frame.nested?} | Process.get(@parts, [])])
    :ok
  end

  # Most statements nest nothing, and most of the others are not limited in what
  # they nest.
  defp check_statement!(parts, kind) do
    nested =
      for {{:query, query, scope}, root, true} <- parts, do: {query, scope, root}

    limits =
      for {query, _scope, root} <- nested,
          limit = Scope.of(query, kind),
          Scope.limited?(limit),
          uniq: true,
          do: {limit, root}

    if limits != [], do: parts |> Enum.reverse() |> Enum.each(&check_part!(&1, limits, kind))
    :ok
  end

  defp check_part!({{:query, query, scope}, _root, true}, limits, kind) do
    own = Scope.of(query, kind)
    hold!(scope || Scope.of(query, :all), for({limit, _root} <- limits, limit != own, do: limit))
  end

  # The table of a set operand is held to what the others nest. An ordinary filter
  # of it says nothing, as beside a limited operand.
  defp check_part!({{:query, query, _scope}, root, false}, limits, _kind),
    do: hold!(Scope.of(query, :host), for({limit, of} <- limits, of != root, do: limit))

  # A reader that is limited on its own table passes that on to the relations it
  # reaches by the same column.
  defp check_part!({{:relation, query, reader, target, target_alias}, _root, _}, limits, kind) do
    field = Scope.tenant_field(target)

    if field && not Selecto.Retarget.bound_target?(query, target_alias) do
      scope = Scope.of(reader, :all)
      own = Scope.of(reader, kind)

      if not Scope.carries?(scope, field) and
           Enum.any?(limits, fn {limit, _root} ->
             limit != own and binds?(limit, field) and
               not joined?(own, query, target, target_alias, limit)
           end),
         do: refuse!(scope, {:relation, field}, :statement)
    end
  end

  defp joined?(scope, query, target, target_alias, %{limits: [_ | _] = limits}),
    do: Enum.all?(limits, &Scope.joined?(scope, query, target, target_alias, &1))

  defp joined?(_scope, _query, _target, _target_alias, _limit), do: false

  defp hold!(scope, limits) do
    # A host's filter on a table without a tenant is about that table alone.
    scope = if Scope.shared?(scope), do: %{scope | marks: []}, else: scope

    for limit <- limits do
      verdict =
        cond do
          limit.limits != [] -> Scope.verdict(scope, %{limit | marks: []})
          Scope.limited?(scope) -> :ok
          true -> unbound(scope, limit)
        end

      if verdict != :ok, do: refuse!(scope, verdict, :statement)
    end
  end

  # A limit on a table that declares no tenant tells only by the column's name that
  # it is one.
  defp unbound(scope, limit) do
    Enum.find_value(scope.columns, :ok, fn {column, _role} ->
      if binds?(limit, column), do: {:unbound, column}
    end)
  end

  defp binds?(%{limits: [_ | _]}, _column), do: true
  defp binds?(%{marks: marks}, column), do: Tenant.column_conditions(marks, column) != {[], []}

  # A query is refused inside another one as it is alone: where its domain requires
  # a tenant that it doesn't have, and where its tenant has no column to limit.
  defp ensure_valid!(query) do
    if Tenant.unbindable_tenant?(query), do: refuse!(Scope.of(query, :all), :unbindable)

    with {:error, error} <- Tenant.validate_scope(query),
         do: ScopeRefusal.unsupported!(error, :missing_tenant_scope)
  end

  @doc """
  Refuses the step of a recursive query that is not limited as its anchor is.
  Their rows end up in one result, as those of set operands do.
  """
  @spec ensure_step!(Selecto.t(), Selecto.t()) :: :ok
  def ensure_step!(anchor, step) do
    with false <- own_part?(anchor) or own_part?(step),
         {:error, difference} <- compare_step(anchor, step) do
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "the step of a recursive query and its anchor cannot mix tenant scopes: #{difference}",
          %{code: :tenant_scope_mismatch}
        ),
        :tenant_scope_mismatch
      )
    end

    :ok
  end

  defp compare_step(anchor, step) do
    if Prefix.attached(anchor) == Prefix.attached(step),
      do: combine(anchor, step),
      else: {:error, "they have different tenant prefixes"}
  end

  # The context of a retarget and a query member the domain declares as data
  # belong to the query that reads them.
  defp own_part?(%{set: %{retarget_context: _}}), do: true
  defp own_part?(%{set: %{query_member_tenant_field: _}}), do: true
  defp own_part?(_query), do: false

  # A part is limited by the query it belongs to, so it is not compared with
  # that. Where nothing limits it, its query has no tenant to give: a shared root
  # with a declared member, or a tenant attached after a retarget to a shared
  # table, inside a limited query or not.
  defp ensure_own_part!(query, around) do
    case query do
      %{set: %{query_member_tenant_field: nil}} ->
        ensure_name!(around, query.domain.source)

      %{set: %{query_member_tenant_field: _}} ->
        record(%{around | nested?: true}, {:query, query, nil})

      _query ->
        :ok
    end

    with true <- own_part?(query) and not Selecto.Retarget.bound_context?(query),
         %{columns: [{column, _role} | _]} = scope <- Scope.of(query, :all),
         false <- Scope.limited?(scope) or limits() == [],
         do: refuse!(scope, {:unbound, column})

    :ok
  end

  # The scopes that limit what the current query embeds.
  defp limits do
    case Process.get(@frame) do
      nil ->
        []

      frame ->
        frame = with_limits(frame)
        Process.put(@frame, frame)
        frame.limits
    end
  end

  defp with_limits(%{limits: nil} = frame) do
    around = frame.around && with_limits(frame.around)
    limits = frame_limits(frame) ++ if(around, do: around.limits, else: [])
    %{frame | around: around, limits: limits}
  end

  defp with_limits(frame), do: frame

  defp frame_limits(%{query: query, reader: query, scope: %Scope{} = scope}),
    do: Enum.filter([scope], &Scope.limited?/1)

  defp frame_limits(%{query: query}), do: own_limits(query)

  @doc "Refuses a read of a tenant relation by a query limited on a root without a tenant field."
  @spec ensure_unlimited!(Selecto.t()) :: :ok
  def ensure_unlimited!(query) do
    if Tenant.tenant_limits(query) == [],
      do: :ok,
      else: refuse_undeclared!(Scope.of(query, :all))
  end

  @spec refuse_undeclared!(Scope.t()) :: no_return()
  defp refuse_undeclared!(scope),
    do: refuse!(scope, {:undeclared, scope, "a relation that belongs to a tenant"})

  @doc """
  Refuses a nested query that reaches a relation with the tenant field `field`,
  as `target_alias` of `reader`, without a tenant of its own. The target of a
  retarget that is itself bound is no such relation.
  """
  @spec ensure_no_relation!(Selecto.t(), String.t(), String.t()) :: :ok
  def ensure_no_relation!(query, target_alias, field) do
    case Process.get(@frame) do
      %{enclosing: [_ | _] = enclosing, reader: reader} ->
        own = host_scope(reader)

        cond do
          Selecto.Retarget.bound_target?(query, target_alias) -> :ok
          # What a set operand says itself of a relation it joins.
          Enum.all?(enclosing, &(&1 == own)) -> :ok
          marked = Enum.find(enclosing, &(&1.marks != [])) -> refuse_undeclared!(marked)
          true -> refuse!(Scope.of(reader, :all), {:relation, field})
        end

      _frame ->
        :ok
    end
  end

  @doc """
  Refuses `query` to reach the relation `target` as `target_alias`, from
  `source` as `source_alias`, unless each column that limits the query, or one
  around it, is held there too. Most domains have one tenant column and most
  queries stand alone, so this is seldom more than a look at the frame.
  `carried?` says that the caller holds the target to the query's own limits.
  """
  @spec ensure_reach!(
          Selecto.t(),
          {map() | nil, String.t()},
          {map() | nil, String.t()},
          boolean()
        ) :: :ok
  def ensure_reach!(query, source, target, carried? \\ false)
  def ensure_reach!(_query, _source, {nil, _target_alias}, _carried?), do: :ok

  def ensure_reach!(query, {source, source_alias}, {target, target_alias}, carried?) do
    frame =
      Process.get(@frame) || %__MODULE__{reader: query, shared_only?: Tenant.shared_only?(query)}

    ensure_shared_member!(frame.member, frame.reader, Scope.tenant_field(target))
    if frame.shared_only?, do: ensure_shared!(frame.reader, target, target_alias)
    record(frame, {:relation, query, frame.reader, target, target_alias})

    own? =
      not carried? and match?([_tenant, _scope], Tenant.domain_tenant_columns(frame.reader))

    cond do
      (frame.enclosing == [] and not own?) or
          Selecto.Retarget.bound_target?(query, target_alias) ->
        :ok

      is_nil(Scope.tenant_field(target)) ->
        ensure_name!(frame, target)

      true ->
        hop = %{source: source, target: target, root?: root?(query, source_alias)}
        reach!(frame, hop, own?)
    end
  end

  @doc "Whether the domain that the query was made from starts on a table that all tenants share."
  @spec shared_root?(Selecto.t()) :: boolean()
  def shared_root?(query) do
    origin = Tenant.retarget_origin(query)
    is_nil(Tenant.domain_tenant_field(query)) and (is_nil(origin) or shared_root?(origin))
  end

  @doc """
  Marks what a query member, declared in Elixir by a domain with a shared root, gave as its
  query. A member declared as data was judged when the domain was loaded.
  """
  @spec mark_member(term(), String.t()) :: term()
  def mark_member(%Selecto{set: %{query_member_tenant_field: _}} = member, _name), do: member
  def mark_member(%Selecto{} = query, name), do: put_in(query.set[:shared_root_member], name)
  def mark_member(other, _name), do: other

  defp ensure_shared_member!(member, _query, field) when is_nil(member) or is_nil(field), do: :ok

  defp ensure_shared_member!(member, query, field),
    do: refuse!(Scope.of(query, :all), {:shared_member, member, field}, :statement)

  @doc """
  Refuses the join table of `through`, which no schema of the domain describes, reached by
  `query` from `source`. Its rows may be those of any tenant, so a query with a tenant and
  a public read are refused. A row of a tenant in `source` says nothing about them: two
  tenants may have the same id, and one may link to the id of another. Scope keys that pair
  the tenant field of `source` with a column of the join table do. Host code without a
  tenant reads the rows of all.
  """
  @spec ensure_described!(Selecto.t(), map() | nil, map()) :: :ok
  def ensure_described!(query, source, through) do
    tenant = is_map(source) && Scope.tenant_field(source)
    paired = Core.map_value(through, :source_scope_key)

    if tenant && paired && to_string(paired) == to_string(tenant) &&
         Core.map_value(through, :through_scope_key) do
      :ok
    else
      frame = Process.get(@frame) || %__MODULE__{reader: query, public?: query.public_read}
      reader = frame.reader

      if frame.public? or frame.enclosing != [] or Scope.limited?(Scope.of(reader, :host)),
        do:
          refuse!(Scope.of(reader, :all), {:undescribed_table, Core.map_value(through, :table)}),
        else: :ok
    end
  end

  # A public read without a tenant. A required filter on the tenant column of one
  # joined relation limits every other one too, by value.
  defp ensure_shared!(reader, target, target_alias) do
    field = Scope.tenant_field(target)

    if not is_nil(field) and is_nil(Tenant.attached_tenant_id(reader)) and
         Scope.passed_on(reader, target_alias, field) == :none,
       do: refuse!(Scope.of(reader, :all), {:shared_only, field})
  end

  # The table that a query inside such a read, or the read itself after a retarget,
  # starts from.
  defp ensure_shared_root!(query) do
    field = Tenant.domain_tenant_field(query)

    if not is_nil(field) and match?({:error, _error}, Tenant.tenant_boundary(query)),
      do: refuse!(Scope.of(query, :all), {:shared_only, field})
  end

  # A reader that has a tenant reads the relation inside another query as it does
  # beside one, or alone.
  defp ensure_name!(%{enclosing: []}, _target), do: :ok

  defp ensure_name!(frame, target) do
    reader = frame.scope || Scope.of(frame.reader, :all)
    around = if Scope.tenanted?(reader), do: frame.outside, else: frame.enclosing

    with reason when reason != :ok <- Scope.reach_name(target, Enum.flat_map(around, & &1.limits)),
         do: refuse!(reader, reason)
  end

  defp reach!(frame, hop, own?) do
    reader = frame.scope || Scope.of(frame.reader, :all)

    with :ok <- if(own?, do: Scope.reach_own(reader, hop), else: :ok),
         :ok <- reach_enclosed(reader, hop.target, frame) do
      :ok
    else
      reason -> refuse!(reader, reason)
    end
  end

  # `ensure_no_relation!/3` refuses a shared reader, which has no tenant to pass on.
  defp reach_enclosed(reader, target, frame) do
    enclosing = if Scope.tenanted?(reader), do: frame.enclosing, else: []

    Enum.find_value(enclosing, :ok, fn outer ->
      case Scope.reach(reader, target, outer.limits) do
        :ok -> nil
        # A set operand is not held to what it says itself.
        reason -> if outer != host_scope(frame.reader), do: reason
      end
    end)
  end

  # The reader's own table, not one that a related read or an aggregate stands on.
  defp root?(%{set: set}, source_alias) do
    source_alias in ["selecto_root", "selecto_rr_owner"] and
      set[:related_row_condition] != true and set[:related_row_owner] != true
  end

  @doc "Runs host code, or a read it starts, outside the statement being compiled."
  @spec apart((-> result)) :: result when result: term()
  def apart(fun), do: with_frame(nil, fun)

  @doc """
  The scopes of the operands that a set operation of two queries combines, each
  different one once, or how they differ when they read different tenants.
  """
  @spec combine(Selecto.t(), Selecto.t()) :: {:ok, [Scope.t()]} | {:error, String.t()}
  def combine(left, right) do
    left_scopes = operand_scopes(left)
    right_scopes = operand_scopes(right)
    scopes = left_scopes ++ Enum.reject(right_scopes, &(&1 in left_scopes))

    with :ok <- siblings(scopes, left_scopes, right_scopes) do
      ensure_operands!(right, left_scopes, right_scopes)
      ensure_operands!(left, right_scopes, left_scopes)
      {:ok, scopes}
    end
  end

  defp operand_scopes(query) do
    case SetOperations.latest(query) do
      nil -> [host_scope(query)]
      %{tenant_scopes: scopes} -> scopes
    end
  end

  defp host_scope(query) do
    %{
      Scope.of(query, :host)
      | comparable: Tenant.set_operation_scope(query),
        required?: Tenant.tenant_required?(query)
    }
  end

  defp siblings(scopes, left, right) do
    cond do
      Enum.any?(scopes, &undeclared_filter?/1) ->
        with :ok <- uniform(scopes, & &1.comparable),
             do: scopes |> Enum.reject(& &1.tenantless?) |> uniform(& &1.marks)

      Enum.any?(scopes, &Scope.limited?/1) ->
        with :ok <- beside(right, left), do: beside(left, right)

      true ->
        scopes
        |> Enum.filter(&(&1.columns != [] or &1.required?))
        |> uniform(& &1.required?)
    end
  end

  # An operand with a required filter, the host's or the domain's, that nothing
  # declares to be a tenant. Operands are then compared filter by filter.
  defp undeclared_filter?(scope) do
    (scope.marks != [] and not scope.tenantless?) or
      (scope.columns == [] and match?({:tenant_scope, %{row: %{}}}, scope.comparable))
  end

  defp uniform(scopes, fun) do
    case Enum.uniq_by(scopes, fun) do
      [one, other | _] -> {:error, difference(one, other)}
      _same -> :ok
    end
  end

  defp beside(scopes, limits) do
    pairs =
      for limit <- limits, Scope.limited?(limit), scope <- scopes, do: {scope, limit}

    Enum.find_value(pairs, :ok, fn {scope, limit} ->
      case beside_limited(scope, limit) do
        :ok -> nil
        reason -> {:error, scope |> explain(reason) |> elem(1)}
      end
    end)
  end

  # A tenant attached without a declared field does not say which tables are
  # shared, so every operand beside it must be bound.
  defp beside_limited(scope, limit) do
    if Scope.shared?(scope) and (scope.required? or limit.explicit?),
      do: :unpaired,
      else: Scope.verdict(scope, limit)
  end

  # A shared operand may reach a tenant relation. Operands that were combined
  # with a limited one before have been checked.
  defp ensure_operands!(query, beside, own) do
    limits = Enum.filter(beside, &Scope.limited?/1)

    if limits != [] and not Enum.any?(own, &Scope.limited?/1),
      do: Enum.each(operands(query), &check_relations!(&1, limits))

    :ok
  end

  defp with_frame(frame, fun) do
    previous = Process.get(@frame)
    put_frame(frame)

    try do
      fun.()
    after
      put_frame(previous)
    end
  end

  defp put_frame(nil), do: Process.delete(@frame)
  defp put_frame(frame), do: Process.put(@frame, frame)

  # A subquery join is rendered when it is added, so it is compiled once more
  # here, where it is part of the statement. A combined query still holds the
  # joins of its left operand, which checks them itself. They are compiled in the order
  # they were added: the map's own order differs from one run of the VM to the next, and
  # the first part that is refused decides the code.
  defp check_subquery_joins!(%{set: %{set_operations: [_ | _]}}), do: :ok

  defp check_subquery_joins!(%{set: %{dynamic_joins: joins} = set}) when map_size(joins) > 0 do
    added = List.wrap(set[:active_joins])
    rest = joins |> Map.drop(added) |> Map.keys() |> Enum.sort_by(&to_string/1)

    for id <- added ++ rest,
        %{subquery_query: %Selecto{} = subquery} <- [joins[id]],
        do: Selecto.gen_sql(subquery, [])

    :ok
  end

  defp check_subquery_joins!(_query), do: :ok

  # Which relations a query on a shared table reads is known once it is
  # compiled. Anything else wrong with it is reported by the statement.
  defp check_relations!(query, limits) do
    if shared_root_reaching_tenant?(query, limits) do
      try do
        with_frame(%__MODULE__{limits: limits}, fn -> Selecto.gen_sql(query, []) end)
      rescue
        refusal in ScopeRefusal ->
          if refusal.reason in @tenant_codes, do: reraise(refusal, __STACKTRACE__)

        _error ->
          :ok
      end
    end

    :ok
  end

  defp shared_root_reaching_tenant?(%Selecto{domain: domain} = query, scopes) do
    schemas = Map.get(domain, :schemas) || Map.get(domain, "schemas") || %{}
    limits = Enum.flat_map(scopes, & &1.limits)

    is_nil(Tenant.domain_tenant_field(query)) and
      Enum.any?(schemas, fn {_name, schema} ->
        Scope.tenant_field(schema) || Enum.any?(limits, &Scope.unnamed?(schema, &1))
      end)
  end

  # The scope of the query, unless it is a combined one or nothing limits it.
  defp check!(_query, []), do: nil

  defp check!(query, limits) do
    operands = operands(query)
    scopes = Enum.map(operands, &Scope.of(&1, :all))

    for scope <- scopes, limit <- limits do
      with reason when reason != :ok <- Scope.verdict(scope, limit), do: refuse!(scope, reason)
    end

    # Around a query without a tenant column nothing else tells whose rows an unknown
    # table holds.
    if limit = Enum.find(limits, & &1.shared_only?) do
      for {operand, scope} <- Enum.zip(operands, scopes),
          scope.columns == [],
          not Tenant.described?(operand),
          do: refuse!(scope, {:undescribed, limit})
    end

    if match?([_one], scopes), do: hd(scopes)
  end

  # Set operands are siblings: only what the host bound makes one speak for the
  # others, not a filter that one of them happens to have.
  defp own_limits(nil), do: []

  defp own_limits(query) do
    case SetOperations.latest(query) do
      nil -> [Scope.of(query, :all)]
      _operation -> operand_scopes(query)
    end
    |> Enum.filter(&Scope.limited?/1)
  end

  defp operands(query) do
    case SetOperations.latest(query) do
      nil -> [query]
      %{left_query: left, right_query: right} -> operands(left) ++ operands(right)
    end
  end

  defp queries(%Selecto{} = query), do: [query]
  defp queries(%_{}), do: []
  defp queries(term) when is_tuple(term), do: term |> Tuple.to_list() |> queries()
  defp queries(terms) when is_list(terms), do: Enum.flat_map(terms, &queries/1)
  defp queries(_term), do: []

  @spec refuse!(Scope.t(), term()) :: no_return()
  @spec refuse!(Scope.t(), term(), atom()) :: no_return()
  defp refuse!(scope, reason, around \\ :enclosing) do
    {code, message} = explain(scope, reason, around)

    error =
      Selecto.Error.validation_error(message, %{
        code: code,
        domain: scope.name,
        tenant_field: with([{column, _role} | _] <- scope.columns, do: column, else: (_ -> nil))
      })

    if around == :statement or
         match?({kind, _} when kind in [:shared_only, :undescribed_table], reason),
       do: Tenant.record_refusal(error)

    ScopeRefusal.unsupported!(error, code)
  end

  # The scope is one of a nested query or a set operand: what is around it.
  defp explain(scope, reason, place \\ :enclosing) do
    query = "the query on #{inspect(scope.name)}"

    around =
      case place do
        :enclosing -> "the query it is nested in or combined with"
        :statement -> "another query nested in the same statement"
      end

    case reason do
      {:unbound, column} ->
        {:missing_tenant_scope,
         "#{query} has no tenant on its column #{inspect(column)}, but #{around} is limited to " <>
           "one; #{bind_advice(scope, column)}"}

      {:origin, column} ->
        {:missing_tenant_scope,
         "#{query} has no tenant on the column #{inspect(column)} of the table it was retargeted " <>
           "from, but #{around} is limited to one; #{bind_advice(scope.origin, column)} before " <>
           "its retarget"}

      {:unbound_name, table, column} ->
        table = inspect(table[:source_table])

        {:missing_tenant_scope,
         "#{query} reads #{table}, which has a field #{inspect(column)} and no declared tenant, " <>
           "and #{around} is limited on its tenant column of that name; declare the tenant_field " <>
           "of #{table} in that domain and bind the query to the tenant; if #{inspect(column)} " <>
           "means something else there, say so by declaring the column that is the tenant"}

      {:mismatch, column} ->
        {:tenant_scope_mismatch,
         "#{query} is bound to another tenant on its column #{inspect(column)} than #{around}"}

      {:undecidable, %{subquery?: true} = limit} ->
        {:missing_tenant_scope,
         "#{around} limits #{inspect(limit.column)} with a subquery, so #{query} cannot be " <>
           "compared with it; to read the tenants a user may see, filter by a list of their ids, " <>
           "or write that subquery on a domain that declares no tenant_field"}

      {:undecidable, limit} ->
        {:missing_tenant_scope,
         "#{around} has conditions on #{inspect(limit.column)} that leave no list of ids, so " <>
           "#{query} cannot be compared with it; #{list_advice(limit)}"}

      {:undecidable_own, limit} ->
        {:missing_tenant_scope,
         "#{query} has conditions on #{inspect(limit.column)} that leave no list of ids, so it " <>
           "cannot be compared with #{around}; #{list_advice(limit)}"}

      {:undecided, column} ->
        {:missing_tenant_scope,
         "#{inspect(column)} is the tenant_field of one domain and the writes.scope.tenant field " <>
           "of another, so #{query} cannot be compared with #{around}; declare it alike in both"}

      :unpaired ->
        {:missing_tenant_scope,
         "#{query} has no tenant column that #{around} is limited on; limit both on the same one"}

      {:reached, target, column} ->
        {:missing_tenant_scope,
         "#{query} reads #{inspect(target[:source_table])}, which has the tenant column " <>
           "#{inspect(column)}, without a limit on it there; read that table with a query of its " <>
           "own that is limited on #{inspect(column)}"}

      :tenant_table ->
        {:missing_tenant_scope,
         "#{query} reads a table that its domain declares with a tenant field under schemas, and " <>
           "#{around} is limited to a tenant; declare source.tenant_field on that domain and " <>
           "call Selecto.with_tenant/2 on the query"}

      {:undeclared, limited, read} ->
        {:missing_tenant_scope,
         "the query on #{inspect(limited.name)} is limited by a required tenant filter, but " <>
           "Selecto cannot tell which column is the tenant, so it cannot bind #{read}; " <>
           declare_advice(limited)}

      {:relation, tenant_field} ->
        {:missing_tenant_scope,
         "#{query} has no tenant, but it reads a relation that belongs to one " <>
           "(#{inspect(tenant_field)}) and #{around} is limited to one; " <>
           shared_root_advice(tenant_field)}

      {:shared_only, _tenant_field} when scope.marks != [] ->
        explain(scope, {:undeclared, scope, "a relation that belongs to a tenant"}, place)

      {:shared_only, tenant_field} ->
        {:missing_tenant_scope,
         "#{query} has no tenant, but it reads a relation that belongs to one " <>
           "(#{inspect(tenant_field)}); #{shared_root_advice(tenant_field)}"}

      {:shared_member, member, tenant_field} ->
        {:missing_tenant_scope,
         "#{query}, in the query member #{inspect(member)}, reads a table that belongs to a tenant " <>
           "(#{inspect(tenant_field)}), and the domain that declares the member starts on a table " <>
           "that all tenants share; start the domain on the tenant's table"}

      {:undescribed_table, table} ->
        {:missing_tenant_scope,
         "#{query} reaches the join table #{inspect(table)}, and " <>
           "the domain does not say whose rows it has; add a schema for #{inspect(table)}, with " <>
           "its tenant_field if it belongs to a tenant"}

      {:undescribed, limit} ->
        [{column, _role} | _] = limit.columns

        {:missing_tenant_scope,
         "#{query} can read a table that its domain does not describe, or limits one by a scope " <>
           "key, and #{around} has a tenant; add a schema for each table and join table, with " <>
           "its tenant_field if it belongs to a tenant (#{inspect(column)})"}

      :unbindable ->
        [{column, _role} | _] = scope.columns

        {:missing_tenant_scope,
         "the tenant attached to #{query} cannot be applied to everything it reads; " <>
           shared_root_advice(column)}
    end
  end

  # How two operands differ whose filters on undeclared columns are compared.
  defp difference(one, other) do
    cond do
      one.marks != other.marks ->
        only = (one.marks -- other.marks) ++ (other.marks -- one.marks)
        limited = if one.marks == [], do: other, else: one

        "only one operand requires #{Enum.map_join(only, ", ", &inspect/1)}; " <>
          "#{declare_advice(limited)}, or require the same of each operand"

      one.comparable != other.comparable ->
        "#{inspect(one.name)} is #{inspect(one.comparable)} and #{inspect(other.name)} is " <>
          "#{inspect(other.comparable)}; require the same tenant of each operand"

      true ->
        "only one of #{inspect(one.name)} and #{inspect(other.name)} requires a tenant; " <>
          "call Selecto.with_tenant/2 with the same tenant on each operand"
    end
  end

  # `with_tenant/2` binds the declared tenant_field of the query's root only.
  defp bind_advice(scope, column) do
    if column == Scope.tenant_field(scope.source),
      do: "call Selecto.with_tenant/2 on it",
      else: "call Selecto.Tenant.require_tenant_filter(query, #{inspect(column)}, value) on it"
  end

  defp list_advice(limit),
    do: "limit #{inspect(limit.column)} to one id, or with {:in, ids} apart from other conditions"

  defp declare_advice(limited) do
    target =
      if schema = limited.retargeted_to,
        do: " and tenant_field on its schema #{inspect(to_string(schema))}"

    "declare source.tenant_field on the domain #{inspect(limited.name)}#{target}, and the " <>
      "query then binds its relations by itself"
  end

  # with_tenant/2 with an id alone needs a root that declares the tenant field.
  defp shared_root_advice(tenant_field) do
    "root the nested query on that relation and call Selecto.with_tenant/2, or call " <>
      "Selecto.with_tenant(query, %{tenant_id: id, tenant_field: #{inspect(to_string(tenant_field))}}) " <>
      "and read the relation only through Selecto.Expr.related_exists/2"
  end
end
