defmodule Selecto.Reproducibility.FloatAggregate do
  @moduledoc false

  # Compile-time rewrite of binary-floating-point SUM / AVG / STDDEV /
  # VARIANCE aggregates under `Selecto.reproducibility/2`:
  #
  #   :ordered -> SUM(x ORDER BY x)   (or ORDER BY the configured order_key)
  #   :numeric -> CAST(SUM(CAST(x AS NUMERIC)) AS DOUBLE PRECISION)
  #
  # Only operands Selecto infers as `:float` are rewritten: exact (integer,
  # decimal) accumulation is already order-independent. `:single_worker` and
  # `:unconstrained` leave the SQL as written (the former is a transaction
  # setting issued by Selecto.Reproducibility.run/3).

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.Select

  @functions [:sum, :avg, :stddev, :variance, :stddev_samp, :stddev_pop, :var_samp, :var_pop]
  @rewriting_modes [:ordered, :numeric]
  @supported %{ordered: [:postgresql, :duckdb], numeric: [:postgresql]}

  @doc false
  def functions, do: @functions

  @doc false
  # `{arguments, wrap, joins, params}` for one aggregate call: the argument
  # iodata to write inside `FUNC(...)`, a function wrapping the finished call
  # (FILTER included), and the joins and params any order key adds.
  @spec plan(Selecto.Types.t(), atom(), term(), iodata(), map()) ::
          {iodata(), (iodata() -> iodata()), list(), list()}
  def plan(selecto, function, operand, operand_sql, aliases) do
    config = selecto |> Map.get(:set, %{}) |> Map.get(:reproducibility)

    if rewrite?(config, function) and float_operand?(selecto, operand) do
      ensure_supported!(selecto, config.parallel_float, function)
      rewrite(config, selecto, operand_sql, aliases)
    else
      identity(operand_sql)
    end
  end

  defp rewrite?(%{parallel_float: mode}, function),
    do: mode in @rewriting_modes and function in @functions

  defp rewrite?(_config, _function), do: false

  defp identity(operand_sql), do: {operand_sql, &Function.identity/1, [], []}

  defp rewrite(%{parallel_float: :numeric}, _selecto, operand_sql, _aliases) do
    {["CAST(", operand_sql, " AS NUMERIC)"], &["CAST(", &1, " AS DOUBLE PRECISION)"], [], []}
  end

  defp rewrite(%{parallel_float: :ordered} = config, selecto, operand_sql, aliases) do
    {order_sql, joins, params} =
      case Map.get(config, :order_key) do
        keys when is_list(keys) and keys != [] -> order_key_sql(selecto, keys, aliases)
        _value_order -> {operand_sql, [], []}
      end

    {[operand_sql, " ORDER BY ", order_sql], &Function.identity/1, joins, params}
  end

  defp order_key_sql(selecto, keys, aliases) do
    {parts, joins, params} =
      Enum.reduce(keys, {[], [], []}, fn key, {parts, joins, params} ->
        {sql, join, p} = Select.prep_selector(selecto, key, aliases)
        {[sql | parts], joins ++ List.wrap(join), params ++ List.wrap(p)}
      end)

    {parts |> Enum.reverse() |> Enum.intersperse(", "), Enum.uniq(joins), params}
  end

  # A bare name is a field of the query (TypeSystem reads a bare string as a
  # text literal); any other selector is inferred as written.
  defp float_operand?(selecto, operand) when is_binary(operand),
    do: float_type?(selecto, {:field, operand})

  defp float_operand?(selecto, operand) when is_atom(operand) and not is_nil(operand),
    do: float_type?(selecto, {:field, Atom.to_string(operand)})

  defp float_operand?(selecto, operand), do: float_type?(selecto, operand)

  defp float_type?(selecto, expression),
    do: match?({:ok, :float}, Selecto.TypeSystem.infer_type(selecto, expression))

  defp ensure_supported!(selecto, mode, function) do
    adapter = Selecto.AdapterSupport.adapter_name(Map.get(selecto, :adapter))

    unless adapter in Map.fetch!(@supported, mode) do
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "parallel_float: #{inspect(mode)} is not supported for #{function} by the " <>
            "#{adapter || "configured"} adapter",
          %{
            reason: :parallel_determinism_unsupported,
            unsupported_feature: :parallel_float,
            adapter: adapter
          }
        )
      )
    end

    :ok
  end
end
