defmodule Selecto.RefusedOnLoadTest do
  use ExUnit.Case, async: true

  # A domain that could show the rows of one tenant to another, or whose limits cannot be
  # read, does not load, in any way to load one. Every runtime has these cases.

  defmodule Adapter do
    def name, do: :postgresql
    def connect(_config), do: {:ok, :connected}
    def execute(_connection, _sql, _params, _opts), do: {:ok, %{rows: [], columns: []}}
    def placeholder(index), do: "$#{index}"
    def quote_identifier(name), do: ~s("#{name}")
    def supports?(_feature), do: true
  end

  alias Selecto.Domain

  @file_name Path.expand("fixtures/refused_on_load.json", __DIR__)
  @external_resource @file_name
  @shared @file_name |> File.read!() |> Jason.decode!()

  # Owned rows without a tenant column are their parent's by the key alone. A text key
  # needs the word of the domain that its two columns compare in the same way.
  @owner_keys Path.expand("fixtures/owner_key_compare_cases.json", __DIR__)
  @external_resource @owner_keys
  @owner_key_cases @owner_keys |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")

  # A domain in Elixir may have other keys, and its columns need not be listed there.
  @json_only ["an unknown key of the domain", "an unknown key of a table"] ++
               for(
                 %{"id" => id} <- @shared["cases"],
                 id =~ "not listed" or id =~ "only the write scope names",
                 do: id
               )

  # Subqueries are written in Elixir only, so a domain with one as data does not load.
  {subqueries, cases} =
    Enum.split_with(@shared["cases"], &(is_nil(&1["code"]) and &1["id"] =~ "subqueries"))

  @subqueries subqueries

  test "a subquery as data is refused" do
    for %{"id" => id, "document" => document} <- @subqueries do
      assert {:error, %{code: :invalid_domain}} = Domain.load_json(Jason.encode!(document)), id
    end
  end

  for %{"id" => id} = shared <- cases ++ @owner_key_cases do
    @shared_case shared
    test "refused on load: #{id}" do
      %{"document" => document} = @shared_case
      code = @shared_case["code"] && String.to_atom(@shared_case["code"])
      result = Domain.check(document)

      loads = %{
        text: Domain.load_json(Jason.encode!(document)),
        json: Domain.validate_json(document)
      }

      if code do
        path = @shared_case["path"]
        refute result["valid"]

        assert Enum.any?(
                 result["errors"],
                 &(&1["code"] == to_string(code) and &1["path"] == path)
               ),
               inspect(result["errors"])

        assert {:error, error} = loads.text
        assert error.code == code, Exception.message(error)
        assert {:error, _diagnostics} = loads.json

        unless document["schema_version"] == 2 or @shared_case["id"] in @json_only do
          assert {:error, diagnostics} = Domain.validate(document)
          assert hd(diagnostics.errors).code == code, inspect(diagnostics.errors)

          native = native(document)
          assert {:error, error} = Selecto.configure(native, nil, adapter: Adapter)
          assert error.code == code, Exception.message(error)
        end
      else
        assert result["errors"] == []
        assert {:ok, domain} = loads.text
        assert {:ok, _normalized, _diagnostics} = Domain.validate(document)
        assert {:ok, _engine} = Selecto.configure(domain, nil, adapter: Adapter)
      end
    end
  end

  test "the known keys of the write settings are the same in every runtime" do
    safe = Enum.find(@shared["cases"], &is_nil(&1["code"]))["document"]

    places = %{
      "writes" => [],
      "scope" => ["scope"],
      "tenant" => ["scope", "tenant"],
      "operation" => ["operations", "update"],
      "field" => ["fields", "parent_id"],
      "relationship" => ["relationships", "lines"],
      "constraints" => ["constraints"],
      "foreign_key" => ["constraints", "foreign_keys", "parent_id"],
      "reference" => ["constraints", "foreign_keys", "parent_id", "references"]
    }

    for {kind, path} <- places do
      setting = Map.new(@shared["known_write_keys"][kind] ++ ["unknown", "x-own"], &{&1, nil})
      writes = List.foldr(path, setting, &%{&1 => &2})
      errors = Domain.check(Map.put(safe, "writes", writes))["errors"]

      assert {kind, for(%{"code" => "unknown_domain_key", "path" => path} <- errors, do: path)} ==
               {kind, [["writes" | path] ++ ["unknown"]]}
    end
  end

  # The same domain as it is written in Elixir.
  defp native(document) do
    Map.new(document, fn
      {key, value} when key in ["source", "schemas", "joins", "writes", "query_members"] ->
        {String.to_atom(key), atoms(value)}

      {key, value} ->
        {String.to_atom(key), value}
    end)
  end

  defp atoms(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {String.to_atom(key), atoms(value)} end)

  defp atoms(value), do: value
end
