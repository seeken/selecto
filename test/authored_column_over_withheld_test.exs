defmodule Selecto.AuthoredColumnOverWithheldTest do
  use ExUnit.Case, async: false

  defmodule Dialect do
    # A literal needs no cast here.
    def render_computed_value(%{operation: :cast, expression: expression}, _query),
      do: {:ok, expression}

    def render_computed_value(%{operation: :divide, expression: [left, right]}, _query),
      do: {:ok, ["(", left, " / ", right, ")"]}
  end

  defmodule Adapter do
    @behaviour Selecto.DB.Adapter

    def name, do: :sqlite
    def dialect, do: Selecto.AuthoredColumnOverWithheldTest.Dialect
    defdelegate connect(connection), to: SelectoDBSQLite.Adapter
    defdelegate placeholder(index), to: SelectoDBSQLite.Adapter
    defdelegate quote_identifier(name), to: SelectoDBSQLite.Adapter
    defdelegate supports?(feature), to: SelectoDBSQLite.Adapter

    def execute(db, sql, params, opts) do
      params = Enum.map(params, &if(is_boolean(&1), do: if(&1, do: 1, else: 0), else: &1))
      SelectoDBSQLite.Adapter.execute(db, sql, params, opts)
    end
  end

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE aw_people(id INTEGER PRIMARY KEY,name TEXT,ssn TEXT,boss_id INTEGER)",
          "CREATE TABLE aw_items(id INTEGER PRIMARY KEY,title TEXT,pay INTEGER,owner_id INTEGER)",
          "INSERT INTO aw_people VALUES(1,'Ann','111-22-3333',2),(2,'Bob','444-55-6666',NULL)",
          "INSERT INTO aw_items VALUES(1,'one',10,1),(2,'two',20,2)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  @mask %{
    type: :string,
    computed: %{
      kind: :expression,
      expression: [
        "case",
        [["eq", "ssn", "111-22-3333"], ["literal", "XXX-XX-3333", "string"]],
        ["else", ["literal", "XXX-XX-6666", "string"]]
      ]
    }
  }
  @masked ["XXX-XX-3333", "XXX-XX-6666"]

  # The three places that withhold a schema's column.
  @withhold [
    top: &__MODULE__.top/1,
    relation: &__MODULE__.relation/1,
    column: &__MODULE__.column/1
  ]

  def top(domain),
    do: Map.put(domain, :redact_fields, ["pay", "owner_id", "owner.ssn", "owner.boss.ssn"])

  def relation(domain) do
    domain
    |> put_in([:source, :redact_fields], [:pay, :owner_id])
    |> put_in([:schemas, :people, :redact_fields], [:ssn])
  end

  def column(domain) do
    domain
    |> put_in([:source, :columns, :pay, :redacted], true)
    |> put_in([:source, :columns, :owner_id, :redacted], true)
    |> put_in([:schemas, :people, :columns, :ssn, :redacted], true)
  end

  test "a computed column masks a withheld column of its relation", %{db: db} do
    domain = domain() |> computed(:people, "masked", @mask)

    for {_place, withhold} <- @withhold, mode <- [[], [mode: :strict]] do
      query = domain |> withhold.() |> configure(db, mode)
      assert_reads(query, "owner.masked", @masked)
      refute_readable(query, "owner.ssn")
    end
  end

  test "computed columns of the root, predicates and chains read what they name", %{db: db} do
    pay = ["field", "pay"]

    domain =
      domain()
      |> computed(:source, "double", value(:integer, ["add", pay, pay]))
      |> computed(:source, "more", value(:integer, ["add", ["field", "double"], pay]))
      |> computed(:source, "dear", predicate(["gt", "pay", 15]))
      |> computed(:source, "banded", value(:string, band(["eq", "dear", true])))
      |> computed(
        :source,
        "reach",
        value(:string, ["coalesce", ["field", "owner.ssn"], text("-")])
      )
      |> computed(:source, "known", predicate(["exists", "owner", ["eq", "ssn", "111-22-3333"]]))

    for {_place, withhold} <- @withhold do
      query = domain |> withhold.() |> configure(db)
      assert_reads(query, "double", [20, 40])
      assert_reads(query, "more", [30, 60])
      assert_reads(query, "dear", [0, 1])
      assert_reads(query, "banded", ["low", "high"])
      assert_reads(query, "reach", ["111-22-3333", "444-55-6666"])
      assert_reads(query, "known", [1, 0])
      refute_readable(query, "pay")
      refute_readable(query, "owner.ssn")
    end
  end

  test "a custom column reads it in every form of its definition", %{db: db} do
    for {spec, values} <- [
          {%{field: "pay"}, [10, 20]},
          {%{field: :pay}, [10, 20]},
          {%{select: "selecto_root.pay"}, [10, 20]},
          {%{select: "abs(selecto_root.pay)"}, [10, 20]},
          {%{select: {:field, "pay"}}, [10, 20]},
          {%{select: {:field, :pay}}, [10, 20]},
          {%{select: {:abs, "pay"}}, [10, 20]},
          {%{select: {:coalesce, ["pay", {:literal, 0}]}}, [10, 20]},
          {%{select: {:upper, "owner.ssn"}}, ["111-22-3333", "444-55-6666"]},
          {%{select: {:computed_value, ["add", ["field", "pay"], ["field", "pay"]]}}, [20, 40]}
        ],
        {_place, withhold} <- @withhold do
      domain = Map.put(domain(), :custom_columns, %{"nick" => Map.put(spec, :name, "Nick")})
      query = domain |> withhold.() |> configure(db)
      assert_reads(query, "nick", values)
      refute_readable(query, "pay")
    end
  end

  test "a join's custom column answers by its own name alone", %{db: db} do
    for spec <- [%{field: "ssn"}, %{select: {:lower, "owner.ssn"}}],
        {_place, withhold} <- @withhold do
      columns = %{"tax_no" => Map.put(spec, :name, "Tax number")}
      query = put_in(domain(), [:joins, :owner, :custom_columns], columns)
      query = query |> withhold.() |> configure(db)

      assert_reads(query, "tax_no", ["111-22-3333", "444-55-6666"])
      refute_readable(query, "owner.ssn")
      refute "owner.ssn" in Map.keys(Selecto.available_fields(query))
    end
  end

  test "a join's custom column may take the name of the withheld column it masks", %{db: db} do
    columns = %{
      "ssn" => %{name: "Number", select: {:lower, "owner.ssn"}},
      "low" => %{name: "Name", select: {:lower, "owner.name"}}
    }

    for {_place, withhold} <- @withhold do
      query = put_in(domain(), [:joins, :owner, :custom_columns], columns)
      query = query |> withhold.() |> configure(db)

      assert_reads(query, "ssn", ["111-22-3333", "444-55-6666"])
      assert_reads(query, "low", ["ann", "bob"])
      refute_readable(query, "owner.ssn")
      refute_readable(query, "owner.low")
      refute "owner.ssn" in Map.keys(Selecto.available_fields(query))
    end
  end

  test "an association aggregate sums a withheld column of its target", %{db: db} do
    items = %{
      source_table: "aw_items",
      primary_key: :id,
      fields: [:id, :pay, :owner_id],
      redact_fields: [:pay],
      columns: %{id: integer(), pay: integer(), owner_id: integer()},
      associations: %{}
    }

    total = %{
      type: :integer,
      computed: %{
        kind: :association_aggregate,
        association: "items",
        function: "sum",
        field: "pay",
        where: ["gt", "pay", 5]
      }
    }

    domain =
      %{
        name: "people",
        source:
          put_in(
            people(),
            [:associations, :items],
            %{queryable: :items, field: :items, owner_key: :id, related_key: :owner_id} |> many()
          ),
        schemas: %{items: items, people: people()},
        joins: %{}
      }
      |> computed(:source, "total", total)

    assert_reads(configure(domain, db), "total", [10, 20])
  end

  test "an aggregate and a ratio measure that the domain declares show their value", %{db: db} do
    sum = &%{field: &1, function: :sum}

    domain =
      domain()
      |> Map.put(:ratio_measures, %{
        "mean_pay" => %{label: "Mean pay", numerator: sum.("pay"), denominator: sum.("id")},
        "by_boss" => %{label: "By boss", numerator: sum.("pay"), denominator: sum.("owner.level")}
      })
      |> put_in([:schemas, :people, :columns, :level], integer())
      |> update_in([:schemas, :people, :fields], &(&1 ++ [:level]))
      |> Map.put(:custom_columns, %{
        "payroll" => %{name: "Payroll", type: :integer, select: {:sum, "pay"}}
      })

    :ok = Exqlite.Sqlite3.execute(db, "ALTER TABLE aw_people ADD COLUMN level INTEGER DEFAULT 5")

    hidden = fn domain ->
      domain
      |> top()
      |> Map.update!(:redact_fields, &(&1 ++ ["owner.level"]))
      |> put_in([:source, :columns, :pay, :hidden], true)
    end

    for withhold <- [& &1, hidden, &relation/1, &column/1],
        opts <- [[], [mode: :strict]] do
      query = domain |> withhold.() |> configure(db, opts)
      selectors = ["payroll", {:ratio_of_sums, "mean_pay"}, {:ratio_of_sums, "by_boss"}]

      assert query |> Selecto.select(selectors) |> rows() == [[30, 10, 3]]
    end

    for {_place, withhold} <- @withhold,
        function <- [:sum, :avg, :min, :max, :count, :count_distinct] do
      query = domain |> withhold.() |> configure(db)

      assert_raise ArgumentError, ~r/'pay' not found/, fn ->
        Selecto.select(query, [{function, "pay"}])
      end
    end
  end

  test "a display that falls back to a withheld key shows it, as its author asks", %{db: db} do
    :ok = Exqlite.Sqlite3.execute(db, "INSERT INTO aw_items VALUES(3,'lost',30,99)")
    star = %{type: :star_dimension, display_field: :name, display_fallback: :dimension_key}

    for {_place, withhold} <- @withhold do
      query = domain() |> put_in([:joins, :owner], star) |> withhold.() |> configure(db)
      assert_reads(query, "owner_display", ["Ann", "Bob", 99])
      refute_readable(query, "owner_id")
    end
  end

  test "joins that share a name each read their own relation", %{db: db} do
    domain =
      domain()
      |> put_in([:source, :associations, :boss], one(:people, :boss, :owner_id))
      |> put_in([:joins], %{
        owner: %{type: :left, joins: %{boss: %{type: :left}}},
        boss: %{type: :left}
      })
      |> computed(:people, "masked", @mask)
      |> relation()

    query = configure(domain, db)
    assert_reads(query, "boss.masked", @masked)
    assert_reads(query, "owner.boss.masked", ["XXX-XX-6666", "XXX-XX-6666"])
    refute_readable(query, "owner.boss.ssn")
  end

  test "a strict query still knows whose rows such a column reads", %{db: db} do
    nick = %{
      "nick" => %{name: "Nick", select: {:abs, "pay"}},
      "payroll" => %{name: "Payroll", select: {:sum, "pay"}}
    }

    domain =
      domain()
      |> put_in([:source, :associations, :peers], one(:people, :peers, :owner_id) |> many())
      |> put_in([:joins, :peers], %{type: :left, custom_columns: nick})

    for {withheld?, domain} <- [{false, domain}, {true, relation(domain)}],
        {column, selector} <- [{"nick", {:sum, "nick"}}, {"payroll", "payroll"}] do
      query =
        domain
        |> configure(db, mode: :strict)
        |> Selecto.select([selector])
        |> Selecto.filter({"peers.name", "Ann"})

      error = assert_raise Selecto.Error, fn -> Selecto.execute(query) end
      assert error.code == :fanout_aggregate_refused
      assert error.message =~ "can duplicate the rows"
      if withheld?, do: assert(error.message =~ "(#{column})")
      if withheld?, do: refute(error.message =~ "pay)")
    end
  end

  test "a definition that names no column is refused without the withheld names", %{db: db} do
    query =
      domain()
      |> Map.put(:custom_columns, %{"nick" => %{name: "Nick", select: {:abs, "pays"}}})
      |> relation()
      |> configure(db)
      |> Selecto.select(["nick"])

    message =
      try do
        {:error, error} = Selecto.execute(query)
        inspect(error)
      rescue
        error -> Exception.message(error)
      end

    assert message =~ "'pays' not found"
    refute message =~ ~s("pay") or message =~ "ssn" or message =~ "owner_id"
  end

  # The column works wherever a query takes a field.
  defp assert_reads(query, name, values) do
    ids = Enum.to_list(1..length(values))
    base = query |> Selecto.select(["id"]) |> Selecto.order_by(["id"])
    {id, value} = ids |> Enum.zip(values) |> Enum.max_by(&elem(&1, 1))

    assert rows(Selecto.select(base, [name])) == Enum.zip_with(ids, values, &[&1, &2])
    assert [id] in rows(Selecto.filter(base, {name, if(value == 1, do: true, else: value)}))

    assert length(rows(Selecto.order_by(Selecto.select(query, ["id"]), [{:desc, name}]))) ==
             length(ids)

    assert Enum.any?(
             Map.keys(Selecto.available_fields(query)),
             &String.ends_with?(&1, List.last(String.split(name, ".")))
           ) or
             Map.has_key?(query.domain[:custom_columns] || %{}, name)

    grouped = query |> Selecto.select([name, {:count}]) |> Selecto.group_by([name])

    assert Enum.sort(rows(grouped)) ==
             values |> Enum.frequencies() |> Enum.map(&Tuple.to_list/1) |> Enum.sort()
  end

  defp refute_readable(query, name) do
    rows = Selecto.select(query, ["id"])

    for {place, build} <- [
          select: fn -> Selecto.select(query, [name]) end,
          filter: fn -> Selecto.filter(rows, {name, "x"}) end,
          order: fn -> Selecto.order_by(rows, [{:desc, name}]) end,
          group: fn -> query |> Selecto.select([{:count}]) |> Selecto.group_by([name]) end,
          aggregate: fn -> Selecto.select(query, [{:field, {:max, name}, "n"}]) end,
          computed: fn ->
            Selecto.select(query, [{:field, {:computed_value, ["field", name]}, "n"}])
          end
        ] do
      message =
        try do
          case Selecto.execute(build.()) do
            {:ok, {rows, _, _}} -> flunk("#{place} by #{name} returned #{inspect(rows)}")
            {:error, error} -> Exception.message(error)
          end
        rescue
          error in [ExUnit.AssertionError] -> reraise error, __STACKTRACE__
          error -> Exception.message(error)
        end

      field = name |> String.split(".") |> List.last()
      assert message =~ ~r/'([a-z]+\.)*#{field}' not found/, "#{place}: #{message}"
    end
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  defp configure(domain, db, opts \\ []),
    do: Selecto.configure!(domain, db, [adapter: Adapter] ++ opts)

  defp computed(domain, :source, name, column), do: add(domain, [:source], name, column)
  defp computed(domain, key, name, column), do: add(domain, [:schemas, key], name, column)

  defp add(domain, path, name, column) do
    domain
    |> put_in(path ++ [:columns, name], column)
    |> update_in(path ++ [:fields], &(&1 ++ [name]))
  end

  defp value(type, expression),
    do: %{type: type, computed: %{kind: :expression, expression: expression}}

  defp predicate(expression),
    do: %{type: :boolean, computed: %{kind: :predicate, expression: expression}}

  defp band(condition), do: ["case", [condition, text("high")], ["else", text("low")]]
  defp text(value), do: ["literal", value, "string"]
  defp integer, do: %{type: :integer}

  defp domain do
    %{
      name: "items",
      source: %{
        source_table: "aw_items",
        primary_key: :id,
        fields: [:id, :title, :pay, :owner_id],
        redact_fields: [],
        columns: %{
          id: integer(),
          title: %{type: :string},
          pay: integer(),
          owner_id: integer()
        },
        associations: %{owner: one(:people, :owner, :owner_id)}
      },
      schemas: %{people: people()},
      joins: %{owner: %{type: :left}}
    }
  end

  defp people do
    %{
      source_table: "aw_people",
      primary_key: :id,
      fields: [:id, :name, :ssn, :boss_id],
      redact_fields: [],
      columns: %{
        id: integer(),
        name: %{type: :string},
        ssn: %{type: :string},
        boss_id: integer()
      },
      associations: %{boss: one(:people, :boss, :boss_id)}
    }
  end

  defp one(schema, field, key),
    do: %{queryable: schema, field: field, owner_key: key, related_key: :id, cardinality: :one}

  defp many(association), do: Map.put(association, :cardinality, :many)
end
