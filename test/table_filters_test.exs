Code.require_file("support/table_filter_cases.exs", __DIR__)

defmodule Selecto.TableFiltersTest do
  @moduledoc """
  Domain v3 `required_filters`, association `where`, and native Elixir table-level
  `required_filters`: what a domain may state, and where a read refuses.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.Check
  alias Selecto.Runtime.Context
  alias SelectoTest.TableFilterCases, as: Cases

  for item <- Cases.all()["load"] do
    @item item
    test "load, as Elixir writes it: #{item["id"]}" do
      document = Cases.changed(Cases.document(@item["domain"]), @item["change"])

      case @item["expect"] do
        "loaded" -> assert {:ok, _domain} = Cases.load(document)
        "refused" -> assert {:error, _error} = Cases.load(document)
      end
    end
  end

  for item <- Cases.format_3()["load"] do
    @item item
    test "load: #{item["id"]}" do
      document = Cases.changed(Cases.document("3 " <> @item["domain"]), @item["change"])

      case @item["expect"] do
        "loaded" ->
          assert {:ok, _domain} = Cases.load(document)

        "refused" ->
          assert {:error, %Selecto.Error{} = error} = Cases.load(document)
          assert error.code == :invalid_domain
          expected = @item["code"]
          assert Enum.any?(error.details.errors, &(&1.code == expected)), inspect(error)
      end
    end
  end

  test "the filter of a domain written in Elixir is checked too" do
    {:ok, domain} = Cases.load(Cases.document("3 shop"))

    for {filter, message} <- [
          {{"orders.status", "open"}, ~r/its own table only/},
          {{:related_exists, "orders"}, ~r/read no other table/},
          {{"colour", "red"}, ~r/unknown column/},
          {{"state", {:sql, "now()"}}, ~r/fixed values only/}
        ] do
      domain = put_in(domain, [:schemas, customers(domain), :required_filters], [filter])

      assert_raise Selecto.Error, message, fn -> compile(domain, ["id", "customer.name"]) end
    end

    domain =
      put_in(domain, [:schemas, customers(domain), :required_filters], [
        {"state", {:in, ["a", "b"]}}
      ])

    assert compile(domain, ["id", "customer.name"]) =~ ~r/selecto_rows\."?state"? = ANY/
  end

  # An association with a `where` leads to a schema of its own.
  defp customers(domain), do: domain.source.associations["customer"].queryable

  test "a nested owned association's where clause is checked as well" do
    path = ["source", "associations", "lines", "where"]
    document = Cases.changed(Cases.document("3 writer"), [[path, [["eq", "colour", "red"]]]])
    assert {:error, %Selecto.Error{details: %{errors: errors}}} = Cases.load(document)

    assert Enum.any?(errors, fn %{code: code, pointer: ptr} ->
             code == "query_field_not_found" and
               String.starts_with?(ptr, "/source/associations/lines/where")
           end)
  end

  test "an empty list says nothing" do
    {:ok, empty} = Cases.load(Cases.document("3 empty"))
    sql = compile(empty, ["id", "customer.name"])
    refute sql =~ "selecto_rows"
  end

  test "a join that only names a table with filters is refused" do
    {:ok, domain} = Cases.load(Cases.document("3 shop"))

    domain =
      put_in(domain, [:schemas, customers(domain), :required_filters], [{"state", "active"}])

    query =
      domain
      |> engine()
      |> Selecto.join(:extra,
        source: "tf_customers",
        on: [%{left: "customer_id", right: "id"}],
        type: :left,
        fields: %{name: %{type: :string}}
      )
      |> Selecto.select(["id", "extra.name"])

    error = assert_raise Selecto.Builder.ScopeRefusal, fn -> Selecto.to_sql(query) end
    assert %Selecto.Error{code: :unsupported_feature} = Selecto.Error.from_reason(error)
  end

  test "a sample is taken of the table, before its rows are left out" do
    {:ok, domain} = Cases.load(Cases.document("3 open_shop"))
    domain = put_in(domain, [:source, :required_filters], [{"status", "open"}])

    {sql, _params} =
      domain
      |> engine()
      |> Selecto.with_tenant(7)
      |> Selecto.select(["id"])
      |> Selecto.tablesample(percent: 10, seed: 42)
      |> Selecto.to_sql()

    assert sql =~ ~r/SELECT \* FROM "?tf_orders"? selecto_rows tablesample.* where/i
  end

  test "Domain v3 check accepts join tables with or without where and validates through.where" do
    document = Cases.document("3 shop")
    through = ["source", "associations", "tags", "through"]

    assert Check.check(document)["valid"] == true

    limited = put_in(document, through ++ ["where"], [["eq", "state", "ok"]])
    assert Check.check(limited)["valid"] == true

    invalid = put_in(document, through ++ ["where"], [["eq", "missing_col", "ok"]])
    refute Check.check(invalid)["valid"]

    assert Enum.any?(
             Check.check(invalid)["errors"],
             &(&1["code"] == "query_field_not_found")
           )
  end

  test "a filter compares with fixed values, not with another column" do
    for value <- [{:ref, "id"}, {:>, {:ref, "id"}}, {:between, 1, {:ref, "id"}}] do
      relation = %{fields: [:id, :age], columns: %{id: %{type: :integer}, age: %{type: :integer}}}

      source =
        Map.merge(relation, %{
          source_table: "people",
          primary_key: :id,
          associations: %{},
          required_filters: [{"age", value}]
        })

      error =
        assert_raise Selecto.Error, fn ->
          compile(%{name: "People", source: source, schemas: %{}, joins: %{}}, ["id"])
        end

      assert Exception.message(error) =~ "fixed values only"
    end
  end

  test "an overlay adds to the filters and takes none away" do
    base = %{
      source: %{source_table: "orders", columns: %{}},
      schemas: %{customers: %{required_filters: [{"state", "active"}]}}
    }

    merged = fn filters ->
      overlay = %{schemas: %{customers: %{required_filters: filters}}}
      Selecto.Config.Overlay.merge(base, overlay).schemas.customers.required_filters
    end

    assert merged.([]) == [{"state", "active"}]
    assert merged.([{"region", 1}]) == [{"state", "active"}, {"region", 1}]
    assert merged.(nil) == nil
  end

  defp engine(domain),
    do: Selecto.configure!(domain, Context.new(SelectoDBPostgreSQL.Adapter, :compile_only))

  defp compile(domain, fields) do
    query = domain |> engine()
    query = if Map.get(domain, :tenant_required), do: Selecto.with_tenant(query, 7), else: query
    {sql, _params} = query |> Selecto.select(fields) |> Selecto.to_sql()
    sql
  end
end
