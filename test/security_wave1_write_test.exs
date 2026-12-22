defmodule SelectoUpdato.SecurityWave1WriteTest do
  # Regression tests of the Wave 1 security audit, write side (U1, #11, #12).
  use ExUnit.Case, async: true

  alias Selecto.Write.Command
  alias SelectoUpdato.{Mutation, PortableCommand}

  defp domain(overrides \\ %{}) do
    Map.merge(
      %{
        source: %{
          source_table: "items",
          primary_key: :id,
          fields: [:id, :name, :note, :secret, :quantity, :payload],
          redact_fields: [:secret],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string},
            note: %{type: :string},
            secret: %{type: :string},
            quantity: %{type: :integer},
            payload: %{type: :jsonb}
          },
          associations: %{}
        },
        schemas: %{},
        writes: %{
          operations: %{insert: %{enabled: true}, update: %{enabled: true}},
          fields:
            Map.new([:name, :note, :secret, :quantity, :payload], fn field ->
              {field, %{insertable: true, updatable: true}}
            end)
        }
      },
      overrides
    )
  end

  defp returning(domain, value),
    do: put_in(domain, [:writes, :operations, :update, :returning], value)

  defp update(changes, domain \\ domain(), filter \\ {:id, 1}) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filter(filter)
    |> SelectoUpdato.update(changes)
  end

  defp compile(operation, opts \\ []), do: PortableCommand.compile(operation, opts)

  defp code({:error, error}), do: Map.get(error.details, :code, error.type)
  defp code({:ok, _command, _context}), do: :accepted

  defp field(name), do: %{"$mutation" => "field", "name" => name}

  describe "the map form of an expression" do
    test "is data, which a scalar column refuses" do
      for value <- [
            field("name"),
            field("secret"),
            %{"$mutation" => "literal", "value" => "x"},
            %{"$mutation" => "coalesce", "args" => [field("secret"), "none"]},
            %{"$mutation" => "coalesce", "args" => [nil, "none"]}
          ] do
        refute Mutation.expression?(value)
        assert {:error, _error} = compile(update(%{"note" => value}))
      end

      assert {:error, _error} =
               compile(update(%{"quantity" => %{"$mutation" => "add", "args" => [1, 2]}}))
    end

    test "is refused within a struct expression too" do
      assert_raise ArgumentError, fn -> Mutation.coalesce([field("secret"), "none"]) end

      forged = %Mutation{node: {:coalesce, [field("secret"), "none"]}}
      assert {:error, _error} = compile(update(%{note: forged}))
    end

    test "is stored as it is in a JSON column" do
      assert {:ok, %Command{assignments: [%{value: {:literal, stored}}]}, _context} =
               compile(update(%{payload: field("secret")}))

      assert stored == field("secret")
    end

    test "becomes an expression only through from_map/1" do
      assert {:ok, expression} =
               Mutation.from_map(%{"$mutation" => "coalesce", "args" => [field("name"), "none"]})

      assert expression == Mutation.coalesce([Mutation.field("name"), "none"])

      assert {:ok, %Command{assignments: [%{value: {:mutation, {:coalesce, _, :string}}}]}, _} =
               compile(update(%{note: expression}))

      deep =
        Enum.reduce(1..40, "x", fn _, arg -> %{"$mutation" => "coalesce", "args" => [arg]} end)

      for invalid <- [
            deep,
            "text",
            %{"value" => 1},
            %{"$mutation" => "default"},
            %{"$mutation" => "sql", "args" => ["now()"]},
            %{"$mutation" => ["add"], "args" => [1, 2]},
            %{"$mutation" => "literal", "value" => %{"a" => 1}},
            %{"$mutation" => "literal", "value" => 1, "extra" => 1},
            %{"$mutation" => "add", "args" => "1"}
          ] do
        assert {:error, %{details: %{code: :invalid_write}}} = Mutation.from_map(invalid)
      end
    end
  end

  describe "withheld fields" do
    @spellings [
      %{},
      %{redact_fields: ["secret"]},
      %{redact_fields: [:secret]}
    ]

    defp withholding(%{redact_fields: _} = overrides),
      do: overrides |> domain() |> put_in([:source, :redact_fields], [])

    defp withholding(overrides), do: domain(overrides)

    test "cannot be read by an expression, however they are listed" do
      flagged =
        domain()
        |> put_in([:source, :redact_fields], [])
        |> put_in([:source, :columns, :secret, :redacted], true)

      for domain <- [flagged | Enum.map(@spellings, &withholding/1)],
          expression <- [
            Mutation.field(:secret),
            Mutation.field("secret"),
            Mutation.coalesce([Mutation.field("secret"), "none"]),
            Mutation.coalesce([Mutation.coalesce([nil, Mutation.field(:secret)]), "none"])
          ] do
        assert code(compile(update(%{note: expression}, domain))) == :redacted_write_field
      end
    end

    test "cannot be returned" do
      for overrides <- @spellings do
        domain = withholding(overrides)

        for {operation_returning, requested} <- [
              {nil, [:secret]},
              {:all, [:id, "secret"]},
              {[:id, :secret], [:secret]},
              {[:id, :secret], nil}
            ] do
          domain =
            if operation_returning, do: returning(domain, operation_returning), else: domain

          operation = update(%{note: "x"}, domain)

          operation =
            if requested, do: SelectoUpdato.returning(operation, requested), else: operation

          assert code(compile(operation)) == :redacted_write_field
        end
      end
    end

    test "are left out of returning: :all" do
      assert {:ok, command, _context} = compile(update(%{note: "x"}, returning(domain(), :all)))
      assert Enum.sort(command.returning) == ~w(id name note payload quantity)

      open = domain() |> put_in([:source, :redact_fields], []) |> returning(:all)
      assert {:ok, %Command{returning: :all}, _context} = compile(update(%{note: "x"}, open))
    end

    test "cannot be filtered by the caller" do
      for filter <- [
            {:secret, "a"},
            {"secret", "a"},
            {"secret", nil},
            {"secret", :gt, "a"},
            {:or, [{"id", 1}, {"secret", "a"}]}
          ] do
        assert code(compile(update(%{note: "x"}, domain(), filter))) == :redacted_write_field
      end

      deletes = put_in(domain(), [:writes, :operations, :delete], %{enabled: true})

      delete =
        deletes |> SelectoUpdato.new() |> SelectoUpdato.filter({"secret", "a"})

      assert code(compile(SelectoUpdato.delete(delete))) == :redacted_write_field
    end

    test "cannot be filtered through a guarding query" do
      engine =
        domain(%{name: "Items", joins: %{}})
        |> put_in([:source, :redact_fields], [])
        |> Selecto.configure!(:mock_connection, adapter: SelectoDBPostgreSQL.Adapter)
        |> Selecto.select(["id"])
        |> Selecto.filter({"secret", "a"})

      operation = update(%{note: "x"}) |> SelectoUpdato.enforce_query(engine)
      assert code(compile(operation)) == :redacted_write_field
    end

    test "still limit a write where the host says so" do
      required = domain(%{required_filters: [{"secret", "a"}]})
      assert {:ok, command, _context} = compile(update(%{note: "x"}, required))
      assert inspect(command.predicate) =~ "secret"

      opts = [required_filters: [{"secret", "a"}]]
      trusted = SelectoUpdato.Tenant.apply_execution_scope(update(%{note: "x"}), opts)

      assert {:ok, command, _context} = compile(trusted, opts)
      assert inspect(command.predicate) =~ "secret"
    end
  end

  describe "guarded foreign keys" do
    # A customer by association, a country by a declared foreign key and a status
    # by a relation of fixed values.
    defp orders do
      relation = fn table, columns ->
        %{
          source_table: table,
          primary_key: :id,
          fields: Keyword.keys(columns),
          columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
          associations: %{}
        }
      end

      edge = fn schema, owner_key ->
        %{queryable: schema, field: schema, owner_key: owner_key, related_key: :id}
      end

      columns = [
        id: :integer,
        site_id: :integer,
        title: :string,
        customer_id: :integer,
        country_id: :integer,
        status_id: :string,
        batch_id: :integer
      ]

      %{
        name: "Orders",
        source:
          "orders"
          |> relation.(columns)
          |> Map.put(:tenant_field, :site_id)
          |> Map.put(:associations, %{
            customer: edge.(:customer, :customer_id),
            status: edge.(:status, :status_id)
          }),
        schemas: %{
          customer:
            "customers"
            |> relation.(id: :integer, site_id: :integer)
            |> Map.put(:tenant_field, :site_id),
          country: relation.("countries", id: :integer),
          status:
            nil
            |> relation.(id: :string)
            |> Map.delete(:source_table)
            |> Map.put(:values, [%{id: "open"}, %{id: "closed"}])
        },
        joins: %{},
        writes: %{
          operations: %{update: %{enabled: true}},
          fields: Map.new(Keyword.keys(columns), &{&1, %{updatable: true}}),
          scope: %{tenant: %{required: true, field: :site_id, satisfied_by: [:trusted_context]}},
          constraints: %{
            foreign_keys: %{
              country_id: %{
                source: :input,
                references: %{relation: "countries", field: :id, tenant_field: false}
              }
            }
          }
        }
      }
    end

    defp order(changes) do
      orders()
      |> SelectoUpdato.new(tenant: %{tenant_id: 10})
      |> SelectoUpdato.filter({:id, 1})
      |> SelectoUpdato.update(changes)
    end

    @computed [
      Mutation.coalesce([Mutation.null(:integer), 99]),
      Mutation.coalesce([Mutation.field(:batch_id), 99]),
      Mutation.add(98, 1),
      Mutation.field(:batch_id)
    ]

    test "an association's owner key takes no expression" do
      for value <- @computed do
        assert {:error, %{type: :foreign_key_source_mismatch} = error} =
                 compile(order(%{customer_id: value}))

        assert error.details == %{code: :foreign_key_value_not_literal, field: "customer_id"}
      end
    end

    test "nor does a declared foreign key" do
      for value <- @computed do
        assert code(compile(order(%{country_id: value}))) == :foreign_key_value_not_literal
      end
    end

    test "nor a key of a values relation" do
      value = Mutation.coalesce([Mutation.field(:title), "forged"])
      assert code(compile(order(%{status_id: value}))) == :foreign_key_value_not_literal
    end

    test "a literal expression is guarded and a typed NULL names no row" do
      assert {:ok, command, _context} = compile(order(%{customer_id: Mutation.literal(2)}))
      assert [%{field: "customer_id", tenant_value: 10}] = command.metadata.foreign_key_guards

      for value <- [nil, Mutation.null(:integer)] do
        assert {:ok, command, _context} = compile(order(%{customer_id: value}))
        assert Map.get(command.metadata, :foreign_key_guards, []) == []
      end
    end
  end
end
