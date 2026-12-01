defmodule Selecto.Telemetry.Projection do
  @moduledoc "Value-free audit projection restricted to host-approved public fields."
  def sanitize(input, fields, profiles) when is_map(input) do
    field_list = fn values ->
      if is_list(values), do: Enum.filter(values, &(&1 in fields)), else: []
    end

    pairs = fn key, allowed, value_key ->
      for entry <- Map.get(input, key, []),
          is_map(entry),
          entry["field"] in fields,
          entry[value_key] in allowed,
          do: Map.take(entry, ["field", value_key])
    end

    shape = input["shape"]

    if shape in ~w(detail aggregate grouping_sets pivot window set_operation nested other) and
         input["profile"] in profiles do
      result = %{
        "profile" => input["profile"],
        "operation" => "read",
        "shape" => shape,
        "fields" => field_list.(input["fields"]),
        "group_by" => field_list.(input["group_by"]),
        "aggregates" =>
          pairs.("aggregates", ~w(count count_distinct sum avg min max other), "function"),
        "filters" =>
          pairs.(
            "filters",
            ~w(eq neq gt gte lt lte between in not_in contains starts_with ends_with is_null not_null other),
            "operator"
          ),
        "order_by" => pairs.("order_by", ~w(asc desc), "direction")
      }

      Enum.reduce(~w(limit offset), result, fn key, acc ->
        if is_integer(input[key]) and input[key] >= 0,
          do: Map.put(acc, key, input[key]),
          else: acc
      end)
    end
  rescue
    _ -> nil
  end

  def sanitize(_, _, _), do: nil
end
