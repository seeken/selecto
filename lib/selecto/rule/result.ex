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

  @doc """
  Whether an outcome blocks acceptance. Evaluation errors always block;
  failed, pending and unsupported outcomes block when required. Atom and
  portable string keys/values are accepted; omitted enforcement defaults to
  required, as at contract load.
  """
  @spec blocking_outcome?(map()) :: boolean()
  def blocking_outcome?(outcome) when is_map(outcome) do
    disposition = Map.get(outcome, :disposition, Map.get(outcome, "disposition"))
    enforcement = Map.get(outcome, :enforcement, Map.get(outcome, "enforcement", "required"))

    disposition in [:error, "error"] or
      (enforcement in [:required, "required"] and
         disposition in [:failed, "failed", :pending, "pending", :unsupported, "unsupported"])
  end

  def blocking_outcome?(_outcome), do: false
end
