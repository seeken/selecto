defmodule Selecto.Reproducibility.Error do
  @moduledoc """
  Raised for a malformed reproducibility request: a sampling, seeding,
  determinism or provenance option Selecto cannot honor exactly.

  `code` is the `statistical_provenance.v1` refusal code:

    * `:sampling_invalid`, `:sampling_percent_out_of_range`,
      `:sampling_seed_out_of_range`, `:sampling_method_unsupported`,
      `:sampling_dialect_unsupported`
    * `:parallel_determinism_unsupported`, `:provenance_determinism_invalid`
    * `:provenance_count_mismatch`, `:provenance_estimator_mismatch`,
      `:provenance_censoring_untreated`, `:rounding_policy_inconsistent`,
      `:precision_mode_unsupported`
  """

  defexception [:code, :message]

  @type t :: %__MODULE__{code: atom(), message: String.t()}
end
