defmodule Selecto.Write.ReferenceGuards do
  @moduledoc false

  # What the adapters share about `metadata.foreign_key_guards`.
  #
  # A guard with `generated: true` is of a key that the database makes: an adapter
  # leaves it out of the statement, reads the key of each written row and holds that
  # key to the guard in the same transaction.
  #
  # Rows of one key in two tables are no conflict to a database, so two transactions
  # that write them do not see each other. `lock_names/2` names what an adapter that
  # can locks before it checks a guard with `presence: :optional`.

  alias Selecto.Write.{Batch, Command, Error, Graph}

  @doc "The guards that a statement checks by itself."
  @spec before(map()) :: [map()]
  def before(metadata), do: metadata |> guards() |> Enum.reject(&generated?/1)

  @doc "The key that the database makes for the new row and that has guards."
  @spec generated_key(Command.t()) :: String.t() | nil
  def generated_key(%Command{operation: operation, metadata: metadata})
      when operation in [:insert, :upsert] do
    with %{field: field} <- metadata |> guards() |> Enum.find(&generated?/1),
         do: to_string(field)
  end

  def generated_key(_command), do: nil

  @doc "The command, returning its generated key as well."
  @spec returning_key(Command.t(), String.t()) :: Command.t()
  def returning_key(%Command{returning: :all} = command, _key), do: command
  def returning_key(%Command{returning: :none} = command, key), do: %{command | returning: [key]}

  def returning_key(%Command{returning: fields} = command, key) do
    if Enum.any?(fields, &(to_string(&1) == key)),
      do: command,
      else: %{command | returning: fields ++ [key]}
  end

  @doc "The rows as the caller asked for them, without a key that was added."
  @spec returned_rows([map()], Command.t(), String.t()) :: [map()]
  def returned_rows(_rows, %Command{returning: :none}, _key), do: []
  def returned_rows(rows, %Command{returning: :all}, _key), do: rows

  def returned_rows(rows, %Command{returning: fields}, key) do
    if Enum.any?(fields, &(to_string(&1) == key)),
      do: rows,
      else: Enum.map(rows, &Map.delete(&1, key))
  end

  @doc "The command whose guards hold the key that was made."
  @spec for_key(Command.t(), String.t(), term()) :: Command.t()
  def for_key(%Command{metadata: metadata} = command, key, value) do
    guards = for guard <- guards(metadata), generated?(guard), do: Map.delete(guard, :generated)

    %{
      command
      | assignments: [%{field: key, value: {:literal, value}}],
        metadata: Map.put(metadata, :foreign_key_guards, guards)
    }
  end

  @doc """
  Holds each key that the database made to its guards. `check` answers for the command
  that `for_key/3` gives: `{:ok, true}` when the key is allowed.
  """
  @spec check_keys(Command.t(), String.t(), [map()], (Command.t() ->
                                                        {:ok, boolean()} | {:error, term()})) ::
          :ok | {:error, term()}
  def check_keys(command, key, rows, check) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      with {:ok, value} when not is_nil(value) <- Map.fetch(row, key),
           {:ok, true} <- check.(for_key(command, key, value)) do
        {:cont, :ok}
      else
        {:ok, false} -> {:halt, refused()}
        {:error, _reason} = error -> {:halt, error}
        _no_key -> {:halt, unknown_key(key)}
      end
    end)
  end

  @doc """
  Refuses a write of no rows that only its guards kept from writing one, whatever count
  was expected. `matches` answers whether the predicate of an update finds a row.
  """
  @spec written(Command.t(), non_neg_integer(), (-> {:ok, boolean()} | {:error, term()})) ::
          :ok | {:error, term()}
  def written(%Command{operation: operation} = command, 0, matches)
      when operation in [:insert, :update] do
    with [_ | _] <- before(command.metadata),
         {:ok, true} <- if(operation == :insert, do: {:ok, true}, else: matches.()) do
      refused()
    else
      {:error, _reason} = error -> error
      _none -> :ok
    end
  end

  def written(_command, _affected, _matches), do: :ok

  @doc "The refusal of a generated key that another tenant's row has."
  @spec refused() :: {:error, Error.t()}
  def refused do
    {:error,
     Error.new(:cardinality_mismatch, "write affected an unexpected number of rows",
       details: %{expected: {:exactly, 1}, actual: 0}
     )}
  end

  @doc "The refusal of a written row whose generated key cannot be read."
  @spec unknown_key(String.t()) :: {:error, Error.t()}
  def unknown_key(key) do
    {:error,
     Error.new(:query_enforcement, "cannot read the key that the database made for the row",
       details: %{code: :query_rule_not_evaluable, reason: :no_row_identity, field: key}
     )}
  end

  @doc """
  Says in the refusal of a write whose key may be that of another tenant's row in a second
  table what the host can do.
  """
  @spec explain(result, term()) :: result when result: term()
  def explain({:error, %Error{type: :cardinality_mismatch} = error} = result, write) do
    if write |> commands() |> Enum.any?(&shares_key?/1) do
      {:error,
       %{
         error
         | message:
             error.message <>
               "; a row of another tenant may have this key in another table: if each tenant " <>
               "numbers its own rows, name the tenant columns of the two tables as " <>
               "source_scope_key and target_scope_key on the association"
       }}
    else
      result
    end
  end

  def explain(result, _write), do: result

  defp commands(%Command{} = command), do: [command]
  defp commands(%Batch{commands: commands}), do: commands

  defp commands(%Graph{nodes: nodes}),
    do: for(node <- nodes, row <- node.rows, do: row.command)

  defp commands(_other), do: []

  defp shares_key?(%Command{metadata: metadata}) do
    Enum.any?(guards(metadata), &(&1[:presence] == :optional)) or
      Enum.any?(Map.get(metadata || %{}, :reference_conditions) || [], &(&1[:own_key?] == true))
  end

  @doc "One name for each shared key that the command assigns, in one order for all."
  @spec lock_names(Command.t(), keyword()) :: [String.t()]
  def lock_names(command, opts \\ [])
  def lock_names(%Command{operation: :delete}, _opts), do: []

  def lock_names(%Command{} = command, opts) do
    context = Keyword.get(opts, :context) || %{}

    names =
      for %{presence: :optional} = guard <- before(command.metadata),
          not Map.has_key?(guard, :lookup?),
          {:ok, value} <- [assigned(command, guard.field, context)] do
        relations = Enum.sort([to_string(command.relation), to_string(guard.relation)])
        # One spelling of a number or a UUID, whichever type its column has.
        Enum.join(relations ++ [value |> to_string() |> String.trim() |> String.downcase()], " ")
      end

    names |> Enum.uniq() |> Enum.sort()
  end

  defp assigned(command, field, context) do
    case Enum.find(command.assignments, &(to_string(&1.field) == to_string(field))) do
      %{value: {:literal, value}} -> {:ok, value}
      %{value: {:context, key}} -> Map.fetch(context, key)
      _other -> :error
    end
  end

  defp guards(metadata), do: Map.get(metadata || %{}, :foreign_key_guards) || []
  defp generated?(guard), do: Map.get(guard, :generated) == true
end
