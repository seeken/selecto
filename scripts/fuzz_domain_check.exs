# MIX_ENV=test SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE=1 mix run scripts/fuzz_domain_check.exs [count] [candidates.ndjson] [output-directory]
# Deterministic finite mutation verification, including scalar/container swaps at
# every depth. No answer keys are read. Fallback rescues must fail this run.
System.put_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE", "1")
:rand.seed(:exsss, {1205, 711, 311})

{count, args} =
  case System.argv() do
    [] -> {"50000", []}
    [count | args] -> {count, args}
  end

corpus = File.read!("test/fixtures/domain_check/v1.json") |> Jason.decode!()

seeds =
  Enum.flat_map(corpus["cases"], fn probe ->
    if is_map(probe["document"]), do: [probe["document"]], else: []
  end)

seeds =
  seeds ++
    (Path.wildcard("test/fixtures/domain_check/{rereview,crash2}/*.json")
     |> Enum.map(&(File.read!(&1) |> Jason.decode!())))

seeds =
  case args do
    [candidates | _] ->
      seeds ++ (File.stream!(candidates) |> Enum.map(&Jason.decode!(&1)["document"]))

    _ ->
      seeds
  end

seeds =
  seeds |> Enum.filter(&(is_map(&1) and byte_size(Jason.encode!(&1)) < 200_000)) |> Enum.uniq()

# Validate the entire seed corpus in fail-fast mode before choosing mutations.
verify = fn doc ->
  result = Selecto.Domain.check(doc)
  json_result = Selecto.Domain.check(Jason.encode!(doc))
  if result != json_result, do: raise("text/object result mismatch")
  loaded = Selecto.Domain.load_json(Jason.encode!(doc))
  if result["valid"] != match?({:ok, _}, loaded), do: raise("verdict mismatch")

  if result["valid"] and result["schema_version"] == 2 do
    {:ok, loaded} = loaded
    if loaded.domain_fingerprint != result["fingerprint"], do: raise("fingerprint mismatch")
  end

  result["valid"]
end

Enum.each(seeds, verify)
valid = Enum.filter(seeds, &Selecto.Domain.check(&1)["valid"])
# Include invalid seeds too, so a missing prerequisite cannot hide a crash site.
pool = List.to_tuple(valid ++ valid ++ seeds)

walk = fn walk, value, path ->
  [
    {path, value}
    | cond do
        is_map(value) ->
          Enum.flat_map(value, fn {key, child} -> walk.(walk, child, path ++ [key]) end)

        is_list(value) ->
          Enum.with_index(value)
          |> Enum.flat_map(fn {child, i} -> walk.(walk, child, path ++ [i]) end)

        true ->
          []
      end
  ]
end

replace = fn
  _replace, _value, [], new ->
    new

  replace, value, [i | tail], new when is_list(value) ->
    List.update_at(value, i, &replace.(replace, &1, tail, new))

  replace, value, [key | tail], new ->
    Map.update!(value, key, &replace.(replace, &1, tail, new))
end

output =
  case args do
    [_, dir | _] -> dir
    _ -> Path.join(System.tmp_dir!(), "selecto-domain-fuzz")
  end

File.mkdir_p!(output)

stats =
  Enum.reduce(
    1..String.to_integer(count),
    %{mutations: 0, scalar_to_container: 0, container_to_scalar: 0},
    fn i, stats ->
      seed = elem(pool, :rand.uniform(tuple_size(pool)) - 1)

      {doc, kind} =
        Enum.reduce(1..:rand.uniform(3), {seed, :other}, fn _, {doc, _} ->
          {path, target} = Enum.random(walk.(walk, doc, []))
          container? = is_map(target) or is_list(target)

          value =
            if container?,
              do: Enum.random([nil, true, false, 0, 42, 1.5, "", "id", "bogus"]),
              else: Enum.random([%{}, [], [%{}], [[nil]], %{"type" => nil}, [nil], %{"x" => []}])

          {replace.(replace, doc, path, value),
           if(container?, do: :container_to_scalar, else: :scalar_to_container)}
        end)

      try do
        verify.(doc)
        stats |> Map.update!(:mutations, &(&1 + 1)) |> Map.update!(kind, &(&1 + 1))
      rescue
        exception ->
          File.write!(Path.join(output, "failure-#{i}.json"), Jason.encode!(doc))
          reraise exception, __STACKTRACE__
      end
    end
  )

IO.puts(
  Jason.encode!(
    Map.merge(stats, %{
      seeds: length(seeds),
      valid_seeds: length(valid),
      raises: 0,
      verdict_disagreements: 0,
      fingerprint_disagreements: 0
    })
  )
)
