defmodule Selecto.Builder.FunctionHeads do
  @moduledoc false
  # The function names that guards of other modules read while they compile. This
  # module calls none of them, so those modules do not compile in a cycle.

  @window_aggregates [
    :sum,
    :avg,
    :count,
    :min,
    :max,
    :stddev,
    :variance,
    :stddev_samp,
    :stddev_pop,
    :var_samp,
    :var_pop
  ]

  @window_bivariates [
    :corr,
    :covar_samp,
    :covar_pop,
    :regr_slope,
    :regr_intercept,
    :regr_r2,
    :regr_count
  ]

  @ordered_set [:percentile_cont, :percentile_disc, :median, :mode]
  @dispersion [:stddev_samp, :stddev_pop, :var_samp, :var_pop]
  @bivariate @window_bivariates ++ [:regr_avgx, :regr_avgy, :regr_sxx, :regr_syy, :regr_sxy]
  @moments [:skewness, :kurtosis]
  @statistical @ordered_set ++ @dispersion ++ @bivariate ++ @moments ++ [:width_bucket]

  @doc "Window aggregates of one argument."
  def window_aggregates, do: @window_aggregates

  @doc "Window aggregates of two arguments."
  def window_bivariates, do: @window_bivariates

  def ordered_set, do: @ordered_set
  def dispersion, do: @dispersion
  def bivariate, do: @bivariate
  def moments, do: @moments
  def statistical, do: @statistical

  @doc "True when the term is a statistical selector that `Selecto.Builder.Statistics` compiles."
  defguard statistical_selector?(selector)
           when is_tuple(selector) and tuple_size(selector) >= 2 and tuple_size(selector) <= 5 and
                  elem(selector, 0) in @statistical
end
