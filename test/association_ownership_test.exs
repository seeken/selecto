defmodule Selecto.AssociationOwnershipTest do
  @moduledoc """
  An association may say that the rows of its child belong to the row above them. The
  word is checked when the domain loads, and changes neither a read nor a write.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.Ownership

  @lines [:source, :associations, :lines]
  @parts [:schemas, :lines, :associations, :parts]
  @contradiction "contradicts the association, which says owned"

  test "both words load at any depth, as atoms and as text" do
    for word <- [:owned, :composition, "owned", "composition"], place <- [@lines, @parts] do
      domain = put_in(domain(), place ++ [:ownership], word)
      assert {:ok, engine} = configure(domain)
      assert get_in(engine.domain, place ++ [:ownership]) == word
      assert {:ok, _normalized, _diagnostics} = Selecto.Domain.validate_runtime(domain)
      assert Ownership.owned?(get_in(domain, place))
    end
  end

  test "anything else is refused with the path" do
    many = &put_in(&1, [:source, :primary_key], [:id, :tenant_id])
    through = %{table: "order_lines", owner_key: :id, related_key: :id}

    for {name, domain, path} <- [
          {"a relationship's word", own(@lines, :shared_association), @lines ++ [:ownership]},
          {"another word below", own(@parts, "mine"), @parts ++ [:ownership]},
          {"nil", own(@lines, nil), @lines ++ [:ownership]},
          {"a boolean", own(@lines, true), @lines ++ [:ownership]},
          {"a list", own(@lines, [:owned]), @lines ++ [:ownership]},
          {"another owner key", put_in(own(@lines), @lines ++ [:owner_key], :tenant_id),
           @lines ++ [:owner_key]},
          {"another owner key below", put_in(own(@parts), @parts ++ [:owner_key], :order_id),
           @parts ++ [:owner_key]},
          {"one column of two", many.(own(@lines)), @lines ++ [:owner_key]},
          {"a join table", put_in(own(@lines), @lines ++ [:through], through),
           @lines ++ [:ownership]}
        ] do
      assert {name, refusal(domain)} == {name, path}

      # The check does not depend on validation, and the other ways in have it too.
      assert {name, refusal(domain, validate: false)} == {name, path}
      assert {:error, %{errors: errors}} = Selecto.Domain.validate_runtime(domain)
      assert {name, true} == {name, Enum.any?(errors, &(&1.path == path))}
    end
  end

  test "a primary key of two columns has to be matched whole" do
    parent = &put_in(&1, [:source, :primary_key], [:tenant_id, :id])
    tenant = fn domain, place -> put_in(domain, place ++ [:tenant_field], :tenant_id) end

    column = fn domain ->
      domain
      |> update_in([:schemas, :lines, :fields], &[:tenant_id | &1])
      |> put_in([:schemas, :lines, :columns, :tenant_id], %{type: :integer})
    end

    keys = fn domain ->
      update_in(domain, @lines, fn association ->
        Map.merge(association, %{source_scope_key: :tenant_id, target_scope_key: :tenant_id})
      end)
    end

    owned = own(@lines) |> parent.() |> column.()
    paired = owned |> tenant.([:source]) |> tenant.([:schemas, :lines])

    for {name, domain} <- [{"scope keys", keys.(owned)}, {"tenant fields", paired}] do
      assert {name, []} == {name, Ownership.errors(domain)}
      assert {:ok, engine} = configure(domain)
      {sql, []} = engine |> Selecto.select(["id", "lines.id"]) |> Selecto.to_sql()
      assert {name, true} == {name, sql =~ ~r/tenant_id\W+=\W+\w+\W+tenant_id/}
    end

    for {name, domain} <- [
          {"no tenant column on the child", own(@lines) |> parent.() |> tenant.([:source])},
          {"a tenant column that the child does not declare", tenant.(owned, [:source])},
          {"a tenant field of the child alone", tenant.(owned, [:schemas, :lines])},
          {"an owner key beside the primary key",
           paired |> put_in([:source, :primary_key], [:tenant_id, :code])}
        ] do
      assert [%{code: :invalid_domain, path: path}] = Ownership.errors(domain)
      assert {name, @lines ++ [:owner_key]} == {name, path}
    end
  end

  test "a relationship of the same name must not say that the rows are shared" do
    for word <- [:shared_association, :join_association, "shared_reference", "join_only"] do
      relationship = %{lines: %{cardinality: :many, ownership: word}}
      path = [:writes, :relationships, :lines, :ownership]

      domain = Map.put(own(@lines), :writes, %{relationships: relationship})
      assert {word, refusal(domain)} == {word, path}
      assert [%{message: message}] = Ownership.errors(domain)
      assert message =~ @contradiction

      # The relationship alone may say it, as before.
      assert [] == Ownership.errors(Map.put(domain(), :writes, %{relationships: relationship}))
    end

    colocated = put_in(own(@lines), @lines ++ [:write], %{ownership: :shared_association})
    assert refusal(colocated) == @lines ++ [:write, :ownership]

    for word <- [:owned, :composition, :derived, nil] do
      relationship = if word, do: %{ownership: word}, else: %{}
      domain = Map.put(own(@lines), :writes, %{relationships: %{lines: relationship}})
      assert {word, []} == {word, Ownership.errors(domain)}
    end
  end

  test "the domain of a child is checked as well" do
    child = %{source: relation("lines", :order_id), schemas: %{}, joins: %{}}
    parts = &%{relationships: %{parts: %{ownership: &1}}}
    writes = &%{relationships: %{lines: %{ownership: :owned, domain: &1}}}

    shared = Map.put(child, :writes, parts.(:shared_association))
    domain = Map.put(own(@parts), :writes, writes.(shared))
    below = [:writes, :relationships, :lines, :domain]
    assert refusal(domain) == below ++ [:writes, :relationships, :parts, :ownership]

    wrong = put_in(child, [:source, :associations, :parts], %{ownership: :mine})
    domain = Map.put(domain(), :writes, writes.(wrong))
    assert refusal(domain) == below ++ [:source, :associations, :parts, :ownership]
  end

  test "a child is owned if its association or its relationship says so" do
    for {association, relationship, owned?} <- [
          {%{ownership: :owned}, nil, true},
          {%{"ownership" => "composition"}, nil, true},
          {%{}, %{ownership: :composition}, true},
          {%{}, %{"ownership" => "owned"}, true},
          {%{write: %{ownership: :owned}}, nil, true},
          {%{}, %{writable: true}, false},
          {%{}, %{ownership: :shared_association}, false},
          {%{}, %{ownership: :derived}, false},
          {%{}, nil, false}
        ] do
      assert {association, relationship, Ownership.owned?(association, relationship)} ==
               {association, relationship, owned?}
    end
  end

  test "it changes no query and permits no write" do
    sql = fn domain ->
      {:ok, engine} = configure(domain)
      engine |> Selecto.select(["id", "lines.parts.id"]) |> Selecto.to_sql()
    end

    assert sql.(own(@lines)) == sql.(domain())

    writes = %{operations: %{insert: %{enabled: true}}, relationships: %{lines: %{}}}
    compile = &Selecto.Domain.WriteContract.compile(Map.put(&1, :writes, writes))
    assert {:ok, plain} = compile.(domain())
    assert {:ok, owned} = compile.(own(@lines))
    assert owned.relationships == plain.relationships
    assert owned.operations == plain.operations
  end

  test "JSON keeps the word" do
    document = %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{"id" => %{"type" => "integer"}, "tenant_id" => %{"type" => "integer"}},
        "associations" => %{
          "lines" => %{
            "to" => "lines",
            "on" => %{"id" => "order_id"},
            "cardinality" => "many",
            "join" => "left",
            "owned" => true
          }
        }
      },
      "schemas" => %{
        "lines" => %{
          "source_table" => "lines",
          "primary_key" => "id",
          "rows" => "owned",
          "columns" => %{"id" => %{"type" => "integer"}, "order_id" => %{"type" => "integer"}}
        }
      }
    }

    assert :ok == admitted(document)
    assert {:ok, _engine} = configure(document)

    path = ["source", "associations", "lines", "owned"]
    assert {:error, _errors} = admitted(put_in(document, path, "mine"))
    assert {:error, _errors} = admitted(put_in(document, path, nil))

    assert {:error, _errors} =
             admitted(
               update_in(document, ["source", "associations", "lines"], &Map.delete(&1, "owned"))
             )
  end

  defp admitted(document) do
    case Selecto.Domain.validate_json(document) do
      {:error, errors} -> {:error, errors}
      _admitted -> :ok
    end
  end

  defp refusal(domain, options \\ []) do
    assert {:error, %{code: :invalid_domain, details: %{errors: [error | _]}}} =
             configure(domain, options)

    error.path
  end

  defp configure(domain, options \\ []) do
    Selecto.configure(domain, :compile_only, [adapter: SelectoDBPostgreSQL.Adapter] ++ options)
  end

  defp own(place, word \\ :owned), do: put_in(domain(), place ++ [:ownership], word)

  defp domain do
    %{
      domain_version: "1",
      name: "Orders",
      source: relation("orders", :tenant_id, %{lines: child(:lines, :order_id)}),
      schemas: %{
        lines: relation("lines", :order_id, %{parts: child(:parts, :line_id)}),
        parts: relation("parts", :line_id)
      },
      joins: %{
        lines: %{type: :left, name: "lines", joins: %{parts: %{type: :left, name: "parts"}}}
      }
    }
  end

  defp child(schema, key) do
    %{
      queryable: schema,
      field: schema,
      owner_key: :id,
      related_key: key,
      cardinality: :many
    }
  end

  defp relation(table, key, associations \\ %{}) do
    %{
      source_table: table,
      primary_key: :id,
      fields: [:id, key],
      redact_fields: [],
      columns: %{:id => %{type: :integer}, key => %{type: :integer}},
      associations: associations
    }
  end
end
