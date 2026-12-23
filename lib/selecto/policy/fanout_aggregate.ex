defmodule Selecto.Policy.FanoutAggregate do
  @moduledoc false

  alias Selecto.Advanced.CaseExpression.Spec, as: CaseSpec
  alias Selecto.Builder.Provenance
  alias Selecto.Window.Spec, as: WindowSpec

  @keywords ~w(distinct all *)

  def validate!(selecto, required_joins) do
    joins = Selecto.joins(selecto)

    fanouts =
      Enum.filter(required_joins, fn id ->
        join = Map.get(joins, id, %{})
        config = Map.get(join, :config, %{})

        Map.get(join, :cardinality) in [:many, "many"] or
          Map.get(config, :cardinality) in [:many, "many"] or
          Map.get(config, :type) == :tagging
      end)

    if fanouts != [] do
      # Walk expressions, not the whole query state: nested queries have their
      # own grain and are checked at their own compiler boundary.
      expressions =
        Map.values(Map.take(selecto.set, [:selected, :order_by, :group_by, :filtered]))

      windows = selecto.set |> Map.get(:window_functions, []) |> List.wrap()
      context = {selecto, %{}}

      found =
        aggregates(expressions, context) ++
          Enum.flat_map(windows, &window_aggregates(&1, context))

      Enum.each(found, fn {aggregate, operand} ->
        for {field, owner} <- owners(operand, context), fanout <- fanouts do
          # A to-many join is harmless only when the aggregated value lives on
          # it or below it: every other owner (the root, a to-one sibling, a
          # sibling fact) has its rows repeated once per joined child.
          if owner == :unknown or not on_path?(joins, owner, fanout) do
            refuse!(aggregate, field, fanout, owner)
          end
        end
      end)
    end

    :ok
  end

  defp refuse!(aggregate, field, fanout, owner) do
    label = if is_binary(field) or is_atom(field), do: to_string(field), else: inspect(field)

    reason =
      if owner == :unknown,
        do: "its operand has no known owner while flat fan-out join #{inspect(fanout)} is active",
        else: "flat fan-out join #{inspect(fanout)} can duplicate the rows it reads"

    raise Selecto.Error.new(
            :validation_error,
            "Strict mode refuses #{String.upcase(to_string(aggregate))}(#{label}): " <>
              reason <>
              ". Use Selecto.Expr.related_exists/2 for child filtering, " <>
              "Selecto.subselect/2 for nested collections, or a pre-aggregated query_members CTE.",
            code: :fanout_aggregate_refused,
            details: %{join: fanout, aggregate: aggregate, field: field}
          )
  end

  # Whether `fanout` is the owner's own join or one of its ancestors. Join ids
  # are atoms in authored domains and strings in JSON-loaded ones.
  defp on_path?(joins, owner, fanout) do
    to_string(fanout) in Enum.map([owner | ancestors(joins, owner, [])], &to_string/1)
  end

  defp ancestors(joins, id, seen) do
    name = to_string(id)

    join =
      Map.get(joins, id) ||
        Enum.find_value(joins, fn {key, join} -> if to_string(key) == name, do: join end)

    case join do
      %{requires_join: parent} when not is_nil(parent) ->
        if parent in seen, do: [], else: [parent | ancestors(joins, parent, [parent | seen])]

      _ ->
        []
    end
  end

  defp window_aggregates(%WindowSpec{function: function, arguments: arguments}, context) do
    case aggregate_kind(function) do
      nil -> aggregates(arguments, context)
      kind -> [{kind, arguments} | aggregates(arguments, context)]
    end
  end

  defp window_aggregates(other, context), do: aggregates(other, context)

  # Atom heads are matched whatever their case: {:SUM, ...} and {:Avg, ...}
  # render the same aggregate as {:sum, ...} and {:avg, ...}.
  defp aggregate_kind(name) when is_atom(name) or is_binary(name) do
    case String.downcase(to_string(name)) do
      "sum" -> :sum
      "avg" -> :avg
      _ -> nil
    end
  end

  defp aggregate_kind(_), do: nil

  defp aggregates({kind, _}, _) when kind in [:literal, :param, :related_rows, :related_exists],
    do: []

  defp aggregates({kind, _, _}, _) when kind in [:literal, :related_rows, :related_exists],
    do: []

  defp aggregates({:ratio_of_sums, name}, {selecto, _} = context) do
    get = &Selecto.Domain.Contract.Shared.Core.map_value/2

    definition =
      Enum.find_value(Selecto.RatioMeasures.definitions(selecto), fn {id, spec} ->
        if to_string(id) == to_string(name), do: spec
      end)

    for(side <- [:numerator, :denominator], do: {:sum, get.(get.(definition, side), :field)})
    |> declared_aggregates(name, context)
  end

  defp aggregates({:func, name, args, _opts}, context),
    do: function_aggregates(name, args, context)

  defp aggregates({:func, name, args}, context),
    do: function_aggregates(name, args, context)

  defp aggregates({:window, name, args, spec}, context),
    do: function_aggregates(name, args, context) ++ aggregates(spec, context)

  defp aggregates({op, operand} = tuple, context) when is_atom(op) do
    case aggregate_kind(op) do
      nil -> tuple |> Tuple.to_list() |> tl() |> aggregates(context)
      kind -> [{kind, operand} | aggregates(operand, context)]
    end
  end

  defp aggregates({op, operand, filter} = tuple, context) when is_atom(op) do
    case aggregate_kind(op) do
      nil -> tuple |> Tuple.to_list() |> tl() |> aggregates(context)
      kind -> [{kind, operand} | aggregates([operand, filter], context)]
    end
  end

  defp aggregates(tuple, context) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> aggregates(context)

  defp aggregates(list, context) when is_list(list),
    do: Enum.flat_map(list, &aggregates(&1, context))

  defp aggregates(%_{} = struct, context),
    do: struct |> Map.from_struct() |> Map.values() |> aggregates(context)

  defp aggregates(map, context) when is_map(map),
    do: map |> Map.values() |> aggregates(context)

  # A selected name may be a custom column whose definition is itself an
  # aggregate: `select: {:sum, "total"}`.
  defp aggregates(name, {_selecto, seen} = context)
       when is_binary(name) or (is_atom(name) and name not in [nil, true, false]) do
    with false <- is_map_key(seen, to_string(name)),
         %{select: select} when is_tuple(select) <- resolve(context, name) do
      select |> aggregates(body(context, name)) |> declared_aggregates(name, context)
    else
      _ -> []
    end
  end

  defp aggregates(_, _), do: []

  # The definition of a column reads what its author wrote, withheld or not.
  defp body({selecto, seen}, name),
    do: {Provenance.declared_body(selecto), Map.put(seen, to_string(name), true)}

  # The aggregates of a definition, their operands already placed: the caller's
  # context has no owner for a withheld column.
  defp declared_aggregates(found, name, context) do
    for {kind, operand} <- found do
      {kind, {:placed, operand |> owners(body(context, name)) |> named(name, context)}}
    end
  end

  # A refusal names the column that the query wrote, not a withheld one it reads.
  defp named(owners, name, context) do
    for {field, owner} <- owners do
      withheld? = is_binary(field) and owner != :unknown and is_nil(resolve(context, field))
      {if(withheld?, do: name, else: field), owner}
    end
  end

  defp function_aggregates(name, args, context) do
    case aggregate_kind(name) do
      nil -> aggregates(args, context)
      kind -> [{kind, args} | aggregates(args, context)]
    end
  end

  # The {field, owner} pairs an aggregate operand reads. `:unknown` marks an
  # operand the guard cannot place on a join, which is refused.
  defp owners({kind, _}, _) when kind in [:literal, :param, :literal_position], do: []
  defp owners({:literal, _, _}, _), do: []
  defp owners({:placed, owners}, _), do: owners
  defp owners({:func, _name, args}, context), do: owners(args, context)
  defp owners({:func, _name, args, _opts}, context), do: owners(args, context)

  defp owners({:computed_value, expression}, context),
    do: expression |> computed_fields() |> owners(context)

  defp owners({kind, %CaseSpec{} = spec}, context) when kind in [:case, :case_when],
    do: owners(spec, context)

  # The pair form: conditions name their fields first, results are selectors.
  defp owners({:case, clauses}, context) when is_list(clauses),
    do: owners({:case, clauses, nil}, context)

  defp owners({:case, clauses, otherwise}, context) when is_list(clauses) do
    {conditions, results} =
      Enum.reduce(clauses, {[], []}, fn
        {condition, result}, {conditions, results} ->
          {[condition | conditions], [result | results]}

        other, {conditions, results} ->
          {conditions, [other | results]}
      end)

    owners(condition_fields(conditions), context) ++ owners([results, otherwise], context)
  end

  defp owners({kind, sql} = operand, _)
       when kind in [:raw_sql, :raw, :custom] and is_binary(sql),
       do: [{operand, :unknown}]

  defp owners({:custom, _sql, _params} = operand, _), do: [{operand, :unknown}]

  defp owners(%CaseSpec{column: column, when_clauses: clauses}, context) do
    conditions = for {condition, _result} <- List.wrap(clauses), do: condition

    owners(List.wrap(column), context) ++
      (conditions |> Enum.flat_map(&condition_fields/1) |> owners(context))
  end

  defp owners(%_{} = struct, context),
    do: struct |> Map.from_struct() |> Map.values() |> owners(context)

  defp owners(map, context) when is_map(map), do: map |> Map.values() |> owners(context)

  defp owners(field, context) when is_binary(field), do: field_owners(field, context)

  defp owners(field, context) when is_atom(field) and field not in [nil, true, false] do
    # A bare atom that names no field is an expression tag or a type, but a
    # dotted one is a path and has to be placed.
    case field_owners(field, context) do
      [{_, :unknown}] ->
        if String.contains?(to_string(field), "."), do: [{field, :unknown}], else: []

      found ->
        found
    end
  end

  defp owners(tuple, context) when is_tuple(tuple) and tuple_size(tuple) > 0,
    do: tuple |> Tuple.to_list() |> tl() |> owners(context)

  defp owners(list, context) when is_list(list), do: Enum.flat_map(list, &owners(&1, context))
  defp owners(_, _), do: []

  defp field_owners(field, {_selecto, seen} = context) do
    name = to_string(field)

    case resolve(context, field) do
      %{} = definition ->
        # A column defined by an expression is read where it is declared and
        # wherever that expression's own fields live.
        nested =
          case definition do
            %{select: select} when is_tuple(select) ->
              if is_map_key(seen, name),
                do: [],
                else: select |> owners(body(context, name)) |> named(field, context)

            _ ->
              []
          end

        [
          {field, Map.get(definition, :requires_join) || :selecto_root}
          | Enum.reject(nested, &match?({_, :unknown}, &1))
        ]

      nil ->
        cond do
          String.downcase(name) in @keywords -> []
          owner = prefix_owner(name, context) -> [{field, owner}]
          true -> [{field, :unknown}]
        end
    end
  end

  # "meta.amount" reads inside the JSON column `meta`: its owner is the
  # owner of the longest leading path that names a field.
  defp prefix_owner(name, context) do
    segments = String.split(name, ".")

    Enum.find_value((length(segments) - 1)..1//-1, fn count ->
      case resolve(context, segments |> Enum.take(count) |> Enum.join(".")) do
        %{requires_join: owner} when not is_nil(owner) -> owner
        %{} -> :selecto_root
        nil -> nil
      end
    end)
  end

  defp resolve({selecto, _}, field) do
    case Selecto.field(selecto, field) do
      %{} = definition -> definition
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # Filter conditions name their field first: {"status", "paid"}.
  defp condition_fields({op, conditions}) when op in [:and, :or, :not],
    do: condition_fields(List.wrap(conditions))

  defp condition_fields(list) when is_list(list), do: Enum.flat_map(list, &condition_fields/1)

  defp condition_fields(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    case elem(tuple, 0) do
      field when is_binary(field) -> [field]
      field when is_atom(field) and field not in [nil, true, false] -> [field]
      nested -> condition_fields(nested)
    end
  end

  defp condition_fields(_), do: []

  defp computed_fields([op, field]) when op in [:field, "field"], do: [field]
  defp computed_fields(list) when is_list(list), do: Enum.flat_map(list, &computed_fields/1)
  defp computed_fields(_), do: []
end
