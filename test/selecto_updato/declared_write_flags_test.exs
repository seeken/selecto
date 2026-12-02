defmodule SelectoUpdato.DeclaredWriteFlagsTest do
  use ExUnit.Case, async: true
  alias SelectoUpdato.{PortableCommand, DirectWrite}

  def domain(flag, value) do
    %{
      source: %{
        source_table: "flag_rows",
        primary_key: :id,
        fields: [:id, :name, :note],
        columns: %{id: %{type: :integer}, name: %{type: :string}, note: %{type: :string}},
        associations: %{}
      },
      schemas: %{},
      writes: %{
        operations:
          Map.new(
            [:insert, :update, :delete, :upsert],
            &{&1, %{enabled: true, conflict_targets: [[:id]]}}
          ),
        fields: %{
          id: %{insertable: true},
          name: Map.put(%{insertable: true, updatable: true}, flag, value),
          note: %{insertable: true, updatable: true}
        }
      }
    }
  end

  test "every scalar declaration narrows public compilation and direct bridge" do
    for {flag, value, changes, code} <- [
          {:immutable, true, %{name: "changed"}, :write_field_not_writable},
          {:server_managed, true, %{name: "changed"}, :write_field_not_writable},
          {:forbidden_on, [:update], %{name: "changed"}, :write_field_not_writable},
          {:required_on, [:update], %{note: "changed"}, :missing_required_write_fields}
        ] do
      d = domain(flag, value)

      operation =
        d
        |> SelectoUpdato.new()
        |> SelectoUpdato.filter({:id, 1})
        |> SelectoUpdato.update(changes)

      assert {:error, error} = PortableCommand.compile(operation), "#{flag} native"
      assert Map.get(error.details, :code, error.type) == code

      cmd = %{
        "operation" => "update",
        "relation" => "root",
        "assignments" => Map.new(changes, fn {k, v} -> {to_string(k), v} end),
        "predicate" => %{"field" => "id", "op" => "eq", "value" => 1},
        "returning" => []
      }

      assert {:error, error} = DirectWrite.build(d, cmd), "#{flag} direct"
      assert Map.get(error.details, :code, error.type) == code
    end
  end

  test "an explicit upsert-only field mask is enforced on the insert bundle" do
    operation =
      domain(:forbidden_on, [:upsert])
      |> SelectoUpdato.new()
      |> SelectoUpdato.upsert(%{id: 4, name: "caller"})

    assert {:error, error} = PortableCommand.compile(operation)
    assert Map.get(error.details, :code, error.type) == :write_field_not_writable
    assert error.details.reason == :forbidden_on
  end

  test "unknown and no-op operation masks refuse during domain admission" do
    for flag <- [:required_on, :forbidden_on], op <- [:misspelled, :delete] do
      assert {:error, _} = Selecto.Domain.WriteContract.compile(domain(flag, [op]))
    end
  end

  test "write once always adds a conjunctive null guard including reset" do
    d = domain(:write_once, true)

    for value <- [nil, "first"] do
      operation =
        d
        |> SelectoUpdato.new()
        |> SelectoUpdato.filter({:id, 1})
        |> SelectoUpdato.update(%{name: value})

      assert {:ok, command, _} = PortableCommand.compile(operation)
      assert {:is_null, {:field, "name"}} in elem(command.predicate, 1)
    end
  end
end
