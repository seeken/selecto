defmodule SelectoUpdato.Limits do
  @moduledoc false
  # The conditions that a host sets on a write and its caller cannot remove, each
  # with who set it and where it has to hold. `Limits.Source` reads them from the
  # engine that runs a write and the queries that guard it, `trust/3` adds those of
  # the execution's context, and `Limits.Graph` carries those of a nested write to
  # its children.
  #
  # Origins:
  #
  #   * `:tenant` - the bound tenant's id
  #   * `:tenant_filter` - the required filters of the bound tenant
  #   * `:engine_domain` - what the domain of the engine requires, on a write that
  #     was built from another domain
  #   * `:domain` - what the domain of a guarding query requires or, for a row of a
  #     nested write, the domain of a write above it
  #   * `:host_required`, `:host_filter` - `require_tenant_filter/2`, `host_filter/2`
  #   * `:command` - what a query of the host's own adds, for this write alone
  #   * `:context` - the required filters of the execution's context and options
  #   * `:owner` - the owner that the context pins
  #   * `:caller` - an ordinary filter of a guarding query. It limits which rows the
  #     write reaches, but is no limit of the host's.
  #
  # Places:
  #
  #   * `:match` - in the condition that chooses the rows
  #   * `:store` - on the row as it is stored
  #   * `:reference` - on the rows that it refers to
  #   * `:children` - on the rows of a nested write below it
  #
  # A condition with two origins is there twice, as each has its own places. What
  # the written domain itself requires is in that domain, and not here; `required/2`
  # reads both.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.TableFilters

  defmodule Limit do
    @moduledoc false
    # `trusted?`: set by the host for this write, not read from a query that guards
    # it. Only such a one may pin the site of a domain with two tenant columns.
    @enforce_keys [:condition, :origin]
    defstruct [:condition, :origin, places: [], trusted?: false]
  end

  defmodule Graph do
    @moduledoc false
    # What the rows of a nested write are held to by the writes above them:
    # the tenant's required filters on the engine, the limits of the engine's
    # domain, the root's domain, the root's filters on a tenant column it does not
    # declare, and for each parent its limits, from the root down. The filters of the
    # root and the limits of the parents are `Limit`s.
    defstruct tenant_filters: [], domain: {nil, [], []}, root: nil, root_filters: [], parents: []
  end

  # `kept_fields`: what a row may not leave, whatever `writes.scope.may_leave` of the
  # written domain says. `added`: the filters that the execution put into the
  # write's own. For a row of a nested write, `carried` are the limits of the writes
  # above that hold it as what its own domain requires does, and `above` all those of
  # its parents, for what it refers to. `graph` is the domain of the root.
  defstruct entries: [], kept_fields: [], added: [], carried: [], above: [], graph: nil

  @type origin ::
          :tenant
          | :tenant_filter
          | :engine_domain
          | :domain
          | :host_required
          | :host_filter
          | :command
          | :context
          | :owner
          | :caller
  @type place :: :match | :store | :reference | :children
  @type t :: %__MODULE__{}

  @host_origins [:tenant, :engine_domain, :tenant_filter, :host_required, :host_filter]

  @doc "The origins that also limit the rows below a write and those it refers to."
  @spec host_origins() :: [origin()]
  def host_origins, do: @host_origins

  @doc """
  The conditions that hold in a place, in the order in which they were found.
  """
  @spec at(t(), place()) :: [Selecto.Types.filter()]
  def at(%__MODULE__{entries: entries}, place),
    do: for(entry <- entries, place in entry.places, uniq: true, do: entry.condition)

  @doc """
  Those of some origins, one origin after the other.
  """
  @spec from(t(), [origin()], place() | nil) :: [Selecto.Types.filter()]
  def from(%__MODULE__{} = limits, origins, place \\ nil) do
    limits |> entries(origins, place) |> Enum.map(& &1.condition) |> Enum.uniq()
  end

  @doc "The same, each with its origin."
  @spec entries(t(), [origin()], place() | nil) :: [%Limit{}]
  def entries(%__MODULE__{entries: entries}, origins, place \\ nil) do
    for origin <- origins,
        entry <- entries,
        entry.origin == origin and (is_nil(place) or place in entry.places),
        do: entry
  end

  @doc "What the host limits the rows by, and not the caller alone."
  @spec held(t()) :: [Selecto.Types.filter()]
  def held(%__MODULE__{entries: entries}) do
    for %{origin: origin} = entry <- entries,
        origin != :caller and :match in entry.places,
        uniq: true,
        do: entry.condition
  end

  @doc "What the host limits this write by directly, and so may pin its site."
  @spec trusted(t()) :: [Selecto.Types.filter()]
  def trusted(%__MODULE__{entries: entries}) do
    for entry <- entries, entry.trusted?, :match in entry.places, uniq: true, do: entry.condition
  end

  @doc "What an updated row must meet whatever the domain lets it leave."
  @spec bound(t()) :: [Selecto.Types.filter()]
  def bound(limits), do: from(limits, [:tenant, :command], :store)

  @doc "The host's limits, for the rows below and those referred to."
  @spec host(t()) :: [Selecto.Types.filter()]
  def host(limits), do: from(limits, @host_origins, :children)

  @doc "What a domain requires, as the limits of the writes below it."
  @spec of_domain(map() | nil) :: [%Limit{}]
  def of_domain(domain) do
    for condition <- List.wrap(domain_filters(domain)),
        do: %Limit{condition: condition, origin: :domain, places: [:children]}
  end

  @doc """
  What every row of a write has to meet: what its domain requires and, for a row of
  a nested write, what the writes above it carry down.
  """
  @spec required(map() | nil, t()) :: term()
  def required(domain, %__MODULE__{carried: carried}) do
    case {row_filters(domain), carried} do
      {filters, []} -> filters || []
      {filters, carried} -> Enum.uniq(List.wrap(filters) ++ Enum.map(carried, & &1.condition))
    end
  end

  # The filters of the domain's own table hold too. They are no limits of its children:
  # a relation states its own.
  defp row_filters(domain) do
    case TableFilters.of(is_map(domain) && Core.map_value(domain, :source)) do
      [] -> domain_filters(domain)
      filters -> Enum.uniq(filters ++ List.wrap(domain_filters(domain)))
    end
  end

  defp domain_filters(domain) when is_map(domain), do: Core.map_value(domain, :required_filters)
  defp domain_filters(_none), do: nil

  @doc """
  Holds the rows of a nested write to limits from above. Each takes its own places
  there and keeps its origin. `kept_fields` are those that no such row may leave.
  """
  @spec carry(t(), [%Limit{}], [String.t()]) :: t()
  def carry(%__MODULE__{} = limits, entries, kept_fields) do
    carried =
      for entry <- entries,
          do: %{entry | places: [:match, :store, :reference], trusted?: true}

    %{
      limits
      | carried: Enum.uniq(limits.carried ++ carried),
        kept_fields: Enum.uniq(limits.kept_fields ++ kept_fields)
    }
  end

  @doc "What the guarding queries hold a write to."
  @spec guards(map()) :: t()
  def guards(%{query_enforcement: %{limits: %__MODULE__{} = limits}}), do: limits
  def guards(_operation), do: %__MODULE__{}

  @doc "The limits of two sources, which both hold."
  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{} = first, %__MODULE__{} = second) do
    %{
      first
      | entries: Enum.uniq(first.entries ++ second.entries),
        kept_fields: Enum.uniq(first.kept_fields ++ second.kept_fields)
    }
  end

  @doc "Limits a write by the id of a tenant that its root names no column for."
  @spec tenant(t(), Selecto.Types.filter()) :: t()
  def tenant(%__MODULE__{} = limits, condition) do
    entry = %Limit{
      condition: condition,
      origin: :tenant,
      places: [:match, :store, :reference],
      trusted?: true
    }

    %{limits | entries: limits.entries ++ [entry]}
  end

  @doc """
  Adds the engine's limits to those of the write itself. The queries that guard it
  hold it to some of them already; an equal filter of the caller's does not.
  """
  @spec bind_engine(t(), t(), t()) :: t()
  def bind_engine(%__MODULE__{} = limits, %__MODULE__{} = engine, %__MODULE__{} = guards) do
    applied = for condition <- host(guards), condition in at(guards, :match), do: condition

    # A tenant that several sources bind is held to once more.
    {tenants, others} = Enum.split_with(engine.entries, &(&1.origin == :tenant))
    given = at(%{engine | entries: others}, :match) ++ Enum.map(tenants, & &1.condition)
    missing = given -- applied

    entries =
      for entry <- engine.entries do
        if entry.condition in missing,
          do: entry,
          else: %{entry | places: entry.places -- [:match, :store]}
      end

    limits = %{limits | kept_fields: engine.kept_fields}

    if Enum.any?(entries, &(:match in &1.places)),
      do: %{limits | entries: Enum.uniq(limits.entries ++ entries)},
      else: limits
  end

  @doc """
  Adds conditions that the write's own filters have taken, or that a new row is held
  to by the values it is given.
  """
  @spec trust(t(), [Selecto.Types.filter()], origin()) :: t()
  def trust(%__MODULE__{} = limits, conditions, origin) do
    known = at(limits, :store)

    entries =
      for condition <- Enum.uniq(conditions), condition not in known do
        %Limit{condition: condition, origin: origin, places: [:store, :reference], trusted?: true}
      end

    %{limits | entries: limits.entries ++ entries}
  end

  @doc "Remembers the filters that the execution has put into the write's own."
  @spec add(t(), [Selecto.Types.filter()]) :: t()
  def add(%__MODULE__{} = limits, filters),
    do: %{limits | added: Enum.uniq(limits.added ++ filters)}
end
