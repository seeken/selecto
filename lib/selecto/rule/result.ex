defmodule Selecto.Rule.Result do
  @moduledoc """
  Deterministic result from evaluating a compiled Selecto data-rule contract.

  Hosts accept `:passed` or an explicitly condition-skipped `:not_applicable`
  boundary. Pending, unsupported, failed and error results never authorize work.
  Advisory failures stay visible without changing an otherwise passing boundary.
  """

  @type disposition ::
          :passed | :failed | :pending | :unsupported | :error | :not_applicable

  @type t :: %__MODULE__{
          schema: String.t(),
          disposition: disposition(),
          values: term(),
          outcomes: [map()],
          obligations: [map()]
        }

  @derive Jason.Encoder
  defstruct schema: "selecto.rule_evaluation_result.v1",
            disposition: :passed,
            values: %{},
            outcomes: [],
            obligations: []
end
