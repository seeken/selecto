if "--baseline" in System.argv() do
  Code.compiler_options(ignore_module_conflict: true)
  Code.compile_file(".telemetry/baseline-context.ex")
  Code.compile_file(".telemetry/baseline-telemetry.ex")
  Code.compile_file(".telemetry/baseline-executor.ex")
end

Logger.configure(level: :error)

defmodule TelemetryBenchmarkAdapter do
  def connect(value), do: {:ok, value}
  def name, do: :other_sql
  def placeholder(_), do: "?"
  def quote_identifier(value), do: ~s("#{value}")
  def supports?(_), do: false
  def execute(:synthetic, _, _, _), do: {:ok, %{rows: [], columns: ["id"]}}
end

domain = %{
  name: "sample",
  source: %{
    source_table: "sample",
    primary_key: :id,
    fields: [:id],
    redact_fields: [],
    columns: %{id: %{type: :integer}},
    associations: %{}
  },
  schemas: %{},
  joins: %{}
}

query =
  Selecto.configure!(domain, :synthetic, adapter: TelemetryBenchmarkAdapter)
  |> Selecto.select(["id"])

if System.get_env("TELEMETRY_SQL_PROBE") == "1" do
  IO.inspect(Selecto.to_sql(query))
  System.halt(0)
end

work = fn -> {:ok, _} = Selecto.execute(query, analyze_complexity: false, cache: false) end

measure = fn ->
  for _ <- 1..500, do: work.()
  :erlang.garbage_collect()
  {us, _} = :timer.tc(fn -> for _ <- 1..3000, do: work.() end)
  us / 3000
end

median = fn xs -> Enum.at(Enum.sort(xs), div(length(xs), 2)) end

result =
  if "--paired" in System.argv() do
    Code.compiler_options(ignore_module_conflict: true)

    paths = %{
      before:
        ~w(.telemetry/baseline-context.ex .telemetry/baseline-telemetry.ex .telemetry/baseline-executor.ex),
      after: ~w(lib/selecto/telemetry/context.ex lib/selecto/telemetry.ex lib/selecto/executor.ex)
    }

    pairs =
      for index <- 1..7 do
        phases = if rem(index, 2) == 0, do: [:after, :before], else: [:before, :after]

        Map.new(phases, fn phase ->
          Enum.each(paths[phase], &Code.compile_file/1)
          {phase, measure.()}
        end)
      end

    before = median.(Enum.map(pairs, & &1.before))
    after_us = median.(Enum.map(pairs, & &1.after))

    %{
      pairs_us: pairs,
      before_median_us: before,
      after_median_us: after_us,
      difference_us: after_us - before,
      difference_percent: (after_us / before - 1) * 100,
      paired_difference_median_us: median.(Enum.map(pairs, &(&1.after - &1.before)))
    }
  else
    samples = for _ <- 1..7, do: measure.()
    %{samples_us: samples, median_us: median.(samples)}
  end

IO.puts(
  Jason.encode!(
    Map.merge(result, %{iterations: 3000, path: "Selecto.execute synthetic empty read"})
  )
)
