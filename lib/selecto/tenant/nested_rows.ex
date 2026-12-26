defmodule Selecto.Tenant.NestedRows do
  @moduledoc false

  # Whose rows a query inside another query reads: those of a CTE, a subquery join, a
  # LATERAL, IN, ANY/ALL, EXISTS or a set operand. The host's own condition joins or
  # compares them with the rows around them. `Selecto.Tenant.Nested` compares what the
  # queries are limited to; this module looks at the condition.

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.SetOperations
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Ownership
  alias Selecto.Executor
  alias Selecto.Tenant
  alias Selecto.Tenant.Scope

  # Keys of a query's set that hold no expression with a query in it, or that are
  # looked at by themselves.
  @apart [:ctes, :dynamic_joins, :lateral_joins, :set_operations, :retarget_state] ++
           [:retarget_context, :related_row_tenant_scope, :values_clauses, :active_joins]

  # A nested query: `pairs` are the equalities `{own field, outer field}` that hold
  # for each of its rows.
  defstruct [:query, :call, pairs: []]

  @doc """
  Refuses `query` where a query that it nests is not held to the tenant of its rows.
  `around` are the queries that `query` stands in, the nearest first.
  """
  @spec hold!(Selecto.t(), [Selecto.t()]) :: :ok
  def hold!(query, around) do
    case nested(query, around) do
      [] -> :ok
      nested -> hold_children!(nested, query, [query | around])
    end
  end

  # What a query nests itself, a declared member too.
  defp nested(query, around) do
    case SetOperations.latest(query) do
      nil ->
        joined(query, around) ++ laterals(query) ++ expressions(query)

      %{operation: operation, left_query: left, right_query: right} ->
        # The left operand stands in the place of the query itself.
        pairs = if operation == :union, do: fn _side -> [] end, else: &positions(left, &1)
        [%__MODULE__{query: right, call: to_string(operation), pairs: pairs}]
    end
  end

  # The joins of CTEs, the query's own or one of a query around it, and of queries.
  defp joined(query, around) do
    Enum.flat_map(joins(query), fn
      {_id, %{subquery_query: %Selecto{} = nested} = join} ->
        [%__MODULE__{query: nested, call: "a subquery join", pairs: &join_pairs(join, &1)}]

      {_id, %{source_kind: :cte, source: name} = join} ->
        spec =
          Enum.find_value([query | around], fn %{set: set} ->
            Enum.find(List.wrap(set[:ctes]), &named?(&1, name))
          end)

        for body <- if(spec, do: Executor.cte_bodies(spec), else: []) do
          pairs = if spec.type == :recursive, do: [], else: cte_pairs(join, spec, body)
          %__MODULE__{query: body, call: "the CTE #{name}", pairs: fn _side -> pairs end}
        end

      _association ->
        []
    end)
  end

  defp joins(query), do: Map.get(query.set, :dynamic_joins) || %{}

  defp named?(%{name: name}, other), do: to_string(name) == to_string(other)
  defp named?(_raw, _name), do: false

  defp laterals(query) do
    for %{subquery_builder: builder} when is_function(builder, 1) <-
          List.wrap(query.set[:lateral_joins]),
        %Selecto{} = nested <- [Selecto.ReadClock.builder(fn -> builder.(query) end)],
        do: %__MODULE__{query: nested, call: "a LATERAL", pairs: &correlations/1}
  end

  defp expressions(query) do
    query.set |> Map.drop(@apart) |> Map.values() |> Enum.flat_map(&compared/1) |> Enum.uniq()
  end

  defp compared({field, {:subquery, :in, %Selecto{} = nested}}),
    do: [compared("IN", field, nested, true)]

  defp compared({field, op, {:subquery, kind, %Selecto{} = nested}}) do
    pairs? = {kind, to_string(op)} in [{:any, "eq"}, {:any, "="}, {:all, "ne"}, {:all, "!="}]
    [compared(kind |> to_string() |> String.upcase(), field, nested, pairs?)]
  end

  defp compared({:exists, %Selecto{} = nested}), do: [compared("EXISTS", nil, nested, false)]
  defp compared(%Selecto{} = nested), do: [compared("a subquery", nil, nested, false)]
  defp compared(term) when is_tuple(term), do: term |> Tuple.to_list() |> compared()
  defp compared(terms) when is_list(terms), do: each(terms)
  defp compared(_term), do: []

  defp each([head | tail]), do: compared(head) ++ each(tail)
  defp each(_end), do: []

  defp compared(call, field, nested, pairs?) do
    %__MODULE__{
      query: nested,
      call: call,
      pairs: fn side ->
        with true <- pairs?,
             outer when is_binary(outer) <- plain(field),
             [selected | _] <- side.set.selected,
             own when is_binary(own) <- plain(selected) do
          [{own, outer} | correlations(side)]
        else
          _none -> correlations(side)
        end
      end
    }
  end

  # `field = outer field` among the conditions that every row meets.
  defp correlations(%{set: set}) do
    set |> Map.get(:filtered) |> List.wrap() |> Enum.flat_map(&correlation/1)
  end

  defp correlation({:and, filters}) when is_list(filters),
    do: Enum.flat_map(filters, &correlation/1)

  defp correlation({field, {op, {:ref, outer}}}) when op in [:eq, :==, "=", "eq"],
    do: correlation({field, {:ref, outer}})

  defp correlation({field, {:ref, "selecto_root." <> outer}}),
    do: for(own <- List.wrap(plain(field)), do: {own, outer})

  defp correlation(_filter), do: []

  defp join_pairs(%{on: conditions}, side) when is_list(conditions) do
    outputs =
      for selected <- side.set.selected, field = plain(selected), into: %{} do
        {output(selected) || field, field}
      end

    for %{left: left, right: right} = condition <- conditions,
        to_string(Map.get(condition, :operator, "=")) == "=",
        outer = plain(left),
        own = outputs[plain(right)],
        do: {own, outer}
  end

  defp join_pairs(_join, _side), do: []

  defp cte_pairs(join, spec, body) do
    outputs = Enum.map(List.wrap(Map.get(spec, :columns)), &to_string/1)
    selected = List.wrap(body.set[:selected])

    fields =
      if outputs == [],
        do:
          for(one <- selected, field = plain(one), into: %{}, do: {output(one) || field, field}),
        else:
          for(
            {name, one} <- Enum.zip(outputs, selected),
            field = plain(one),
            into: %{},
            do: {name, field}
          )

    on =
      case join do
        %{requires_join: root} when root not in [:selecto_root, "selecto_root"] -> []
        %{on: [_ | _] = on} -> on
        _keys -> [%{left: join.owner_key, right: join.my_key}]
      end

    for %{left: left, right: right} = condition <- on,
        to_string(Map.get(condition, :operator, "=")) == "=",
        outer = plain(left),
        own = fields[plain(right)],
        do: {own, outer}
  end

  # The fields that a set operation compares by their position.
  defp positions(left, side) do
    left = left |> operands() |> hd()

    for {own, outer} <- Enum.zip(List.wrap(side.set[:selected]), List.wrap(left.set[:selected])),
        own = plain(own),
        outer = plain(outer),
        do: {own, outer}
  end

  # The name of a plain field, or nil.
  defp plain({:as, selector, _name}), do: plain(selector)
  defp plain({:field, field}), do: plain(field)
  defp plain({:field, field, _name}), do: plain(field)
  defp plain("selecto_root." <> field), do: field
  defp plain(field) when is_binary(field), do: field
  defp plain(field) when is_atom(field) and field not in [nil, true, false], do: to_string(field)
  defp plain(_expression), do: nil

  defp output({:as, _selector, name}), do: to_string(name)
  defp output({:field, _field, name}), do: to_string(name)
  defp output(_selector), do: nil

  defp operands(query) do
    case SetOperations.latest(query) do
      nil -> [query]
      %{left_query: left, right_query: right} -> operands(left) ++ operands(right)
    end
  end

  # A table whose rows belong to a row of a tenant, and that has no tenant column, is
  # read inside another query only for a given row of its parent, or below the parent.
  defp hold_children!(nested, query, around) do
    for %{query: inner, call: call, pairs: pairs} <- nested,
        side <- operands(inner),
        Tenant.domain_tenant_columns(side) == [],
        do: hold_child!(side, call, pairs.(side), query, [side | around])

    :ok
  end

  defp hold_child!(side, call, pairs, outer, around) do
    origin = Tenant.retarget_origin(side)
    tables = for query <- [side, origin], query, do: table(query.domain.source)

    declared =
      for query <- around, child <- children(query.domain), child.table in tables, do: child

    held? =
      is_nil(origin) and
        Enum.any?(operands(outer), fn root -> Enum.any?(declared, &reaches?(root, &1, pairs)) end)

    if declared != [] and not held? do
      %{table: table, parent: parent, keys: [{child_key, parent_key} | _]} = List.last(declared)

      ScopeRefusal.missing_tenant!(
        "#{call} reads #{table}, whose rows have the tenant of their row of #{parent}, and " <>
          "nothing holds them to it: join the parent inside the query, that is, start the query " <>
          "on #{parent} with its tenant and reach #{table} from there, or compare " <>
          "#{parent_key} of #{parent} with #{child_key}",
        %{domain: Map.get(side.domain, :name), source: table, parent: parent}
      )
    end
  end

  # Whether `pairs` compare the whole key of the child with that of one row of its parent.
  defp reaches?(root, child, pairs) do
    Enum.any?(pairs, fn {_own, outer} ->
      path = Regex.run(~r/\A(.*\.)?/s, outer) |> hd()

      parent(root, outer) == child.parent and
        Enum.all?(child.keys, fn {own, key} -> {own, path <> key} in pairs end)
    end)
  end

  defp parent(root, field) do
    case Selecto.field(root, field) do
      nil -> nil
      conf -> root |> ExactCompare.field_relation(conf) |> short()
    end
  end

  # What a domain declares as owned below a table with a tenant, at any depth, where the
  # child has no tenant column.
  defp children(domain) do
    schemas = domain |> Core.map_value(:schemas) |> map()
    source = domain |> Core.map_value(:source) |> map()
    writes = domain |> Core.map_value(:writes) |> map() |> Core.map_value(:relationships) |> map()

    below(source, writes, schemas, []) ++
      Enum.flat_map(schemas, fn {_name, schema} -> below(map(schema), %{}, schemas, []) end)
  end

  defp below(relation, writes, schemas, seen) do
    if seen == [] and is_nil(Scope.tenant_field(relation)),
      do: [],
      else: Enum.flat_map(associations(relation), &child(&1, relation, writes, schemas, seen))
  end

  defp child({name, edge}, relation, writes, schemas, seen) do
    child = schemas |> named(Core.map_value(edge, :queryable)) |> map()
    table = table(child)

    if Ownership.owned?(edge, named(writes, name)) and not through?(edge) and
         is_nil(Scope.tenant_field(child)) and table not in seen do
      keys =
        keys(edge, :related_key, :owner_key) ++ keys(edge, :target_scope_key, :source_scope_key)

      [%{table: table, parent: table(relation), keys: keys}] ++
        below(child, %{}, schemas, [table | seen])
    else
      []
    end
  end

  defp named(entries, name) do
    Enum.find_value(entries, fn {key, value} -> to_string(key) == to_string(name) && value end)
  end

  defp associations(relation) do
    for {name, edge} <- relation |> Core.map_value(:associations) |> map(),
        is_map(edge),
        do: {name, edge}
  end

  defp through?(edge),
    do: Enum.any?([:through, :join_through], &(not is_nil(Core.map_value(edge, &1))))

  defp keys(edge, own, parent) do
    [List.wrap(Core.map_value(edge, own)), List.wrap(Core.map_value(edge, parent))]
    |> Enum.zip_with(fn [own, parent] -> {to_string(own), to_string(parent)} end)
  end

  defp table(relation), do: relation |> ExactCompare.relation_table() |> short()

  # A table may be named with or without its schema, and in either case.
  defp short(nil), do: nil

  defp short(table) do
    table
    |> String.split(".")
    |> List.last()
    |> String.replace(~r/["`\[\]]/, "")
    |> String.downcase()
  end

  defp map(value) when is_map(value) and not is_struct(value), do: value
  defp map(_value), do: %{}
end
