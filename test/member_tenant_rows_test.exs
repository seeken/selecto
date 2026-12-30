defmodule Selecto.MemberTenantRowsTest do
  @moduledoc """
  A named query shows a row only beside a row of the same tenant.

  The cases are the same in every runtime. Subquery members are host functions here,
  and SQLite has no laterals, so those are only compiled. Two lists on one tenant
  column are refused as ambiguous before a member is looked at.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @contract __DIR__
            |> Path.join("fixtures/member_tenant_cases.json")
            |> File.read!()
            |> Jason.decode!()

  # The adapters themselves compare tenants by their bytes; those of the tests do not.
  for {module, adapter} <- [
        SQLite: SelectoDBSQLite.Adapter,
        PostgreSQL: SelectoDBPostgreSQL.Adapter
      ] do
    defmodule Module.concat(__MODULE__, module) do
      for {name, arity} <- adapter.__info__(:functions), name != :supports? do
        arguments = Macro.generate_arguments(arity, __MODULE__)

        def unquote(name)(unquote_splicing(arguments)),
          do: apply(unquote(adapter), unquote(name), unquote(arguments))
      end

      def supports?(:exact_tenant_compare), do: true
      def supports?(feature), do: unquote(adapter).supports?(feature)
    end
  end

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)
    for sql <- @contract["setup"], do: {:ok, _} = Adapter.execute(connection, sql, [], [])
    %{connection: connection}
  end

  for {item, index} <- Enum.with_index(@contract["cases"]),
      [group, name] = item["member"],
      group != "subqueries",
      host = item["host"],
      not Enum.any?(host["trusted"] || %{}, fn {field, _ids} -> host["required"][field] end) do
    @tag item: item
    test "#{index} #{item["domain"]}, #{name}: #{item["note"]}", %{
      connection: connection,
      item: item
    } do
      [group, name] = item["member"]
      query = item["domain"] |> root(connection, item["host"], group) |> member(group, name)
      query = query |> Selecto.select(["id", name <> ".n"]) |> Selecto.order_by("id")

      cond do
        item["code"] || (item["may_refuse"] && refused?(fn -> read(query, group) end)) ->
          assert refused?(fn -> read(query, group) end)

        group == "laterals" ->
          assert {_sql, _params} = Selecto.to_sql(query)

        true ->
          assert read(query, group) == item["rows"]
      end

      if item["rows"] && group == "ctes" && !item["may_refuse"] do
        count =
          Selecto.replace_select(put_in(query.set[:order_by], []), [Expr.as(Expr.count("*"), "n")])

        assert read(count, group) == [[length(item["rows"])]]
      end
    end
  end

  test "every execute call returns the refusal, to_sql raises it", %{connection: connection} do
    query =
      "one_column"
      |> root(connection, %{"required" => %{"tenant_id" => [7, 8]}}, "ctes")
      |> member("ctes", "item")
      |> Selecto.select(["id", "item.n"])

    for call <- [
          &Selecto.execute/1,
          &Selecto.execute_one/1,
          &Selecto.execute_with_metadata/1,
          &Selecto.execute_count_with_metadata/1,
          &Selecto.execute_stream/1,
          &Selecto.stream_batches/1,
          &Selecto.explain/1
        ] do
      assert {:error, %Selecto.Error{code: :missing_tenant_scope, message: message}} =
               call.(query)

      assert message =~ "query member item is not held to the tenant_id"
      assert message =~ "select tenant_id in the member and compare it with tenant_id in its join"
    end

    assert_raise Selecto.Builder.ScopeRefusal, ~r/not held to the tenant_id/, fn ->
      Selecto.to_sql(query)
    end
  end

  test "a query with a named query is held to the same rule inside another query", %{
    connection: connection
  } do
    host = %{"required" => %{"tenant_id" => [7, 8]}}
    query = fn -> root("one_column", connection, host, "ctes") end

    shapes = [
      fn name ->
        Selecto.union(
          Selecto.select(query.(), ["id", "item_id"]),
          query.() |> member("ctes", name) |> Selecto.select(["id", name <> ".n"])
        )
      end,
      fn name ->
        nested =
          query.()
          |> member("ctes", name)
          |> Selecto.select(["tenant_id", "item_id", name <> ".n"])

        query.()
        |> Selecto.join_subquery(:nested, nested,
          on: [
            %{left: "item_id", right: "item_id"},
            %{left: "tenant_id", right: "tenant_id"}
          ]
        )
        |> Selecto.select(["id", "nested.n"])
      end,
      fn name ->
        nested = query.() |> member("ctes", name) |> Selecto.select([name <> ".n"])
        query.() |> Selecto.select(["id"]) |> Selecto.filter(Expr.exists(nested))
      end
    ]

    for build <- shapes do
      assert [_ | _] = read(build.("greatest"), "ctes")
      assert refused?(fn -> read(build.("item"), "ctes") end)
    end
  end

  test "tenants a and A are two in columns that ignore case", %{connection: connection} do
    cases =
      __DIR__
      |> Path.join("fixtures/member_tenant_text_cases.json")
      |> File.read!()
      |> Jason.decode!()

    for sql <- cases["setup"], do: {:ok, _} = Adapter.execute(connection, sql, [], [])
    {:ok, domain} = cases["domain"] |> Jason.encode!() |> Selecto.Domain.load_json()
    domain = Map.put(domain, :query_members, cases["query_members"])

    for %{"member" => [group, name]} = item <- cases["cases"], group != "subqueries" do
      {connection, adapter} =
        if group == "ctes",
          do: {connection, __MODULE__.SQLite},
          else: {:compile_only, __MODULE__.PostgreSQL}

      query =
        domain
        |> Selecto.configure!(connection, adapter: adapter, validate: false)
        |> Selecto.with_tenant(%{required_filters: [{"tenant_id", {:in, cases["tenants"]}}]})
        |> member(group, name)
        |> Selecto.select(["id", name <> ".n"])
        |> Selecto.order_by(["id", name <> ".n"])

      if group == "ctes" do
        assert {name, read(query, group)} == {name, item["rows"]}
      else
        {sql, _params} = Selecto.to_sql(query)

        assert sql =~
                 ~r/tenant_id = selecto_root\."tenant_id" AND .*COLLATE pg_catalog\."C", \(selecto_root\."tenant_id"\)/
      end
    end
  end

  defp root(name, connection, host, group) do
    adapter = if group == "laterals", do: SelectoDBPostgreSQL.Adapter, else: Adapter
    connection = if group == "laterals", do: :compile_only, else: connection
    document = @contract["domains"][name]

    document =
      if host == %{} and is_map(document["source"]["rows"]),
        do: Map.put(document, "tenants", "all"),
        else: document

    # The second column is one that the host limits by itself. The engine refuses a table
    # for which the domain declares a further scope (`Selecto.Domain.V3.Ordinary`).
    {:ok, domain} = document |> one_scope() |> Jason.encode!() |> Selecto.Domain.load_json()
    domain = Map.put(domain, :query_members, @contract["query_members"][name])

    domain =
      case document["source"]["rows"] do
        %{"tenant" => _primary} = rows when map_size(rows) > 1 ->
          secondary = rows |> Map.delete("tenant") |> Map.values() |> hd()
          put_in(domain, [:writes], %{"scope" => %{"tenant" => %{"field" => secondary}}})

        _ ->
          domain
      end

    column = if name == "site_and_tenant", do: "site_id", else: "tenant_id"

    filters = for {field, ids} <- host["required"] || %{}, do: {field, {:in, ids}}
    tenant = if id = host["engine"], do: %{tenant_id: id, tenant_field: column}, else: %{}

    domain
    |> Selecto.configure!(connection, adapter: adapter, validate: false)
    |> then(
      &if host == %{},
        do: &1,
        else: Selecto.with_tenant(&1, Map.put(tenant, :required_filters, filters))
    )
    |> then(fn query ->
      Enum.reduce(host["trusted"] || %{}, query, fn {field, ids}, query ->
        Selecto.Tenant.require_tenant_filter(query, field, {:in, ids})
      end)
    end)
  end

  defp one_scope(document) do
    tenant_only = fn
      %{"rows" => %{} = rows} = table -> %{table | "rows" => Map.take(rows, ["tenant"])}
      table -> table
    end

    document
    |> Map.update!("source", tenant_only)
    |> Map.update!("schemas", &Map.new(&1, fn {id, table} -> {id, tenant_only.(table)} end))
  end

  defp member(query, "ctes", name), do: Selecto.with_cte(query, name)
  defp member(query, "laterals", name), do: Selecto.with_lateral(query, name)

  defp read(query, "laterals"), do: Selecto.to_sql(query)

  defp read(query, _group) do
    case Selecto.execute(query) do
      {:ok, {rows, _columns, _aliases}} -> Enum.map(rows, &Enum.to_list/1)
      {:error, error} -> raise error
    end
  end

  defp refused?(fun) do
    fun.()
    false
  rescue
    error -> inspect(error) =~ "missing_tenant_scope"
  end
end
