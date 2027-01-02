defmodule SelectoUpdato.ActionCondition do
  @moduledoc false
  # The `if` of a format 3 action, with the values of the host in it, in the words of the
  # engine's own required filters. The compiler has refused what those cannot say
  # (`Selecto.Domain.V3.Ordinary.action_condition/2`).

  alias Selecto.Domain.Contract.ComputedPredicates
  alias Selecto.Domain.V3.Ordinary

  import SelectoUpdato.ActionPlanner.Support

  @doc "The stored columns that a condition reads."
  @spec fields(list()) :: [String.t()]
  def fields([op, filters]) when op in ["and", "or"], do: Enum.flat_map(filters, &fields/1)
  def fields(["not", filter]), do: fields(filter)
  def fields([_op, field, ["field", other]]), do: [field, other]
  def fields([_op, field | _values]), do: [field]

  @doc "The condition as a filter, or why the host's values do not serve."
  @spec bind(list(), map(), list()) :: {:ok, Selecto.Types.filter()} | {:error, map()}
  def bind(condition, context, path) do
    {:ok, filter(condition, context)}
  catch
    {:refused, code, name, message} -> {:error, error(code, path, message, context: name)}
  end

  defp filter([op, filters], context) when op in ["and", "or"],
    do: {String.to_existing_atom(op), Enum.map(filters, &filter(&1, context))}

  defp filter(["not", filter], context), do: {:not, filter(filter, context)}

  # Both ends belong to it, also of a date.
  defp filter(["between", field, low, high], context),
    do: {:and, [filter(["gte", field, low], context), filter(["lte", field, high], context)]}

  defp filter([op, field, ["field", other]], _context),
    do: {field, {String.to_existing_atom(op), {:column, other}}}

  defp filter([op, field, values], context) when op in ["in", "not_in"] do
    case {op, listed(values, context)} do
      # In a list of nothing is no row, and outside of it each that has a value.
      {"in", []} -> {:and, [{field, nil}, {field, :not_null}]}
      {"not_in", []} -> {field, :not_null}
      {op, values} -> portable([op, field, values])
    end
  end

  defp filter([op, field, value], context), do: portable([op, field, single(value, context)])
  defp filter(filter, _context), do: portable(filter)

  defp portable(filter), do: filter |> Ordinary.portable() |> ComputedPredicates.to_filter()

  defp listed(["context", name], context) do
    case given(name, context) do
      values when is_list(values) -> Enum.map(values, &single(&1, name))
      _value -> refuse(name, "is no list")
    end
  end

  defp listed(values, context), do: Enum.map(values, &single(&1, context))

  defp single(["context", name], context) when is_map(context),
    do: name |> given(context) |> single(name)

  # A list, a map and NULL are no single value, and a condition with one would say
  # something else.
  defp single(value, name) when is_binary(name) do
    if is_nil(value) or is_list(value) or is_tuple(value) or
         (is_map(value) and not is_struct(value)),
       do: refuse(name, "is no single value"),
       else: value
  end

  defp single(value, _context), do: value

  defp given(name, context) do
    case fetch_value(context, name) do
      {:ok, value} when not is_nil(value) ->
        value

      _missing ->
        throw(
          {:refused, :missing_action_context_reference, name,
           "The condition of the action needs the value #{inspect(name)} of the host."}
        )
    end
  end

  defp refuse(name, why) do
    throw(
      {:refused, :invalid_action_context_reference, name,
       "The value #{inspect(name)} of the host #{why}."}
    )
  end
end
