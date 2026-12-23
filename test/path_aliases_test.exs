defmodule Selecto.PathAliasesTest do
  use ExUnit.Case, async: true

  import Selecto.Expr, only: [as: 2, coalesce: 1, field: 1, lit: 1]

  alias Selecto.Config.Overlay
  alias Selecto.Domain
  alias Selecto.DomainValidator.ValidationError
  alias SelectoDBSQLite.Adapter

  # The cases hold for every runtime. "set" replaces members of the domain.
  @cases "fixtures/path_aliases.json"
         |> Path.expand(__DIR__)
         |> File.read!()
         |> Jason.decode!()

  @alias "manager"
  @path "assignee.manager"

  defp contract(set \\ %{}) do
    Enum.reduce(set, @cases["domain"], fn {path, value}, domain ->
      put(domain, String.split(path, "/"), value)
    end)
  end

  defp put(map, [last], nil), do: Map.delete(map, last)
  defp put(map, [last], value), do: Map.put(map, last, value)

  defp put(map, [step | rest], value),
    do: Map.put(map, step, put(Map.get(map, step) || %{}, rest, value))

  # The same domain as an Elixir author writes it.
  defp domain(changes \\ %{}) do
    people = %{
      source_table: "people",
      primary_key: :id,
      tenant_field: nil,
      fields: [:id, :name, :manager_id, :data, :tags, :hired],
      redact_fields: [],
      columns: %{
        id: %{type: :integer},
        name: %{type: :string},
        manager_id: %{type: :integer},
        data: %{type: :jsonb},
        tags: %{type: {:array, :string}},
        hired: %{type: :date}
      },
      associations: %{
        manager: %{queryable: :people, field: :manager, owner_key: :manager_id, related_key: :id}
      }
    }

    Map.merge(
      %{
        name: "Tickets",
        source: %{
          source_table: "tickets",
          primary_key: :id,
          fields: [:id, :assignee_id],
          redact_fields: [],
          columns: %{id: %{type: :integer}, assignee_id: %{type: :integer}},
          associations: %{
            assignee: %{
              queryable: :people,
              field: :assignee,
              owner_key: :assignee_id,
              related_key: :id
            }
          }
        },
        schemas: %{people: people},
        joins: %{
          assignee: %{
            name: "Assignee",
            type: :left,
            joins: %{manager: %{name: "Manager", type: :left}}
          }
        },
        path_aliases: %{manager: "assignee.manager"}
      },
      changes
    )
  end

  # Related-row filters number their relations.
  defp sql(query) do
    {sql, params} = Selecto.to_sql(query)
    {String.replace(sql, ~r/selecto_rr_\d+/, "selecto_rr"), params}
  end

  defp query(domain \\ domain(), adapter \\ SelectoDBPostgreSQL.Adapter),
    do: Selecto.configure!(domain, [], adapter: adapter)

  # The people of the domain, as a query of their own.
  defp peers(outer, domain \\ domain()) do
    people = %{name: "People", source: domain.schemas.people, schemas: domain.schemas, joins: %{}}

    people
    |> Selecto.configure!(outer.connection, adapter: Adapter)
    |> Selecto.select("id")
  end

  defp database(domain) do
    {:ok, db} = Adapter.connect(database: ":memory:")

    for statement <- [
          "CREATE TABLE tickets (id INTEGER PRIMARY KEY, assignee_id INTEGER)",
          "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, manager_id INTEGER, data TEXT, tags TEXT)",
          "INSERT INTO people (id, name, manager_id) VALUES (1,'Ann',NULL),(2,'Bo',1),(3,'Cy',2)",
          "INSERT INTO tickets VALUES (1,2),(2,3),(3,1)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    Selecto.configure!(domain, db, adapter: Adapter)
  end

  defp reasons(domain) do
    [checked, unchecked] =
      for opts <- [[], [validate: false]] do
        error =
          assert_raise ValidationError, fn ->
            Selecto.Configuration.configure(domain, [], [adapter: Adapter] ++ opts)
          end

        assert {:error, %{code: :invalid_domain}} =
                 Selecto.configure(domain, [], [adapter: Adapter] ++ opts)

        for %{reason: reason} <- error.errors, do: reason
      end

    assert unchecked -- checked == []
    unchecked
  end

  describe "an alias that could mean something else refuses the domain:" do
    test "the domain of the cases loads" do
      assert {:ok, domain} = Domain.load_json(Jason.encode!(contract()))
      assert Domain.path_aliases(domain) == %{@alias => @path}
    end

    for %{"name" => name, "reason" => reason, "set" => set} <- @cases["refused"] do
      @set set
      @reason String.to_atom(reason)

      test "#{name}" do
        assert @reason in Enum.map(Selecto.PathAliases.errors(contract(@set)), & &1.reason)
        assert {:error, diagnostics} = Domain.validate_json(contract(@set))
        assert @reason in Enum.map(diagnostics.errors, &Map.get(&1, :reason))

        assert {:error, %{code: :invalid_domain}} =
                 Domain.load_json(Jason.encode!(contract(@set)))
      end
    end

    for %{"name" => name, "set" => set} <- @cases["accepted"] do
      @set set
      test "but not #{name}" do
        assert Selecto.PathAliases.errors(contract(@set)) == []
        assert {:ok, _domain} = Domain.load_json(Jason.encode!(contract(@set)))
      end
    end

    test "nor by its native spelling, whatever validate: says" do
      for {changes, reason} <- [
            {%{path_aliases: %{assignee: @path}}, :path_alias_ambiguous},
            {%{path_aliases: %{manager: [:assignee, :manager]}}, :invalid_path_alias},
            {%{path_aliases: %{:manager => @path, "manager" => @path}}, :invalid_path_alias},
            {%{path_aliases: %{boss: :assignee}}, :path_alias_not_found},
            {%{query_members: %{ctes: %{manager: %{}}}}, :path_alias_ambiguous},
            {%{required_filters: [{"manager.name", "Ann"}]}, :path_alias_in_declaration},
            {%{required_filters: [{:or, [{:"manager.name", "Ann"}, {"id", 1}]}]},
             :path_alias_in_declaration},
            {%{required_filters: [{{:upper, "manager.name"}, "ANN"}]},
             :path_alias_in_declaration},
            {%{required_filters: [{"id", {:ref, "manager.id"}}]}, :path_alias_in_declaration},
            {%{required_filters: [{:related_exists, "manager"}]}, :path_alias_in_declaration},
            {%{required_order_by: [{"manager.name", :asc}]}, :path_alias_in_declaration},
            {%{custom_columns: %{"loud" => %{name: "Loud", select: {:upper, "manager.name"}}}},
             :path_alias_in_declaration}
          ] do
        assert reason in reasons(domain(changes)), inspect(changes)
      end
    end

    test "but a value may read like one" do
      for filter <- [
            {"assignee.name", "manager.name"},
            {:id, {:in, ["manager.name"]}},
            {"assignee.name", {:like, "manager.name"}},
            {:not, {"assignee.name", {:literal, "manager.name"}}}
          ] do
        assert Selecto.PathAliases.errors(domain(%{required_filters: [filter]})) == []
      end
    end
  end

  describe "an alias is the full path under another name" do
    test "in what a query reads and returns" do
      for spell <- [& &1, &String.to_atom/1] do
        [short, full] =
          for path <- [@alias, @path] do
            name = spell.("#{path}.name")

            domain()
            |> database()
            |> Selecto.select(["id", name, as(coalesce([name, lit("-")]), "either")])
            |> Selecto.filter({:or, [{name, "Ann"}, {:not, {"#{path}.name", nil}}]})
            |> Selecto.order_by({name, :desc})
          end

        assert Selecto.to_sql(short) == Selecto.to_sql(full)
        assert {:ok, {rows, columns, _aliases}} = Selecto.execute(short)
        assert Enum.map(rows, &Enum.to_list/1) == [[2, "Bo", "Bo"], [1, "Ann", "Ann"]]
        assert Enum.at(columns, 1) =~ "name"
        assert {:ok, {^rows, ^columns, _aliases}} = Selecto.execute(full)
      end
    end

    @places [
      group: quote(do: &Selecto.group_by(&1, [&2 <> ".name"])),
      rollup: quote(do: &Selecto.group_by(&1, Selecto.Expr.rollup([&2 <> ".name"]))),
      replaced: quote(do: &Selecto.replace_select(&1, [&2 <> ".name"])),
      function: quote(do: &Selecto.select(&1, Selecto.Expr.sum(&2 <> ".id"))),
      nested_function:
        quote(do: &Selecto.select(&1, {:lower, {:concat, [&2 <> ".name", {:literal, "!"}]}})),
      filtered_aggregate:
        quote(
          do: &Selecto.select(&1, {:func, "SUM", [&2 <> ".id"], filter: [{&2 <> ".name", "Ann"}]})
        ),
      filtered_count: quote(do: &Selecto.select(&1, {:count, "*", {&2 <> ".name", "Ann"}})),
      statistic: quote(do: &Selecto.select(&1, {:median, &2 <> ".id"})),
      bivariate:
        quote(do: &Selecto.select(&1, {:corr, &2 <> ".id", "id", filter: [{&2 <> ".id", 1}]})),
      date_trunc: quote(do: &Selecto.select(&1, {:date_trunc, "year", &2 <> ".hired"})),
      computed:
        quote(
          do:
            &Selecto.select(
              &1,
              {:computed_value,
               [
                 "case",
                 [
                   [
                     "and",
                     ["eq", &2 <> ".name", ["field", "assignee.name"]],
                     ["not", ["in", &2 <> ".id", [1]]]
                   ],
                   ["field", &2 <> ".name"]
                 ],
                 ["else", ["literal", "none", "string"]]
               ]}
            )
        ),
      arithmetic: quote(do: &Selecto.select(&1, Selecto.Expr.add(&2 <> ".id", 1))),
      case:
        quote(
          do:
            &Selecto.select(
              &1,
              {:case, [{{&2 <> ".name", "Ann"}, {:literal, "x"}}], {:upper, &2 <> ".name"}}
            )
        ),
      case_select: quote(do: &Selecto.case_select(&1, &2 <> ".name", [{"Ann", "x"}], as: "c")),
      case_when_select:
        quote(do: &Selecto.case_when_select(&1, [{[{&2 <> ".name", "Ann"}], "x"}], as: "c")),
      iif:
        quote(
          do:
            &Selecto.select(
              &1,
              {:iif, {&2 <> ".id", :>, &2 <> ".manager_id"}, &2 <> ".id", {:literal, 0}}
            )
        ),
      window_function:
        quote(
          do:
            &Selecto.window_function(&1, :sum, [&2 <> ".id"],
              over: [partition_by: [&2 <> ".name"], order_by: [{&2 <> ".id", :desc}]],
              as: "total"
            )
        ),
      window:
        quote(
          do:
            &Selecto.select(
              &1,
              {:window, {:lag, &2 <> ".id"},
               over: [partition_by: [&2 <> ".name"], order_by: [&2 <> ".id"]]}
            )
        ),
      compared: quote(do: &Selecto.filter(&1, {"id", {:gt, {:ref, &2 <> ".id"}}})),
      portable_filter:
        quote(do: &Selecto.filter(&1, ["or", [["eq", &2 <> ".id", 1], ["is_null", &2 <> ".id"]]])),
      named_window:
        quote(
          do:
            &(&1
              |> Selecto.window("w", order_by: [&2 <> ".id"])
              |> Selecto.window_function(:rank, [], over: "w", as: "place"))
        ),
      exists: quote(do: &Selecto.filter(&1, Selecto.Expr.related_exists(&2))),
      exists_condition:
        quote(
          do: &Selecto.filter(&1, Selecto.Expr.related_exists(&2 <> ".manager", {"name", "Ann"}))
        ),
      array_filter: quote(do: &Selecto.filter(&1, {:array_contains, &2 <> ".tags", ["x"]})),
      array_select:
        quote(do: &Selecto.array_select(&1, {:array_agg, &2 <> ".name", as: "names"})),
      json_select:
        quote(do: &Selecto.json_select(&1, {:json_extract_text, &2 <> ".data", "$.k", as: "k"})),
      json_filter:
        quote(do: &Selecto.json_filter(&1, {:json_contains, &2 <> ".data", %{"k" => 1}})),
      json_order:
        quote(do: &Selecto.json_order_by(&1, {:json_extract_text, &2 <> ".data", "$.k", :desc}))
    ]

    for {place, build} <- @places do
      test "in #{place}" do
        build = unquote(build)
        base = Selecto.select(query(), "id")
        full = build.(base, @path)
        short = build.(base, @alias)

        assert sql(short) == sql(full)
        assert sql(full) != sql(base)
      end
    end

    test "in the text and ranks of a search" do
      [short, full] =
        for path <- [@alias, @path] do
          query()
          |> Selecto.select("id")
          |> Selecto.text_search_rank(["#{path}.name"], query: "ann", as: "score")
        end

      assert short.set == full.set
    end

    test "in a shape" do
      [short, full] =
        for path <- [@alias, @path] do
          Selecto.select_shape(query(), ["id", {"#{path}.name"}, {:lower, "#{path}.name"}])
        end

      assert short.set == full.set
      assert short.set.selected == ["id", {:lower, "assignee.manager.name"}]
    end

    test "in the filters that a host adds" do
      [short, full] =
        for path <- [@alias, @path] do
          query()
          |> Selecto.select("id")
          |> Selecto.Tenant.host_filter({"#{path}.id", 1})
        end

      assert short.set == full.set
    end

    test "in a row set of JSON" do
      [short, full] =
        for path <- [@alias, @path] do
          domain()
          |> query(Adapter)
          |> Selecto.json_rowset("#{path}.data", as: "items")
          |> Selecto.select(["id", "#{path}.id", "items.value"])
          |> Selecto.to_sql()
        end

      assert short == full
      assert {sql, _params} = full
      assert sql =~ ~r/JSON_EACH\("?manager"?\."?data"?\)/i
    end

    test "in a nested query, which names the query around it" do
      [short, full] =
        for path <- [@alias, @path] do
          outer = database(domain())
          peers = outer |> peers() |> Selecto.filter({"name", {:ref, "#{path}.name"}})

          outer
          |> Selecto.select(["id", "#{path}.id"])
          |> Selecto.filter({"assignee_id", {:subquery, :in, peers}})
        end

      assert Selecto.to_sql(full) |> elem(0) =~ ~r/= "?manager"?\."?name"?/
      assert {:ok, _result} = Selecto.execute(full)
      assert Selecto.to_sql(short) == Selecto.to_sql(full)
    end

    test "but not past the redaction of the query around it" do
      outer = query(domain(%{redact_fields: ["assignee.manager.name"]}), Adapter)

      for path <- [@alias, @path] do
        peers = outer |> peers() |> Selecto.filter({"name", {:ref, "#{path}.name"}})

        assert_raise ArgumentError, ~r/not found/, fn ->
          Selecto.filter(outer, {"assignee_id", {:subquery, :in, peers}})
        end
      end
    end

    test "but the text of a value stays" do
      query =
        query()
        |> Selecto.select({:field, {:literal, "manager.name"}, "manager.name"})
        |> Selecto.filter({"assignee.name", "manager.name"})
        |> Selecto.filter({"assignee.name", {:in, ["manager.name"]}})

      {sql, params} = Selecto.to_sql(query)
      assert Enum.count(params, &(List.wrap(&1) == ["manager.name"])) >= 2
      refute sql =~ @path
    end

    test "and nothing more" do
      for name <- [@alias, "Manager.name", "managers.name", "manager.", "manager.nothing"] do
        assert_raise ArgumentError, fn -> Selecto.select(query(), name) end
      end

      assert_raise ArgumentError, fn -> Selecto.group_by(query(), [field(@alias)]) end
      assert Selecto.field(query(), "boss.name") == nil
    end

    test "for a path that goes on from it" do
      domain =
        domain(%{path_aliases: %{"boss" => @path}})
        |> put_in([:joins, :assignee, :joins, :manager, :joins], %{
          manager: %{name: "Director", type: :left}
        })

      query = Selecto.select(query(domain), "boss.manager.name")
      assert query.set.selected == ["assignee.manager.manager.name"]
    end

    test "that a source of the query cannot take" do
      other = Selecto.select(query(), "id")

      for source <- [
            &Selecto.with_cte(&1, "Manager", fn -> other end),
            &Selecto.with_values(&1, [[1]], columns: ["id"], as: "manager"),
            &Selecto.lateral_join(&1, :left, fn _query -> other end, "manager"),
            &Selecto.join_subquery(&1, :MANAGER, other, on: [%{left: "id", right: "id"}]),
            &Selecto.unnest(&1, "assignee.tags", as: "manager")
          ] do
        assert_raise ArgumentError, ~r/conflicts with a path alias/, fn -> source.(query()) end
      end
    end

    test "until a retarget, whose names are those of the target" do
      context = Selecto.filter(query(), {"manager.name", "Ann"})
      target = Selecto.retarget(context, "assignee")

      assert Selecto.path_aliases(target) == %{}
      assert Selecto.select(target, "manager.name").set.selected == ["manager.name"]

      assert Selecto.to_sql(Selecto.select(Selecto.retarget(context, @alias), "name")) ==
               Selecto.to_sql(Selecto.select(Selecto.retarget(context, @path), "name"))
    end
  end

  test "an alias keeps the limits of its path" do
    query = query(domain(%{redact_fields: ["assignee.manager.name"]}))

    for use <- [
          &Selecto.select(query, &1),
          &Selecto.select(query, {:lower, &1}),
          &Selecto.filter(query, {&1, "Ann"}),
          &Selecto.filter(query, {"id", {:ref, &1}}),
          &Selecto.order_by(query, &1),
          &Selecto.group_by(query, &1)
        ] do
      [short, full] =
        for name <- ["manager.name", "assignee.manager.name"],
            do: Exception.message(assert_raise(ArgumentError, fn -> use.(name) end))

      assert short == full
    end
  end

  describe "loading" do
    test "gives the aliases and the full path of a name" do
      query = query()
      assert Selecto.path_aliases(query) == %{@alias => @path}
      assert Domain.path_aliases(domain()) == %{@alias => @path}

      for {name, path} <- [
            {"manager.name", "assignee.manager.name"},
            {:"manager.name", "assignee.manager.name"},
            {"manager.manager.name", "assignee.manager.manager.name"},
            {"id", "id"},
            {"assignee.name", "assignee.name"},
            {"manager", "manager"},
            {"managers.name", "managers.name"}
          ] do
        assert Selecto.full_path(query, name) == path
        assert Domain.full_path(domain(), name) == path
      end

      assert Selecto.path_aliases(query(Map.delete(domain(), :path_aliases))) == %{}
    end

    test "keeps them in what is made from a domain" do
      {:ok, normalized, diagnostics} = Domain.normalize(domain())
      assert diagnostics.unknown_sections == []

      for projection <- [:query, :ui, :api, :query_contract],
          do: assert(Domain.project(normalized, projection).path_aliases)

      {:ok, plain, _diagnostics} = Domain.normalize(Map.delete(domain(), :path_aliases))
      refute is_map_key(Domain.project(plain, :query_contract), :path_aliases)
    end

    test "lists no field a second time under an alias" do
      # A schema may have the alias's name where only its path reads it.
      domain =
        domain()
        |> put_in([:schemas, :manager], domain().schemas.people)
        |> put_in([:schemas, :manager, :associations], %{})
        |> put_in([:schemas, :people, :associations, :manager, :queryable], :manager)

      assert Selecto.PathAliases.errors(domain) == []
      {:ok, contract, _diagnostics} = Domain.query_contract(domain)
      ids = Enum.map(contract.fields, & &1.id)
      assert "assignee.manager.name" in ids
      refute Enum.any?(ids, &String.starts_with?(&1, "manager."))
    end

    defmodule AliasOverlay do
      @moduledoc false
      use Selecto.Config.OverlayDSL
      defpath_alias(:boss, "assignee.manager")
    end

    test "takes them from an overlay, and checks the domain with it" do
      merged = Overlay.merge(domain(), AliasOverlay.overlay())
      assert Selecto.path_aliases(query(merged)) == %{"manager" => @path, "boss" => @path}

      assert :path_alias_in_declaration in reasons(
               Overlay.merge(domain(), %{default_selected: ["manager.name"]})
             )

      assert {:ok, _composed, _diagnostics} =
               Domain.compose(domain(), [%{path_aliases: %{boss: @path}}])
    end
  end
end
