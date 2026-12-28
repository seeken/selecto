defmodule Selecto.JoinOnPathTest do
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  # Orders and invoices are a tenant's. Customers, regions and labels are everyone's.
  defp domain(on, joins \\ %{customer: %{type: :left, joins: %{region: %{type: :left}}}}) do
    label = %{
      type: :left,
      non_assoc: true,
      source: "labels",
      on: on,
      fields: %{
        "label.name" => %{
          colid: "label.name",
          name: "Label",
          field: "name",
          requires_join: :label,
          type: :string
        }
      }
    }

    %{
      name: "Orders",
      source:
        table("orders", [:id, :tenant_id, :customer_id, :secret], %{
          customer: edge(:customers, :customer_id, :id),
          invoice: edge(:invoices, :id, :order_id),
          label: edge(:labels, :id, :id)
        }),
      schemas: %{
        customers:
          table("customers", [:id, :region_id, :secret], %{
            region: edge(:regions, :region_id, :id)
          }),
        regions: table("regions", [:id, :code]),
        invoices: table("invoices", [:id, :tenant_id, :order_id, :label_id]),
        labels: table("labels", [:id, :name])
      },
      joins: Map.put(joins, :label, label)
    }
  end

  # Customers lead to the invoices of every tenant.
  defp leading(domain) do
    joins = %{customer: %{type: :left, joins: %{orders: %{type: :left}}}}
    orders = edge(:invoices, :id, :order_id)

    %{domain | joins: Map.merge(domain.joins, joins)}
    |> put_in([:schemas, :customers, :associations, :orders], orders)
  end

  defp table(name, fields, associations \\ %{}) do
    base = %{
      source_table: name,
      primary_key: :id,
      fields: fields,
      redact_fields: Enum.filter(fields, &(&1 == :secret)),
      columns:
        Map.new(fields, &{&1, %{type: if(&1 in [:name, :code], do: :string, else: :integer)}}),
      associations: associations
    }

    if :tenant_id in fields, do: Map.put(base, :tenant_field, :tenant_id), else: base
  end

  defp edge(queryable, owner, related),
    do: %{queryable: queryable, field: queryable, owner_key: owner, related_key: related}

  defp on(path), do: [%{left: path, right: "id"}]

  defp database do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(db) end)

    for sql <- [
          "CREATE TABLE orders(id INTEGER PRIMARY KEY, tenant_id INTEGER, customer_id INTEGER, secret INTEGER)",
          "CREATE TABLE customers(id INTEGER PRIMARY KEY, region_id INTEGER, secret INTEGER)",
          "CREATE TABLE regions(id INTEGER PRIMARY KEY, code TEXT)",
          "CREATE TABLE invoices(id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, label_id INTEGER)",
          "CREATE TABLE labels(id INTEGER PRIMARY KEY, name TEXT)",
          # Orders 1 and 3 are of two tenants and share customer 5.
          "INSERT INTO orders VALUES (1,7,5,50),(2,7,6,60),(3,8,5,60),(4,7,NULL,50)",
          "INSERT INTO customers VALUES (5,50,1),(6,60,2)",
          "INSERT INTO regions VALUES (50,'north'),(60,'south')",
          # Each tenant has an invoice that names an order of the other.
          "INSERT INTO invoices VALUES (10,7,1,50),(11,8,3,60),(12,8,1,60),(13,7,3,50)",
          "INSERT INTO labels VALUES (50,'fifty'),(60,'sixty')"
        ],
        do: {:ok, _} = Adapter.execute(db, sql, [], [])

    db
  end

  defp rows(query) do
    assert {:ok, {rows, _, _}} = query |> Selecto.order_by("id") |> Selecto.execute()
    rows
  end

  defp tenant(query, id),
    do: Selecto.with_tenant(query, %{tenant_id: id, tenant_field: "tenant_id"})

  defp refused(domain) do
    assert {:error, error} = Selecto.configure(domain, :mock_connection)
    assert {:error, _} = Selecto.configure(domain, :mock_connection, validate: false)
    Exception.message(error)
  end

  test "a path brings its joins before the one that names it, and stays LEFT" do
    query =
      domain(on("customer.region.id"))
      |> Selecto.configure!(database(), adapter: Adapter)
      |> Selecto.select(["id", "label.name"])

    assert rows(tenant(query, 7)) == [[1, "fifty"], [2, "sixty"], [4, nil]]
    assert rows(tenant(query, 8)) == [[3, "fifty"]]
    assert rows(query) == [[1, "fifty"], [2, "sixty"], [3, "fifty"], [4, nil]]

    {sql, []} = Selecto.to_sql(query)
    assert sql =~ ~r/left join customers .*left join regions .*left join labels/s
  end

  test "a path uses the alias that the domain gives its join" do
    {sql, []} =
      domain(on("customer.id"), %{customer: %{type: :left, alias: "buyer"}})
      |> Selecto.configure!(:mock_connection)
      |> Selecto.select(["label.name"])
      |> Selecto.to_sql()

    assert sql =~ ~r/left join customers buyer .*left join labels label on buyer.id = label.id/s
  end

  test "a path names a declared join and a column of its table" do
    assert refused(domain(on("customer.id"), %{})) =~ ~s(declare "customer" under `joins`)
    assert refused(domain(on("other.id"))) =~ ~s(declare "other")
    assert refused(domain(on("region.id"))) =~ ~s(declare "region")
    assert refused(domain(on("customer.other"))) =~ "names no column"
  end

  test "the author may name a hidden column, a query may not" do
    assert {:ok, query} = Selecto.configure(domain(on("customer.secret")), :mock_connection)

    # A query may change the join in another way.
    changed = query |> Selecto.join(:label, type: :inner) |> Selecto.select(["label.name"])

    assert elem(Selecto.to_sql(changed), 0) =~
             "inner join labels label on customer.secret = label.id"

    for join <- [:extra, :label] do
      assert_raise Selecto.Error, ~r/withholds/, fn ->
        Selecto.join(query, join, source: "labels", on: on("customer.secret") ++ on("id"))
      end
    end

    assert_raise Selecto.Error, ~r/all tenants share/, fn ->
      Selecto.join(query, :label, source: "invoices")
    end
  end

  test "a path never leads from a shared table to a tenant's" do
    assert refused(leading(domain(on("customer.orders.label_id")))) =~ "from shared table"
  end

  test "a join table on the path has to be described and not shared before a tenant's table" do
    base = domain(on("invoice.label_id"), %{invoice: %{type: :left}})

    through =
      put_in(base.source.associations.invoice, %{
        queryable: :invoices,
        field: :invoice,
        owner_key: :id,
        related_key: :id,
        through: %{table: "links", owner_key: :order_id, related_key: :invoice_id}
      })

    assert refused(through) =~ "links without a consistent table definition"

    links = table("links", [:id, :order_id, :invoice_id])
    assert refused(put_in(through, [:schemas, :links], links)) =~ "from shared table links"

    links = table("links", [:id, :tenant_id, :order_id, :invoice_id])

    assert {:ok, _} =
             Selecto.configure(put_in(through, [:schemas, :links], links), :mock_connection,
               validate: false
             )
  end

  test "only a table that all tenants share is joined on a path" do
    base = domain(on("invoice.label_id"), %{invoice: %{type: :left}})
    assert {:ok, _} = Selecto.configure(base, :mock_connection)

    for table <- ["invoices", "elsewhere"],
        do: assert(refused(put_in(base.joins.label.source, table)) =~ "all tenants share")

    # A column called like a tenant's says that the table may not be shared.
    labels = Map.delete(table("labels", [:id, :name, :tenant_id]), :tenant_field)
    assert refused(put_in(base.schemas.labels, labels)) =~ "all tenants share"
  end

  test "the `on` of an association's join repeats its key or is refused" do
    base = domain(on("customer.id"))
    with_on = &put_in(base.joins.customer[:on], &1)
    key = [%{left: "customer_id", right: "id"}]

    for on <- [
          on("customer.region.id"),
          on("id"),
          key ++ key,
          [%{left: "customer_id", right: "id", operator: ">"}],
          [%{left: "customer_id"}],
          "customer_id = id"
        ],
        do: assert(refused(with_on.(on)) =~ "may only repeat the key")

    # Said once more, the key is still the declared one.
    sql = fn domain ->
      domain
      |> Selecto.configure!(:mock_connection)
      |> Selecto.select(["customer.id"])
      |> Selecto.to_sql()
    end

    assert sql.(with_on.(key)) == sql.(base)
  end

  test "a JSON domain is held to the same" do
    v3_doc = fn on_map ->
      %{
        "schema_version" => 3,
        "name" => "orders",
        "source" => %{
          "source_table" => "orders",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "columns" => %{
            "id" => %{"type" => "integer"},
            "tenant_id" => %{"type" => "integer"},
            "customer_id" => %{"type" => "integer"}
          },
          "associations" => %{
            "customer" => %{
              "to" => "customers",
              "on" => on_map,
              "cardinality" => "one",
              "join" => "left"
            }
          }
        },
        "schemas" => %{
          "customers" => %{
            "source_table" => "customers",
            "primary_key" => "id",
            "rows" => "shared",
            "columns" => %{"id" => %{"type" => "integer"}}
          }
        }
      }
    end

    assert {:ok, _} =
             v3_doc.(%{"customer_id" => "id"}) |> Jason.encode!() |> Selecto.Domain.load_json()

    for bad_on <- [%{"region.id" => "id"}, %{"missing" => "id"}] do
      assert {:error, %Selecto.Error{code: :invalid_domain}} =
               v3_doc.(bad_on) |> Jason.encode!() |> Selecto.Domain.load_json()
    end

    assert {:error, %Selecto.Error{code: :invalid_domain}} =
             v3_doc.(%{"customer_id" => "id"})
             |> Map.put("joins", %{"customer" => %{"type" => "left"}})
             |> Jason.encode!()
             |> Selecto.Domain.load_json()
  end

  test "a query does not replace the key of an association" do
    query = Selecto.configure!(domain(on("customer.id")), :mock_connection)

    for join <- [
          &Selecto.join(query, :customer, on: &1),
          &Selecto.join_parameterize(query, :customer, "a", on: &1)
        ] do
      assert %Selecto{} = join.([%{left: :customer_id, right: :id}])
      assert_raise Selecto.Error, ~r/may only repeat the key/, fn -> join.(on("id")) end
    end
  end

  test "the paths of a declared query are checked on load" do
    base = domain(on("customer.id"))

    member = fn group, spec ->
      Map.put(base, :query_members, %{group => %{totals: spec}})
    end

    subquery = &member.(:subqueries, Map.merge(%{query: fn -> :unused end, type: :left}, &1))

    assert refused(subquery.(%{on: on("other.id")})) =~ ~s(declare "other")
    assert refused(subquery.(%{on: on("customer.other")})) =~ "names no column"
    assert refused(subquery.(%{options: [on: on("region.id")]})) =~ ~s(declare "region")

    assert refused(leading(subquery.(%{on: on("customer.orders.id")}))) =~ "from shared table"

    for group <- [:ctes, :values] do
      spec = %{query: fn -> :unused end, rows: [[1]], columns: ["id"]}
      assert refused(member.(group, Map.put(spec, :join, on: on("other.id")))) =~ "other"
    end

    # The root, the query itself, another declared query and a declared path.
    for on <- [on("selecto_root.id"), on("customer.region.id"), on("mine.id"), on("rates.id")] do
      rates = %{rates: %{query: fn -> :unused end, columns: ["id"]}}
      domain = put_in(subquery.(%{on: on, join_id: :mine}), [:query_members, :ctes], rates)

      assert {:ok, _} = Selecto.configure(domain, :mock_connection)
    end
  end

  test "a query joins on no hidden column" do
    db = database()
    outer = domain(on("customer.id"))
    query = outer |> Selecto.configure!(db, adapter: Adapter) |> tenant(7)

    labels =
      %{name: "Labels", source: outer.schemas.labels, schemas: %{}, joins: %{}}
      |> Selecto.configure!(db, adapter: Adapter)
      |> Selecto.select(["id", "name"])

    label = &Selecto.join(query, :extra, [source: "labels"] ++ &1)
    customer = &Selecto.join(query, :extra, [source: "customers"] ++ &1)
    both = &[%{left: "customer_id", right: "id"}, %{left: "id", right: &1, operator: "<"}]
    cte = &Selecto.with_cte(query, "names", fn -> labels end, columns: ["id", "name"], join: &1)

    hidden = [
      fn -> label.(on: on("secret")) end,
      fn -> label.(on: on(:secret)) end,
      fn -> label.(on: on("SECRET")) end,
      fn -> label.(on: on("selecto_root.secret")) end,
      fn -> label.(on: on(~s(selecto_root."secret"))) end,
      fn -> label.(on: on("customer.secret")) end,
      fn -> label.(owner_key: :secret, related_key: :id) end,
      fn -> customer.(on: both.("secret")) end,
      fn -> customer.(on: both.("extra.secret")) end,
      fn -> customer.(owner_key: :id, related_key: :secret) end,
      fn ->
        Selecto.join(query, :label, source: "customers", on: on("customer.id") ++ both.("secret"))
      end,
      fn -> Selecto.join(query, :customer, owner_key: :secret) end,
      fn -> Selecto.join(query, :customer, related_key: :secret) end,
      fn -> Selecto.join_parameterize(query, :customer, "a", related_key: "secret") end,
      fn ->
        [on: both.("id")]
        |> customer.()
        |> Selecto.join(:more, source: "labels", on: on("extra.secret"))
      end,
      fn -> Selecto.join_subquery(query, :names, labels, on: on("secret")) end,
      fn -> Selecto.join_subquery(query, :names, labels, on: on("selecto_root.secret")) end,
      fn -> cte.(owner_key: :secret, related_key: :id) end,
      fn -> cte.(on: on("secret")) end,
      fn ->
        Selecto.with_values(query, [[50]], columns: ["secret"], as: "given", join: true)
      end
    ]

    for run <- hidden, do: assert_raise(Selecto.Error, ~r/the domain withholds/, run)

    # Other columns still join, and the tenant holds.
    joined = Selecto.join_subquery(query, :names, labels, on: on("customer_id"))
    assert rows(Selecto.select(joined, ["id", "names.name"])) == [[1, nil], [2, nil], [4, nil]]
  end

  test "a query reads no hidden column of a described table that it joins by name" do
    db = database()
    query = domain(on("customer.id")) |> Selecto.configure!(db, adapter: Adapter) |> tenant(7)
    key = [%{left: "customer_id", right: "id"}]
    column = %{type: :integer}

    join = fn fields, source ->
      Selecto.join(query, :extra, source: source, on: key, fields: fields)
    end

    for fields <- [
          %{secret: column},
          %{other: Map.put(column, :field, "secret")},
          %{other: Map.put(column, :field, "SECRET")},
          %{other: Map.put(column, :select, "extra.secret")},
          %{other: Map.put(column, :select, {:ref, "extra.secret"})},
          %{other: Map.put(column, :select, {:func, "abs", [{:ref, "extra.secret"}]})}
        ] do
      assert_raise ArgumentError, ~r/withholds; declare a computed column for it/, fn ->
        join.(fields, "customers")
      end
    end

    # A column that the join does not list is no field of the query.
    open = join.(%{region_id: column}, "customers")
    assert rows(Selecto.select(open, ["id", "extra.region_id"])) == [[1, 50], [2, 60], [4, nil]]

    for use <- [
          &Selecto.select(&1, ["extra.secret"]),
          &(&1 |> Selecto.select(["id"]) |> Selecto.filter({"extra.secret", 1})),
          &(&1 |> Selecto.select(["id"]) |> Selecto.order_by("extra.secret"))
        ],
        do:
          assert_raise(ArgumentError, ~r/not found/, fn -> open |> use.() |> Selecto.to_sql() end)

    # Nothing says what a table outside the domain may show.
    {:ok, _} =
      Adapter.execute(db, "CREATE TABLE notes(id INTEGER PRIMARY KEY, secret INTEGER)", [], [])

    {:ok, _} = Adapter.execute(db, "INSERT INTO notes VALUES (5, 9)", [], [])
    noted = %{secret: column} |> join.("notes") |> Selecto.select(["id", "extra.secret"])
    assert rows(noted) == [[1, 9], [2, nil], [4, nil]]
  end

  test "the domain itself may join on a hidden column" do
    db = database()
    base = domain(on("secret"))

    labels = fn ->
      %{name: "Labels", source: base.schemas.labels, schemas: %{}, joins: %{}}
      |> Selecto.configure!(db, adapter: Adapter)
      |> Selecto.select(["id", "name"])
    end

    keys = [owner_key: :secret, related_key: :id, fields: :infer]

    query =
      base
      |> Map.put(:query_members, %{
        subqueries: %{names: %{query: labels, on: on("secret")}},
        ctes: %{listed: %{query: labels, columns: ["id", "name"], join: keys}},
        values: %{
          given: %{
            rows: [[50, "v"]],
            columns: ["id", "name"],
            join: Keyword.delete(keys, :fields)
          }
        }
      })
      |> Selecto.configure!(db, adapter: Adapter)
      |> tenant(7)

    expected = [[1, "fifty"], [2, "sixty"], [4, "fifty"]]
    assert rows(Selecto.select(query, ["id", "label.name"])) == expected

    named = &(&1 |> Selecto.select(["id", &2]) |> rows())
    assert named.(Selecto.with_subquery(query, :names), "names.name") == expected
    assert named.(Selecto.with_cte(query, :listed), "listed.name") == expected

    assert named.(Selecto.with_values(query, :given), "given.name") == [
             [1, "v"],
             [2, nil],
             [4, "v"]
           ]

    # A query may change the join, but not its condition.
    inner = Selecto.with_cte(query, :listed, join: [type: :inner])
    assert named.(inner, "listed.name") == expected

    for run <- [
          fn -> Selecto.with_subquery(query, :names, on: on("secret") ++ on("id")) end,
          fn -> Selecto.with_cte(query, :listed, join: [related_key: :name]) end,
          fn -> Selecto.with_values(query, :given, join: [related_key: :name]) end
        ],
        do: assert_raise(Selecto.Error, ~r/the domain withholds/, run)
  end

  test "host code joins a shared table on a path" do
    query =
      domain(on("customer.id"))
      |> Selecto.configure!(database(), adapter: Adapter)
      |> Selecto.join(:extra,
        source: "labels",
        on: on("customer.region.id"),
        fields: %{name: %{type: :string}}
      )
      |> Selecto.select(["id", "extra.name"])

    assert rows(tenant(query, 8)) == [[3, "fifty"]]
    assert length(rows(query)) == 4

    assert_raise Selecto.Error, ~r/all tenants share/, fn ->
      Selecto.join(query, :more, source: "invoices", on: on("customer.id"))
    end
  end

  test "a query is joined on a path, a tenant's only from a tenant's table" do
    db = database()
    outer = domain(on("customer.id"), %{customer: %{}, invoice: %{type: :left}})
    query = outer |> Selecto.configure!(db, adapter: Adapter) |> tenant(7)

    invoices =
      %{name: "Invoices", source: outer.schemas.invoices, schemas: %{}, joins: %{}}
      |> Selecto.configure!(db, adapter: Adapter)
      |> Selecto.select(["id", "label_id"])

    joined =
      query
      |> Selecto.join_subquery(:same, tenant(invoices, 7), on: on("invoice.id"))
      |> Selecto.select(["id", "same.label_id"])

    # Invoice 12 names order 1 as well, and is of tenant 8.
    assert rows(joined) == [[1, 50], [2, nil], [4, nil]]

    assert_raise Selecto.Error, ~r/from a shared table/, fn ->
      Selecto.join_subquery(query, :same, tenant(invoices, 7), on: on("customer.id"))
    end

    for other <- [invoices, tenant(invoices, 8)] do
      assert_raise Selecto.Builder.ScopeRefusal, fn ->
        Selecto.join_subquery(query, :same, other, on: on("invoice.id"))
      end
    end
  end

  test "SQL in `on` is left as written" do
    {sql, []} =
      domain([%{left: "abs(selecto_root.customer_id)", right: "id"}])
      |> Selecto.configure!(:mock_connection)
      |> Selecto.select(["label.name"])
      |> Selecto.to_sql()

    assert sql =~ "on abs(selecto_root.customer_id) = label.id"
  end

  test "a reference to the root, to the join itself or to a join beside it is left as written" do
    {sql, []} =
      domain([%{left: "selecto_root.customer_id", right: "label.id"}])
      |> Selecto.configure!(:mock_connection)
      |> Selecto.select(["label.name"])
      |> Selecto.to_sql()

    assert sql =~ "on selecto_root.customer_id = label.id"
    refute sql =~ "customers"
  end
end
