defmodule Selecto.Write.Preview do
  @moduledoc """
  Opaque adapter-generated preview of a portable write command.

  `review` is what a person has to see before they confirm an action
  (`t:SelectoUpdato.Confirmation.review/0`), or nil if nobody has to.
  """

  @type statement :: %{required(:text) => String.t(), optional(:params) => [term()]}
  @type t :: %__MODULE__{
          statements: [statement()],
          metadata: map(),
          review: SelectoUpdato.Confirmation.review() | nil
        }

  @enforce_keys [:statements]
  defstruct statements: [], metadata: %{}, review: nil
end
