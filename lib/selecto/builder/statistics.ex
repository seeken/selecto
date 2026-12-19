defmodule Selecto.Builder.Statistics do
  @moduledoc """
  Governed statistical selectors: ordered-set aggregates, explicit sample and
  population estimators, bivariate statistics, histogram buckets and the third
  and fourth standardized moments.

  Every operand is a selector of the query (a field, a computed value, a
  governed expression), compiled exactly as `Selecto.select/2` compiles it.
  Fractions, bucket bounds and bucket counts are validated numbers rendered as
  SQL numeric literals; caller text is never written as SQL.

  ## Ordered-set aggregates (`WITHIN GROUP (ORDER BY ...)`)

      {:percentile_cont, 0.9, "latency"}           # PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY latency ASC)
      {:percentile_cont, [0.25, 0.5, 0.75], "x"}   # array of fractions -> array result
      {:percentile_disc, 0.5, {"amount", :desc}}   # explicit ordering direction
      {:median, "amount"}                          # PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY amount ASC)
      {:mode, "category"}                          # MODE() WITHIN GROUP (ORDER BY category ASC)

  ## Explicit sample / population estimators

      {:stddev_samp, "x"}  {:stddev_pop, "x"}  {:var_samp, "x"}  {:var_pop, "x"}

  ## Bivariate statistics (dependent `y` first, as in PostgreSQL)

      {:corr, "y", "x"}  {:covar_samp, "y", "x"}  {:covar_pop, "y", "x"}
      {:regr_slope, "y", "x"}  {:regr_intercept, "y", "x"}  {:regr_r2, "y", "x"}
      {:regr_count, "y", "x"}  {:regr_avgx, "y", "x"}  {:regr_avgy, "y", "x"}
      {:regr_sxx, "y", "x"}  {:regr_syy, "y", "x"}  {:regr_sxy, "y", "x"}

  ## Moments

      {:skewness, "x"}   # adjusted Fisher-Pearson sample skewness (G1)
      {:kurtosis, "x"}   # sample excess kurtosis (G2)

  PostgreSQL has no built-in skewness or kurtosis. They compile to a single
  aggregate expression over exact `NUMERIC` power sums (no catastrophic
  cancellation for large-mean data), finished in `DOUBLE PRECISION`. They are
  `NULL` when fewer than 3 (skewness) or 4 (kurtosis) non-null values are
  present, or when all values are equal. DuckDB uses its native `SKEWNESS` and
  `KURTOSIS`, which compute the same estimators.

  ## Histogram buckets

      {:width_bucket, "x", 0, 100, 10}        # WIDTH_BUCKET(x, 0, 100, 10)
      {:width_bucket, "x", [0, 10, 50, 100]}  # WIDTH_BUCKET(x, ARRAY[0, 10, 50, 100])

  ## Filters

  Every aggregate accepts a trailing `[filter: filters]` option (or, for the
  single-operand forms, the filter list itself, as `{:sum, field, filter}`
  does), compiled to `FILTER (WHERE ...)`:

      {:corr, "y", "x", filter: [{"region", "west"}]}
      {:median, "amount", [{"status", "paid"}]}
  """

  alias Selecto.AdapterSupport
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.Select
  alias Selecto.Builder.Sql.Where
  alias Selecto.Reproducibility.FloatAggregate

  @ordered_set [:percentile_cont, :percentile_disc, :median, :mode]
  @dispersion [:stddev_samp, :stddev_pop, :var_samp, :var_pop]
  @bivariate [
    :corr,
    :covar_samp,
    :covar_pop,
    :regr_slope,
    :regr_intercept,
    :regr_r2,
    :regr_count,
    :regr_avgx,
    :regr_avgy,
    :regr_sxx,
    :regr_syy,
    :regr_sxy
  ]
  @moments [:skewness, :kurtosis]
  @functions @ordered_set ++ @dispersion ++ @bivariate ++ @moments ++ [:width_bucket]

  @directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  @option_keys [:filter]

  # Adapters whose SQL has no such construct are refused, typed, before any
  # SQL is written.
  @unsupported %{
    ordered_set: [:sqlite, :mysql, :mariadb],
    dispersion: [:sqlite],
    bivariate: [:sqlite, :mysql, :mariadb],
    moment: [:sqlite, :mysql, :mariadb],
    width_bucket: [:sqlite, :mysql, :mariadb]
  }

  @typedoc "A selector normalized by `normalize!/1`."
  @type normalized :: %{
          required(:function) => atom(),
          required(:kind) => :ordered_set | :dispersion | :bivariate | :moment | :width_bucket,
          required(:operands) => [term()],
          optional(:order) => {term(), atom()} | nil,
          optional(:fraction) => number() | [number()] | nil,
          optional(:filter) => term(),
          optional(:low) => term(),
          optional(:high) => term(),
          optional(:count) => pos_integer(),
          optional(:thresholds) => [number()] | nil
        }

  @doc "Statistical selector heads handled by this module."
  @spec functions() :: [atom()]
  def functions, do: @functions

  @doc "Ordered-set aggregate heads."
  def ordered_set_functions, do: @ordered_set

  @doc "Bivariate aggregate heads."
  def bivariate_functions, do: @bivariate

  @doc "True when the term is a statistical selector this module compiles."
  defguard statistical_selector?(selector)
           when is_tuple(selector) and tuple_size(selector) >= 2 and tuple_size(selector) <= 5 and
                  elem(selector, 0) in @functions

  @doc """
  Validate a statistical selector's shape and return its normalized form.

  Raises `ArgumentError` for a malformed selector: a fraction outside `0..1`,
  a missing operand, an unsorted threshold list, a non-positive bucket count.
  """
  @spec normalize!(tuple()) :: normalized()
  def normalize!({function, fraction, order})
      when function in [:percentile_cont, :percentile_disc],
      do: normalize!({function, fraction, order, []})

  def normalize!({function, fraction, order, opts})
      when function in [:percentile_cont, :percentile_disc] do
    %{
      function: function,
      kind: :ordered_set,
      operands: [],
      fraction: fraction!(function, fraction),
      order: order!(function, order),
      filter: filter_option!(function, opts)
    }
  end

  def normalize!({function, order}) when function in [:median, :mode],
    do: normalize!({function, order, []})

  def normalize!({function, order, opts}) when function in [:median, :mode] do
    %{
      function: function,
      kind: :ordered_set,
      operands: [],
      fraction: if(function == :median, do: 0.5),
      order: order!(function, order),
      filter: filter_option!(function, opts)
    }
  end

  def normalize!({function, operand}) when function in @dispersion or function in @moments,
    do: normalize!({function, operand, []})

  def normalize!({function, operand, opts})
      when function in @dispersion or function in @moments do
    %{
      function: function,
      kind: if(function in @moments, do: :moment, else: :dispersion),
      operands: [operand!(function, operand)],
      filter: filter_option!(function, opts)
    }
  end

  def normalize!({function, y, x}) when function in @bivariate,
    do: normalize!({function, y, x, []})

  def normalize!({function, y, x, opts}) when function in @bivariate do
    %{
      function: function,
      kind: :bivariate,
      operands: [operand!(function, y), operand!(function, x)],
      filter: keyword_options!(function, opts)
    }
  end

  def normalize!({:width_bucket, operand, thresholds}) when is_list(thresholds) do
    numbers = Enum.map(thresholds, &number!(:width_bucket, &1))

    cond do
      numbers == [] ->
        invalid!(:width_bucket, "requires at least one threshold")

      Enum.sort(numbers, &(compare(&1, &2) != :gt)) != numbers ->
        invalid!(:width_bucket, "thresholds must be sorted in ascending order")

      true ->
        %{
          function: :width_bucket,
          kind: :width_bucket,
          operands: [operand!(:width_bucket, operand)],
          thresholds: numbers
        }
    end
  end

  def normalize!({:width_bucket, operand, low, high, count}) do
    unless is_integer(count) and count > 0,
      do: invalid!(:width_bucket, "bucket count must be a positive integer")

    low = bound!(low)
    high = bound!(high)

    if is_number_like(low) and is_number_like(high) and compare(low, high) == :eq,
      do: invalid!(:width_bucket, "lower and upper bounds must differ")

    %{
      function: :width_bucket,
      kind: :width_bucket,
      operands: [operand!(:width_bucket, operand)],
      low: low,
      high: high,
      count: count
    }
  end

  def normalize!(selector) do
    raise ArgumentError, "malformed statistical selector: #{inspect(selector, limit: 8)}"
  end

  @doc """
  Every selector an operand position reads (operands, ordering expressions and
  selector-valued bucket bounds), for validation.
  """
  @spec selectors(normalized()) :: [term()]
  def selectors(%{} = normalized) do
    order =
      case Map.get(normalized, :order) do
        {expr, _direction} -> [expr]
        nil -> []
      end

    bounds =
      for key <- [:low, :high],
          value = Map.get(normalized, key),
          not is_number_like(value),
          do: value

    normalized.operands ++ order ++ bounds
  end

  @doc "The dispersion aggregate a function name spells, in any case, or `nil`."
  @spec dispersion_function(String.t()) :: atom() | nil
  def dispersion_function(name) do
    name = String.downcase(name)
    Enum.find([:stddev, :variance | @dispersion], &(Atom.to_string(&1) == name))
  end

  @doc """
  The SQL name of a dispersion aggregate on the query's adapter.

  `:stddev` and `:variance` are the sample estimators everywhere. MySQL and
  MariaDB read a bare `STDDEV` or `VARIANCE` as the population form, so there
  the sample form is named. SQLite has none of them and is refused.
  """
  @spec dispersion_name!(Selecto.Types.t(), atom()) :: String.t()
  def dispersion_name!(selecto, function)
      when function in [:stddev, :variance] or function in @dispersion do
    adapter = Map.get(selecto, :adapter) || AdapterSupport.default_adapter()
    ensure_supported!(selecto, %{kind: :dispersion, function: function})

    case generic_dispersion_name(adapter, function, selecto) do
      name when is_binary(name) -> name
      :not_implemented -> portable_dispersion_name(AdapterSupport.adapter_name(adapter), function)
    end
  end

  defp generic_dispersion_name(adapter, function, selecto) when function in [:stddev, :variance],
    do: Selecto.DialectSupport.aggregate_function_name(adapter, function, selecto)

  defp generic_dispersion_name(_adapter, _function, _selecto), do: :not_implemented

  defp portable_dispersion_name(adapter, :stddev) when adapter in [:mysql, :mariadb],
    do: "stddev_samp"

  defp portable_dispersion_name(adapter, :variance) when adapter in [:mysql, :mariadb],
    do: "var_samp"

  defp portable_dispersion_name(_adapter, function), do: Atom.to_string(function)

  @doc "Compile a statistical selector to `{iodata, joins, params}`."
  @spec prep_selector(Selecto.Types.t(), tuple(), map()) :: {iodata(), list(), list()}
  def prep_selector(selecto, selector, retarget_aliases) do
    normalized = normalize!(selector)
    ensure_supported!(selecto, normalized)
    compile(selecto, normalized, retarget_aliases)
  end

  # -- compile ---------------------------------------------------------------

  defp compile(selecto, %{kind: :ordered_set} = n, aliases) do
    {expr, dir} = n.order
    {order_sql, joins, _params} = operand(selecto, expr, aliases)

    head =
      case n.function do
        :mode -> ["MODE()"]
        :percentile_disc -> ["PERCENTILE_DISC(", fraction_sql(selecto, n.fraction), ")"]
        _cont_or_median -> ["PERCENTILE_CONT(", fraction_sql(selecto, n.fraction), ")"]
      end

    call = [head, " WITHIN GROUP (ORDER BY ", order_sql, direction_sql(dir), ")"]
    with_filter(selecto, call, joins, n.filter)
  end

  # Selecto.reproducibility/2 rewrites a float dispersion's accumulation
  # (ordered or exact NUMERIC); see Selecto.Reproducibility.FloatAggregate.
  defp compile(selecto, %{kind: :dispersion, operands: [operand]} = n, aliases) do
    {sql, joins, _params} = operand(selecto, operand, aliases)

    {args, wrap, order_joins, _order_params} =
      FloatAggregate.plan(selecto, n.function, operand, sql, aliases)

    name = n.function |> Atom.to_string() |> String.upcase()
    call = [name, "(", args, ")"]

    {iodata, joins, params} =
      with_filter(selecto, call, joins ++ order_joins, n.filter, name, [args])

    {wrap.(iodata), joins, params}
  end

  defp compile(selecto, %{kind: kind} = n, aliases) when kind in [:dispersion, :bivariate] do
    {parts, joins} = operands(selecto, n.operands, aliases)
    name = n.function |> Atom.to_string() |> String.upcase()
    call = [name, "(", Enum.intersperse(parts, ", "), ")"]
    with_filter(selecto, call, joins, n.filter, name, parts)
  end

  defp compile(selecto, %{kind: :width_bucket} = n, aliases) do
    {[operand_sql], joins} = operands(selecto, n.operands, aliases)

    case n do
      %{thresholds: thresholds} when is_list(thresholds) ->
        array = ["ARRAY[", Enum.map_intersperse(thresholds, ", ", &number_sql/1), "]"]
        finish(["WIDTH_BUCKET(", operand_sql, ", ", array, ")"], joins)

      %{low: low, high: high, count: count} ->
        {low_sql, low_joins} = bound_sql(selecto, low, aliases)
        {high_sql, high_joins} = bound_sql(selecto, high, aliases)

        finish(
          [
            "WIDTH_BUCKET(",
            operand_sql,
            ", ",
            low_sql,
            ", ",
            high_sql,
            ", ",
            Integer.to_string(count),
            ")"
          ],
          joins ++ low_joins ++ high_joins
        )
    end
  end

  defp compile(selecto, %{kind: :moment} = n, aliases) do
    {[x], joins} = operands(selecto, n.operands, aliases)

    {filter_sql, filter_joins} =
      case n.filter do
        nil ->
          {nil, []}

        filter ->
          {fj, sql, _fp} = Where.build(selecto, {:and, List.wrap(filter)})
          {sql, List.wrap(fj)}
      end

    if AdapterSupport.adapter_name(selecto.adapter) == :duckdb do
      name = if n.function == :skewness, do: "SKEWNESS", else: "KURTOSIS"
      finish(aggregate(name, x, filter_sql), joins ++ filter_joins)
    else
      finish(moment_expression(n.function, x, filter_sql), joins ++ filter_joins)
    end
  end

  # Power sums are exact NUMERIC; only the final, already-cancelled quantities
  # are converted to DOUBLE PRECISION. With n = COUNT(x), S_k = SUM(x^k):
  #
  #   B = n*S2 - S1^2                         (= n * M2)
  #   A = n^2*S3 - 3n*S1*S2 + 2*S1^3          (= n^2 * M3)
  #   C = n^3*S4 - 4n^2*S1*S3 + 6n*S1^2*S2 - 3*S1^4   (= n^3 * M4)
  #
  #   G1 = sqrt(n(n-1)) * A / ((n-2) * B^1.5)
  #   G2 = (n-1)/((n-2)(n-3)) * ((n+1) * (C/B^2 - 3) + 6)
  defp moment_expression(function, x, filter_sql) do
    numeric_x = ["CAST(", x, " AS NUMERIC)"]
    count = aggregate("COUNT", x, filter_sql)
    n = ["CAST(", count, " AS NUMERIC)"]
    nf = ["CAST(", count, " AS DOUBLE PRECISION)"]

    power_sum = fn k ->
      aggregate("SUM", Enum.intersperse(List.duplicate(numeric_x, k), " * "), filter_sql)
    end

    s1 = power_sum.(1)
    s2 = power_sum.(2)
    b = ["(", n, " * ", s2, " - ", s1, " * ", s1, ")"]
    b_float = ["CAST(NULLIF(", b, ", 0) AS DOUBLE PRECISION)"]

    case function do
      :skewness ->
        s3 = power_sum.(3)

        a = [
          "(",
          n,
          " * ",
          n,
          " * ",
          s3,
          " - 3 * ",
          n,
          " * ",
          s1,
          " * ",
          s2,
          " + 2 * ",
          s1,
          " * ",
          s1,
          " * ",
          s1,
          ")"
        ]

        [
          "(CASE WHEN ",
          count,
          " > 2 THEN SQRT(",
          nf,
          " * (",
          nf,
          " - 1)) * (CAST(",
          a,
          " AS DOUBLE PRECISION) / ",
          b_float,
          " / SQRT(",
          b_float,
          ")) / (",
          nf,
          " - 2) END)"
        ]

      :kurtosis ->
        s3 = power_sum.(3)
        s4 = power_sum.(4)

        c = [
          "(",
          n,
          " * ",
          n,
          " * ",
          n,
          " * ",
          s4,
          " - 4 * ",
          n,
          " * ",
          n,
          " * ",
          s1,
          " * ",
          s3,
          " + 6 * ",
          n,
          " * ",
          s1,
          " * ",
          s1,
          " * ",
          s2,
          " - 3 * ",
          s1,
          " * ",
          s1,
          " * ",
          s1,
          " * ",
          s1,
          ")"
        ]

        [
          "(CASE WHEN ",
          count,
          " > 3 THEN (",
          nf,
          " - 1) / ((",
          nf,
          " - 2) * (",
          nf,
          " - 3)) * ((",
          nf,
          " + 1) * (CAST(",
          c,
          " AS DOUBLE PRECISION) / ",
          b_float,
          " / ",
          b_float,
          " - 3) + 6) END)"
        ]
    end
  end

  defp aggregate(name, argument, nil), do: [name, "(", argument, ")"]

  defp aggregate(name, argument, filter_sql),
    do: [name, "(", argument, ") FILTER (WHERE ", filter_sql, ")"]

  defp with_filter(selecto, call, joins, filter, name \\ nil, parts \\ [])

  defp with_filter(_selecto, call, joins, nil, _name, _parts), do: finish(call, joins)

  # Ordered-set aggregates have no dialect fallback: they are written only for
  # adapters with standard `FILTER (WHERE ...)`.
  defp with_filter(selecto, call, joins, filter, nil, _parts) do
    {filter_joins, filter_sql, _params} = Where.build(selecto, {:and, List.wrap(filter)})
    finish([call, " FILTER (WHERE ", filter_sql, ")"], joins ++ List.wrap(filter_joins))
  end

  defp with_filter(selecto, call, joins, filter, name, parts) do
    {filter_joins, filter_sql, _params} = Where.build(selecto, {:and, List.wrap(filter)})

    fragment = %Selecto.Dialect.Query.Aggregate{
      function: name,
      arguments: parts,
      distinct: false,
      filter: filter_sql,
      fallback: call
    }

    sql =
      case Selecto.DialectSupport.render_filtered_aggregate(selecto.adapter, fragment, selecto) do
        {:ok, sql} -> sql
        {:error, error} -> ScopeRefusal.unsupported!(error)
        :not_implemented -> [call, " FILTER (WHERE ", filter_sql, ")"]
      end

    finish(sql, joins ++ List.wrap(filter_joins))
  end

  defp finish(iodata, joins), do: {iodata, Enum.uniq(joins), param_values(iodata)}

  defp operands(selecto, operands, aliases) do
    {parts, joins} =
      Enum.reduce(operands, {[], []}, fn expr, {parts, joins} ->
        {sql, j, _p} = operand(selecto, expr, aliases)
        {[sql | parts], joins ++ j}
      end)

    {Enum.reverse(parts), joins}
  end

  defp operand(selecto, expr, aliases) do
    {sql, joins, params} = Select.prep_selector(selecto, expr, aliases)
    {sql, List.wrap(joins), params}
  end

  defp bound_sql(selecto, bound, aliases) do
    if is_number_like(bound) do
      {number_sql(bound), []}
    else
      {sql, joins, _params} = operand(selecto, bound, aliases)
      {sql, joins}
    end
  end

  # PostgreSQL resolves `percentile_cont(float8[])` from a typed array; DuckDB
  # takes a list literal.
  defp fraction_sql(_selecto, fraction) when is_number(fraction) or is_struct(fraction, Decimal),
    do: number_sql(fraction)

  defp fraction_sql(selecto, fractions) when is_list(fractions) do
    items = Enum.map_intersperse(fractions, ", ", &number_sql/1)

    if AdapterSupport.adapter_name(selecto.adapter) == :duckdb,
      do: ["[", items, "]"],
      else: ["CAST(ARRAY[", items, "] AS DOUBLE PRECISION[])"]
  end

  defp direction_sql(:asc), do: " ASC"
  defp direction_sql(:desc), do: " DESC"
  defp direction_sql(:asc_nulls_first), do: " ASC NULLS FIRST"
  defp direction_sql(:asc_nulls_last), do: " ASC NULLS LAST"
  defp direction_sql(:desc_nulls_first), do: " DESC NULLS FIRST"
  defp direction_sql(:desc_nulls_last), do: " DESC NULLS LAST"

  @doc false
  # A validated finite number written as a SQL numeric literal. Negative
  # values are parenthesized so no operator can bind to the sign.
  def number_sql(value) when is_integer(value) and value < 0,
    do: ["(", Integer.to_string(value), ")"]

  def number_sql(value) when is_integer(value), do: Integer.to_string(value)

  def number_sql(value) when is_float(value) and value < 0,
    do: ["(", :erlang.float_to_binary(value, [:short]), ")"]

  def number_sql(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])

  def number_sql(%Decimal{} = value) do
    unless finite_decimal?(value),
      do: raise(ArgumentError, "a statistical literal must be finite, got: #{inspect(value)}")

    text = Decimal.to_string(value, :normal)
    if Decimal.negative?(value), do: ["(", text, ")"], else: text
  end

  # -- validation ------------------------------------------------------------

  defp ensure_supported!(selecto, %{kind: kind, function: function}) do
    adapter = AdapterSupport.adapter_name(Map.get(selecto, :adapter))

    if adapter in Map.fetch!(@unsupported, kind) do
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "#{function} is not supported by the #{adapter} adapter",
          %{unsupported_feature: function, adapter: adapter}
        )
      )
    end

    :ok
  end

  defp fraction!(function, fractions) when is_list(fractions) do
    if fractions == [], do: invalid!(function, "requires at least one fraction")
    Enum.map(fractions, &fraction!(function, &1))
  end

  defp fraction!(function, fraction) do
    number = number!(function, fraction)

    if compare(number, 0) == :lt or compare(number, 1) == :gt,
      do: invalid!(function, "fraction must be between 0 and 1, got: #{inspect(fraction)}")

    number
  end

  defp number!(_function, value) when is_integer(value) or is_float(value), do: value

  defp number!(function, %Decimal{} = value) do
    if finite_decimal?(value),
      do: value,
      else: invalid!(function, "numbers must be finite, got: #{inspect(value)}")
  end

  defp number!(function, value),
    do: invalid!(function, "expected a number, got: #{inspect(value, limit: 5)}")

  defp bound!(value) when is_integer(value) or is_float(value), do: value
  defp bound!(%Decimal{} = value), do: number!(:width_bucket, value)
  defp bound!(value), do: operand!(:width_bucket, value)

  defp order!(function, {expr, direction}) when direction in @directions,
    do: {operand!(function, expr), direction}

  defp order!(function, expr), do: {operand!(function, expr), :asc}

  defp operand!(function, nil), do: invalid!(function, "requires an operand")
  defp operand!(function, []), do: invalid!(function, "requires an operand")

  defp operand!(function, operand) when is_list(operand),
    do:
      invalid!(
        function,
        "an operand must be a selector, got a list: #{inspect(operand, limit: 5)}"
      )

  defp operand!(_function, operand), do: operand

  # The single-operand forms keep `{func, field, filter}`: a third element is
  # options only when it is a keyword list of known option keys.
  defp filter_option!(_function, nil), do: nil
  defp filter_option!(_function, []), do: nil

  defp filter_option!(function, opts) when is_list(opts) do
    if options?(opts), do: keyword_options!(function, opts), else: opts
  end

  defp filter_option!(_function, filter), do: filter

  defp keyword_options!(_function, []), do: nil

  defp keyword_options!(function, opts) when is_list(opts) do
    unless options?(opts),
      do:
        invalid!(
          function,
          "options must be a keyword list of #{inspect(@option_keys)}, got: #{inspect(opts, limit: 5)}"
        )

    case Keyword.get(opts, :filter) do
      [] -> nil
      filter -> filter
    end
  end

  defp keyword_options!(function, opts),
    do: invalid!(function, "options must be a keyword list, got: #{inspect(opts, limit: 5)}")

  defp options?(opts),
    do:
      Keyword.keyword?(opts) and opts != [] and
        Enum.all?(Keyword.keys(opts), &(&1 in @option_keys))

  defp finite_decimal?(%Decimal{} = value), do: not (Decimal.nan?(value) or Decimal.inf?(value))

  defp is_number_like(value), do: is_number(value) or is_struct(value, Decimal)

  defp compare(%Decimal{} = a, b), do: Decimal.compare(a, to_decimal(b))
  defp compare(a, %Decimal{} = b), do: Decimal.compare(to_decimal(a), b)

  defp compare(a, b) when is_number(a) and is_number(b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  defp to_decimal(%Decimal{} = d), do: d
  defp to_decimal(i) when is_integer(i), do: Decimal.new(i)
  defp to_decimal(f) when is_float(f), do: Decimal.from_float(f)

  @spec invalid!(atom(), String.t()) :: no_return()
  defp invalid!(function, message), do: raise(ArgumentError, "#{function} #{message}")

  # The bind values of an iodata fragment, in the order its markers appear.
  defp param_values(iodata), do: iodata |> collect_params([]) |> Enum.reverse()

  defp collect_params({:param, value}, acc), do: [value | acc]
  defp collect_params([head | tail], acc), do: collect_params(tail, collect_params(head, acc))
  defp collect_params(_other, acc), do: acc
end
