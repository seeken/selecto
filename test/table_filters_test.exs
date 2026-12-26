Code.require_file("support/table_filter_cases.exs", __DIR__)

defmodule Selecto.TableFiltersTest do
  @moduledoc """
  `required_filters` on `source` and on a schema: what a domain may state, and where a
  read refuses. The adapters' own tests compare the rows (`SelectoTest.TableFilterCases`).
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.Check
  alias Selecto.Runtime.Context
  alias SelectoTest.TableFilterCases, as: Cases

  for item <- Cases.all()["load"] do
    @item item
    test "load: #{item["id"]}" do
      document = Cases.changed(Cases.document(@item["domain"]), @item["change"])

      case @item["expect"] do
        "loaded" ->
          assert {:ok, _domain} = Cases.load(document)

        "refused" ->
          assert {:error, %Selecto.Error{} = error} = Cases.load(document)
          assert error.code == :invalid_domain
          assert Enum.any?(error.details.errors, &filters?/1), inspect(error)
      end
    end
  end

  # A list of fixed values has other faults here as well.
  defp filters?(%{code: code, path: path}),
    do: code == :invalid_required_filter and "required_filters" in Enum.map(path, &to_string/1)

  test "the filter of a domain written in Elixir is checked too" do
    {:ok, domain} = Cases.load(Cases.document("shop"))

    for {filter, message} <- [
          {{"orders.status", "open"}, ~r/its own table only/},
          {{:related_exists, "orders"}, ~r/read no other table/},
          {{"colour", "red"}, ~r/unknown column/},
          {{"state", {:sql, "now()"}}, ~r/fixed values only/}
        ] do
      domain = put_in(domain, [:schemas, "customers", :required_filters], [filter])

      assert_raise Selecto.Error, message, fn -> compile(domain, ["id", "customer.name"]) end
    end

    domain =
      put_in(domain, [:schemas, "customers", :required_filters], [{"state", {:in, ["a", "b"]}}])

    assert compile(domain, ["id", "customer.name"]) =~ ~r/selecto_rows\."?state"? = ANY/
  end

  test "a nested domain is checked as well" do
    path = [
      "writes",
      "relationships",
      "lines",
      "domain",
      "schemas",
      "products",
      "required_filters"
    ]

    document = Cases.changed(Cases.document("writer"), [[path, [["colour", "red"]]]])
    assert {:error, %Selecto.Error{details: %{errors: errors}}} = Cases.load(document)

    assert Enum.any?(errors, fn %{path: found} = error ->
             filters?(error) and Enum.take(Enum.map(found, &to_string/1), length(path)) == path
           end)
  end

  test "an empty list says nothing" do
    {:ok, empty} = Cases.load(Cases.document("empty"))
    sql = compile(empty, ["id", "customer.name"])
    refute sql =~ "selecto_rows"
  end

  test "a join that only names a table with filters is refused" do
    {:ok, domain} = Cases.load(Cases.document("shop"))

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
    {:ok, domain} = Cases.load(Cases.document("open_shop"))

    {sql, _params} =
      domain
      |> engine()
      |> Selecto.select(["id"])
      |> Selecto.tablesample(percent: 10, seed: 42)
      |> Selecto.to_sql()

    assert sql =~ ~r/SELECT \* FROM "?tf_orders"? selecto_rows tablesample.* where/i
  end

  test "the check names join tables that take no filter" do
    warnings = fn document ->
      for %{"code" => "join_table_unfiltered", "path" => path} <-
            Check.check(document)["warnings"],
          do: path
    end

    document = Cases.document("shop")
    through = ["source", "associations", "tags", "through"]
    assert warnings.(document) == [through]

    limited = put_in(document, through ++ ["where"], %{"state" => "ok"})
    assert warnings.(limited) == []
    assert warnings.(Cases.document("empty")) == []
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
    {sql, _params} = domain |> engine() |> Selecto.select(fields) |> Selecto.to_sql()
    sql
  end
end
