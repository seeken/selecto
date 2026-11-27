defmodule Selecto.Transaction.Stream do
  @moduledoc false

  defstruct [:selecto, :enumerable]
end

defimpl Enumerable, for: Selecto.Transaction.Stream do
  def reduce(%{selecto: selecto, enumerable: enumerable}, accumulator, reducer) do
    lease = make_ref()

    run(selecto, lease, fn ->
      # Stream.resource acquires before yielding, and the reducer may open
      # another scoped stream before this first reduction suspends.
      Selecto.Transaction.reserve_stream(selecto, lease)
      Enumerable.reduce(enumerable, accumulator, reducer)
    end)
  end

  def member?(_stream, _value), do: {:error, __MODULE__}
  def count(_stream), do: {:error, __MODULE__}
  def slice(_stream), do: {:error, __MODULE__}

  defp run(selecto, lease, callback, command \\ nil) do
    if match?({:halt, _}, command) and Selecto.Transaction.closed_stream?(selecto, lease) do
      # A composed enumerable can halt an inner lease already drained by this
      # same active scope. Never invoke its native finalizer a second time.
      {:halted, elem(command, 1)}
    else
      case Selecto.Transaction.validate_scope(selecto) do
        :ok -> :ok
        {:error, error} -> raise error
      end

      continue(selecto, lease, callback)
    end
  rescue
    error in Selecto.Error ->
      Selecto.Transaction.observe(selecto, {:error, error})
      reraise error, __STACKTRACE__

    error in Selecto.Builder.ScopeRefusal ->
      Selecto.Transaction.observe(selecto, {:error, Selecto.Error.from_reason(error)})
      reraise error, __STACKTRACE__
  end

  defp continue(selecto, lease, callback) do
    case callback.() do
      {:suspended, accumulator, continuation} ->
        Selecto.Transaction.suspend_stream(selecto, lease, continuation, accumulator)

        {:suspended, accumulator,
         fn next_accumulator ->
           run(selecto, lease, fn -> continuation.(next_accumulator) end, next_accumulator)
         end}

      result ->
        Selecto.Transaction.complete_stream(selecto, lease)
        result
    end
  catch
    kind, reason ->
      Selecto.Transaction.complete_stream(selecto, lease)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end
end
