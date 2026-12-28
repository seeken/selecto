defmodule Selecto.RefusedOnLoadTest do
  use ExUnit.Case, async: true

  # A Domain v3 document that could show the rows of one tenant to another, or whose limits
  # cannot be read, does not load through any entrypoint.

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

  @owner_keys Path.expand("fixtures/owner_key_compare_cases.json", __DIR__)
  @external_resource @owner_keys
  @owner_key_cases @owner_keys |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")

  for %{"id" => id} = shared <- @shared["cases"] ++ @owner_key_cases do
    @shared_case shared
    test "refused on load: #{id}" do
      %{"document" => document} = @shared_case
      code = @shared_case["code"]
      result = Domain.check(document)

      loads = %{
        text: Domain.load_json(Jason.encode!(document)),
        json: Domain.validate_json(document)
      }

      if code do
        pointer = @shared_case["pointer"]
        refute result["valid"]

        assert Enum.any?(
                 result["errors"],
                 &(&1["code"] == code and &1["pointer"] == pointer)
               ),
               inspect(result["errors"])

        assert {:error, %Selecto.Error{}} = loads.text
        assert {:error, diagnostics} = loads.json

        assert Enum.any?(
                 diagnostics.errors,
                 &(to_string(&1.code) == code and &1.pointer == pointer)
               ),
               inspect(diagnostics.errors)

        assert {:error, _diagnostics} = Domain.validate(document)
        assert {:error, %Selecto.Error{}} = Selecto.configure(document, nil, adapter: Adapter)
      else
        assert result["valid"] == true
        assert result["errors"] == []
        assert {:ok, domain} = loads.text
        assert {:ok, _normalized, _diagnostics} = loads.json
        assert {:ok, _normalized, _diagnostics} = Domain.validate(document)
        assert {:ok, _engine} = Selecto.configure(domain, nil, adapter: Adapter)
      end
    end
  end

  test "an unknown key in Domain v3 writes is refused at every depth" do
    safe = Enum.find(@shared["cases"], &is_nil(&1["code"]))["document"]

    for {path, expected_pointer} <- [
          {["writes", "unknown"], "/writes/unknown"},
          {["writes", "insert", "unknown"], "/writes/insert/unknown"},
          {["writes", "update", "unknown"], "/writes/update/unknown"},
          {["writes", "delete", "unknown"], "/writes/delete/unknown"}
        ] do
      mutated = put_in(safe, path, true)
      result = Domain.check(mutated)
      refute result["valid"]

      assert Enum.any?(
               result["errors"],
               &(&1["code"] == "unknown_domain_key" and &1["pointer"] == expected_pointer)
             ),
             inspect(result["errors"])

      assert {:error, %Selecto.Error{code: :invalid_domain}} =
               Domain.load_json(Jason.encode!(mutated))
    end
  end
end
