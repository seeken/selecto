defmodule Selecto.Reproducibility.Provenance do
  @moduledoc """
  A `statistical_provenance.v1` envelope: what one statistical output
  counted, how it was estimated and sampled, and which arithmetic and
  determinism guarantees applied.

  Build one with `new/1` (or `Selecto.Reproducibility.provenance/2`, which
  fills `dialect`, `sampling` and `parallel_determinism` from the query) and
  serialize it with `to_map/1`, which returns the closed, string-keyed
  protocol object (`format`, `format_version`, `profile` included).

      {:ok, provenance} =
        Selecto.Reproducibility.Provenance.new(
          statistic: :stddev,
          field: "latency_ms",
          sample_size: 9_812,
          null_count: 14,
          non_finite_count: 0,
          estimator: :sample,
          precision_mode: %{mode: :ieee_f64}
        )

  ## Invariants

  `new/1` refuses, with the protocol's refusal code, an envelope the
  protocol oracle would refuse:

    * `rows_considered == sample_size + null_count` plus `non_finite_count`
      under `non_finite_policy: :exclude` and `censored_count` under
      `censoring_treatment: :exclude` (derived when omitted);
      `non_finite_policy: :refuse` reports no non-finite values; censored
      values need a censoring treatment;
    * an `estimator` is present exactly for `:variance`, `:stddev` and
      `:z_score` (`:sample` is `ddof` 1, `:population` is `ddof` 0);
    * `sampling` follows the method (percent for Bernoulli/System, rows for
      reservoir, `repeatable` exactly when a seed is recorded);
    * the `rounding_policy` agrees with the `precision_mode` (derived when
      omitted);
    * `bit_reproducible: true` is refused for unconstrained `ieee_f64`
      aggregation and for unseeded sampling; `ordered_aggregate` needs an
      `order_key`.

  `compiled_at` (a `DateTime`, defaulting to now) is host metadata kept on
  the struct; the protocol envelope is closed, so `to_map/1` omits it.
  """

  alias Selecto.Reproducibility.Error
  alias Selecto.Reproducibility.Sample

  @statistics ~w(count sum mean min max variance stddev z_score moving_average cumulative_sum)
  @variance_family ~w(variance stddev z_score)
  @non_finite_policies ~w(propagate exclude refuse)
  @censoring_treatments ~w(refuse exclude substitute_limit substitute_fraction)
  @determinism_modes ~w(ordered_aggregate numeric_accumulation unconstrained)
  @rounding_modes ~w(none ieee_nearest_even half_even half_up half_down up down ceiling floor)
  @decimal_roundings ~w(half_even half_up half_down up down ceiling floor)
  @rounding_stages ~w(none final every_operation)
  @isolations ~w(repeatable_read serializable snapshot read_committed)
  @percent_pattern ~r/\A(0|[1-9][0-9]{0,2})(\.[0-9]{1,6})?\z/
  @dialect_pattern ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @estimator_name_pattern ~r/\A[a-z][a-z0-9_.-]{0,63}\z/

  @attribute_keys [
    :statistic,
    :field,
    :dialect,
    :rows_considered,
    :sample_size,
    :null_count,
    :non_finite_count,
    :non_finite_policy,
    :censored_count,
    :censoring_treatment,
    :estimator,
    :sampling,
    :precision_mode,
    :rounding_policy,
    :parallel_determinism,
    :snapshot,
    :compiled_at
  ]

  defstruct statistic: nil,
            field: nil,
            dialect: nil,
            rows_considered: 0,
            sample_size: 0,
            null_count: 0,
            non_finite_count: 0,
            non_finite_policy: "propagate",
            censored_count: nil,
            censoring_treatment: nil,
            estimator: nil,
            sampling: %{"method" => "none", "repeatable" => false},
            precision_mode: %{"mode" => "ieee_f64"},
            rounding_policy: %{"mode" => "ieee_nearest_even", "stage" => "every_operation"},
            parallel_determinism: %{"mode" => "unconstrained", "bit_reproducible" => false},
            snapshot: nil,
            compiled_at: nil

  @type t :: %__MODULE__{
          statistic: String.t(),
          field: String.t(),
          dialect: String.t() | nil,
          rows_considered: non_neg_integer(),
          sample_size: non_neg_integer(),
          null_count: non_neg_integer(),
          non_finite_count: non_neg_integer(),
          non_finite_policy: String.t(),
          censored_count: non_neg_integer() | nil,
          censoring_treatment: String.t() | nil,
          estimator: map() | nil,
          sampling: map(),
          precision_mode: map(),
          rounding_policy: map(),
          parallel_determinism: map(),
          snapshot: map() | nil,
          compiled_at: DateTime.t()
        }

  @doc "Attribute keys `new/1` accepts."
  def attribute_keys, do: @attribute_keys

  @doc """
  Build and validate an envelope. Returns `{:ok, provenance}` or
  `{:error, %Selecto.Reproducibility.Error{}}`.
  """
  @spec new(keyword() | map()) :: {:ok, t()} | {:error, Error.t()}
  def new(attrs) do
    {:ok, new!(attrs)}
  rescue
    error in Error -> {:error, error}
  end

  @doc "As `new/1`, raising `Selecto.Reproducibility.Error`."
  @spec new!(keyword() | map()) :: t()
  def new!(attrs) when is_map(attrs), do: attrs |> Map.to_list() |> new!()

  def new!(attrs) when is_list(attrs) do
    attrs = Enum.map(attrs, fn {key, value} -> {attribute_key!(key), value} end)

    precision_mode = precision_mode!(Keyword.get(attrs, :precision_mode, %{"mode" => "ieee_f64"}))

    non_finite_policy =
      enum!(
        :non_finite_policy,
        Keyword.get(attrs, :non_finite_policy, :propagate),
        @non_finite_policies
      )

    provenance = %__MODULE__{
      statistic: enum!(:statistic, Keyword.get(attrs, :statistic), @statistics),
      field: field!(Keyword.get(attrs, :field)),
      dialect: dialect!(Keyword.get(attrs, :dialect)),
      sample_size: count!(:sample_size, Keyword.get(attrs, :sample_size)),
      null_count: count!(:null_count, Keyword.get(attrs, :null_count, 0)),
      non_finite_count: count!(:non_finite_count, Keyword.get(attrs, :non_finite_count, 0)),
      non_finite_policy: non_finite_policy,
      censored_count: optional_count!(:censored_count, Keyword.get(attrs, :censored_count)),
      censoring_treatment:
        optional_enum!(
          :censoring_treatment,
          Keyword.get(attrs, :censoring_treatment),
          @censoring_treatments
        ),
      estimator: estimator!(Keyword.get(attrs, :estimator)),
      sampling: sampling!(Keyword.get(attrs, :sampling)),
      precision_mode: precision_mode,
      rounding_policy: rounding_policy!(Keyword.get(attrs, :rounding_policy), precision_mode),
      parallel_determinism: determinism!(Keyword.get(attrs, :parallel_determinism)),
      snapshot: snapshot!(Keyword.get(attrs, :snapshot)),
      compiled_at: compiled_at!(Keyword.get(attrs, :compiled_at))
    }

    provenance = %{provenance | rows_considered: rows_considered!(attrs, provenance)}
    check!(provenance)
    provenance
  end

  def new!(other),
    do:
      invalid!(
        :provenance_count_mismatch,
        "provenance attributes must be a keyword list, got: #{inspect(other)}"
      )

  @doc """
  Count `values` (one statistic's input column, as returned by the driver)
  into `sample_size`, `null_count` and `non_finite_count`, then build the
  envelope with `attrs`.

  `nil` is a NULL; `:NaN`, `:inf` and `:"-inf"` (how drivers decode IEEE
  special values), the strings `"NaN"`, `"Infinity"` and `"-Infinity"`, and
  non-finite `Decimal`s are non-finite. Under `non_finite_policy: :exclude`
  non-finite values do not enter `sample_size`.
  """
  @spec from_values(Enumerable.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def from_values(values, attrs \\ []) do
    {rows, nulls, non_finite} =
      Enum.reduce(values, {0, 0, 0}, fn value, {rows, nulls, non_finite} ->
        cond do
          is_nil(value) -> {rows + 1, nulls + 1, non_finite}
          non_finite?(value) -> {rows + 1, nulls, non_finite + 1}
          true -> {rows + 1, nulls, non_finite}
        end
      end)

    policy = attrs |> Keyword.get(:non_finite_policy, :propagate) |> to_string()
    excluded = nulls + if(policy == "exclude", do: non_finite, else: 0)

    attrs
    |> Keyword.merge(
      rows_considered: rows,
      sample_size: rows - excluded,
      null_count: nulls,
      non_finite_count: non_finite
    )
    |> new()
  end

  @doc "True for a value an IEEE-754 binary64 column decodes as NaN or ±Infinity."
  @spec non_finite?(term()) :: boolean()
  def non_finite?(value) when value in [:NaN, :inf, :"-inf", :nan, :infinity, :"-infinity"],
    do: true

  def non_finite?(value) when value in ["NaN", "Infinity", "-Infinity", "inf", "-inf"], do: true
  def non_finite?(%Decimal{coef: coef}), do: not is_integer(coef)
  def non_finite?(_value), do: false

  @doc """
  The protocol object: a closed, string-keyed map with `format`,
  `format_version` and `profile`, omitting absent optional members.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = p) do
    %{
      "format" => "selecto.statistical-provenance",
      "format_version" => 1,
      "profile" => "statistical_provenance.v1",
      "statistic" => p.statistic,
      "field" => p.field,
      "rows_considered" => p.rows_considered,
      "sample_size" => p.sample_size,
      "null_count" => p.null_count,
      "non_finite_count" => p.non_finite_count,
      "non_finite_policy" => p.non_finite_policy,
      "sampling" => p.sampling,
      "precision_mode" => p.precision_mode,
      "rounding_policy" => p.rounding_policy,
      "parallel_determinism" => p.parallel_determinism
    }
    |> put_present("dialect", p.dialect)
    |> put_present("censored_count", p.censored_count)
    |> put_present("censoring_treatment", p.censoring_treatment)
    |> put_present("estimator", p.estimator)
    |> put_present("snapshot", p.snapshot)
  end

  # -- cross-member invariants (the protocol oracle's CheckProvenance) ---------

  defp rows_considered!(attrs, p) do
    excluded = excluded(p)

    case Keyword.get(attrs, :rows_considered) do
      nil -> p.sample_size + excluded
      rows -> count!(:rows_considered, rows)
    end
  end

  defp excluded(p) do
    p.null_count +
      if(p.non_finite_policy == "exclude", do: p.non_finite_count, else: 0) +
      if(p.censoring_treatment == "exclude", do: p.censored_count || 0, else: 0)
  end

  defp check!(p) do
    censored = p.censored_count || 0

    if p.non_finite_policy == "refuse" and p.non_finite_count != 0,
      do:
        invalid!(
          :provenance_count_mismatch,
          "non_finite_policy refuse cannot report #{p.non_finite_count} non-finite values"
        )

    if p.censoring_treatment && is_nil(p.censored_count),
      do: invalid!(:provenance_count_mismatch, "censoring_treatment requires censored_count")

    if censored > 0 and p.censoring_treatment in [nil, "refuse"],
      do:
        invalid!(
          :provenance_censoring_untreated,
          "#{censored} censored values were aggregated without a censoring_treatment"
        )

    if p.rows_considered != p.sample_size + excluded(p),
      do:
        invalid!(
          :provenance_count_mismatch,
          "rows_considered #{p.rows_considered} != sample_size #{p.sample_size} + excluded #{excluded(p)}"
        )

    if p.non_finite_policy == "propagate" and p.non_finite_count > p.sample_size,
      do:
        invalid!(
          :provenance_count_mismatch,
          "propagated non_finite_count #{p.non_finite_count} exceeds sample_size #{p.sample_size}"
        )

    if p.statistic in @variance_family != not is_nil(p.estimator),
      do:
        invalid!(
          :provenance_estimator_mismatch,
          "estimator is required exactly for variance, stddev and z_score"
        )

    check_determinism!(p)
  end

  defp check_determinism!(p) do
    determinism = p.parallel_determinism
    mode = determinism["mode"]

    if mode == "ordered_aggregate" and Map.get(determinism, "order_key", []) == [],
      do:
        invalid!(:provenance_determinism_invalid, "ordered_aggregate requires a total order_key")

    if determinism["bit_reproducible"] do
      if p.precision_mode["mode"] == "ieee_f64" and mode == "unconstrained",
        do:
          invalid!(
            :provenance_determinism_invalid,
            "unconstrained ieee_f64 aggregation is not bit-reproducible"
          )

      if p.sampling["method"] != "none" and not p.sampling["repeatable"],
        do: invalid!(:provenance_determinism_invalid, "unseeded sampling is not bit-reproducible")
    end

    :ok
  end

  # -- members -----------------------------------------------------------------

  defp attribute_key!(key) when key in @attribute_keys, do: key

  defp attribute_key!(key) when is_binary(key) do
    case Enum.find(@attribute_keys, &(Atom.to_string(&1) == key)) do
      nil -> attribute_key!(:unknown)
      known -> known
    end
  end

  defp attribute_key!(key),
    do: invalid!(:provenance_count_mismatch, "unknown provenance attribute: #{inspect(key)}")

  defp field!(field) when is_atom(field) and not is_nil(field), do: field!(Atom.to_string(field))
  defp field!(field) when is_binary(field) and field != "", do: field

  defp field!(field),
    do:
      invalid!(
        :provenance_count_mismatch,
        "field must be a non-empty name, got: #{inspect(field)}"
      )

  defp dialect!(nil), do: nil
  defp dialect!(dialect) when is_atom(dialect), do: dialect!(Atom.to_string(dialect))

  defp dialect!(dialect) when is_binary(dialect) do
    if Regex.match?(@dialect_pattern, dialect),
      do: dialect,
      else:
        invalid!(
          :provenance_count_mismatch,
          "dialect must match #{inspect(@dialect_pattern.source)}"
        )
  end

  defp count!(_key, value) when is_integer(value) and value >= 0, do: value

  defp count!(key, value),
    do:
      invalid!(
        :provenance_count_mismatch,
        "#{key} must be a non-negative integer, got: #{inspect(value)}"
      )

  defp optional_count!(_key, nil), do: nil
  defp optional_count!(key, value), do: count!(key, value)

  defp enum!(key, value, allowed) when is_atom(value) and not is_nil(value),
    do: enum!(key, Atom.to_string(value), allowed)

  defp enum!(key, value, allowed) do
    if value in allowed,
      do: value,
      else:
        invalid!(
          code_for(key),
          "#{key} must be one of #{Enum.join(allowed, ", ")}, got: #{inspect(value)}"
        )
  end

  defp optional_enum!(_key, nil, _allowed), do: nil
  defp optional_enum!(key, value, allowed), do: enum!(key, value, allowed)

  defp code_for(:statistic), do: :provenance_estimator_mismatch
  defp code_for(:censoring_treatment), do: :provenance_censoring_untreated
  defp code_for(:rounding_policy), do: :rounding_policy_inconsistent
  defp code_for(:precision_mode), do: :precision_mode_unsupported
  defp code_for(:parallel_determinism), do: :provenance_determinism_invalid
  defp code_for(:sampling), do: :sampling_invalid
  defp code_for(_key), do: :provenance_count_mismatch

  defp estimator!(nil), do: nil
  defp estimator!(:sample), do: %{"kind" => "sample_n_minus_1", "ddof" => 1}
  defp estimator!(:population), do: %{"kind" => "population_n", "ddof" => 0}

  defp estimator!({:custom, name, ddof}),
    do: estimator!(%{"kind" => "custom", "name" => to_string(name), "ddof" => ddof})

  defp estimator!(estimator) when is_map(estimator) do
    estimator = stringify(estimator)
    kind = estimator["kind"]
    ddof = estimator["ddof"]
    name = estimator["name"]

    unless Map.keys(estimator) -- ["kind", "ddof", "name"] == [],
      do: invalid!(:provenance_estimator_mismatch, "estimator members are kind, ddof and name")

    unless is_nil(ddof) or (is_integer(ddof) and ddof >= 0 and ddof <= 1_000_000),
      do:
        invalid!(
          :provenance_estimator_mismatch,
          "estimator ddof must be an integer in [0, 1000000]"
        )

    case kind do
      "sample_n_minus_1" when ddof in [nil, 1] and is_nil(name) ->
        estimator

      "population_n" when ddof in [nil, 0] and is_nil(name) ->
        estimator

      "custom" when is_integer(ddof) and is_binary(name) ->
        if Regex.match?(@estimator_name_pattern, name),
          do: estimator,
          else: invalid!(:provenance_estimator_mismatch, "custom estimator name is malformed")

      _other ->
        invalid!(
          :provenance_estimator_mismatch,
          "estimator must be :sample (ddof 1), :population (ddof 0) or a named custom ddof, got: " <>
            inspect(estimator)
        )
    end
  end

  defp estimator!(other),
    do: invalid!(:provenance_estimator_mismatch, "unknown estimator: #{inspect(other)}")

  defp sampling!(nil), do: Sample.to_provenance(nil, nil)
  defp sampling!(%Sample{} = sample), do: Sample.to_provenance(sample, nil)

  defp sampling!(sampling) when is_map(sampling) do
    sampling = stringify(sampling)
    method = sampling["method"]
    repeatable = sampling["repeatable"]
    has? = &Map.has_key?(sampling, &1)

    unless Map.keys(sampling) -- ~w(method percent rows seed repeatable clause) == [] and
             is_boolean(repeatable),
           do: invalid!(:sampling_invalid, "sampling needs method and a boolean repeatable")

    case method do
      "none" ->
        if has?.("percent") or has?.("rows") or has?.("seed") or repeatable,
          do: invalid!(:sampling_invalid, "method none carries no size, seed or repeatable flag")

      method when method in ["bernoulli", "system"] ->
        if not has?.("percent") or has?.("rows"),
          do: invalid!(:sampling_invalid, "#{method} sampling takes percent, not rows")

        percent!(sampling["percent"])

      "reservoir" ->
        if not has?.("rows") or has?.("percent"),
          do: invalid!(:sampling_invalid, "reservoir sampling takes rows, not percent")

        rows = sampling["rows"]

        unless is_integer(rows) and rows >= 1 and rows <= 1_000_000_000,
          do: invalid!(:sampling_invalid, "reservoir rows must be in [1, 1000000000]")

      other ->
        invalid!(
          :sampling_method_unsupported,
          "sampling method #{inspect(other)} is not governed"
        )
    end

    if method != "none" and repeatable != has?.("seed"),
      do: invalid!(:sampling_invalid, "repeatable is true exactly when a seed is recorded")

    if has?.("seed") do
      seed = sampling["seed"]

      unless is_integer(seed) and seed >= Sample.min_seed() and seed <= Sample.max_seed(),
        do:
          invalid!(
            :sampling_seed_out_of_range,
            "seed must be an integer in [#{Sample.min_seed()}, #{Sample.max_seed()}]"
          )
    end

    sampling
  end

  defp sampling!(other), do: invalid!(:sampling_invalid, "malformed sampling: #{inspect(other)}")

  defp percent!(percent) when is_binary(percent) do
    with true <- Regex.match?(@percent_pattern, percent),
         {decimal, ""} <- Decimal.parse(percent),
         true <- Decimal.gt?(decimal, 0) do
      if Decimal.gt?(decimal, 100),
        do: invalid!(:sampling_percent_out_of_range, "percent must be in (0, 100]"),
        else: :ok
    else
      _ ->
        invalid!(
          :sampling_invalid,
          "percent must be a decimal string in (0, 100] with at most 6 fractional digits"
        )
    end
  end

  defp percent!(_percent),
    do:
      invalid!(
        :sampling_invalid,
        "percent must be a decimal string with at most 6 fractional digits"
      )

  defp precision_mode!(mode) when is_atom(mode),
    do: precision_mode!(%{"mode" => Atom.to_string(mode)})

  defp precision_mode!(mode) when is_map(mode) do
    mode = stringify(mode)

    case mode["mode"] do
      "ieee_f64" ->
        allowed_keys!(mode, ~w(mode summation variance_algorithm), :precision_mode)
        optional_member!(mode, "summation", ~w(sequential pairwise compensated))
        optional_member!(mode, "variance_algorithm", ~w(welford two_pass youngs_cramer))
        mode

      "exact_rational" ->
        allowed_keys!(mode, ~w(mode), :precision_mode)
        mode

      "exact_decimal" ->
        allowed_keys!(
          mode,
          ~w(mode precision scale rounding intermediate_precision),
          :precision_mode
        )

        for key <-
              ["precision", "scale"] ++
                if(Map.has_key?(mode, "intermediate_precision"),
                  do: ["intermediate_precision"],
                  else: []
                ) do
          minimum = if key == "scale", do: 0, else: 1
          value = mode[key]

          unless is_integer(value) and value >= minimum and value <= 1000,
            do:
              invalid!(
                :precision_mode_unsupported,
                "exact_decimal #{key} must be an integer in [#{minimum}, 1000]"
              )
        end

        unless mode["rounding"] in @decimal_roundings,
          do:
            invalid!(
              :precision_mode_unsupported,
              "exact_decimal rounding must be one of #{Enum.join(@decimal_roundings, ", ")}"
            )

        mode

      other ->
        invalid!(:precision_mode_unsupported, "precision mode #{inspect(other)} is not defined")
    end
  end

  defp precision_mode!(other),
    do: invalid!(:precision_mode_unsupported, "malformed precision_mode: #{inspect(other)}")

  defp rounding_policy!(nil, %{"mode" => "ieee_f64"}),
    do: %{"mode" => "ieee_nearest_even", "stage" => "every_operation"}

  defp rounding_policy!(nil, %{"mode" => "exact_rational"}),
    do: %{"mode" => "none", "stage" => "none"}

  defp rounding_policy!(nil, %{"mode" => "exact_decimal"} = mode) do
    stage = if Map.has_key?(mode, "intermediate_precision"), do: "every_operation", else: "final"
    %{"mode" => mode["rounding"], "stage" => stage, "scale" => mode["scale"]}
  end

  defp rounding_policy!(policy, precision_mode) when is_map(policy) do
    policy = stringify(policy)
    allowed_keys!(policy, ~w(mode stage scale), :rounding_policy)
    enum!(:rounding_policy, policy["mode"], @rounding_modes)
    enum!(:rounding_policy, policy["stage"], @rounding_stages)

    unless rounding_policy!(nil, precision_mode) == policy,
      do:
        invalid!(
          :rounding_policy_inconsistent,
          "rounding_policy #{inspect(policy)} does not agree with precision_mode #{inspect(precision_mode)}"
        )

    policy
  end

  defp rounding_policy!(other, _mode),
    do: invalid!(:rounding_policy_inconsistent, "malformed rounding_policy: #{inspect(other)}")

  defp determinism!(nil), do: %{"mode" => "unconstrained", "bit_reproducible" => false}

  defp determinism!(determinism) when is_map(determinism) do
    determinism = stringify(determinism)
    allowed_keys!(determinism, ~w(mode bit_reproducible order_key workers), :parallel_determinism)
    enum!(:parallel_determinism, determinism["mode"], @determinism_modes)

    unless is_boolean(determinism["bit_reproducible"]),
      do:
        invalid!(
          :provenance_determinism_invalid,
          "parallel_determinism bit_reproducible must be a boolean"
        )

    case Map.fetch(determinism, "order_key") do
      :error ->
        :ok

      {:ok, keys} ->
        unless is_list(keys) and keys != [] and length(keys) <= 16 and
                 Enum.all?(keys, &(is_binary(&1) and &1 != "")) and Enum.uniq(keys) == keys,
               do:
                 invalid!(:provenance_determinism_invalid, "order_key must be 1..16 unique names")
    end

    case Map.fetch(determinism, "workers") do
      :error ->
        :ok

      {:ok, workers} when is_integer(workers) and workers >= 1 and workers <= 1024 ->
        :ok

      {:ok, _} ->
        invalid!(:provenance_determinism_invalid, "workers must be an integer in [1, 1024]")
    end

    determinism
  end

  defp determinism!(other),
    do:
      invalid!(
        :provenance_determinism_invalid,
        "malformed parallel_determinism: #{inspect(other)}"
      )

  defp snapshot!(nil), do: nil

  defp snapshot!(snapshot) when is_map(snapshot) do
    snapshot = stringify(snapshot)
    allowed_keys!(snapshot, ~w(isolation as_of timezone), :snapshot)
    enum!(:snapshot, snapshot["isolation"], @isolations)

    for {key, max} <- [{"as_of", 45}, {"timezone", 64}],
        value = snapshot[key],
        not is_nil(value) do
      unless is_binary(value) and byte_size(value) in 1..max,
        do:
          invalid!(
            :provenance_count_mismatch,
            "snapshot #{key} must be a string of 1..#{max} characters"
          )
    end

    snapshot
  end

  defp snapshot!(other),
    do: invalid!(:provenance_count_mismatch, "malformed snapshot: #{inspect(other)}")

  defp compiled_at!(nil), do: DateTime.utc_now()
  defp compiled_at!(%DateTime{} = at), do: at

  defp compiled_at!(other),
    do:
      invalid!(
        :provenance_count_mismatch,
        "compiled_at must be a DateTime, got: #{inspect(other)}"
      )

  defp optional_member!(map, key, allowed) do
    case Map.fetch(map, key) do
      :error -> :ok
      {:ok, value} -> enum!(:precision_mode, value, allowed)
    end
  end

  defp allowed_keys!(map, allowed, member) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      extra -> invalid!(code_for(member), "unknown #{member} member(s): #{inspect(extra)}")
    end
  end

  # Nested members are protocol objects: string keys, atom values as strings
  # (booleans and integers kept).
  defp stringify(map) do
    Map.new(map, fn {key, value} -> {to_string(key), stringify_value(value)} end)
  end

  defp stringify_value(value) when is_boolean(value) or is_nil(value), do: value
  defp stringify_value(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify_value(value) when is_list(value), do: Enum.map(value, &stringify_value/1)
  defp stringify_value(value), do: value

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp invalid!(code, message), do: raise(Error, code: code, message: message)
end
