defmodule Selecto.Tenant.Scope do
  @moduledoc false

  # What a query says about tenants, and the one rule that compares two of them.
  #
  # A domain has a tenant column per role: `:tenant` (source.tenant_field) and,
  # where it differs, `:scope` (writes.scope.tenant). One that declares only the
  # latter has it as its `:tenant` column.
  #
  # A limit is in normal form: one entry per column, whose `values` are the ids
  # that every equality and list of ids on the column admits. A single one settles
  # it, for any other condition can only remove rows of that tenant. Otherwise the
  # values are `:undecidable` when there is another condition, or no id is left.
  # Nothing else reads a limit out of a query's filters.
  #
  # A query inside, or combined with, a limited one is held to each limit on
  # every table it reads that has a column for it: its root and the one it was
  # retargeted from (`verdict/2`), and the relations it reaches (`reach/3`).
  # Columns pair by role, never by value or by name. A table that declares no
  # tenant but has a field with the name of a declared, limited column is refused:
  # only its domain can say whether that is the tenant. What cannot be decided is
  # refused too.

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.Where
  alias Selecto.DecimalText
  alias Selecto.Tenant

  defstruct [
    :name,
    :table,
    :source,
    :origin,
    :retargeted_to,
    :comparable,
    columns: [],
    family: [],
    conditions: [],
    own: [],
    limits: [],
    marks: [],
    explicit?: false,
    required?: false,
    tenantless?: false,
    tenant_table?: false,
    unbindable?: false,
    shared_only?: false,
    paired?: false
  ]

  @type t :: %__MODULE__{}
  @type role :: :tenant | :scope

  @type limit :: %{
          column: String.t(),
          role: role(),
          columns: [{String.t(), role()}],
          table: term(),
          type: term(),
          values: [term()] | :undecidable,
          subquery?: boolean()
        }

  @doc """
  The scope of one query. `:host` reads the filters the host bound it with, all
  a set operand may rely on; `:all` reads its ordinary filters too.
  """
  @spec of(Selecto.t(), :host | :all) :: t()
  def of(query, kind) do
    source = Map.get(query.domain, :source) || %{}
    table = source[:source_table]
    origin = if origin = Tenant.retarget_origin(query), do: of(origin, kind)
    attached = Tenant.attached_tenant_id(query)
    family = Tenant.domain_tenant_columns(query)
    columns = columns(query, source, if(is_nil(origin), do: family, else: []), family)
    explicit? = columns == [] and not is_nil(attached)
    context = if attached, do: {Tenant.context_field(query), attached}

    scope = %__MODULE__{
      name: Map.get(query.domain, :name) || table,
      table: table,
      source: source,
      origin: origin,
      columns: if(explicit?, do: [{elem(context, 0), :tenant}], else: columns),
      family: family,
      conditions: if(explicit?, do: [context], else: []) ++ Tenant.conditions(query, kind),
      marks: Tenant.tenant_limits(query),
      explicit?: explicit?,
      tenantless?:
        columns == [] and not explicit? and (is_nil(origin) or origin.tenantless?) and
          Tenant.tenantless?(query),
      unbindable?: explicit? and Tenant.unbindable_tenant?(query),
      shared_only?: explicit? and Tenant.shared_tables_only?(query, elem(context, 0))
    }

    own = for {column, role} <- scope.columns, limit = limit(scope, column, role), do: limit

    scope = %{
      scope
      | tenant_table?:
          scope.columns == [] and ExactCompare.table_tenant_fields(query, table) != [],
        own: own,
        limits:
          own ++
            attached_limits(scope, query, context) ++
            joined_limits(scope, query) ++ if(scope.origin, do: scope.origin.limits, else: [])
    }

    case Selecto.Retarget.get_retarget_config(query) do
      nil -> scope
      config -> %{scope | retargeted_to: config.target_schema, paired?: config.tenant_paired?}
    end
  end

  @doc "Whether the query is limited to a tenant, in a form Selecto can compare or not."
  @spec limited?(t()) :: boolean()
  def limited?(scope), do: scope.limits != [] or scope.marks != []

  @doc """
  The limits on the tenant columns of the table that the query started on. `outer` is
  the column of the query's own table that holds the same tenant, or nil: after a
  retarget only the tenant field of the target does.
  """
  @spec root_limits(t()) :: [
          %{column: String.t(), outer: String.t() | nil, values: term(), type: term()}
        ]
  def root_limits(%{origin: %__MODULE__{} = origin} = scope) do
    target = column(scope, :tenant) || column(scope, :scope)

    own =
      for limit <- scope.own,
          do: %{column: limit.column, outer: limit.column, values: limit.values, type: limit.type}

    # A single tenant of the origin settles it, whatever else limits the target.
    from_origin =
      for limit <- root_limits(origin) do
        pairs? = match?([_], origin.family) or limit.column == target
        %{limit | outer: if(pairs?, do: target)}
      end

    if from_origin == [], do: own, else: from_origin
  end

  def root_limits(scope) do
    for limit <- scope.own,
        do: %{column: limit.column, outer: limit.column, values: limit.values, type: limit.type}
  end

  @doc """
  Whether the query has a limit of its own to pass on to a relation that it
  reaches and that has the tenant field `field`: relations pair by one column.
  """
  @spec carries?(t() | nil, String.t()) :: boolean()
  def carries?(nil, _field), do: false

  def carries?(scope, field) do
    role = role(scope.family, field)
    Enum.any?(scope.own, &(&1.role == role)) or carries?(scope.origin, field)
  end

  @doc "Whether nothing says that the query's own table, or the one it came from, has tenants."
  @spec shared?(t()) :: boolean()
  def shared?(scope) do
    scope.columns == [] and not scope.tenant_table? and
      (is_nil(scope.origin) or shared?(scope.origin))
  end

  @doc "Whether the query has a tenant of its own to pass on to what it reaches."
  @spec tenanted?(t() | nil) :: boolean()
  def tenanted?(nil), do: false
  def tenanted?(scope), do: scope.columns != [] or tenanted?(scope.origin)

  @doc "Whether `inner` may be read inside, or beside, a query limited as `outer`."
  @spec verdict(t(), t()) :: :ok | term()
  def verdict(inner, outer) do
    cond do
      not inner.tenantless? and unnamed_marks(inner, outer) != outer.marks and
          not (inner.marks == [] and shared?(inner) and inner.table != outer.table) ->
        {:undeclared, if(outer.marks == [], do: inner, else: outer), "a nested query of a tenant"}

      inner.unbindable? ->
        :unbindable

      tenant_table?(inner) and outer.limits != [] ->
        :tenant_table

      true ->
        outer.limits |> Enum.map(&judge(inner, &1)) |> settle(inner)
    end
  end

  # A host filter on a root that declares no tenant, less those that limit a
  # column the outer query is limited on by its declaration.
  defp unnamed_marks(inner, outer) do
    names =
      for limit <- outer.limits,
          inner.columns == [] and unnamed?(inner.source, limit),
          do: limit.column

    Enum.reject(inner.marks, fn mark ->
      Enum.any?(names, &(Tenant.column_conditions([mark], &1) != {[], []}))
    end)
  end

  defp tenant_table?(%{tenant_table?: true, marks: []}), do: true
  defp tenant_table?(%{origin: %__MODULE__{} = origin}), do: tenant_table?(origin)
  defp tenant_table?(_scope), do: false

  # A query on a tenant table that no limit applies to is undecided.
  defp settle(verdicts, inner) do
    cond do
      reason = Enum.find(verdicts, &(&1 not in [:ok, :free])) -> reason
      verdicts == [] or :ok in verdicts or shared?(inner) -> :ok
      true -> :unpaired
    end
  end

  # A retargeted query reads its origin as well. A limit on the target alone
  # also holds for the origin where every hop between the two pairs their
  # tenants.
  defp judge(scope, limit) do
    own = judge_table(scope, limit)

    case scope.origin && judge(scope.origin, limit) do
      nil -> own
      :free -> own
      :ok when own == :free -> :ok
      :ok -> own
      {:unbound, column} -> if paired?(scope, limit, column), do: own, else: {:origin, column}
      reason -> reason
    end
  end

  defp paired?(scope, limit, column) do
    scope.paired? and column == column(scope.origin, :tenant) and
      column(scope, limit) == column(scope, :tenant)
  end

  # The tenant field of a retarget's target that is the second column of the
  # domain holds either, so no limit can be told to hold for it.
  defp judge_table(%{origin: %__MODULE__{}, columns: [{column, :scope}]}, _limit),
    do: {:undecided, column}

  defp judge_table(scope, limit) do
    case column(scope, limit) do
      nil -> judge_name(scope, limit)
      {:undecided, _column} = undecided -> undecided
      column -> compare(entry(scope, column), limit, column)
    end
  end

  # No column pairs with the limit. A filter that the query has on the same name
  # all the same is compared with it.
  defp judge_name(%{columns: [], source: source} = scope, limit) do
    with true <- unnamed?(source, limit),
         {:unbound, column} <- compare(entry(scope, limit.column), limit, limit.column) do
      {:unbound_name, source, column}
    else
      false -> :free
      verdict -> verdict
    end
  end

  defp judge_name(scope, limit) do
    entry = if field?(scope.source, limit.column), do: entry(scope, limit.column)
    if entry && compare(entry, limit, limit.column) == :ok, do: :ok, else: :free
  end

  @doc """
  Whether the query `reader` may reach the relation `target` inside the scopes
  that set `limits`.

  A relation is held to the tenant of the row it is reached from by its tenant
  field alone, so nothing else it has is compared. It is undecided where that
  field has another role in the domain of `reader` or of a limit.
  """
  @spec reach(t(), map(), [limit()]) :: :ok | term()
  def reach(_reader, _target, []), do: :ok

  def reach(reader, target, limits) do
    field = tenant_field(target)

    if role(reader.family, field) == :scope do
      {:undecided, field}
    else
      Enum.find_value(limits, :ok, fn limit ->
        case paired_column([{field, :tenant}], limit) do
          {:undecided, _column} = undecided -> undecided
          _column -> nil
        end
      end)
    end
  end

  @doc """
  Whether the relation `target`, which declares no tenant, may be read inside a
  query limited as `limits` say.
  """
  @spec reach_name(map(), [limit()]) :: :ok | term()
  def reach_name(target, limits) do
    Enum.find_value(limits, :ok, fn limit ->
      if unnamed?(target, limit), do: {:unbound_name, target, limit.column}
    end)
  end

  @doc """
  Whether the query `reader` is held to its own limits in the relation `target`
  that it reaches from `source`. In a two-column domain a relation may pair by the
  second tenant column with a row that is not limited on it itself. The other column,
  where the relation has it, is held by the join (Selecto.Tenant.held_columns/2).
  `root?` says that `source` is the reader's own table.
  """
  @spec reach_own(t(), %{source: map() | nil, target: map(), root?: boolean()}) ::
          :ok | term()
  def reach_own(%{family: [_tenant, scope]} = reader, %{target: target} = hop) do
    if tenant_field(target) == scope and not linked?(reader, hop, scope) and
         Enum.any?(reader.limits, &(&1.role == :scope)),
       do: {:reached, target, scope},
       else: :ok
  end

  def reach_own(_reader, _hop), do: :ok

  # In a two-column domain a relation pairs with the same column of the one
  # before it, which is limited only where that is its tenant field.
  defp linked?(%{family: [_tenant, _scope]}, %{root?: false, source: source}, field)
       when is_map(source),
       do: tenant_field(source) in [nil, field]

  defp linked?(_reader, _hop, _field), do: true

  # The column of a table that a limit holds: the same one on the same table,
  # else the one declared for its role; nil when there is none. Where one name
  # has another role on each side nothing is decided.
  defp column(table, role) when is_atom(role), do: role_column(table.columns, role)

  defp column(%{columns: []}, _limit), do: nil

  defp column(
         %{columns: [{a, :tenant}, {b, :scope}]},
         %{columns: [{b, :tenant}, {a, :scope}], column: column}
       ),
       do: {:undecided, column}

  defp column(%{table: name, origin: origin} = table, %{table: name, role: role} = limit)
       when is_nil(origin) or role == :tenant,
       do: if(field?(table.source, limit.column), do: limit.column)

  defp column(table, limit), do: paired_column(table.columns, limit)

  defp paired_column(columns, limit) do
    case crossed(columns, limit.columns) do
      nil -> role_column(columns, limit.role)
      name -> {:undecided, name}
    end
  end

  defp role_column(columns, role),
    do: Enum.find_value(columns, fn {name, of} -> of == role && name end)

  defp crossed(columns, others) do
    Enum.find_value(columns, fn {name, role} ->
      List.keyfind(others, name, 0, {name, role}) != {name, role} && name
    end)
  end

  # Whether the table declares no tenant, but has a field with the name of the
  # limited column, which the outer domain does declare. The primary key of another
  # table is no such field: any table may call its key `id`.
  @doc false
  @spec unnamed?(map(), limit()) :: boolean()
  def unnamed?(source, %{column: column} = limit) do
    is_nil(tenant_field(source)) and List.keymember?(limit.columns, column, 0) and
      field?(source, column) and
      not (key?(source, column) and other_table?(source[:source_table], limit.table))
  end

  defp key?(source, column) do
    case source[:primary_key] || source["primary_key"] do
      nil -> false
      key -> Enum.map(List.wrap(key), &to_string/1) == [column]
    end
  end

  # A table may be named with or without its schema, so only the last part tells.
  defp other_table?(one, other) when is_binary(one) and is_binary(other),
    do: table_name(one) != table_name(other)

  defp other_table?(_one, _other), do: false

  defp table_name(table) do
    table
    |> String.split(".")
    |> List.last()
    |> String.replace(~r/["`\[\]]/, "")
    |> String.downcase()
  end

  defp entry(scope, column),
    do: Enum.find(scope.own, &(&1.column == column)) || limit(scope, column, :tenant)

  defp compare(_own, %{values: :undecidable} = limit, _column), do: {:undecidable, limit}
  defp compare(nil, _limit, column), do: {:unbound, column}
  defp compare(%{values: :undecidable} = own, _limit, _column), do: {:undecidable_own, own}

  defp compare(own, limit, column) do
    type = own.type || limit.type
    admitted = MapSet.new(limit.values, &typed(&1, type))

    if Enum.all?(own.values, &(typed(&1, type) in admitted)), do: :ok, else: {:mismatch, column}
  end

  # The target of a retarget is a relation, which has the tenant field it declares
  # and no second column.
  defp columns(query, source, own, family) do
    declared = Tenant.domain_tenant_field(query)

    if declared do
      others = for column <- own, column != declared, field?(source, column), do: column

      [declared | others]
      |> Enum.map(&{&1, role(family, &1)})
      |> Enum.sort_by(fn {_column, role} -> role == :scope end)
    else
      []
    end
  end

  defp role([_tenant, scope], scope), do: :scope
  defp role(_family, _column), do: :tenant

  # A tenant attached for another column than the root declares cannot be bound,
  # but limits the query all the same.
  defp attached_limits(%{explicit?: false} = scope, query, {column, _id}) do
    if column == Tenant.domain_tenant_field(query),
      do: [],
      else: [%{limit(column, :tenant, scope, :undecidable) | table: nil, columns: []}]
  end

  defp attached_limits(_scope, _query, _context), do: []

  # A host filter on the tenant column of a joined relation limits the query
  # like one on its own. The column may belong to several relations, so one id
  # does not settle what another condition says.
  defp joined_limits(scope, query) do
    for {column, conditions} <- Tenant.joined_conditions(query, scope.conditions) do
      conditions = with {_sets, [_ | _] = rest} <- conditions, do: {[], rest}
      %{limit(column, :tenant, scope, conditions) | table: nil, columns: []}
    end
  end

  defp limit(scope, column, role) do
    case Tenant.column_conditions(scope.conditions, column) do
      {[], []} -> nil
      conditions -> limit(column, role, scope, conditions)
    end
  end

  defp limit(column, role, scope, conditions) do
    type = ExactCompare.declared_type_of(scope.source, column)

    {values, subquery?} =
      case conditions do
        :undecidable -> {:undecidable, false}
        {sets, rest} -> {values(common(sets, type), rest), subquery?(rest)}
      end

    %{
      column: column,
      role: role,
      columns: scope.columns,
      table: scope.table,
      type: type,
      values: values,
      subquery?: subquery?
    }
  end

  @doc """
  What the host's conditions on the tenant column of a joined relation say about
  the relation joined as `name`, whose tenant field is `field`: nothing at all
  (`:none`), its own conditions (`:named`), the ids of another one (a list), or
  something that cannot be told for it (`:undecidable`).
  """
  @spec passed_on(Selecto.t(), String.t(), String.t()) ::
          :none | :named | :undecidable | [term()]
  def passed_on(query, name, field) do
    conditions = Tenant.conditions(query, :host)

    case Tenant.joined_conditions(query, conditions) do
      [] ->
        :none

      joined ->
        named = Tenant.column_conditions(conditions, name <> "." <> field)
        if named == {[], []}, do: passed_ids(joined, field, query), else: :named
    end
  end

  defp passed_ids(joined, field, query) do
    type = relation_type(query, field)

    case List.keyfind(joined, field, 0) || joined do
      {_column, {sets, []}} -> sets |> common(type) |> values([]) |> typed_ids(type)
      [{_column, {sets, []}}] -> sets |> common(type) |> values([]) |> typed_ids(type)
      _undecidable -> :undecidable
    end
  end

  defp typed_ids(:undecidable, _type), do: :undecidable
  defp typed_ids(ids, type), do: Enum.map(ids, &typed(&1, type))

  # The type that every relation with this tenant field declares for it.
  defp relation_type(query, field) do
    types =
      for {_name, relation} <- Map.get(query.domain, :schemas) || %{},
          tenant_field(relation) == field,
          uniq: true,
          do: ExactCompare.declared_type_of(relation, field)

    with [type] <- types, do: type, else: (_types -> nil)
  end

  @doc """
  Whether the host's own conditions on the relation `target`, that the query joins
  as `name`, or those it takes from another joined relation, hold it to `limit`.
  """
  @spec joined?(t(), Selecto.t(), map(), String.t(), limit()) :: boolean()
  def joined?(scope, query, target, name, limit) do
    field = tenant_field(target)
    type = ExactCompare.declared_type_of(target, field)

    case Tenant.column_conditions(scope.conditions, name <> "." <> field) do
      {[], []} ->
        with ids when is_list(ids) <- passed_on(query, name, field),
             do: compare(%{type: type, values: ids}, limit, field) == :ok,
             else: (_none -> false)

      {sets, rest} ->
        compare(%{type: type, values: values(common(sets, type), rest)}, limit, field) == :ok
    end
  end

  @doc "Whether both limits are to one and the same id."
  @spec one_tenant?(map(), map()) :: boolean()
  def one_tenant?(%{values: [one], type: type}, %{values: [other]}),
    do: typed(one, type) == typed(other, type)

  def one_tenant?(_limit, _other), do: false

  @doc "Whether `filters` leave the column of `relation` a single id."
  @spec settled?([Selecto.Types.filter()], map(), String.t()) :: boolean()
  def settled?(filters, relation, column) do
    {sets, _rest} = Tenant.column_conditions(filters, column)
    match?([_id], common(sets, ExactCompare.declared_type_of(relation, column)))
  end

  defp values([_id] = settled, _rest), do: settled
  defp values([_, _ | _] = ids, []), do: ids
  defp values(_ids, _rest), do: :undecidable

  defp common([], _type), do: []

  defp common([ids | sets], type) do
    ids = Enum.uniq_by(ids, &typed(&1, type))

    Enum.reduce(sets, ids, fn set, common ->
      keys = MapSet.new(set, &typed(&1, type))
      Enum.filter(common, &(typed(&1, type) in keys))
    end)
  end

  defp subquery?(%Selecto{}), do: true
  defp subquery?(term) when is_tuple(term) and elem(term, 0) == :subquery, do: true
  defp subquery?(term) when is_tuple(term), do: term |> Tuple.to_list() |> subquery?()
  defp subquery?(terms) when is_list(terms), do: Enum.any?(terms, &subquery?/1)
  defp subquery?(_term), do: false

  defp typed(id, :decimal) do
    case if(is_binary(id), do: DecimalText.parse(id), else: Decimal.cast(id)) do
      {:ok, decimal} -> Decimal.normalize(decimal)
      :error -> id
    end
  end

  defp typed(id, type) when type in [:string, :text] and is_number(id), do: to_string(id)

  defp typed(id, type) do
    Where.typed_value(type, id)
  rescue
    _refusal in ScopeRefusal -> id
  end

  @doc "The tenant field that a relation declares."
  @spec tenant_field(map()) :: String.t() | nil
  def tenant_field(relation), do: Tenant.domain_tenant_field(%{source: relation})

  defp field?(source, column) do
    Enum.any?(source[:fields] || source["fields"] || [], &(to_string(&1) == column))
  end
end
