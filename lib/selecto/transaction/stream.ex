defmodule Selecto.Transaction.Stream do
  @moduledoc false

  defstruct [:selecto, :enumerable]
end

defimpl Enumerable, for: Selecto.Transaction.Stream do
  def reduce(%{selecto: selecto, enumerable: enumerable}, accumulator, reducer) do
    run(selecto, fn -> Enumerable.reduce(enumerable, accumulator, reducer) end)
  end

  def member?(_stream, _value), do: {:error, __MODULE__}
  def count(_stream), do: {:error, __MODULE__}
  def slice(_stream), do: {:error, __MODULE__}

  defp run(selecto, callback) do
    case Selecto.Transaction.validate_scope(selecto) do
      :ok -> :ok
      {:error, error} -> raise error
    end

    case callback.() do
      {:suspended, accumulator, continuation} ->
        {:suspended, accumulator,
         fn next_accumulator ->
           run(selecto, fn -> continuation.(next_accumulator) end)
         end}

      result ->
        result
    end
  rescue
    error in Selecto.Error ->
      Selecto.Transaction.observe(selecto, {:error, error})
      reraise error, __STACKTRACE__
  end
end
