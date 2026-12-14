defmodule Selecto.Telemetry.QueryShape do
  @moduledoc false
  def of(%{set: set}) when is_map(set) do
    cond do
      present?(set[:pivot]) ->
        "pivot"

      tagged?(set[:group_by], [:grouping_sets, :rollup, :cube]) ->
        "grouping_sets"

      Enum.any?([:subselects, :subselected, :laterals, :ctes], &present?(set[&1])) ->
        "nested"

      present?(set[:set_operations]) or present?(set[:set_operation]) ->
        "set_operation"

      Enum.any?([:windows, :window_functions, :named_windows, :qualify], &present?(set[&1])) or
          tagged?(set[:selected], [:over, :window]) ->
        "window"

      present?(set[:group_by]) or
          tagged?(set[:selected], [:count, :count_distinct, :sum, :avg, :min, :max, :aggregate]) ->
        "aggregate"

      true ->
        "detail"
    end
  end

  def of(_), do: "other"
  defp present?(value), do: value not in [nil, false, [], %{}]

  defp tagged?(tuple, tags) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.any?(&tagged?(&1, tags))

  defp tagged?(list, tags) when is_list(list), do: Enum.any?(list, &tagged?(&1, tags))
  defp tagged?(value, tags) when is_atom(value), do: value in tags
  defp tagged?(_, _), do: false
end
