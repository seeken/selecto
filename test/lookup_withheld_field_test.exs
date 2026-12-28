defmodule Selecto.LookupWithheldFieldTest do
  use ExUnit.Case, async: true

  alias Selecto.Expr, as: X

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

      {[field], :redact_fields} ->
        put_in(domain(), [:source, :redact_fields], [String.to_atom(field)])

      {["owner", field], :redact_fields} ->
        put_in(domain(), [:schemas, :people, :redact_fields], [String.to_atom(field)])

      {[field], flag} ->
        put_in(domain(), [:source, :columns, String.to_atom(field), flag], true)

      {["owner", field], flag} ->
        put_in(domain(), [:schemas, :people, :columns, String.to_atom(field), flag], true)
    end
  end

  @marks [:path, :redact_fields, :redacted, :hidden, :internal]

  test "a domain whose lookups name public fields is configured" do
    assert %Selecto{} = configure!(domain())

    for mark <- @marks, do: assert(%Selecto{} = configure!(withheld("note", mark)))
    # No lookup of this domain reads the email; `:suppliers` is not described here.
    for mark <- @marks, do: assert(%Selecto{} = configure!(withheld("owner.email", mark)))
  end

  test "validation reports what configuring the domain refuses" do
    assert Selecto.Domain.LookupVisibility.errors(domain()) == []

    for mark <- @marks do
      codes =
        "owner.name"
        |> withheld(mark)
        |> Selecto.Domain.LookupVisibility.errors()
        |> Enum.map(& &1.code)

      assert :choice_source_redacted_field in codes, "#{mark}"
    end

    # Domain v3 lookup validation via Selecto.Domain.validate/1
    v3_base = %{
      "schema_version" => 3,
      "name" => "tasks",
      "source" => %{
        "source_table" => "tasks",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "owner_id" => %{"type" => "integer", "write" => ["insert", "update"]}
        },
        "associations" => %{
          "owner" => %{
            "to" => "people",
            "on" => %{"owner_id" => "id"},
            "cardinality" => "one",
            "join" => "left"
          }
        }
      },
      "schemas" => %{
        "people" => %{
          "source_table" => "staff",
          "primary_key" => "id",
          "rows" => "shared",
          "label_field" => "name",
          "lookup" => %{"search" => ["name"]},
          "columns" => %{
            "id" => %{"type" => "integer"},
            "name" => %{"type" => "string"},
            "email" => %{"type" => "string"}
          }
        }
      },
      "writes" => %{"insert" => %{}, "update" => %{}}
    }

    assert {:ok, _normalized, _diagnostics} = Selecto.Domain.validate(v3_base)

    v3_hidden = put_in(v3_base, ["schemas", "people", "columns", "name", "hidden"], true)
    assert {:error, diagnostics} = Selecto.Domain.validate(v3_hidden)
    assert Enum.any?(diagnostics.errors, &(&1.code == "hidden_field_used"))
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

  test "a mark on a column of any table withholds it from the host's own queries" do
    joined = Map.put(domain(), :joins, %{owner: %{type: :left}})

    uses = fn field ->
      [
        &Selecto.select(&1, ["id", field]),
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter({field, "a"})),
        &(&1 |> Selecto.select(["id"]) |> Selecto.order_by(field)),
        &(&1 |> Selecto.select([X.count("*")]) |> Selecto.group_by([field])),
        &Selecto.select(&1, [X.as(X.max(field), "n")]),
        &Selecto.select(&1, [X.as({:func, "lower", [field]}, "n")]),
        &Selecto.select(&1, [X.as({:computed_value, ["lower", ["field", field]]}, "n")])
      ]
    end

    for mark <- [:redacted, :hidden, :internal],
        {field, path} <- [
          {"note", [:source, :columns, :note]},
          {"owner.email", [:schemas, :people, :columns, :email]}
        ],
        use <- uses.(field) do
      assert {_sql, _params} =
               joined |> Selecto.configure!(:mock_connection) |> use.() |> Selecto.to_sql()

      marked = joined |> update_in(path, &Map.put(&1, mark, true))
      query = Selecto.configure!(marked, :mock_connection)
      assert refusal(fn -> query |> use.() |> Selecto.to_sql() end) =~ "not found"
    end
  end

  test "only `internal` leaves a computed column to the host" do
    computed = %{type: :boolean, computed: %{kind: :predicate, expression: [:eq, :title, "a"]}}

    read = fn mark ->
      domain()
      |> update_in([:source, :fields], &(&1 ++ [:ready]))
      |> put_in([:source, :columns, :ready], Map.put(computed, mark, true))
      |> Selecto.configure!(:mock_connection)
      |> Selecto.select(["id", "ready"])
      |> Selecto.to_sql()
    end

    assert {_sql, ["a"]} = read.(:internal)
    for mark <- [:redacted, :hidden], do: assert_raise(ArgumentError, fn -> read.(mark) end)
  end

  describe "a named query over a withheld field" do
    @marks [:redact_fields, :redacted, :hidden, :internal, :path, :marked_path]

    @shows [
      %{select: ["id", "email"]},
      %{select: ["id", %{as: "last", aggregate: "max", field: "email"}], group_by: ["id"]},
      %{select: ["id", %{as: "low", value: ["lower", ["field", "email"]]}]}
    ]

    @compares %{select: ["id"], filter: ["not", ["eq", "name", ["field", "email"]]]}

    @uses [
      @compares,
      %{select: ["id"], filter: ["and", ["not_null", "name"], ["eq", "email", "a@b.c"]]},
      %{select: ["id"], group_by: ["id", "email"]},
      %{select: ["id"], order_by: [["email", "desc"]], limit: 1}
    ]

    defp with_query(domain, group, query) do
      join = %{owner_key: :owner_id, related_key: :id, type: :left}

      member =
        if group == :ctes,
          do: %{source: :people, query: query, join: join},
          else: %{source: :people, query: query, correlations: %{id: :owner_id}, join_type: :left}

      open = %{member | query: %{select: ["id", "name"]}}
      Map.put(domain, :query_members, %{group => %{hides: member, open: open}})
    end

    defp mark(domain, :redact_fields),
      do: put_in(domain.schemas.people.redact_fields, [:email])

    defp mark(domain, :path), do: Map.put(domain, :redact_fields, ["owner.email"])

    defp mark(domain, :marked_path),
      do: Map.put(domain, :columns, %{"owner.email" => %{hidden: true}})

    defp mark(domain, mark),
      do: update_in(domain.schemas.people.columns.email, &Map.put(&1, mark, true))

    test "refuses the domain, whatever the validation, and is dropped for a narrowed reader" do
      for mark <- @marks,
          group <- [:ctes, :laterals],
          query <- @shows do
        open = with_query(domain(), group, query)
        assert {:ok, _} = Selecto.configure(open, :mock_connection)
        narrowed = mark(open, mark)

        for validate <- [true, false] do
          assert {:error, error} =
                   Selecto.configure(narrowed, :mock_connection, validate: validate)

          assert Exception.message(error) =~ ~s(query member :hides in #{group} selects "email")
          refute Exception.message(error) =~ ":open"
        end

        dropped = Selecto.Domain.drop_withheld_lookups(narrowed)
        assert {:ok, _} = Selecto.configure(dropped, :mock_connection)
        assert Map.keys(dropped.query_members[group]) == [:open]
      end
    end

    test "an array that it takes apart is one too" do
      array = %{type: {:array, :string}}

      tagged =
        domain()
        |> update_in([:source, :fields], &(&1 ++ [:tags]))
        |> put_in([:source, :columns, :tags], array)
        |> update_in([:schemas, :people, :fields], &(&1 ++ [:tags]))
        |> put_in([:schemas, :people, :columns, :tags], array)

      hide = fn
        "tags", :own -> put_in(tagged.source.redact_fields, [:tags])
        "owner.tags", :own -> put_in(tagged.schemas.people.redact_fields, [:tags])
        name, :path -> Map.put(tagged, :redact_fields, [name])
      end

      for field <- ["tags", "owner.tags"], mark <- [:own, :path] do
        unnests = %{hides: %{array_field: field, as: "t"}, open: %{array_field: "title"}}
        members = &Map.put(&1, :query_members, %{unnests: unnests})
        assert {:ok, _} = Selecto.configure(members.(tagged), :mock_connection, validate: false)

        narrowed = members.(hide.(field, mark))
        assert {:error, error} = Selecto.configure(narrowed, :mock_connection, validate: false)

        assert Exception.message(error) =~
                 ~s(query member :hides in unnests takes apart "#{field}")

        dropped = Selecto.Domain.drop_withheld_lookups(narrowed)
        assert Map.keys(dropped.query_members.unnests) == [:open]
      end
    end

    test "may filter, group and order by it" do
      for mark <- @marks,
          {group, use} <- [ctes: &Selecto.with_cte/2, laterals: &Selecto.with_lateral/2],
          query <- @uses,
          # A lateral reads a named field as a value of the row it stands beside.
          group == :ctes or query != @compares do
        {sql, _params} =
          domain()
          |> with_query(group, query)
          |> mark(mark)
          |> Selecto.configure!(:mock_connection)
          |> use.(:hides)
          |> Selecto.select(["title", "hides.id"])
          |> Selecto.to_sql()

        assert sql =~ "email"
      end
    end

    test "a CTE may not have it as the key of its join, which a CTE has to select" do
      join = %{owner_key: :note, related_key: :email, type: :left}

      for mark <- @marks do
        assert {:error, error} =
                 domain()
                 |> with_query(:ctes, %{select: ["email", "name"]})
                 |> put_in([:query_members, :ctes, :hides, :join], join)
                 |> mark(mark)
                 |> Selecto.configure(:mock_connection)

        assert Exception.message(error) =~ ~s(selects "email")
      end
    end

    test "a lateral may be correlated by it" do
      for mark <- @marks do
        used =
          domain()
          |> with_query(:laterals, %{select: ["name"], limit: 1})
          |> put_in([:query_members, :laterals, :hides, :correlations], %{email: :note})
          |> mark(mark)
          |> Selecto.configure!(:mock_connection)
          |> Selecto.with_lateral(:hides)

        assert {sql, _params} =
                 used |> Selecto.select(["title", "hides.name"]) |> Selecto.to_sql()

        assert sql =~ "email"

        assert refusal(fn ->
                 used |> Selecto.select(["title", "hides.email"]) |> Selecto.to_sql()
               end) != "no refusal"
      end
    end

    test "an output or a value that is called like the field is no use of it" do
      count = %{as: "email", aggregate: "count"}

      for query <- [
            %{select: ["id", count], group_by: ["id"], order_by: [["email", "desc"]]},
            %{select: ["id"], filter: ["eq", "name", "email"]},
            %{select: ["id"], filter: ["in", "name", ["field", "email"]]}
          ] do
        domain = domain() |> with_query(:ctes, query) |> mark(:hidden)
        assert {:ok, _} = Selecto.configure(domain, :mock_connection)
      end
    end
  end

  # A name in an expression is refused with another exception than a name by itself.
  defp refusal(run) do
    run.()
    "no refusal"
  rescue
    error in [ArgumentError, RuntimeError] -> Exception.message(error)
  end
end
