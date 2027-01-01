defmodule SelectoUpdato.Limits.Source do
  @moduledoc false
  # Derives the limits of a write from the engine that runs it and from the queries
  # that guard it. Nothing else does.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.TableFilters
  alias Selecto.Domain.WriteScope
  alias SelectoUpdato.{Limits, QueryEnforcement}
  alias SelectoUpdato.Limits.{Graph, Limit}

  @typep domain_limits :: {String.t() | nil, [Selecto.Types.filter()], [String.t()]}

  @doc "What a domain requires, as the limits of the writes below it."
  @spec of_domain(map() | nil) :: [%Limit{}]
  def of_domain(domain) do
    for condition <- List.wrap(own_required_filters(domain)),
        do: %Limit{condition: condition, origin: :domain, places: [:children]}
  end

  @doc """
  What every row of a write has to meet: what its domain requires and, for a row of
  a nested write, what the writes above it carry down.
  """
  @spec required(map() | nil, Limits.t()) :: term()
  def required(domain, %Limits{carried: carried}) do
    case {required_row_filters(domain), carried} do
      {filters, []} -> filters || []
      {filters, carried} -> Enum.uniq(List.wrap(filters) ++ Enum.map(carried, & &1.condition))
    end
  end

  # The filters of the domain's own table hold too. They are no limits of its children:
  # a relation states its own.
  defp required_row_filters(domain) do
    case TableFilters.of(is_map(domain) && Core.map_value(domain, :source)) do
      [] -> own_required_filters(domain)
      filters -> Enum.uniq(filters ++ List.wrap(own_required_filters(domain)))
    end
  end

  defp own_required_filters(domain) when is_map(domain),
    do: Core.map_value(domain, :required_filters)

  defp own_required_filters(_none), do: nil

  @doc """
  The limits of a query that guards a write, for the rows it reaches by
  `conditions`. With `host_scope: true` the query is the host's own, and what it adds
  is for this write alone; with `host_scope: :engine` it is the engine that a write
  starts from, and adds nothing. `resolve` gives a condition as the write takes it.

  The write may run on another engine, so what limits this query's engine is kept
  also where the write reaches its rows without it.
  """
  @spec guard(Selecto.t(), [Selecto.Types.filter()], (term() -> term()), keyword()) :: Limits.t()
  def guard(%Selecto{} = selecto, conditions, resolve, opts \\ []) do
    scope = Keyword.get(opts, :host_scope)
    host_scope? = scope in [true, :engine]
    tenant? = host_scope? and Keyword.get(opts, :include_engine_tenant, true)
    sources = guard_sources(selecto, scope)

    reached =
      for condition <- conditions, origin <- origins(sources, condition) do
        # A tenant that the host left out is there as another limit of the host's.
        left_out? = origin == :tenant and host_scope? and not tenant?
        places = if origin == :caller or left_out?, do: [:match], else: [:match, :store]
        entry(resolve.(condition), origin, places, host_scope?)
      end

    beside =
      for {origin, filters} <- sources,
          origin not in [:domain, :command],
          condition <- filters,
          condition not in conditions do
        places = if origin == :tenant and tenant?, do: [:store], else: []
        entry(resolve.(condition), origin, places, host_scope?)
      end

    host = for origin <- [:tenant_filter, :host_required, :host_filter], do: sources[origin]

    %Limits{
      entries: Enum.uniq(reached ++ beside),
      # The write may be built from another domain with the same name.
      kept_fields:
        kept_fields(row_limits(selecto), value(selecto.domain, :source), Enum.concat(host))
    }
  end

  defp guard_sources(selecto, scope) do
    [
      tenant: Selecto.Tenant.engine_filters(selecto),
      tenant_filter: tenant_required(selecto),
      domain: TableFilters.root(selecto.domain),
      host_required: host_required(selecto),
      host_filter: host_filters(selecto),
      command: if(scope == true, do: own_filters(selecto) -- host_filters(selecto), else: []),
      caller: if(scope in [true, :engine], do: [], else: caller_filters(selecto))
    ]
  end

  # One that no source names is the host's: only the caller's are the caller's.
  defp origins(sources, condition) do
    case for {origin, filters} <- sources, condition in filters, do: origin do
      [] -> [:domain]
      origins -> origins
    end
  end

  # Who set a condition says where else than on the row it holds.
  defp entry(condition, origin, places, trusted?) do
    beyond = if origin in Limits.host_origins(), do: [:reference, :children], else: []
    %Limit{condition: condition, origin: origin, places: places ++ beyond, trusted?: trusted?}
  end

  @doc """
  The limits of the engine that runs a write to `domain`, for one that was not built
  from its query. What the engine's own domain requires limits a write to the same
  relation, also when the write was built from a domain without it. The bound
  tenant's own condition comes from the write's tenant context.
  """
  @spec engine(Selecto.t(), map() | nil) :: Limits.t()
  def engine(%Selecto{} = selecto, domain) do
    source = value(domain, :source)
    limits = row_limits(selecto)
    required = tenant_required(selecto)
    host = host_required(selecto) ++ host_filters(selecto)

    # The bound tenant's filters reach the children by themselves (`graph/1`), and are
    # among the host's where the query has them as well.
    {asked, own} = Enum.split_with(host_required(selecto), &(&1 in required))

    sources = [
      tenant_filter: required,
      engine_domain: on_relation(limits, source) -- TableFilters.root(domain),
      host_required: own,
      host_filter: host_filters(selecto)
    ]

    entries =
      for {origin, filters} <- sources, condition <- filters do
        bound? = without_bound_tenant([condition], selecto) == []
        entry = entry(condition, origin, if(bound?, do: [], else: [:match, :store]), true)

        if origin == :tenant_filter and condition not in asked,
          do: %{entry | places: entry.places -- [:children]},
          else: entry
      end

    %Limits{
      entries: Enum.uniq(entries),
      kept_fields: kept_fields(limits, source, required ++ host)
    }
  end

  @doc "What the engine carries into a nested write."
  @spec graph(Selecto.t()) :: %Graph{}
  def graph(%Selecto{} = selecto),
    do: %Graph{tenant_filters: tenant_required(selecto), domain: domain_limits(selecto)}

  @doc """
  The limits of the engine for a child on `source`, of which `own` holds already: the
  conditions, and the fields that they keep.
  """
  @spec for_child(%Graph{}, map() | nil, [Selecto.Types.filter()]) ::
          {[%Limit{}], [String.t()]}
  def for_child(%Graph{tenant_filters: filters, domain: domain}, source, own) do
    sources = [tenant_filter: filters, engine_domain: on_relation(domain, source) -- own]

    entries =
      for {origin, conditions} <- sources,
          condition <- conditions,
          do: %Limit{condition: condition, origin: origin}

    {entries, kept_fields(domain, source, filters)}
  end

  @doc """
  The query's ordinary filters, without the host's. They compare under the column's
  collation.
  """
  @spec caller_filters(Selecto.t()) :: [Selecto.Types.filter()]
  def caller_filters(selecto) do
    host =
      TableFilters.root(selecto.domain) ++
        Selecto.required_filters(selecto) ++ host_filters(selecto)

    selecto |> own_filters() |> Enum.uniq() |> Enum.reject(&(&1 in host))
  end

  @doc "The bound tenant's own condition comes from the write's tenant context."
  @spec without_bound_tenant([Selecto.Types.filter()], Selecto.t()) :: [Selecto.Types.filter()]
  def without_bound_tenant(filters, %Selecto{} = engine) do
    tenant = Selecto.Tenant.tenant(engine) || %{}
    field = Selecto.Tenant.domain_tenant_field(engine)

    Enum.reject(filters, fn
      {key, value} when is_atom(key) or is_binary(key) ->
        to_string(key) == field and value === Map.get(tenant, :tenant_id) and not is_nil(value)

      _ ->
        false
    end)
  end

  defp own_filters(selecto),
    do: set(selecto, :filtered) ++ set(selecto, :post_retarget_filters)

  defp host_filters(selecto), do: set(selecto, :host_filtered)

  defp tenant_required(selecto),
    do: List.wrap(Map.get(Selecto.Tenant.tenant(selecto) || %{}, :required_filters))

  # The configured query starts its required filters with the domain's
  # (Selecto.configure/3); the host's own required filters follow them.
  defp host_required(selecto) do
    domain = List.wrap(value(Map.get(selecto, :domain), :required_filters))
    required = set(selecto, :required_filters)

    if Enum.take(required, length(domain)) == domain,
      do: Enum.drop(required, length(domain)),
      else: required
  end

  defp set(selecto, key), do: List.wrap(Map.get(Map.get(selecto, :set) || %{}, key))

  # The filters that an engine's domain requires, with the relation they limit and
  # the fields that an update may take out of them.
  @spec domain_limits(Selecto.t()) :: domain_limits()
  defp domain_limits(%Selecto{domain: domain}) do
    {relation_key(value(domain, :source)), List.wrap(value(domain, :required_filters)),
     WriteScope.may_leave(domain)}
  end

  # The same with the filters of the domain's own table, which limit its rows but none of
  # a nested write.
  @spec row_limits(Selecto.t()) :: domain_limits()
  defp row_limits(%Selecto{domain: domain} = selecto) do
    {relation, _filters, may_leave} = domain_limits(selecto)
    {relation, TableFilters.root(domain), may_leave}
  end

  # The fields that the engine's conditions bind after an update of the same
  # relation, also when the domain that is written lets a row leave them.
  defp kept_fields({relation, filters, may_leave}, source, host) do
    if same_relation?(relation, relation_key(source)),
      do: QueryEnforcement.filter_fields(filters ++ host, nil) -- may_leave,
      else: []
  end

  # Those filters for a write to `source`. A name without a schema may be any
  # schema's, so it is taken as the same relation.
  defp on_relation({_relation, [], _may_leave}, _source), do: []

  defp on_relation({relation, filters, _may_leave}, source),
    do: if(same_relation?(relation, relation_key(source)), do: filters, else: [])

  defp same_relation?(nil, _other), do: false
  defp same_relation?(_relation, nil), do: false

  defp same_relation?(left, right) do
    left == right or String.ends_with?(left, "." <> right) or
      String.ends_with?(right, "." <> left)
  end

  # Some databases take names that differ in case alone as one table.
  defp relation_key(source) when is_map(source) do
    with name when not is_nil(name) <- QueryEnforcement.relation(source),
         do: name |> to_string() |> String.downcase()
  end

  defp relation_key(_source), do: nil

  defp value(map, key) when is_map(map), do: Core.map_value(map, key)
  defp value(_none, _key), do: nil
end
