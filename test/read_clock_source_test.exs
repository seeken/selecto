defmodule Selecto.ReadClockSourceTest do
  # A read skips its clock sample when its compile never asks Selecto.ReadClock
  # for the zone, today or now. Code that found one of them elsewhere would skip
  # the sample and use the wrong clock, so every other mention is listed here:
  # clock calls, also through apply or an Erlang module, and zone names.
  use ExUnit.Case, async: true

  @keys [:timezone, :as_of, :read_today, :local_now]
  @clock_calls [:utc_now, :utc_today, :local_now, :now, :now!]
  # Erlang modules whose calls read the wall clock or the local zone.
  @erlang_clock %{
    erlang: [:date, :time, :localtime, :universaltime, :now, :system_time],
    os: [:timestamp, :system_time],
    calendar: [
      :local_time,
      :universal_time,
      :local_time_to_universal_time,
      :local_time_to_universal_time_dst,
      :universal_time_to_local_time,
      :now_to_local_time,
      :now_to_universal_time,
      :now_to_datetime,
      :system_time_to_local_time,
      :system_time_to_universal_time,
      :system_time_to_rfc3339
    ]
  }
  @erlang_calls @erlang_clock |> Map.values() |> List.flatten() |> Enum.uniq()
  # A zone written out: "UTC", "GMT", "Etc/UTC" or an Area/Location name.
  # (A "Z" suffix on an ISO 8601 text is an offset, not a zone.)
  @zone_text ~r{\A(UTC|GMT|Etc/[A-Za-z0-9+-]+|(Africa|America|Antarctica|Asia|Atlantic|Australia|Europe|Indian|Pacific)/[A-Za-z_/+-]+)\z}
  @clock_sql ~r/\b(CURRENT_(DATE|TIME|TIMESTAMP)|LOCALTIME(STAMP)?|GETDATE|SYSDATETIME)\b|\bnow\(/i

  @allowed %{
    # When a verification report was generated.
    "lib/mix/tasks/selecto.verify.ex" => %{utc_now: 1},
    "lib/mix/tasks/selecto_updato.verify.ex" => %{utc_now: 1},
    # Public functions that set the query's clock through ReadClock.
    "lib/selecto.ex" => %{timezone: 1},
    # A naive value is UTC when it is compared as an instant.
    "lib/selecto/builder/exact_compare.ex" => %{zone_text: 1},
    # Leaves the clock out when it compares the settings of set operands.
    "lib/selecto/builder/set_operations.ex" => %{timezone: 1, as_of: 1, read_today: 1},
    # Compiles the filters of a table with the clock settings of the query around them.
    "lib/selecto/builder/table_filters.ex" => %{timezone: 1, as_of: 1},
    # Passes a zone that came from ReadClock to the dialect, and checks
    # whether that zone is UTC.
    "lib/selecto/builder/sql/select.ex" => %{timezone: 1, zone_text: 2},
    # Whether ReadClock's zone is UTC, for databases that convert to no other.
    "lib/selecto/builder/instant.ex" => %{zone_text: 2},
    # Passes the zone named in a date_trunc selector, or ReadClock's, to the
    # dialect; the selector's constructor takes it as an option.
    "lib/selecto/date_trunc.ex" => %{timezone: 2},
    "lib/selecto/expr.ex" => %{timezone: 2},
    # Example documents with a timezone field.
    "lib/selecto/document/fixtures.ex" => %{zone_text: 11},
    # Naive values as UTC, and ReadClock's zone "UTC" as "Etc/UTC".
    "lib/selecto/helpers/date.ex" => %{zone_text: 3},
    # When a result was exported.
    "lib/selecto/output/transformers/json.ex" => %{utc_now: 1},
    # When a declarative schema plan was applied to the _selecto_schema ledger.
    "lib/selecto/physical_schema/apply.ex" => %{utc_now: 1},
    # DDL column default normalization and SQLite DEFAULT CURRENT_TIMESTAMP rendering (not query reads).
    "lib/selecto/physical_schema/expression.ex" => %{sql: 3},
    "lib/selecto/physical_schema/renderer/sqlite.ex" => %{sql: 2},
    # The zone that naive storage is read in, as metadata.
    "lib/selecto/presentation.ex" => %{zone_text: 1},
    # When a statistical provenance envelope was built (host metadata, not
    # part of any query).
    "lib/selecto/reproducibility/provenance.ex" => %{utc_now: 1},
    # Gives the retargeted query the clock settings of the original.
    "lib/selecto/retarget.ex" => %{timezone: 1, as_of: 1},
    # Accepts the clock settings as plain ones when it looks for other settings.
    "lib/selecto/telemetry/query_text.ex" => %{timezone: 1, read_today: 1},
    # Stored naive values, local readings and datetimes with an offset as UTC instants.
    "lib/selecto/temporal.ex" => %{zone_text: 10},
    # Splits a UTC interval at the transitions of a zone it is given.
    "lib/selecto/temporal_period.ex" => %{zone_text: 4},
    # When an action ran and when a write contract was generated.
    "lib/selecto_updato/action_execution_adapter.ex" => %{utc_now: 1},
    "lib/selecto_updato/domain_contract.ex" => %{utc_now: 1}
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

  defp mention({:., _, [module, call]}, found)
       when is_atom(module) and is_map_key(@erlang_clock, module) and call in @erlang_calls do
    if call in Map.fetch!(@erlang_clock, module),
      do: {nil, [{module, call} | found]},
      else: {nil, found}
  end

  # apply(Date, :utc_today, []), Kernel.apply/3 or :erlang.apply/3.
  defp mention({:apply, _, [_module, call, _args]} = node, found)
       when call in @clock_calls or call in @erlang_calls,
       do: {node, [{:apply, call} | found]}

  defp mention({{:., _, [apply_module, :apply]}, _, [_module, call, _args]} = node, found)
       when call in @clock_calls or call in @erlang_calls do
    if apply_module == :erlang or match?({:__aliases__, _, [:Kernel]}, apply_module),
      do: {node, [{:apply, call} | found]},
      else: {node, found}
  end

  defp mention({:., _, [from, key]}, found) when key in @keys, do: {from, [key | found]}
  defp mention(key, found) when key in @keys, do: {key, [key | found]}

  defp mention(text, found) when is_binary(text) do
    # A list of SQL words is not SQL.
    sql? = Regex.match?(@clock_sql, text) and not String.contains?(text, "asymmetric")
    found = if(sql?, do: [:sql | found], else: found)
    {text, if(Regex.match?(@zone_text, text), do: [:zone_text | found], else: found)}
  end

  defp mention(node, found), do: {node, found}

  defp clock?({{:., _, [{:__aliases__, _, aliases}, :context]}, _, _}),
    do: List.last(aliases) == :ReadClock

  defp clock?(_from), do: false

  test "only ReadClock finds out the zone, today or now" do
    files =
      (["lib/selecto.ex"] ++
         Path.wildcard("lib/selecto/**/*.ex") ++
         Path.wildcard("lib/selecto_updato/**/*.ex") ++
         Path.wildcard("lib/mix/**/*.ex")) -- ["lib/selecto/read_clock.ex"]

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
          {~s|DateTime.now!("Etc/UTC")|, [:now!, :zone_text]},
          {"DateTime.now(zone)", [:now]},
          {"apply(Date, :utc_today, [])", [apply: :utc_today]},
          {"Kernel.apply(DateTime, :utc_now, [])", [apply: :utc_now]},
          {":erlang.apply(:erlang, :date, [])", [apply: :date]},
          {":erlang.date()", [erlang: :date]},
          {":erlang.localtime()", [erlang: :localtime]},
          {":os.timestamp()", [os: :timestamp]},
          {":calendar.local_time()", [calendar: :local_time]},
          {~s|Map.put(opts, :zone, "America/Denver")|, [:zone_text]},
          {~s|"UTC"|, [:zone_text]},
          {~s|["x < ", "CURRENT_DATE"]|, [:sql]},
          {"Selecto.ReadClock.context(query)[:timezone]", []},
          {"Map.get(ReadClock.context(query), :timezone)", []}
        ] do
      assert {source, mentions(source)} == {source, expected}
    end
  end
end
