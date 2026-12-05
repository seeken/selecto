# Run with MIX_ENV=test mix run scripts/bench_domain_check.exs.
# One declared association per schema, all using a shared stored key.
relation = %{"source_table" => "items", "primary_key" => "id",
  "columns" => %{"id" => %{"type" => "integer", "description" => "Identifier"}},
  "associations" => %{}}
schemas = Map.new(1..4000, fn i -> {"schema_#{i}", relation} end)
associations = Map.new(schemas, fn {id, _} ->
  {id, %{"queryable" => id, "owner_key" => "id", "related_key" => "id"}}
end)
doc = %{"schema_version" => 2, "name" => "Scale", "schemas" => schemas,
  "source" => Map.put(relation, "associations", associations), "joins" => %{}}
json = Jason.encode!(doc)
# Warm both code paths and assert the fingerprint before timing.
%{"valid" => true, "fingerprint" => fingerprint} = Selecto.Domain.check(json)
{:ok, %{domain_fingerprint: ^fingerprint}} = Selecto.Domain.load_json(json)
measure = fn fun ->
  Enum.map(1..5, fn _ -> {time, _} = :timer.tc(fun); time / 1000 end) |> Enum.sort() |> Enum.at(2)
end
load_ms = measure.(fn -> {:ok, _} = Selecto.Domain.load_json(json) end)
check_ms = measure.(fn -> %{"valid" => true} = Selecto.Domain.check(json) end)
IO.puts(Jason.encode!(%{schemas: 4000, associations: 4000, bytes: byte_size(json),
  load_ms: load_ms, check_ms: check_ms, ratio: check_ms / load_ms, samples: 5}))
if check_ms / load_ms > 3, do: raise("check exceeds a small factor of load time")
