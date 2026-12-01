Code.require_file("lib/telemetry_corpus.exs", __DIR__)

protocol =
  System.get_env("SELECTO_PROTOCOL_DIR") || Path.expand("../../selecto-protocol", __DIR__)

cases =
  protocol
  |> Path.join("spec/fixtures/telemetry/cases.v1.json")
  |> File.read!()
  |> Jason.decode!()

for c <- cases["cases"] do
  c
  |> Map.take(["id", "scenario"])
  |> Selecto.Telemetry.Corpus.observe()
  |> Jason.encode!()
  |> IO.puts()
end
