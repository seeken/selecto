defmodule SelectoUpdato.ColumnLimits do
  @moduledoc false
  # What the columns of a table say about a write of it, whoever writes: a column that is
  # never left empty, and the steps from one value to the next. And a row that still has
  # rows of its own below it stays.

  alias Selecto.ComputedOwnerKeys
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.TableFilters
  alias Selecto.Domain.WriteContract
  alias SelectoUpdato.{Error, Operation}

  @doc """
  The predicate of a write with what its columns add to it: a row that would take a step
  which `transitions` does not name is not found.
  """
  @spec check(Operation.t(), WriteContract.t(), [map()], term()) ::
          {:ok, term()} | {:error, Error.t()}
  def check(%Operation{type: type}, contract, assignments, predicate) do
    # Refuses a table with a limit that the engine cannot keep.
    _filters = TableFilters.of(contract.source)

    with :ok <- rows_below(type, contract),
         :ok <- never_empty(assignments, contract),
         {:ok, steps} <- steps(type, assignments, contract) do
      case steps do
        [] -> {:ok, predicate}
        steps -> {:ok, {:and, [predicate | steps]}}
      end
    end
  end

  defp rows_below(:delete, contract) do
    case Core.map_value(contract.source, :rows_below) do
      [name | _] ->
        unsupported(
          "a delete of a row that may have rows below it, by the association #{name}",
          %{association: name}
        )

      _none ->
        :ok
    end
  end

  defp rows_below(_type, _contract), do: :ok

  defp never_empty(assignments, contract) do
    case for %{field: field, value: {:literal, nil}} <- assignments,
             column(contract, field, :never_empty) == true,
             do: to_string(field) do
      [] ->
        :ok

      fields ->
        {:error,
         Error.new(:validation, "required write fields are missing",
           details: %{
             code: :missing_required_write_fields,
             errors: Enum.map(fields, &{[&1], "is required"}),
             fields: fields
           }
         )}
    end
  end

  # A new row takes no step.
  defp steps(:insert, _assignments, _contract), do: {:ok, []}

  defp steps(type, assignments, contract) do
    given =
      for %{field: field, value: value} <- assignments,
          steps = column(contract, field, :transitions),
          is_map(steps),
          do: {to_string(field), value, steps}

    case {type, given} do
      {_type, []} ->
        {:ok, []}

      {:update, given} ->
        steps_of_update(given, contract)

      {_type, [{field, _, _} | _]} ->
        unsupported("transitions of #{field} in an upsert", %{field: field})
    end
  end

  defp steps_of_update(given, contract) do
    Enum.reduce_while(given, {:ok, []}, fn {field, value, steps}, {:ok, guards} ->
      case step(field, value, steps, contract) do
        {:ok, nil} -> {:cont, {:ok, guards}}
        {:ok, guard} -> {:cont, {:ok, [guard | guards]}}
        error -> {:halt, error}
      end
    end)
  end

  defp step(field, {:literal, nil}, _steps, _contract), do: {:ok, {:is_null, {:field, field}}}

  defp step(field, {:literal, value}, steps, contract) do
    write_once? = Core.map_value(WriteContract.field_spec(contract, field) || %{}, :write_once)

    if write_once? == true do
      # It is only filled while it is empty, and `fill` allows the first value.
      {:ok, nil}
    else
      # The value that is there already is no step. None leads from an empty value.
      from =
        for {from, to} <- steps,
            to_string(value) in Enum.map(to, &to_string/1),
            do: like(value, from)

      values = Enum.map(Enum.uniq([value | Enum.sort(from)]), &{:literal, &1})
      {:ok, {:in, {:field, field}, values}}
    end
  end

  defp step(field, _expression, _steps, _contract),
    do: unsupported("a computed value for #{field}, which has transitions", %{field: field})

  # The document names each value as a text.
  defp like(value, from) when is_integer(value) and is_binary(from), do: String.to_integer(from)
  defp like(value, from) when is_boolean(value) and is_binary(from), do: from == "true"
  defp like(_value, from), do: from

  defp column(contract, field, key) do
    contract.source |> ComputedOwnerKeys.column(to_string(field)) |> Core.map_value(key)
  end

  defp unsupported(what, details) do
    {:error,
     Error.new(:unsupported_feature, "unsupported: #{what}",
       details: Map.put(details, :code, :unsupported_feature)
     )}
  end
end
