defmodule Selecto.LookupWithheldFieldTest do
  use ExUnit.Case, async: true

  defp domain do
    integer = %{type: :integer}
    string = %{type: :string}

    %{
      name: "tasks",
      source: %{
        source_table: "tasks",
        primary_key: :id,
        fields: [:id, :title, :note, :owner_id],
        redact_fields: [],
        columns: %{
          id: integer,
          title: string,
          note: string,
          owner_id: %{
            type: :integer,
            choice_source: :owners,
            reference: %{value_source: "owner.id", caption_source: "owner.name"}
          }
        },
        associations: %{
          owner: %{queryable: :people, field: :owner, owner_key: :owner_id, related_key: :id},
          reviewer: %{
            queryable: :people,
            field: :reviewer,
            owner_key: :owner_id,
            related_key: :id
          }
        }
      },
      schemas: %{
        people: %{
          source_table: "staff",
          primary_key: :id,
          fields: [:id, :name, :email],
          redact_fields: [],
          columns: %{id: integer, name: string, email: string},
          associations: %{}
        }
      },
      joins: %{owner: %{type: :left}, reviewer: %{type: :left}},
      choice_sources: %{
        owners: %{
          domain: :staff,
          value_field: :id,
          label_field: :name,
          value_source: "owner.id",
          caption_source: "owner.name"
        },
        titles: %{domain: :tasks, value_field: :id, label_field: :title}
      },
      co_domains: %{
        people: co_domain(:people, "name", ["name"]),
        elsewhere: co_domain(:suppliers, "email", ["email"])
      },
      actions: %{
        assign: %{type: :update, inputs: %{owner_id: %{type: :lookup, co_domain: :people}}},
        close: %{type: :update, inputs: %{}}
      }
    }
  end

  defp co_domain(target, label, search) do
    %{
      domain: target,
      projection: :short,
      search: %{fields: search},
      result: %{value_field: "id", label_field: label, description_fields: []}
    }
  end

  defp configure(domain),
    do: Selecto.configure(domain, nil, adapter: SelectoDBPostgreSQL.Adapter, validate: false)

  defp configure!(domain),
    do: Selecto.configure!(domain, nil, adapter: SelectoDBPostgreSQL.Adapter, validate: false)

  defp codes(domain) do
    assert {:error, %Selecto.Error{code: :invalid_domain, details: details}} = configure(domain)
    details.errors |> Enum.map(& &1.code) |> Enum.uniq()
  end

  defp withheld(name, mark) do
    case {String.split(name, "."), mark} do
      {_name, :path} ->
        Map.put(domain(), :redact_fields, [name])

      {[field], list} when list in [:redact_fields, :hidden_fields] ->
        put_in(domain(), [:source, list], [String.to_atom(field)])

      {["owner", field], list} when list in [:redact_fields, :hidden_fields] ->
        put_in(domain(), [:schemas, :people, list], [String.to_atom(field)])

      {[field], flag} ->
        put_in(domain(), [:source, :columns, String.to_atom(field), flag], true)

      {["owner", field], flag} ->
        put_in(domain(), [:schemas, :people, :columns, String.to_atom(field), flag], true)
    end
  end

  @marks [:path, :redact_fields, :hidden_fields, :redacted, :hidden, :internal]

  test "a domain whose lookups name public fields is configured" do
    assert %Selecto{} = configure!(domain())

    for mark <- @marks, do: assert(%Selecto{} = configure!(withheld("note", mark)))
    # No lookup of this domain reads the email; `:suppliers` is not described here.
    for mark <- @marks, do: assert(%Selecto{} = configure!(withheld("owner.email", mark)))
  end

  test "validation reports what configuring the domain refuses" do
    invalid = fn domain ->
      assert {:error, diagnostics} = Selecto.Domain.validate(domain)
      Enum.map(diagnostics.errors, & &1.code)
    end

    assert {:ok, _normalized, _diagnostics} = Selecto.Domain.validate(domain())

    for mark <- @marks, mark != :hidden_fields do
      assert :choice_source_redacted_field in invalid.(withheld("owner.name", mark)), "#{mark}"
    end
  end

  test "a lookup that names a withheld field is refused, however it is withheld" do
    for mark <- @marks do
      assert codes(withheld("title", mark)) == [:choice_source_redacted_field], "#{mark}"

      # By path, the co-domain on the schema names no path.
      expected =
        if mark == :path,
          do: [:choice_source_redacted_field],
          else: [:choice_source_redacted_field, :co_domain_redacted_field]

      assert codes(withheld("owner.name", mark)) == expected, "#{mark}"
    end
  end

  test "each key of a lookup is checked" do
    base = withheld("owner.email", :redact_fields)

    for key <- [:value_source, :caption_source, :description_source] do
      assert codes(put_in(base, [:choice_sources, :owners, key], "owner.email")) ==
               [:choice_source_redacted_field]
    end

    for key <- [:value_field, :label_field, :description_field] do
      assert codes(put_in(base, [:choice_sources, :owners, key], :email)) ==
               [:choice_source_redacted_field]
    end

    for key <- [:value_source, :caption_source, :caption_field], path <- ~w(owner people) do
      reference = Map.put(%{value_source: "owner.id"}, key, "#{path}.email")

      assert codes(put_in(base, [:source, :columns, :owner_id, :reference], reference)) ==
               [:choice_source_redacted_field]
    end

    for change <- [
          %{search: %{fields: ["name", "email"]}},
          %{result: %{value_field: "email", label_field: "name"}},
          %{result: %{value_field: "id", label_field: "email"}},
          %{result: %{value_field: "id", label_field: "name", description_fields: ["email"]}}
        ] do
      assert codes(update_in(base, [:co_domains, :people], &Map.merge(&1, change))) ==
               [:co_domain_redacted_field]
    end
  end

  test "a path that another association names is not withheld" do
    assert %Selecto{} = configure!(Map.put(domain(), :redact_fields, ["reviewer.name"]))
  end

  test "the error names the lookup and its key, not the field" do
    assert {:error, error} = configure(withheld("owner.name", :redact_fields))
    message = Exception.message(error)

    assert %{code: :co_domain_redacted_field, path: [:co_domains, :people]} in error.details.errors

    assert message =~ "choice source :owners reads a field in label_field"
    assert message =~ "the reference of source.owner_id"
    assert message =~ "co-domain :people"
    refute message =~ "owner.name"
  end

  test "a host drops the lookups that its narrowed domain withholds" do
    for mark <- [:redact_fields, :hidden, :internal] do
      narrowed = withheld("owner.name", mark)
      assert {:error, _} = configure(narrowed)

      dropped = Selecto.Domain.drop_withheld_lookups(narrowed)
      assert %Selecto{} = configure!(dropped), "#{mark}"
      assert Map.keys(dropped.choice_sources) == [:titles]
      assert Map.keys(dropped.co_domains) == [:elsewhere]
      assert Map.keys(dropped.actions) == [:close]
      assert Map.keys(dropped.source.columns.owner_id) == [:type]
    end
  end

  test "a JSON-keyed domain is narrowed in the same way" do
    narrowed =
      "owner.name" |> withheld(:redact_fields) |> Jason.encode!() |> Jason.decode!()

    dropped = Selecto.Domain.drop_withheld_lookups(narrowed)
    assert Map.keys(dropped["choice_sources"]) == ["titles"]
    assert Map.keys(dropped["co_domains"]) == ["elsewhere"]
    assert Map.keys(dropped["source"]["columns"]["owner_id"]) == ["type"]
  end

  test "a domain without such a lookup is returned as it is" do
    assert Selecto.Domain.drop_withheld_lookups(domain()) == domain()
    narrowed = withheld("note", :redact_fields)
    assert Selecto.Domain.drop_withheld_lookups(narrowed) == narrowed
  end
end
