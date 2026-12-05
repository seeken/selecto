# MIX_ENV=test mix run scripts/bench_domain_check.exs
# Synthetic Go-review shapes plus successful and failing rule collectors.
defmodule DomainCheckBench do
  def base do
    %{
      "schema_version" => 2,
      "name" => "Scale",
      "source" => relation(),
      "schemas" => %{},
      "joins" => %{}
    }
  end

  def relation do
    %{
      "source_table" => "items",
      "primary_key" => "id",
      "columns" => %{
        "id" => %{"type" => "integer", "description" => "Identifier"}
      },
      "associations" => %{}
    }
  end

  def shape(:schemas, n) do
    schemas = Map.new(1..n, &{"schema_#{&1}", relation()})

    associations =
      Map.new(schemas, fn {id, _} ->
        {id, %{"queryable" => id, "owner_key" => "id", "related_key" => "id"}}
      end)

    base() |> Map.put("schemas", schemas) |> put_in(["source", "associations"], associations)
  end

  def shape(kind, n) when kind in [:cols, :storage] do
    columns =
      Map.new(1..n, fn i ->
        column = %{"type" => "integer", "description" => "Synthetic column"}
        {"c#{i}", if(kind == :storage, do: Map.put(column, "storage", "x"), else: column)}
      end)

    put_in(base(), ["source", "columns"], Map.merge(relation()["columns"], columns))
  end

  def shape(:writes, n),
    do:
      Map.put(base(), "writes", %{"fields" => Map.new(1..n, &{"w#{&1}", %{"insertable" => true}})})

  def shape(:joins, n),
    do:
      base()
      |> Map.put("joins", Map.new(1..n, &{"j#{&1}", %{}}))
      |> Map.put("default_selected", Enum.map(1..n, &"x#{&1}"))

  def shape(:selection_path, n),
    do:
      base()
      |> Map.put("joins", %{"j" => %{}})
      |> Map.put("default_selected", [String.duplicate("x.", n) <> "id"])

  def shape(:chain, n), do: tree(n, 1)
  def shape(:branch, n), do: tree(n, 2)

  def shape(kind, n) when kind in [:bindings, :definitions, :subjects] do
    definitions =
      if kind == :definitions,
        do:
          Map.new(1..n, &{"d#{&1}", %{"version" => 0, "test" => %{"op" => "presence.required"}}}),
        else: %{"present" => %{"version" => 1, "test" => %{"op" => "presence.required"}}}

    bindings =
      if kind == :definitions,
        do: %{},
        else:
          Map.new(1..n, fn i ->
            {"b#{i}",
             %{
               "subject" => %{
                 "scope" => "candidate",
                 "path" => [if(kind == :subjects, do: "absent", else: "id")]
               },
               "rule" => %{
                 "id" => if(kind == :bindings, do: "missing#{i}", else: "present"),
                 "version" => 1
               }
             }}
          end)

    Map.put(base(), "rules", %{
      "schema" => "selecto.data_rules.v1",
      "definitions" => definitions,
      "normalizers" => %{},
      "bindings" => bindings
    })
  end

  # Three warnings per node, matching the re-review's deep branching shape.
  def shape(:deep_branch, n), do: deep_branch(n)

  defp deep_branch(n) do
    leaf = %{
      "schema_version" => 1,
      "name" => "L",
      "schemas" => %{},
      "source" => %{
        "source_table" => "t",
        "primary_key" => "id",
        "fields" => ["id", "parent_id"],
        "associations" => %{},
        "columns" => %{"id" => %{"type" => "integer"}, "parent_id" => %{"type" => "integer"}}
      }
    }

    if n == 0 do
      leaf
    else
      child = deep_branch(n - 1)

      spec = %{
        "enabled" => true,
        "writable" => true,
        "cardinality" => "many",
        "allowed_ops" => ["insert"],
        "ownership" => "owned",
        "child_key" => "parent_id",
        "parent_key" => "id",
        "identity_fields" => ["id"],
        "domain" => child
      }

      Map.put(leaf, "writes", %{
        "operations" => %{"insert" => %{"enabled" => true}},
        "relationships" => %{"a" => spec, "b" => spec}
      })
    end
  end

  defp tree(0, _),
    do: base() |> Map.put("schema_version", 1) |> put_in(["source", "fields"], ["id"])

  defp tree(n, branches) do
    child = tree(n - 1, branches)
    relationships = Map.new(1..branches, &{"child#{&1}", %{"domain" => child}})
    tree(0, branches) |> Map.put("writes", %{"relationships" => relationships})
  end

  defp median(fun) do
    for _ <- 1..3 do
      :erlang.garbage_collect()
      {us, _} = :timer.tc(fun)
      us / 1000
    end
    |> Enum.sort()
    |> Enum.at(1)
  end

  def run(kind, sizes) do
    rows =
      Enum.map(sizes, fn n ->
        json = Jason.encode!(shape(kind, n))
        result = Selecto.Domain.check(json)
        loaded = Selecto.Domain.load_json(json)
        if result["valid"] != match?({:ok, _}, loaded), do: raise("verdict mismatch")
        load_ms = median(fn -> Selecto.Domain.load_json(json) end)
        check_ms = median(fn -> Selecto.Domain.check(json) end)

        row = %{
          shape: kind,
          n: n,
          bytes: byte_size(json),
          load_ms: load_ms,
          check_ms: check_ms,
          ratio: check_ms / load_ms,
          errors: length(result["errors"]),
          valid: result["valid"]
        }

        IO.puts(Jason.encode!(row))
        if row.ratio > 4, do: raise("check exceeds a small factor of load")
        row
      end)

    for [previous, current] <- Enum.chunk_every(rows, 2, 1, :discard),
        previous.load_ms > 20 do
      growth = current.bytes / previous.bytes

      if current.load_ms / previous.load_ms > 1.8 * growth or
           current.check_ms / previous.check_ms > 1.8 * growth,
         do: raise("superlinear growth for #{kind}")
    end

    rows
  end

  def run_file(path) do
    json = File.read!(path)
    result = Selecto.Domain.check(json)
    loaded = Selecto.Domain.load_json(json)
    if result["valid"] != match?({:ok, _}, loaded), do: raise("verdict mismatch")
    load_ms = median(fn -> Selecto.Domain.load_json(json) end)
    check_ms = median(fn -> Selecto.Domain.check(json) end)

    IO.puts(
      Jason.encode!(%{
        shape: Path.basename(path),
        bytes: byte_size(json),
        load_ms: load_ms,
        check_ms: check_ms,
        ratio: check_ms / load_ms,
        errors: length(result["errors"]),
        valid: result["valid"]
      })
    )

    if check_ms / load_ms > 4, do: raise("check exceeds a small factor of load")
  end
end

for {shape, sizes} <- [
      schemas: [1000, 2000, 4000],
      cols: [2500, 5000, 10000],
      storage: [2500, 5000, 10000],
      writes: [2500, 5000, 10000],
      joins: [2500, 5000, 10000],
      bindings: [15000, 30000, 60000, 120_000],
      definitions: [10000, 20000, 40000],
      subjects: [10000, 20000, 40000],
      selection_path: [8000, 16000, 32000],
      chain: [4, 8, 12, 15],
      branch: [3, 5, 7],
      deep_branch: [6, 8, 10, 12]
    ] do
  DomainCheckBench.run(shape, sizes)
end

# Exact synthetic documents supplied with the Go review, without external paths.
for path <- Path.wildcard(Path.join(__DIR__, "fixtures/domain_check/*.json")) do
  DomainCheckBench.run_file(path)
end
