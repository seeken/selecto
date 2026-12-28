Code.require_file("support/column_mark_cases.exs", __DIR__)

defmodule Selecto.ColumnMarkTest do
  # A `hidden`, `internal` or `redacted` mark in the domain's own `columns` withholds that
  # path from every query, as the same name in `redact_fields` does.
  use ExUnit.Case, async: true

  alias Selecto.Domain
  alias SelectoDBSQLite.Adapter
  alias SelectoTest.ColumnMarkCases, as: Cases

  setup_all do
    {:ok, db} = Adapter.connect(database: ":memory:")
    for sql <- Cases.tables(), do: {:ok, _} = Adapter.execute(db, sql, [], [])
    %{db: db}
  end

  test "a mark on a name that is no field refuses the domain" do
    check(%{"load" => fn document, _field -> load(document) end})
  end

  test "a query of the host", %{db: db} do
    use? = fn change -> fn document, field -> run(db, document, &change.(&1, field)) end end
    id = &Selecto.select(&1, ["id"])

    check(%{
      "api.select" => use?.(&Selecto.select(&1, ["id", &2])),
      "api.filter" => use?.(&(&1 |> id.() |> Selecto.filter({&2, :not_null}))),
      "api.sort" => use?.(&(&1 |> id.() |> Selecto.order_by([&2]))),
      "api.group" =>
        use?.(&(&1 |> Selecto.select([&2, {:count, "id"}]) |> Selecto.group_by([&2]))),
      "api.aggregate" =>
        use?.(&(&1 |> Selecto.select(["title", {:count, &2}]) |> Selecto.group_by(["title"]))),
      "api.exists" =>
        use?.(fn query, field ->
          [path, name] = String.split(field, ".")

          query
          |> id.()
          |> Selecto.filter(Selecto.Expr.related_exists(path, {name, :not_null}))
        end)
    })
  end

  test "the fields that a configured domain lists", %{db: db} do
    check(%{
      "catalog.list" => fn document, field ->
        {:ok, domain} = Domain.load_json(Jason.encode!(document))
        fields = domain |> Selecto.configure!(db, adapter: Adapter) |> Selecto.available_fields()
        if is_map_key(fields, field), do: :open, else: :not_listed
      end
    })
  end

  test "an overlay marks the path of a joined field", %{db: db} do
    {:ok, domain} = Domain.load_json(Jason.encode!(Cases.document("none")))
    overlay = %{columns: %{"buyer.email" => %{hidden: true}, "note" => %{label: "Remark"}}}
    merged = Selecto.Config.Overlay.merge(domain, overlay)

    refute is_map_key(merged.source.columns, "buyer.email")
    fields = merged |> Selecto.configure!(db, adapter: Adapter) |> Selecto.available_fields()
    refute is_map_key(fields, "buyer.email")
    assert is_map_key(fields, "seller.email")
  end

  test "a hidden_paths entry under a path alias refuses the domain" do
    document =
      "none"
      |> Cases.document()
      |> Map.merge(%{
        "path_aliases" => %{"mate" => "buyer.partner"},
        "hidden_paths" => ["mate.email"]
      })

    assert {:error, %{errors: errors}} = Domain.validate(document)
    assert Enum.any?(errors, &(&1.code == "query_field_not_found"))

    assert {:error, %{code: :invalid_domain}} = Domain.load_json(Jason.encode!(document))
  end

  test "required_order_by and default_selected refuse hidden paths while required_filters may read them",
       %{db: db} do
    for required <- [
          %{"required_order_by" => [["buyer.email", "asc"]]},
          %{"default_selected" => ["buyer.email"]}
        ] do
      document =
        "none"
        |> Cases.document()
        |> Map.merge(required)
        |> Map.put("hidden_paths", ["buyer.email"])

      assert {:error, %{errors: errors}} = Domain.validate(document)
      assert Enum.any?(errors, &(&1.code == "hidden_field_used"))
    end

    filtered =
      "none"
      |> Cases.document()
      |> Map.put("required_filters", [["eq", "buyer.email", "bob@x"]])
      |> Map.put("hidden_paths", ["buyer.email"])

    assert :open == run(db, filtered, &Selecto.select(&1, ["id"]))
  end

  defp check(surfaces) do
    refute 0 in Map.values(Cases.counts(surfaces))
    failures = Cases.failures(surfaces)
    assert failures == [], Enum.join(failures, "\n")
  end

  defp load(document) do
    {:ok, domain} = Domain.load_json(Jason.encode!(document))
    domain |> Selecto.configure!(nil) |> then(fn _ -> :open end)
  rescue
    error -> {:refused, {error.__struct__, Exception.message(error)}}
  end

  defp run(db, document, change) do
    {:ok, domain} = Domain.load_json(Jason.encode!(document))
    query = domain |> Selecto.configure!(db, adapter: Adapter) |> change.()

    case Selecto.execute(query) do
      {:ok, _} -> :open
      # The stand-in adapter of these tests writes no computed text.
      {:error, %{message: "Adapter does not support" <> _}} -> :open
      {:error, error} -> {:refused, {error.type, error.message}}
    end
  rescue
    error -> {:refused, Exception.message(error)}
  end
end
