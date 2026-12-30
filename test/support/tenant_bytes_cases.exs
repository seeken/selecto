Code.require_file("elixir_domain.exs", __DIR__)

defmodule SelectoTest.TenantBytesCases do
  import ExUnit.Assertions

  # Tenants that a column's collation takes for one are different tenants, in every part
  # of a statement that a tenant limits. The cases are data, the same in every runtime.
  #
  # Each runs with a domain as Elixir code writes it, and with one of format 3. There the
  # engine has to know the tenant, so a limit of the host comes beside it.

  @file_name Path.join(__DIR__, "tenant_bytes_cases.json")
  @external_resource @file_name
  @cases @file_name |> File.read!() |> Jason.decode!()

  @sites_name Path.join(__DIR__, "second_tenant_cases.json")
  @external_resource @sites_name
  @sites @sites_name |> File.read!() |> Jason.decode!()

  @format_3_name Path.join(__DIR__, "second_tenant_domain_format_3.json")
  @external_resource @format_3_name
  @format_3_sites @format_3_name |> File.read!() |> Jason.decode!()

  # The orders, customers and lines of the cases in format 3.
  @integer %{"type" => "integer"}
  @own_integer %{"type" => "integer", "write" => ["insert", "update"]}
  @own_text %{"type" => "string", "write" => ["insert", "update"]}
  @rows %{"primary_key" => "id", "rows" => %{"tenant" => "tenant_id"}}
  @orders_format_3 %{
    "schema_version" => 3,
    "name" => "orders",
    "domain_version" => "3",
    "source" =>
      Map.merge(@rows, %{
        "source_table" => "tb_orders",
        "columns" => %{
          "id" => %{"type" => "integer", "write" => ["insert"]},
          "tenant_id" => %{"type" => "string"},
          "customer_id" => @own_integer,
          "code" => @own_text,
          "qty" => @own_integer
        },
        "associations" => %{
          "customer" => %{
            "to" => "customers",
            "on" => %{"customer_id" => "id"},
            "cardinality" => "one",
            "join" => "left"
          },
          "lines" => %{
            "to" => "lines",
            "on" => %{"id" => "order_id"},
            "cardinality" => "many",
            "join" => "left",
            "owned" => true,
            "write" => ["insert", "update", "delete"],
            "left_out" => "delete"
          }
        }
      }),
    "schemas" => %{
      "customers" =>
        Map.merge(@rows, %{
          "source_table" => "tb_customers",
          "columns" => %{
            "id" => @integer,
            "tenant_id" => %{"type" => "string"},
            "name" => %{"type" => "string"}
          }
        }),
      "lines" =>
        Map.merge(@rows, %{
          "source_table" => "tb_lines",
          "columns" => %{
            "id" => @integer,
            "tenant_id" => %{"type" => "string"},
            "order_id" => @integer,
            "qty" => @own_integer
          }
        })
    },
    "retarget" => %{"targets" => %{"customer" => %{}}},
    "writes" => %{
      "insert" => %{},
      "update" => %{"expected_cardinality" => "many"},
      "delete" => %{"expected_cardinality" => "many"},
      "upsert" => %{"conflict_targets" => [["tenant_id", "code"]]}
    }
  }

  # The module that uses this gives a `connect` for each test. A connection prepares no
  # statement for more than one type of the column.
  defmacro __using__(opts) do
    quote do
      alias SelectoTest.TenantBytesCases, as: Cases

      for column <- Cases.columns(unquote(opts[:database])),
          limit <- Cases.limits(),
          declared <- ["string", "account_code"] do
        @tag column: column, limit: limit, declared: declared
        test "#{column["name"]}, declared #{declared}, limited by #{limit}",
             %{db: db} = context do
          Cases.check(db, context.column, context.limit, context.declared)
        end
      end

      for column <- Cases.columns(unquote(opts[:database])), limit <- Cases.limits() do
        @tag column: column, limit: limit
        test "3 #{column["name"]}, limited by #{limit}", %{db: db} = context do
          db |> Map.put(:format, 3) |> Cases.check(context.column, context.limit, "string")
        end
      end

      for column <- Cases.columns(unquote(opts[:database])) do
        @tag column: column
        test "#{column["name"]}, a list with null", %{db: db, column: column} do
          Cases.check_lists(db, column)
        end

        if unquote(opts[:database]) == "postgresql" do
          @tag column: column
          test "#{column["name"]}, a condition on text", %{db: db, column: column} do
            Cases.check_text(db, column)
          end
        end
      end

      test "joined rows keep to the host's site", %{db: db} do
        Cases.check_sites(db)
      end

      test "3 joined rows keep to the host's site", %{db: db} do
        db |> Map.put(:format, 3) |> Cases.check_sites()
      end

      if Cases.uuid(unquote(opts[:database])) do
        for declared <- ["string", "uuid", "account_code"],
            {given, index} <- Enum.with_index(Cases.uuids()),
            limit <- ["the engine's tenant", "a required list"] do
          @tag limit: limit, declared: declared, given: given
          test "a uuid declared #{declared}, spelling #{index}, limited by #{limit}",
               %{db: db} = context do
            type = Cases.uuid(unquote(opts[:database]))
            Cases.check_uuid(db, type, context.limit, context.declared, context.given)
          end
        end
      end
    end
  end

  def columns(database), do: @cases["columns"][database]
  def uuid(database), do: @cases["uuid"]["types"][database]
  def uuids, do: @cases["uuid"]["given"]

  def limits do
    [
      "the engine's tenant",
      "a required tenant",
      "a required list",
      "a list, null last",
      "a list, null first",
      "none of the others",
      "not one, not the other"
    ]
  end

  def check(db, column, limit, declared) do
    tenants = column["tenants"] || @cases["tenants"]
    Enum.each(@cases["drop"] ++ (column["setup"] || []), &sql!(db, &1))
    fill = fn -> fill(db, column["type"], tenants) end
    fill.()
    query = db |> configure(declared) |> limited(limit, tenants)
    if db[:format], do: check_unbound(db, limit, tenants)

    if String.starts_with?(limit, "no") and folds?(db, tenants) do
      check_nothing(db, query)
    else
      # Another tenant's customer does not count below a NOT of the host either.
      without = db |> configure(declared) |> limited(limit, tenants, [without_customer()])
      assert {:ok, {[[4], [5]], _columns, _aliases}} = without |> ids() |> Selecto.execute()
      check_all(db, query, limit, tenants, fill)
    end

    Enum.each(@cases["drop"] ++ (column["reset"] || []), &sql!(db, &1))
  end

  # Whether the database's comparison finds the tenant of order 1 equal to another, where
  # a negated limit follows it: what it finds equal to a tenant that is left out is left
  # out with it.
  defp folds?(db, tenants) do
    db.adapter.name() in [:postgresql, :duckdb] and
      sql!(
        db,
        "SELECT id FROM tb_orders WHERE id = 1 AND " <>
          "(tenant_id = '#{tenants["b"]}' OR tenant_id = '#{tenants["c"]}')"
      ) != []
  end

  # The host may name tenants in a filter for a read. A condition that names none, or NULL
  # too, is no tenant, and a write takes the engine's only.
  defp check_unbound(_db, "the engine's tenant", _tenants), do: :ok

  defp check_unbound(db, limit, tenants) do
    query = db |> configure("string") |> filtered(limit, tenants, [])
    before = rows(db)

    case "orders" |> read(query) |> Selecto.execute() do
      {:ok, {rows, _columns, _aliases}} ->
        assert {limit, rows} == {limit, [[1], [4], [5]]}
        assert limit in ["a required tenant", "a required list"]

      {:error, error} ->
        assert {limit, error.code} == {limit, :missing_tenant_scope}
        assert limit not in ["a required tenant", "a required list"]
    end

    assert {:error, _refused} = update(query, %{"qty" => 9}, {"id", 1}, {:exactly, 1})
    assert rows(db) == before
  end

  defp check_nothing(db, query) do
    before = rows(db)
    assert {:ok, {[], _columns, _aliases}} = "orders" |> read(query) |> Selecto.execute()
    result = delete(alone(query), {"customer_id", 12}, :many)
    assert {result, rows(db)} == {result, before}
  end

  defp check_all(db, query, limit, tenants, fill) do
    for {name, rows} <- @cases["reads"] do
      case answer(name, query) do
        {:ok, {found, _columns, _aliases}} ->
          assert {name, Enum.map(found, &plain/1)} == {name, rows}

        # DuckDB has no collections of related rows.
        {:error, %{message: "DuckDB does not support this JSON operation"}}
        when name == "lines of order 1" ->
          :ok

        # No tenant is named that the customers could have.
        {:error, error} ->
          assert {name, limit, error.message} ==
                   {"customers of the orders", "no" <> String.trim_leading(limit, "no"),
                    error.message}
      end
    end

    for write <- writes(tenants["a"]), do: check_write(db, query, limit, write, fill)
  end

  # A NULL in a list equals nothing: it does not let in what the list finds under the
  # collation only. Such a list may be refused.
  def check_lists(db, column) do
    tenants = column["tenants"] || @cases["tenants"]
    Enum.each(@cases["drop"] ++ (column["setup"] || []), &sql!(db, &1))

    # The column declared as a tenant, and as an ordinary text.
    for tenant? <- [true, false],
        %{"name" => name, "in" => list, "rows" => ids} = limit <- @cases["lists"]["limits"] do
      name = {name, tenant?}
      fill(db, column["type"], tenants)
      values = Enum.map(list, &(&1 && tenants[String.trim(&1, "{") |> String.trim("}")]))
      operator = if limit["not"], do: :not_in, else: :in
      ids = if limit["not"] && folds?(db, tenants), do: [], else: ids

      query =
        if(tenant?,
          do: configure(db, "string"),
          else:
            false
            |> text_domain("string")
            |> put_in(["writes"], %{
              "operations" => %{"update" => %{"enabled" => true, "bulk" => true}},
              "fields" => %{"qty" => %{"updatable" => true}}
            })
            |> put_in(["source", "fields"], ~w(id tenant_id customer_id qty))
            |> put_in(["source", "columns", "qty"], %{"type" => "integer"})
            |> load()
            |> Selecto.configure!(db.connection, adapter: db.adapter)
        )
        |> Selecto.with_tenant(%{required_filters: [{"tenant_id", {operator, values}}]})

      case attempt(fn -> "orders" |> read(query) |> Selecto.execute() end) do
        {:ok, {rows, _columns, _aliases}} -> assert {name, List.flatten(rows)} == {name, ids}
        {:error, error} -> assert {name, nil in values, error} == {name, true, error}
      end

      # Orders 2 and 4 name customer 12.
      result = attempt(fn -> update(query, %{"qty" => 9}, {"customer_id", 12}, :many) end)
      {{own, _lines}, {others, _other_lines}} = rows(db)
      changed = for [id, 9, _reference] <- own ++ others, do: id

      case result do
        {:ok, _result} ->
          assert {name, Enum.sort(changed)} == {name, for(id <- ids, id in [2, 4], do: id)}

        {:error, error} ->
          assert {name, nil in values, changed, error} == {name, true, [], error}
      end
    end

    Enum.each(@cases["drop"] ++ (column["reset"] || []), &sql!(db, &1))
  end

  # A host that limits a read to a tenant and a site shows rows of that site only, from
  # every joined table that has the column. The cases are the same in every runtime.
  def check_sites(db) do
    drop = Enum.map(@sites["tables"], &"DROP TABLE IF EXISTS #{&1}")
    Enum.each(drop ++ @sites["setup"], &sql!(db, &1))

    # LINES is a word of MySQL's own.
    domain =
      if db[:format],
        do: @format_3_sites,
        else: put_in(@sites["domain"], ["joins", "lines", "alias"], "order_lines")

    join =
      if db[:format],
        do: ["source", "associations", "customer", "join"],
        else: ["joins", "customer", "type"]

    query = &(&1 |> load() |> Selecto.configure!(db.connection, adapter: db.adapter))
    reads = for {name, rows} <- site_reads(db[:format]), do: {name, name, rows, domain}

    # A row that no order leads to has no order that is limited: it is not shown at all.
    outer =
      for {type, rows} <- @sites["outer"],
          Selecto.AdapterSupport.supports_feature?(db.adapter, String.to_atom(type <> "_join")),
          do: {type <> " join", "customer", rows, put_in(domain, join, type)}

    both = "tenant and site"

    hosts = [
      {both, both, %{required_filters: [{"tenant_id", 7}, {"site_id", 70}]}},
      {"the engine's tenant, a site", both, %{tenant_id: 7, required_filters: [{"site_id", 70}]}},
      {"a list of sites", both, %{tenant_id: 7, required_filters: [{"site_id", {:in, [70]}}]}},
      {"tenant only", "tenant only", %{required_filters: [{"tenant_id", 7}]}}
    ]

    hosts =
      if db[:format],
        do: [{"the engine's tenant", "tenant only", %{tenant_id: 7}} | Enum.take(hosts, -1)],
        else: hosts

    if db[:format], do: check_two_scopes(db, domain)

    for {host, limited, limit} <- hosts,
        {name, read, rows, domain} <- reads ++ outer do
      case attempt(fn ->
             read |> site_read(Selecto.with_tenant(query.(domain), limit)) |> Selecto.execute()
           end) do
        # DuckDB has no collections of related rows.
        {:error, %{message: "DuckDB does not support this JSON operation"}} ->
          :ok

        {:ok, {found, _columns, _aliases}} ->
          # PostgreSQL gives NULL for a collection without rows.
          empty = &if(name == "lines", do: List.replace_at(&1, 1, Enum.at(&1, 1) || []), else: &1)
          found = found |> Enum.map(&(&1 |> plain_site() |> empty.())) |> Enum.sort()
          assert {host, name, found} == {host, name, Enum.sort(rows[limited])}

        other ->
          flunk("#{host}, #{name}: #{inspect(other)}")
      end
    end

    Enum.each(drop, &sql!(db, &1))
  end

  # There depot 41 is its tenant's own; the other domain takes its site for the tenant.
  defp site_reads(3),
    do: put_in(@sites["reads"], ["depot", "tenant only"], [[1, "ours"], [2, nil], [3, "ours"]])

  defp site_reads(_elixir), do: @sites["reads"]

  # A site limits the joined tables as well where the domain says that it is a scope, and the
  # engine takes no second scope in format 3. It is refused, and no other site is shown.
  defp check_two_scopes(db, domain) do
    scopes = %{"tenant" => "tenant_id", "site" => "site_id"}

    document =
      domain
      |> put_in(["source", "rows"], scopes)
      |> put_in(["schemas", "customers", "rows"], scopes)

    query = document |> load() |> Selecto.configure!(db.connection, adapter: db.adapter)

    for limit <- [%{tenant_id: 7}, %{tenant_id: 7, required_filters: [{"site_id", 70}]}] do
      result =
        attempt(fn ->
          "customer" |> site_read(Selecto.with_tenant(query, limit)) |> Selecto.execute()
        end)

      assert {:error, _refused} = result
    end
  end

  defp plain_site([id, "[" <> _ = lines]), do: plain_site([id, Jason.decode!(lines)])

  defp plain_site([id, lines]) when is_list(lines),
    do: [id, Enum.map(lines, &%{"id" => &1 |> List.wrap() |> hd()})]

  defp plain_site(row), do: Enum.to_list(row)

  defp site_read("has a customer", query), do: exists(query, {"name", {:neq, ""}})
  defp site_read("customers", query), do: read("customers of the orders", query)

  defp site_read("customer's name is", query),
    do: query |> Selecto.filter({"customer.name", "other site"}) |> ids()

  defp site_read("has a customer whose agent is", query),
    do: exists(query, {"agent.name", "other site"})

  defp site_read("customers and agents", query),
    do: "customers of the orders" |> read(query) |> Selecto.select(["agent.name"])

  defp site_read("lines", query) do
    lines = %{
      target_schema: "lines",
      join_path: ["lines"],
      fields: ["id"],
      format: :json_agg,
      alias: "lines",
      filters: []
    }

    query |> Selecto.filter({"id", 2}) |> Selecto.select(["id"]) |> Selecto.subselect([lines])
  end

  defp site_read("agent", query), do: Selecto.select(query, ["id", "customer.agent.name"])
  defp site_read("line", query), do: Selecto.select(query, ["id", "lines.id"])
  defp site_read(join, query), do: Selecto.select(query, ["id", join <> ".name"])

  # A condition of the host admits neither a row that only the collation finds equal, nor
  # under a negation one that it finds equal.
  def check_text(db, column) do
    tenants = column["tenants"] || @cases["tenants"]
    Enum.each(@cases["drop"] ++ (column["setup"] || []), &sql!(db, &1))
    fill(db, column["type"], tenants)
    own = tenants["a"]
    is = "tenant_id = '#{own}'"

    ids = fn condition ->
      List.flatten(sql!(db, "SELECT id FROM tb_orders WHERE #{condition} ORDER BY id"))
    end

    customer = "EXISTS (SELECT 1 FROM tb_customers c WHERE c.id = customer_id AND c.#{is})"

    limits = [
      {{"tenant_id", own}, [1, 4, 5]},
      {{"tenant_id", {:in, [own, own]}}, [1, 4, 5]},
      {{"tenant_id", {:in, [own, nil]}}, [1, 4, 5]},
      {{"tenant_id", {:in, [nil, own, nil]}}, [1, 4, 5]},
      {{"tenant_id", {:not_in, [own, nil]}}, []},
      {{:not, {"tenant_id", {:in, [nil, own]}}}, []},
      {{:not, {:not, {"tenant_id", own}}}, [1, 4, 5]},
      {{"tenant_id", {"!=", own}}, ids.("NOT (#{is})")},
      {{"tenant_id", {:not_in, [own, own]}}, ids.("NOT (#{is})")},
      {{:not, {"tenant_id", own}}, ids.("NOT (#{is})")},
      {{:not, {"tenant_id", {:in, [own, own]}}}, ids.("NOT (#{is})")},
      {{:not, {:and, [{"tenant_id", own}, {"id", {">", 1}}]}}, ids.("NOT (#{is} AND id > 1)")},
      {{:not, {:or, [{"tenant_id", {:in, [own, own]}}, {"id", 2}]}},
       ids.("NOT (#{is} OR id = 2)")},
      {{:not, {:and, [{"tenant_id", {"!=", own}}, {"id", {">", 0}}]}}, [1, 4, 5]}
    ]

    related = [
      {Selecto.Expr.related_exists("customer", {"tenant_id", own}), [1, 6]},
      {Selecto.Expr.related_exists("customer", {"tenant_id", {:in, [nil, own]}}), [1, 6]},
      {{:not, Selecto.Expr.related_exists("customer", {"tenant_id", {:in, [nil, own]}})},
       ids.("NOT #{customer}")},
      {{:not, Selecto.Expr.related_exists("customer", {"tenant_id", own})},
       ids.("NOT #{customer}")},
      {{:not, Selecto.Expr.related_exists("customer", {"tenant_id", {:neq, own}})}, [1, 6]}
    ]

    for declared <- ["string", "account_code"],
        tenant? <- [true, false],
        {filter, ids} <- if(tenant?, do: limits, else: limits ++ related) do
      result =
        tenant?
        |> text_domain(declared)
        |> load()
        |> Selecto.configure!(db.connection, adapter: db.adapter)
        |> Selecto.with_tenant(%{required_filters: [filter]})
        |> Selecto.select(["id"])
        |> Selecto.order_by("id")
        |> Selecto.execute()

      assert {:ok, {rows, _columns, _aliases}} = result
      assert {declared, tenant?, filter, List.flatten(rows)} == {declared, tenant?, filter, ids}
    end

    Enum.each(@cases["drop"] ++ (column["reset"] || []), &sql!(db, &1))
  end

  # The orders, with a tenant column or with an ordinary column of that name.
  defp text_domain(true, declared) do
    %{
      "schema_version" => 1,
      "name" => "orders",
      "source" => relation("tb_orders", declared, ["customer_id"]),
      "schemas" => %{},
      "joins" => %{}
    }
  end

  defp text_domain(false, declared) do
    customer = %{
      "queryable" => "customers",
      "owner_key" => "customer_id",
      "related_key" => "id",
      "cardinality" => "one"
    }

    orders = "tb_orders" |> relation(declared, ["customer_id"]) |> Map.delete("tenant_field")
    customers = "tb_customers" |> relation(declared, []) |> Map.delete("tenant_field")

    true
    |> text_domain(declared)
    |> Map.merge(%{
      "source" => Map.put(orders, "associations", %{"customer" => customer}),
      "schemas" => %{"customers" => customers},
      "joins" => %{"customer" => %{"name" => "customer", "type" => "left"}}
    })
  end

  defp attempt(run) do
    run.()
  rescue
    error -> {:error, error}
  end

  def check_uuid(db, type, limit, declared, given) do
    other = "0b1c2d3e-0000-4000-8000-00000000000b"
    Enum.each(@cases["drop"], &sql!(db, &1))
    fill(db, type, %{"a" => @cases["uuid"]["stored"], "b" => other, "c" => other})
    query = db |> configure(declared) |> limited(limit, %{"a" => given, "b" => other})
    result = "orders" |> read(query) |> Selecto.execute()
    Enum.each(@cases["drop"], &sql!(db, &1))
    # A driver may take a uuid in its own form only.
    assert match?({:ok, {[[1], [4], [5]], _columns, _aliases}}, result) or
             match?({:error, _error}, result)
  end

  defp answer(name, query) do
    name |> read(query) |> Selecto.execute()
  rescue
    error in Selecto.Retarget.Error -> {:error, error}
  end

  defp fill(db, type, tenants) do
    Enum.each(@cases["drop"], &sql!(db, &1))

    for statement <- @cases["tables"] do
      tenants
      |> Enum.reduce(statement, fn {name, value}, statement ->
        String.replace(statement, "{#{name}}", "'#{value}'")
      end)
      |> String.replace("{tenant}", type)
      |> then(&sql!(db, &1))
    end

    sql!(db, "CREATE UNIQUE INDEX tb_code ON tb_orders (tenant_id, code)")
  end

  defp read("orders", query), do: ids(query)
  defp read("order of its own id", query), do: query |> Selecto.filter({"id", 1}) |> ids()
  defp read("order 2", query), do: query |> Selecto.filter({"id", 2}) |> ids()
  defp read("count", query), do: Selecto.select(query, [{:count, "id"}])

  defp read("customer of each order", query),
    do: query |> Selecto.select(["id", "customer.name"]) |> Selecto.order_by(["id"])

  defp read("orders with a customer", query), do: exists(query, {"name", {:neq, ""}})
  defp read("orders whose customer is upper", query), do: exists(query, {"name", "upper"})

  defp read("orders without a customer", query),
    do: query |> Selecto.filter(without_customer()) |> ids()

  defp read("lines of order 1", query) do
    lines = %{
      target_schema: "lines",
      join_path: ["lines"],
      fields: ["id"],
      format: :json_agg,
      alias: "lines",
      filters: []
    }

    query
    |> Selecto.filter({"id", 1})
    |> Selecto.select(["id"])
    |> Selecto.subselect([lines])
  end

  defp read("customers of the orders", query) do
    query |> Selecto.filter({"id", {">", 0}}) |> Selecto.retarget("customer") |> ids()
  end

  defp exists(query, filter),
    do: query |> Selecto.filter(Selecto.Expr.related_exists("customer", filter)) |> ids()

  defp without_customer,
    do: {:not, Selecto.Expr.related_exists("customer", {"name", {:neq, ""}})}

  defp ids(query), do: query |> Selecto.select(["id"]) |> Selecto.order_by(["id"])

  # The value of a row of one, the id of each line of a collection of one.
  defp plain([_id, lines]) when is_list(lines), do: one(lines)
  defp plain([_id, "[" <> _ = lines]), do: plain([nil, Jason.decode!(lines)])
  defp plain(row), do: one(row)

  defp one([value]), do: value
  defp one(row), do: row

  @before {[[1, 1, 11], [4, 4, 12], [5, 5, 13]], [[20, 1, 1]]}

  # What the tenant's own orders and lines are afterwards, :refused where the write must
  # not go through, or :either.
  defp writes(own) do
    {_orders, lines} = @before
    # Order 4, and order 2 of the other tenant.
    same = {"customer_id", 12}
    save = %{"id" => 9, "tenant_id" => own, "code" => "y", "customer_id" => 11, "qty" => 9}
    save = &if(&1.domain[:domain_version] == "3", do: Map.delete(save, "tenant_id"), else: save)
    lines_of = fn lines -> %{"qty" => 1, "lines" => lines} end

    [
      {"an update of all", &update(&1, %{"qty" => 9}, same, :many),
       {[[1, 1, 11], [4, 9, 12], [5, 5, 13]], lines}},
      {"a delete of all", &delete(alone(&1), same, :many), {[[1, 1, 11], [5, 5, 13]], lines}},
      {"an update of another", &update(&1, %{"qty" => 9}, {"id", 2}, {:exactly, 1}), :refused},
      {"a delete of another", &delete(alone(&1), {"id", 3}, {:exactly, 1}), :refused},
      {"the customer of another", &update(&1, %{"customer_id" => 12}, {"id", 1}, {:exactly, 1}),
       :refused},
      {"the customer of a third", &update(&1, %{"customer_id" => 13}, {"id", 1}, {:exactly, 1}),
       :refused},
      {"a save with the code of another", &save(&1, save.(&1)), :either},
      {"an own line", &nested(&1, lines_of.(%{"update" => [%{"id" => 20, "qty" => 9}]})),
       :either},
      {"a line of another", &nested(&1, lines_of.(%{"update" => [%{"id" => 21, "qty" => 9}]})),
       :refused},
      {"a line of another is deleted", &nested(&1, lines_of.(%{"delete" => [%{"id" => 22}]})),
       :refused},
      {"a full set of no lines", &nested(&1, lines_of.([])), :either}
    ]
  end

  defp check_write(db, query, limit, {name, write, own}, fill) do
    fill.()
    {before, others} = rows(db)
    result = write.(query)
    {now, theirs} = rows(db)
    label = "#{name}: #{result |> inspect(limit: 30) |> String.slice(0, 700)}"
    nulls = ["a list, null last", "a list, null first"]
    open = ["none of the others", "not one, not the other" | nulls]
    assert {label, theirs} == {label, others}

    case own do
      :either ->
        :ok

      # A write of any number of rows may find none.
      :refused ->
        assert {label, now} == {label, before}
        assert elem(result, 0) == :error or label =~ "affected_rows: 0"

      own ->
        # A limit without a list of tenants, or with a NULL, may refuse a write.
        if limit in open and elem(result, 0) == :error,
          do: assert({label, now} == {label, before}),
          else: assert({label, now} == {label, own})
    end
  end

  defp update(query, values, filter, count),
    do: query |> write() |> SelectoUpdato.update(values) |> execute(query, filter, count)

  defp delete(query, filter, count),
    do: query |> write() |> SelectoUpdato.delete() |> execute(query, filter, count)

  defp nested(query, values), do: update(query, values, {"id", 1}, {:exactly, 1})

  defp save(query, values) do
    query
    |> write()
    |> SelectoUpdato.upsert(values)
    |> SelectoUpdato.conflict_target(["tenant_id", "code"])
    |> SelectoUpdato.expected_cardinality({:exactly, 1})
    |> SelectoUpdato.execute(query)
  end

  defp write(query), do: SelectoUpdato.new(query.domain)

  defp execute(write, query, filter, count) do
    write
    |> SelectoUpdato.filter(filter)
    |> SelectoUpdato.expected_cardinality(count)
    |> SelectoUpdato.execute(query)
  end

  # The rows of tenant "a", and the others'.
  defp rows(db) do
    orders = sql!(db, "SELECT id, qty, customer_id FROM tb_orders ORDER BY id")
    lines = sql!(db, "SELECT id, qty, order_id FROM tb_lines ORDER BY id")
    {own, others} = Enum.split_with(orders, &(hd(&1) in [1, 4, 5, 9]))
    {own_lines, other_lines} = Enum.split_with(lines, &(hd(&1) == 20))
    {{own, own_lines}, {others, other_lines}}
  end

  defp limited(query, limit, tenants, more \\ [])

  defp limited(%{domain: %{domain_version: "3"}} = query, limit, tenants, more)
       when limit != "the engine's tenant",
       do:
         query
         |> Selecto.with_tenant(tenants["a"])
         |> filtered(limit, tenants, more)

  defp limited(query, "the engine's tenant", tenants, more),
    do: Selecto.with_tenant(query, %{tenant_id: tenants["a"], required_filters: more})

  defp limited(query, limit, tenants, more), do: filtered(query, limit, tenants, more)

  defp filtered(query, limit, %{"a" => a, "b" => b} = tenants, more) do
    # A tenant without rows, of the column's type.
    unused = if byte_size(b) == 36, do: "0b1c2d3e-0000-4000-8000-00000000000c", else: "b"

    filters =
      case limit do
        "a required tenant" -> [{"tenant_id", a}]
        "a required list" -> [{"tenant_id", {:in, [a, unused]}}]
        "a list, null last" -> [{"tenant_id", {:in, [a, unused, nil]}}]
        "a list, null first" -> [{"tenant_id", {:in, [nil, nil, a]}}]
        "none of the others" -> [{"tenant_id", {:not_in, [b, tenants["c"]]}}]
        _not -> [{"tenant_id", {"!=", b}}, {:not, {"tenant_id", tenants["c"]}}]
      end

    Selecto.with_tenant(query, %{required_filters: filters ++ more})
  end

  defp configure(%{format: 3} = db, _declared) do
    @orders_format_3
    |> load()
    |> Selecto.configure!(db.connection, adapter: db.adapter)
  end

  defp configure(db, declared) do
    customer = %{
      "queryable" => "customers",
      "owner_key" => "customer_id",
      "related_key" => "id",
      "cardinality" => "one"
    }

    lines = %{
      "queryable" => "lines",
      "owner_key" => "id",
      "related_key" => "order_id",
      "cardinality" => "many"
    }

    order_fields = ["customer_id", "code", "qty"]
    owned = relationship(declared)

    %{
      "name" => "orders",
      "source" =>
        "tb_orders"
        |> relation(declared, order_fields)
        |> Map.put("associations", %{"customer" => customer, "lines" => lines}),
      "schemas" => %{
        "customers" => relation("tb_customers", declared, ["name"]),
        "lines" => relation("tb_lines", declared, ["order_id", "qty"])
      },
      "joins" => %{
        "customer" => %{"name" => "customer", "type" => "left"},
        "lines" => %{"name" => "lines", "type" => "left"}
      },
      "writes" =>
        order_fields
        |> writable(%{"lines" => owned})
        |> Map.put("constraints", %{
          "foreign_keys" => %{
            "customer_id" => %{
              "source" => "input",
              "references" => %{
                "relation" => "tb_customers",
                "field" => "id",
                "tenant_field" => "tenant_id"
              }
            }
          }
        })
    }
    |> load()
    |> Selecto.configure!(db.connection, adapter: db.adapter)
  end

  # A row that may have rows below is not deleted: the same orders without their lines.
  defp alone(%{domain: %{domain_version: "3"}} = query) do
    {_lines, document} = pop_in(@orders_format_3, ["source", "associations", "lines"])

    %{
      query
      | domain:
          Selecto.configure!(load(document), query.connection, adapter: query.adapter).domain
    }
  end

  defp alone(query), do: query

  defp load(%{"schema_version" => 3} = document) do
    assert {:ok, domain} = document |> Jason.encode!() |> Selecto.Domain.load_json()
    domain
  end

  defp load(document) do
    assert {:ok, domain} = SelectoTest.ElixirDomain.load(document)
    domain
  end

  defp relationship(declared) do
    fields = ["order_id", "qty"]

    %{
      "writable" => true,
      "ownership" => "owned",
      "cardinality" => "many",
      "parent_key" => "id",
      "child_key" => "order_id",
      "identity_fields" => ["id"],
      "delete_missing" => true,
      "allowed_ops" => ["insert", "update", "delete"],
      "write" => %{"modes" => ["delta", "full_set"], "omission" => "delete_missing"},
      "domain" => %{
        "name" => "lines",
        "source" => relation("tb_lines", declared, fields),
        "schemas" => %{},
        "joins" => %{},
        "writes" => writable(fields, %{})
      }
    }
  end

  defp relation(table, declared, fields) do
    types = %{"id" => "integer", "tenant_id" => declared, "name" => "string", "code" => "string"}
    fields = ["id", "tenant_id" | fields]

    %{
      "source_table" => table,
      "primary_key" => "id",
      "tenant_field" => "tenant_id",
      "fields" => fields,
      "columns" => Map.new(fields, &{&1, %{"type" => Map.get(types, &1, "integer")}}),
      "associations" => %{}
    }
  end

  defp writable(fields, relationships) do
    %{
      "operations" => %{
        "insert" => %{"enabled" => true},
        "update" => %{"enabled" => true, "expected_cardinality" => "many"},
        "delete" => %{"enabled" => true, "expected_cardinality" => "many"},
        "upsert" => %{"enabled" => true, "conflict_targets" => [["tenant_id", "code"]]}
      },
      "fields" =>
        Map.new(["id", "tenant_id" | fields], &{&1, %{"insertable" => true, "updatable" => true}}),
      "relationships" => relationships
    }
  end

  defp sql!(db, statement) do
    assert {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    Enum.map(result.rows || [], &Enum.to_list/1)
  end
end
