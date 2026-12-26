defmodule Selecto.SharedTableWriteTest do
  use ExUnit.Case, async: true

  # `tenant_field: false` on a table is enough for a row that refers to it: the reference
  # need not say it again. Every runtime has these cases.

  alias Selecto.Domain
  alias Selecto.Runtime.Context

  @file_name Path.expand("fixtures/shared_table_write_cases.json", __DIR__)
  @external_resource @file_name
  @shared @file_name |> File.read!() |> Jason.decode!()

  for %{"id" => id} = shared <- @shared["cases"] do
    @shared_case shared
    test "shared table: #{id}" do
      %{"document" => document, "write" => write, "expect" => expect} = @shared_case
      loaded = document |> Jason.encode!() |> Domain.load_json()

      if expect == "does not load" do
        assert {:error, error} = loaded
        assert to_string(error.code) == @shared_case["code"]
      else
        assert {:ok, domain} = loaded
        adapter = SelectoDBPostgreSQL.Adapter

        {:ok, engine} =
          Selecto.configure(domain, Context.new(adapter, :compile_only), adapter: adapter)

        # A host may make the write from its domain or from that of its engine.
        for domain <- [domain, Selecto.domain(engine)] do
          case compile(domain, write) do
            {:ok, _command, _context} ->
              assert expect == "taken"

            {:error, error} ->
              assert expect == "refused", inspect(error)
              assert error.details.code == :foreign_key_tenant_scope_undeclared
          end
        end
      end
    end
  end

  defp compile(domain, %{"assignments" => assignments} = write) do
    operation = SelectoUpdato.new(domain, tenant: %{tenant_id: @shared["tenant"]})

    operation =
      case write do
        %{"child" => child} ->
          rows = %{"create" => [child["assignments"]]}
          SelectoUpdato.insert(operation, Map.put(assignments, child["relationship"], rows))

        %{"operation" => "insert"} ->
          SelectoUpdato.insert(operation, assignments)

        %{"operation" => "update", "id" => id} ->
          operation
          |> SelectoUpdato.update(assignments)
          |> SelectoUpdato.filter({"id", id})
          |> SelectoUpdato.expected_cardinality({:exactly, 1})
      end

    SelectoUpdato.PortableCommand.compile(operation)
  end
end
