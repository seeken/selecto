defmodule SelectoUpdato.WriteFlagsReviewTest do
  use ExUnit.Case, async: false
  alias SelectoUpdato.{PortableCommand, DirectWrite}

  def domain(table, fields) do
    %{
      source: %{
        source_table: table,
        primary_key: :id,
        fields: [:id | fields],
        columns:
          Map.new(
            [:id | fields],
            &{&1, %{type: if(&1 in [:id, :parent_id, :qty], do: :integer, else: :string)}}
          ),
        associations: %{}
      },
      schemas: %{},
      writes: %{
        operations:
          Map.new(
            [:insert, :update, :delete, :upsert],
            &{&1,
             if(&1 == :upsert,
               do: %{enabled: true, conflict_targets: [[:id]]},
               else: %{enabled: true}
             )}
          ),
        fields: Map.new([:id | fields], &{&1, %{insertable: true, updatable: &1 != :id}})
      }
    }
  end

  def family(flags \\ %{}) do
    child = domain("review_children", [:parent_id, :sku, :qty, :day])
    parent = domain("review_parents", [:name])

    spec =
      Map.merge(
        %{
          writable: true,
          cardinality: :many,
          ownership: :owned,
          allowed_ops: [:insert, :update, :delete, :upsert],
          domain: child,
          parent_key: :id,
          child_key: :parent_id,
          identity_fields: [:id],
          strategy: :sync,
          delete_missing: false
        },
        flags
      )

    put_in(parent, [:writes, :relationships], %{children: spec})
  end

  def update(d, children),
    do:
      d
      |> SelectoUpdato.new()
      |> SelectoUpdato.filter({:id, 1})
      |> SelectoUpdato.update(%{name: "changed", children: children})

  def code({:error, %{details: d, type: t}}), do: Map.get(d, :code, t)
  def code(_), do: :accepted

  test "E-1 public compilation cannot forge bound required fields" do
    d = put_in(domain("review_parents", [:name]), [:writes, :fields, :name, :required], true)
    op = d |> SelectoUpdato.new() |> SelectoUpdato.insert(%{id: 3})

    for compile <- [&PortableCommand.compile/2, &PortableCommand.compile_flat/2] do
      assert code(compile.(op, graph_bound_fields: [:name])) == :missing_required_write_fields
    end
  end

  test "E-4 omitted collections at depth two are checked" do
    leaf = domain("review_leaves", [:parent_id, :sku])
    d = family()

    d =
      put_in(d, [:writes, :relationships, :children, :domain, :writes, :relationships], %{
        leaves: %{
          writable: true,
          cardinality: :many,
          ownership: :owned,
          allowed_ops: [:insert],
          parent_key: :id,
          child_key: :parent_id,
          domain: leaf,
          required: true,
          min_items: 1
        }
      })

    op =
      d
      |> SelectoUpdato.new()
      |> SelectoUpdato.insert(%{id: 3, name: "new", children: [%{id: 31, sku: "A"}]})

    assert code(PortableCommand.compile(op)) == :invalid_graph
  end

  test "E-10 flat compilation cannot omit required collection creation" do
    op =
      family(%{required: true})
      |> SelectoUpdato.new()
      |> SelectoUpdato.insert(%{id: 3, name: "new"})

    assert code(PortableCommand.compile_flat(op)) == :invalid_graph
  end

  test "E-11 candidate entry errors halt without crashing on a following entry" do
    request = %Selecto.Write.CandidateRequest{
      operation: "update",
      representation: :delta,
      relationship: "children",
      path: ["children"],
      parent_command: nil,
      parent_key: :id,
      child_relation: "review_children",
      child_key: :parent_id,
      identity_fields: ["id"],
      fields: ["id"],
      max_rows: 1000
    }

    loader = fn _ -> {:ok, SelectoUpdato.CandidateState.complete([%{id: 1}])} end

    assert {:error, _} =
             SelectoUpdato.CandidateState.materialize(loader, request, [
               %{operation: :update, attrs: %{id: 99}},
               %{operation: :create, attrs: %{id: 2}}
             ])
  end

  test "E-13 explicit masks validate type, normalize atoms and identify unassigned fields" do
    d = domain("review_parents", [:name, :note])
    op = d |> SelectoUpdato.new() |> SelectoUpdato.upsert(%{id: 1, name: "A"})

    for mask <- ["name", true, [%{}], [1], [nil]] do
      assert {:error, _} = PortableCommand.compile(%{op | upsert_update_fields: mask})
    end

    assert {:ok, cmd, _} = PortableCommand.compile(%{op | upsert_update_fields: [:name]})
    assert cmd.metadata.upsert_update_fields == ["name"]
    assert {:error, e} = PortableCommand.compile(%{op | upsert_update_fields: ["note"]})
    assert e.details.reason == :unassigned_field

    assert {:ok, _} =
             DirectWrite.build(d, %{
               "operation" => "upsert",
               "relation" => "root",
               "assignments" => %{"id" => 1, "name" => "A"},
               "upsert_update_fields" => [:name]
             })
  end

  test "E-14 shape masks and writable projection agree with execution" do
    d = domain("review_parents", [:name])

    for mask <- [:required_on, :forbidden_on] do
      bad = put_in(d, [:writes, :fields, :name, mask], [:delete])
      assert {:error, _} = SelectoUpdato.validate_domain(bad)
    end

    for {flag, val, operation} <- [
          {:immutable, true, :update},
          {:forbidden_on, [:insert], :insert},
          {:server_managed, true, :upsert}
        ] do
      flagged = put_in(d, [:writes, :fields, :name, flag], val)
      refute SelectoUpdato.WriteContract.field_writable?(flagged, :name, operation)
    end

    {:ok, contract, _} =
      SelectoUpdato.domain_contract(put_in(d, [:writes, :fields, :name, :immutable], true))

    refute SelectoUpdato.DomainContract.IntentValidator.validate(contract, %{
             operation: "update",
             fields: ["name"]
           }).valid?
  end

  test "E-15 and decision 8 legacy field declarations have stable admission errors" do
    d = domain("review_parents", [:name])

    assert {:ok, _} =
             Selecto.Domain.WriteContract.compile(
               put_in(d, [:writes, :fields, :name, :validators], [])
             )

    assert {:error, error} =
             Selecto.Domain.WriteContract.compile(
               put_in(d, [:writes, :fields, :name, :constraints], [])
             )

    assert Enum.any?(error.details.errors, &(&1.code == :invalid_field_rules))

    assert Selecto.Error.Codes.normalize(:unsupported_write_field_validation) ==
             :unsupported_write_field_validation
  end

  test "E-6 unprotected parent upsert branch state refuses" do
    d = family(%{max_items: 5})

    op =
      d
      |> SelectoUpdato.new()
      |> SelectoUpdato.upsert(%{
        id: 1,
        name: "first",
        children: %{mode: :delta, create: [%{sku: "C"}]}
      })

    loader = fn
      %Selecto.Write.RecordRequest{} ->
        {:ok,
         %Selecto.Write.RecordState{
           values: %{"id" => 1},
           complete?: true,
           protection: :unprotected
         }}

      %Selecto.Write.CandidateRequest{} ->
        {:ok,
         SelectoUpdato.CandidateState.complete([], protection: :locked, revision: %{parent_id: 1})}

      _ ->
        {:error, :unsupported}
    end

    assert {:error, _} = PortableCommand.compile_internal(op, candidate_state_provider: loader)
  end

  test "E-7 unprotected prior collection state is never promoted" do
    d = family(%{max_items: 5})

    loader = fn _ ->
      {:ok,
       SelectoUpdato.CandidateState.complete([],
         protection: :unprotected,
         revision: %{parent_id: 1}
       )}
    end

    assert {:error, error} =
             PortableCommand.compile_internal(update(d, %{mode: :delta, create: [%{sku: "C"}]}),
               candidate_state_provider: loader
             )

    assert Enum.map(error.details.path, &to_string/1) == ["children"]
  end

  test "E-6 scoped parent upsert refuses before hydration" do
    d = family(%{max_items: 5})

    op =
      d
      |> SelectoUpdato.new()
      |> SelectoUpdato.filter({:name, "first"})
      |> SelectoUpdato.upsert(%{id: 1, name: "first", children: []})

    assert code(PortableCommand.compile(op)) == :query_enforcement_unsupported_operation
  end

  test "E-6 an existing parent upsert carries the normal protected membership lock" do
    d = family(%{max_items: 5})
    op = d |> SelectoUpdato.new() |> SelectoUpdato.upsert(%{id: 1, name: "first", children: []})

    loader = fn
      %Selecto.Write.RecordRequest{} ->
        {:ok,
         %Selecto.Write.RecordState{values: %{"id" => 1}, complete?: true, protection: :locked}}

      %Selecto.Write.CandidateRequest{} ->
        {:ok,
         SelectoUpdato.CandidateState.complete([], protection: :locked, revision: %{parent_id: 1})}
    end

    assert {:ok, graph, _} =
             PortableCommand.compile_internal(op, candidate_state_provider: loader)

    assert graph.metadata.membership_parent_lock == %{parent_key: :id}
    assert hd(hd(graph.nodes).rows).command.operation == :update
  end

  test "unique_by may stand beside the other keys of a relationship" do
    op = fn unique, second ->
      family(%{unique_by: unique})
      |> SelectoUpdato.new()
      |> SelectoUpdato.insert(%{
        id: 3,
        name: "new",
        children: [%{id: 31, sku: "A"}, %{id: 32, sku: second}]
      })
      |> PortableCommand.compile()
    end

    for unique <- [[[:sku]], [["sku"]], [[:qty], [:sku]]] do
      assert {:ok, normalized, _} = Selecto.Domain.normalize(family(%{unique_by: unique}))
      assert normalized
    end

    assert code(op.([[:sku]], "A")) == :invalid_graph
    assert {:ok, _, _} = op.([[:sku]], "B")

    for unique <- [[], nil, :sku, [:sku], ["sku"], [[]], [[:sku], []], [[:nope]], [[nil]], [[1]]] do
      assert {unique, {:error, %{errors: [%{code: :invalid_field_rules}]}}} =
               {unique, Selecto.Domain.normalize(family(%{unique_by: unique}))}
    end
  end

  test "E-8 native temporal and decimal values form stable uniqueness tuples" do
    for {type, first, same, other} <- [
          {:date, ~D[2026-01-01], ~D[2026-01-01], ~D[2026-01-02]},
          {:naive_datetime, ~N[2026-01-01 12:00:00], ~N[2026-01-01 12:00:00],
           ~N[2026-01-02 12:00:00]},
          {:utc_datetime, ~U[2026-01-01 12:00:00Z], ~U[2026-01-01 12:00:00Z],
           ~U[2026-01-02 12:00:00Z]},
          {:decimal, Decimal.new("1.0"), Decimal.new("1.00"), Decimal.new("2.0")}
        ] do
      d =
        family(%{write: %{unique_by: [[:day]]}})
        |> put_in(
          [:writes, :relationships, :children, :domain, :source, :columns, :day, :type],
          type
        )

      op = fn value ->
        d
        |> SelectoUpdato.new()
        |> SelectoUpdato.insert(%{
          id: 3,
          name: "typed",
          children: [%{id: 31, sku: "A", day: first}, %{id: 32, sku: "B", day: value}]
        })
      end

      assert code(PortableCommand.compile(op.(same))) == :invalid_graph
      assert {:ok, _, _} = PortableCommand.compile(op.(other))
    end
  end

  test "decimals are unique by value, whatever names the column and however long they are" do
    long = 10 ** 39 + 1

    for column <- [:day, "day"],
        {first, same, other} <- [
          {Decimal.new(long), Decimal.new(long), Decimal.new(long + 1)},
          {long, Decimal.new(long), long + 1},
          {"1.0", Decimal.new("1.00"), "1.01"},
          {1.5, "1.50", 2.5},
          {"#{long}", long, "#{long + 1}"},
          {"1e7000", "10e6999", "1e6999"}
        ] do
      domain =
        family(%{write: %{unique_by: [[:day]]}})
        |> update_in(
          [:writes, :relationships, :children, :domain, :source, :columns],
          &(&1 |> Map.delete(:day) |> Map.put(column, %{type: :decimal}))
        )

      write = fn value ->
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.insert(%{
          id: 3,
          name: "typed",
          children: [%{id: 31, sku: "A", day: first}, %{id: 32, sku: "B", day: value}]
        })
        |> PortableCommand.compile()
      end

      assert {column, first, code(write.(same))} == {column, first, :invalid_graph}
      assert {column, first, {:ok, _, _}} = {column, first, write.(other)}

      # As long a number is refused as a text of that length is.
      for endless <- [10 ** 8_192, Decimal.new(10 ** 8_192), String.duplicate("9", 8_193)] do
        assert code(write.(endless)) == :required_data_rule_pending
      end
    end
  end
end
