defmodule Selecto.ReadClockSourceTest do
  # A read skips its clock sample when its compile never asks Selecto.ReadClock
  # for the zone, today or now. Code that found one of them elsewhere would skip
  # the sample and use the wrong clock, so every other mention is listed here.
  use ExUnit.Case, async: true

  @keys [:timezone, :as_of, :read_today, :local_now]
  @clock_calls [:utc_now, :utc_today, :local_now]
  @clock_sql ~r/\b(CURRENT_(DATE|TIME|TIMESTAMP)|LOCALTIME(STAMP)?|GETDATE|SYSDATETIME)\b|\bnow\(/i

  @allowed %{
    # Public functions that set the query's clock through ReadClock.
    "lib/selecto.ex" => %{timezone: 1},
    # Leaves the clock out when it compares the settings of set operands.
    "lib/selecto/builder/set_operations.ex" => %{timezone: 1, as_of: 1, read_today: 1},
    # Passes a zone that came from ReadClock to the dialect.
    "lib/selecto/builder/sql/select.ex" => %{timezone: 1},
    # When a result was exported.
    "lib/selecto/output/transformers/json.ex" => %{utc_now: 1},
    # Gives the retargeted query the clock settings of the original.
    "lib/selecto/retarget.ex" => %{timezone: 1, as_of: 1},
    # Accepts the clock settings as plain ones when it looks for other settings.
    "lib/selecto/telemetry/query_text.ex" => %{timezone: 1, read_today: 1}
  }

  defp mentions(source) do
    {_ast, found} = source |> Code.string_to_quoted!() |> Macro.prewalk([], &mention/2)
    Enum.sort(found)
  end

  # Documentation shows queries.
  defp mention({:@, _, [{name, _, _}]}, found) when name in [:doc, :moduledoc, :typedoc],
    do: {nil, found}

  defp mention({{:., _, [module, _get]}, _, [from, key | _]} = node, found)
       when key in @keys and (module == Access or is_tuple(module)) do
    if clock?(from), do: {nil, found}, else: {node, found}
  end

  defp mention({:., _, [{:__aliases__, _, _}, call]}, found) when call in @clock_calls,
    do: {nil, [call | found]}

  defp mention({:., _, [from, key]}, found) when key in @keys, do: {from, [key | found]}
  defp mention(key, found) when key in @keys, do: {key, [key | found]}

  defp mention(text, found) when is_binary(text) do
    # A list of SQL words is not SQL.
    sql? = Regex.match?(@clock_sql, text) and not String.contains?(text, "asymmetric")
    {text, if(sql?, do: [:sql | found], else: found)}
  end

  defp mention(node, found), do: {node, found}

  defp clock?({{:., _, [{:__aliases__, _, aliases}, :context]}, _, _}),
    do: List.last(aliases) == :ReadClock

  defp clock?(_from), do: false

  test "only ReadClock finds out the zone, today or now" do
    files =
      ["lib/selecto.ex" | Path.wildcard("lib/selecto/**/*.ex")] -- ["lib/selecto/read_clock.ex"]

    found =
      for file <- files, mentions = mentions(File.read!(file)), mentions != [], into: %{} do
        {file, Enum.frequencies(mentions)}
      end

    assert found == @allowed
  end

  test "the check sees a zone or date taken from anywhere else" do
    for {source, expected} <- [
          {"query.set[:timezone]", [:timezone]},
          {"query.set.timezone", [:timezone]},
          {"Map.get(query.set, :read_today)", [:read_today]},
          {"%{set: %{as_of: value}} = query", [:as_of]},
          {"Date.utc_today()", [:utc_today]},
          {~s|["x < ", "CURRENT_DATE"]|, [:sql]},
          {"Selecto.ReadClock.context(query)[:timezone]", []},
          {"Map.get(ReadClock.context(query), :timezone)", []}
        ] do
      assert {source, mentions(source)} == {source, expected}
    end
  end
end
