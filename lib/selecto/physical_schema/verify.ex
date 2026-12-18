defmodule Selecto.PhysicalSchema.Verify do
  @moduledoc """
  Compares a desired schema with an actual one, for tables of every ownership.

  `verify/2` changes nothing. Its report is plain data:

    * `:status` - `:ok` or `:drift`
    * `:desired_fingerprint`, `:actual_fingerprint`
    * `:tables` - how many tables were checked
    * `:differences` - each with a `kind`, the `schema`, `table`, `object` and
      `name` it is about, and the `expected` and `actual` facts
    * `:warnings` - findings that do not fail verification

  Difference kinds are `:missing_table`, `:missing_column`, `:extra_column`,
  `:type_mismatch`, `:nullability_mismatch`, `:default_mismatch` (also an identity
  or generated column that differs), `:length_mismatch`, `:missing_index`,
  `:index_mismatch`, `:missing_constraint` and `:constraint_mismatch`.

  Warning kinds are `:extra_index`, `:extra_constraint`, and
  `:expression_unverified`: a check, predicate or generated expression whose
  stored text could not be confirmed equal. Databases rewrite expressions, so
  this is not proof of drift. To change one, give it a new name.

  The fingerprints may differ while the status is `:ok`, for instance when a
  `bigint` column satisfies a declared `integer`. The status is authoritative.
  """

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.Comparison

  @type report :: %{
          status: :ok | :drift,
          desired_fingerprint: String.t(),
          actual_fingerprint: String.t(),
          tables: non_neg_integer(),
          differences: [map()],
          warnings: [map()]
        }

  @doc "Verifies an actual schema against the desired one."
  @spec verify(PhysicalSchema.t(), PhysicalSchema.t()) :: {:ok, report()} | {:error, report()}
  def verify(%PhysicalSchema{} = desired, %PhysicalSchema{} = actual) do
    {warnings, differences} =
      desired.tables
      |> Comparison.differences(actual)
      |> Enum.split_with(&Comparison.warning?/1)

    status = if differences == [], do: :ok, else: :drift

    report = %{
      status: status,
      desired_fingerprint: PhysicalSchema.canonical_fingerprint(desired),
      actual_fingerprint: PhysicalSchema.canonical_fingerprint(actual),
      tables: length(desired.tables),
      differences: Enum.map(differences, &Comparison.public/1),
      warnings: Enum.map(warnings, &Comparison.public/1)
    }

    if status == :ok, do: {:ok, report}, else: {:error, report}
  end
end
