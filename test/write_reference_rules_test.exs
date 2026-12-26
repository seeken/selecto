defmodule Selecto.WriteReferenceRulesTest do
  use ExUnit.Case, async: true

  alias SelectoUpdato.PortableCommand

  test "a required reference is not set to NULL" do
    fields = %{
      customer_id: %{
        source: :input,
        required: true,
        references: %{relation: "customers", field: :id}
      }
    }

    for {kind, values} <- [
          insert: %{name: "a", customer_id: nil},
          insert: %{name: "a"},
          update: %{customer_id: nil}
        ] do
      assert {:error, %{type: :missing_foreign_key}} = compile(domain(fields), kind, values)
    end

    assert {:ok, _command, _} = compile(domain(fields), :update, %{name: "b"})
    assert {:ok, _command, _} = compile(domain(fields), :insert, %{name: "a", customer_id: 1})
    optional = put_in(fields, [:customer_id, :required], false)
    assert {:ok, _command, _} = compile(domain(optional), :update, %{customer_id: nil})
  end

  test "a reference that names no source takes the value of the caller" do
    fields = %{customer_id: %{required: true, references: %{relation: "customers", field: :id}}}

    assert {:error, %{type: :missing_foreign_key}} =
             compile(domain(fields), :insert, %{name: "a"})

    assert {:ok, command, _} = compile(domain(fields), :insert, %{name: "a", customer_id: 1})
    assert Enum.any?(command.assignments, &(to_string(&1.field) == "customer_id"))
  end

  test "a reference that the host fills takes no value of the caller, not the host's either" do
    fields = %{
      customer_id: %{
        source: {:context, :customer},
        references: %{relation: "customers", field: :id}
      }
    }

    for kind <- [:insert, :update], value <- [7, 8] do
      assert {:error, %{type: :foreign_key_source_mismatch}} =
               compile(domain(fields), kind, %{customer_id: value}, context: %{customer: 7})
    end

    assert {:ok, command, _} =
             compile(domain(fields), :insert, %{name: "a"}, context: %{customer: 7})

    assert Enum.any?(command.assignments, &(to_string(&1.field) == "customer_id"))
  end

  test "a table is not shared where an association pairs it with the tenant" do
    fields = %{
      customer_id: %{
        source: :input,
        references: %{relation: "customers", field: :id, tenant_field: false}
      }
    }

    paired =
      fields
      |> domain()
      |> put_in([:source, :tenant_field], :tenant_id)
      |> put_in([:source, :associations], %{
        customer: %{
          queryable: :customers,
          field: :customer,
          owner_key: :customer_id,
          related_key: :id,
          source_scope_key: :tenant_id,
          target_scope_key: :region
        }
      })

    assert {:error, error} =
             compile(paired, :insert, %{customer_id: 1}, context: %{tenant_id: 7})

    assert error.type == :invalid_domain
    assert inspect(error) =~ "foreign_key_tenant_field_conflict"
    assert error.message =~ ~s(declare "tenant_field": "region")
  end

  defp compile(domain, kind, values, opts \\ []) do
    draft = SelectoUpdato.new(domain)

    draft =
      if kind == :insert,
        do: SelectoUpdato.insert(draft, values),
        else: draft |> SelectoUpdato.update(values) |> SelectoUpdato.filter({"id", 1})

    PortableCommand.compile(draft, opts)
  end

  defp domain(foreign_keys) do
    grant = %{insertable: true, updatable: true}

    %{
      name: "Orders",
      source: table("orders", [:id, :tenant_id, :customer_id, :name]),
      schemas: %{customers: table("customers", [:id, :region])},
      joins: %{},
      writes: %{
        operations: %{insert: %{enabled: true}, update: %{enabled: true}},
        fields: %{name: grant, customer_id: grant},
        constraints: %{foreign_keys: foreign_keys}
      }
    }
  end

  defp table(name, fields) do
    %{
      source_table: name,
      primary_key: :id,
      fields: fields,
      columns:
        Map.new(fields, &{&1, %{type: if(&1 in [:name, :region], do: :string, else: :integer)}}),
      associations: %{},
      redact_fields: []
    }
  end
end
