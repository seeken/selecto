defmodule Selecto.Rule.Selection do
  @moduledoc false

  # Every step that picks rules for an operation asks here: evaluation, the
  # fields and stored rows that rules need, and whether there are rules at all.

  @doc """
  Whether the binding applies to the operation.

  A binding that names no operation applies to all of them. An upsert can insert
  or update, so it follows the bindings of both, whichever of the two it does.
  Action inputs are not written, so their bindings apply only as they are named.
  """
  @spec applies?(map(), atom() | String.t() | nil) :: boolean()
  def applies?(%{operations: []}, _operation), do: true
  def applies?(_binding, nil), do: false

  def applies?(%{stage: stage, operations: operations}, operation) do
    operation = to_string(operation)

    operation in operations or
      (operation == "upsert" and stage != "action_input" and
         ("insert" in operations or "update" in operations))
  end
end
