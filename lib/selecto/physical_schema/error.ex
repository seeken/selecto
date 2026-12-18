defmodule Selecto.PhysicalSchema.Error do
  @moduledoc """
  A fail-closed physical-schema error.

  `code` is stable and machine readable; `details` names the entity, column or
  operation that was refused.
  """

  defexception [:code, :message, details: %{}]

  @type t :: %__MODULE__{code: atom(), message: String.t(), details: map()}

  @doc "Builds an error."
  @spec new(atom(), String.t(), map()) :: t()
  def new(code, message, details \\ %{}) do
    %__MODULE__{code: code, message: message, details: details}
  end

  @doc "Builds an `{:error, error}` tuple."
  @spec error(atom(), String.t(), map()) :: {:error, t()}
  def error(code, message, details \\ %{}), do: {:error, new(code, message, details)}

  @doc "Maps items with a function returning `{:ok, value}`, stopping at the first error."
  @spec map_ok(Enumerable.t(), (term() -> {:ok, term()} | {:error, term()})) ::
          {:ok, [term()]} | {:error, term()}
  def map_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, mapped} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | mapped]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, mapped} -> {:ok, Enum.reverse(mapped)}
      error -> error
    end
  end
end
