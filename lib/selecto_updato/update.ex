defmodule SelectoUpdato.Update do
  @moduledoc """
  Portable update operation building for SelectoUpdato.

  Values are literal data or closed `SelectoUpdato.Mutation` expressions.
  The governed compiler checks root-field ownership and types; write adapters
  bind operands and evaluate expressions natively.
  """

  alias SelectoUpdato.Operation

  @doc """
  Set up an update operation with the given changes.

  ## Example

      |> SelectoUpdato.update(%{status: "shipped"})
  """
  @spec update(Operation.t(), map()) :: Operation.t()
  def update(%Operation{} = op, changes) when is_map(changes) do
    %{op | type: :update, changes: changes, reference_only: false}
  end

  @doc """
  Anchor a nested child-only update on an existing root row without mutating
  any root scalar columns.

  The root is still verified and locked under the governed predicate (identity,
  tenant scope, query enforcement, and any declared row revision), then its
  returned key binds owned child mutations inside the same atomic transaction.
  """
  @spec anchor(Operation.t(), map()) :: Operation.t()
  def anchor(%Operation{} = op, changes) when is_map(changes) do
    %{op | type: :update, changes: changes, reference_only: true}
  end
end
