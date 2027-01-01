defmodule Selecto.HiddenPathsTest do
  use ExUnit.Case, async: false

  alias Selecto.Config.Overlay
  alias Selecto.Domain.Redaction
  alias SelectoDBSQLite.Adapter

  # Two joins to one relation, a nested join to it, a relation that leads back to
  # it, a to-many join, a `through` list and a join with the relation's own id.

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE hp_people(id INTEGER PRIMARY KEY,name TEXT,email TEXT,partner_id INTEGER,last_id INTEGER)",
          "CREATE TABLE hp_orders(id INTEGER PRIMARY KEY,title TEXT,buyer_id INTEGER,seller_id INTEGER)",
          "CREATE TABLE hp_lines(id INTEGER PRIMARY KEY,order_id INTEGER,cost INTEGER,item_id INTEGER)",
          "CREATE TABLE hp_items(id INTEGER PRIMARY KEY,label TEXT)",
          "INSERT INTO hp_people VALUES(1,'Ann','ann@x',2,2),(2,'Bob','bob@x',1,1)",
          "INSERT INTO hp_orders VALUES(1,'one',1,2),(2,'two',2,1)",
          "INSERT INTO hp_lines VALUES(1,1,5,1),(2,2,7,2)",
          "INSERT INTO hp_items VALUES(1,'pen'),(2,'cup')"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  @emails ~w(buyer.email people.email buyer.partner.email people.partner.email
             buyer.last_order.buyer.email)

  defmodule PathOverlay do
    @moduledoc false
    use Selecto.Config.OverlayDSL
    @redactions [:title, "buyer.email"]
  end

  describe "a path in an overlay's redact_fields" do
    test "hides that path and no other", %{db: db} do
      for overlay <- [
            %{redact_fields: ["buyer.email"]},
            %{redact_fields: [:"buyer.email"]},
            PathOverlay.overlay()
          ] do
        query = domain() |> Overlay.merge(overlay) |> configure(db)

        refute_readable(query, "buyer.email")
        for path <- @emails -- ["buyer.email"], do: assert_readable(query, path)
      end

      query = domain() |> Overlay.merge(PathOverlay.overlay()) |> configure(db)
      refute_readable(query, "title")
    end

    test "adds to the domain's own list", %{db: db} do
      overlay = %{redact_fields: ["buyer.email", "people.email"]}

      for base <- [
            redact(domain(), ["people.email"]),
            Map.put(domain(), "redact_fields", ["people.email"])
          ] do
        query = base |> Overlay.merge(overlay) |> configure(db)

        for path <- ["buyer.email", "people.email"], do: refute_readable(query, path)
        assert_readable(query, "buyer.partner.email")
      end
    end

    test "refuses a path that names no field", %{db: db} do
      merged = Overlay.merge(domain(), %{redact_fields: ["buyer.emial"]})
      assert_raise Selecto.Error, ~r/names "buyer.emial"/, fn -> configure(merged, db) end
    end
  end

  describe "a path in the domain's redact_fields" do
    test "hides that path and no other", %{db: db} do
      open = configure(domain(), db)
      for path <- @emails, do: assert_readable(open, path)

      for hidden <- @emails, key <- [:text, :atom] do
        entry = if key == :atom, do: String.to_atom(hidden), else: hidden
        query = configure(redact(domain(), [entry]), db)

        refute_readable(query, hidden)
        for path <- @emails -- [hidden], do: assert_readable(query, path)
      end
    end

    test "hides an association with the relation's own id, and only that one", %{db: db} do
      query = configure(redact(domain(), ["people.name"]), db)

      refute_readable(query, "people.name")
      assert_readable(query, "buyer.name")
      assert_readable(query, "people.partner.name")

      query = configure(redact(domain(), ["buyer.name"]), db)
      refute_readable(query, "buyer.name")
      assert_readable(query, "people.name")
    end

    test "hides a nested join's field, whose short name is unknown anyway", %{db: db} do
      refute_selectable(configure(domain(), db), "last_order.title")

      query = configure(redact(domain(), ["buyer.last_order.title"]), db)
      refute_readable(query, "buyer.last_order.title")
      refute_selectable(query, "last_order.title")
      assert_readable(query, "title")
    end

    test "hides the field of a to-many join, and of a through list by either name", %{db: db} do
      query = configure(redact(domain(), ["lines.cost"]), db)
      refute_readable(query, "lines.cost")

      for entry <- ["items.label", "lines.item.label"] do
        query = configure(redact(domain(), [entry]), db)
        refute_selectable(query, "items.label")
        refute_selectable(query, "lines.item.label")
        assert [[1], [2]] = query |> Selecto.select(["items.id"]) |> rows()
      end
    end

    test "a private target identity correlates without becoming selectable", %{db: db} do
      domain = put_in(domain(), [:schemas, :people, :columns, :id, :hidden], true)
      origin = domain |> configure(db) |> Selecto.filter({"title", "one"})
      refute_selectable(origin, "buyer.id")

      forged = {:retarget_key, :buyer, :id}

      assert_raise ArgumentError, "unmarked internal selector", fn ->
        Selecto.Builder.Sql.Select.prep_selector(origin, forged, %{})
      end

      assert_raise ArgumentError, "invalid internal selector provenance", fn ->
        Selecto.Builder.Sql.Select.prep_selector(origin, {:selecto_internal, nil, forged}, %{})
      end

      for strategy <- [:in, :exists] do
        buyer = Selecto.retarget(origin, "buyer", strategy: strategy)
        refute_selectable(buyer, "id")
        assert {:ok, {[["Ann"]], _, _}} = buyer |> Selecto.select(["name"]) |> Selecto.execute()
      end
    end

    test "stays hidden in a retargeted query, and other paths stay readable", %{db: db} do
      query = configure(redact(domain(), ["buyer.email", "buyer.partner.email"]), db)
      buyer = Selecto.retarget(query, "buyer")
      refute_selectable(buyer, "email")
      refute_selectable(buyer, "partner.email")
      assert [["Ann"], ["Bob"]] = buyer |> Selecto.select(["name"]) |> rows()

      assert [["ann@x"], ["bob@x"]] =
               query |> Selecto.retarget("people") |> Selecto.select(["email"]) |> rows()

      partner = configure(redact(domain(), ["buyer.partner.email"]), db)
      partner = Selecto.retarget(partner, "buyer")
      refute_selectable(partner, "partner.email")
      assert [["ann@x"], ["bob@x"]] = partner |> Selecto.select(["email"]) |> rows()
    end

    test "stays hidden in a collection that reads the path", %{db: db} do
      for {hidden, path} <- [{"lines.cost", [:lines]}, {"people.email", [:people]}] do
        [schema, field] = String.split(hidden, ".")

        spec = %{
          fields: [field],
          target_schema: String.to_existing_atom(schema),
          format: :json_agg,
          alias: "rows",
          join_path: path
        }

        open = domain() |> configure(db) |> Selecto.select(["id"])
        assert {:ok, _} = open |> Selecto.subselect([spec]) |> Selecto.execute()

        query = domain() |> redact([hidden]) |> configure(db) |> Selecto.select(["id"])

        for changed <- [
              spec,
              Map.delete(spec, :join_path),
              %{spec | fields: ["id"]} |> Map.put(:filters, [{field, 1}]),
              %{spec | fields: ["id"]} |> Map.put(:order_by, [field])
            ] do
          assert_raise ArgumentError, ~r/Invalid subselect/, fn ->
            Selecto.subselect(query, [changed])
          end
        end
      end

      # The same relation on another path.
      query = domain() |> redact(["people.email"]) |> configure(db) |> Selecto.select(["id"])

      spec = %{
        fields: ["email"],
        target_schema: :people,
        format: :json_agg,
        alias: "rows",
        join_path: [:buyer]
      }

      assert {:ok, _} = query |> Selecto.subselect([spec]) |> Selecto.execute()
    end

    test "leaves a custom column that masks it, and an aggregate over another path", %{db: db} do
      masked =
        domain()
        |> redact(["buyer.email"])
        |> Map.put(:custom_columns, %{
          "masked" => %{name: "Masked", select: "substr(buyer.email, 1, 1)"}
        })
        |> configure(db)

      assert [[<<_::binary-size(1)>>] | _] =
               masked
               |> Selecto.select(["masked", "buyer.name"])
               |> rows()
               |> Enum.map(&Enum.take(&1, 1))

      assert {:error, _} = execute(fn -> Selecto.select(masked, ["buyer.email"]) end)

      total = %{
        type: :integer,
        computed: %{
          kind: :association_aggregate,
          association: :lines,
          function: :sum,
          field: :cost
        }
      }

      domain = update_in(domain().source, &column(&1, :total, total))
      query = domain |> redact(["buyer.email"]) |> configure(db)
      assert [[5], [7]] = query |> Selecto.select(["total"]) |> rows()
    end

    test "is refused where a join condition reads it" do
      domain = %{domain() | joins: %{}}

      condition = fn domain, relation, association ->
        put_in(
          domain,
          relation ++ [:associations, association, :conditions],
          [%{left: "name", op: "eq", right: "email"}]
        )
      end

      partner = condition.(domain, [:schemas, :people], :partner)

      for {entry, refused?} <- [
            {"buyer.name", true},
            {"buyer.partner.email", true},
            {"people.partner.email", true},
            {"buyer.partner.name", true},
            {"buyer.last_order.title", false},
            {"buyer.email", false}
          ] do
        errors = partner |> redact([entry]) |> condition_errors()
        assert errors != [] == refused?, "#{entry}: #{inspect(errors)}"
      end

      assert condition_errors(partner) == []
    end
  end

  test "the relation's own redact_fields hide every path", %{db: db} do
    for withhold <- [
          &put_in(&1, [:schemas, :people, :redact_fields], [:email]),
          &put_in(&1, [:schemas, :people, :columns, :email, :redacted], true)
        ] do
      query = domain() |> withhold.() |> configure(db)
      for path <- @emails, do: refute_readable(query, path)
    end
  end

  test "an entry that names the relation by its schema id is refused", %{db: db} do
    for entry <- ["orders.title", :"items_list.label"], opts <- [[], [validate: false]] do
      [id, field] = entry |> to_string() |> String.split(".")

      error =
        assert_raise Selecto.Error, fn -> configure(redact(domain(), [entry]), db, opts) end

      assert error.message =~ ~s("#{id}.#{field}" by a schema id)
      assert error.message =~ "in the relation's own redact_fields (schemas.#{id}.redact_fields)"
    end

    for entry <- ["last_order.title", "partner.email", "buyer.missing", "source.title"] do
      error = assert_raise Selecto.Error, fn -> configure(redact(domain(), [entry]), db) end
      assert error.message =~ "redact_fields names"
    end
  end

  test "the names an interface may list for a hidden path" do
    names = &(domain() |> redact(&1) |> Redaction.listed_names() |> Enum.sort())

    assert names.(["title"]) == []
    assert names.(["people.email"]) == ["people.email"]
    # `people` is an association here, so it names its own path only.
    assert names.(["buyer.email"]) == ["buyer.email"]

    assert names.(["buyer.last_order.title"]) ==
             ["buyer.last_order.title", "orders.title"]
  end

  test "a Domain v3 document honors hidden_paths on one path and leaves the other readable", %{
    db: db
  } do
    v3_doc = %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "hp_orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "title" => %{"type" => "string"},
          "buyer_id" => %{"type" => "integer"},
          "seller_id" => %{"type" => "integer"}
        },
        "associations" => %{
          "buyer" => %{
            "to" => "people",
            "on" => %{"buyer_id" => "id"},
            "cardinality" => "one",
            "join" => "left"
          },
          "people" => %{
            "to" => "people",
            "on" => %{"seller_id" => "id"},
            "cardinality" => "one",
            "join" => "left"
          }
        }
      },
      "schemas" => %{
        "people" => %{
          "source_table" => "hp_people",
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
      "hidden_paths" => ["buyer.email"]
    }

    assert {:ok, compiled} = v3_doc |> Jason.encode!() |> Selecto.Domain.load_json()
    query = configure(compiled, db)

    refute_readable(query, "buyer.email")
    assert_readable(query, "people.email")

    # A hidden column on the lookup schema itself is refused by v3 validation.
    hidden_lookup = put_in(v3_doc, ["schemas", "people", "columns", "name", "hidden"], true)
    assert {:error, diagnostics} = Selecto.Domain.validate(hidden_lookup)
    assert Enum.any?(diagnostics.errors, &(&1.code == "hidden_field_used"))
  end

  defp condition_errors(domain) do
    case Selecto.Domain.normalize(domain) do
      {:ok, normalized, _diagnostics} ->
        normalized
        |> Selecto.Domain.JoinConditions.errors()
        |> Enum.filter(&(&1.code == :invalid_join_conditions))

      {:error, %{errors: errors}} ->
        Enum.filter(errors, &(&1.code == :invalid_join_conditions))
    end
  end

  # Every way a query can name a field.
  defp uses(query, name) do
    ids = Selecto.select(query, ["id"])
    {path, [field]} = name |> String.split(".") |> Enum.split(-1)

    common = [
      select: fn -> Selecto.select(query, [name]) end,
      filter: fn -> Selecto.filter(ids, {name, "x"}) end,
      order: fn -> Selecto.order_by(ids, [{:desc, name}]) end,
      group: fn -> query |> Selecto.select([{:count}]) |> Selecto.group_by([name]) end,
      aggregate: fn -> Selecto.select(query, [{:field, {:max, name}, "n"}]) end,
      function: fn -> Selecto.select(query, [{:field, {:upper, name}, "n"}]) end
    ]

    if path == [] do
      common
    else
      related = Enum.join(path, ".")
      below = Enum.join(tl(path) ++ [field], ".")

      common ++
        [
          exists: fn -> Selecto.filter(ids, {:related_exists, related, {field, "x"}}) end,
          exists_below: fn -> Selecto.filter(ids, {:related_exists, hd(path), {below, "x"}}) end
        ]
    end
  end

  defp assert_readable(query, name) do
    if String.contains?(name, "."), do: assert(is_map_key(Selecto.available_fields(query), name))

    for {use, build} <- uses(query, name) do
      assert {:ok, _} = execute(build), "#{use} by #{name} is refused"
    end
  end

  defp refute_readable(query, name) do
    refute is_map_key(Selecto.available_fields(query), name)

    for {use, build} <- uses(query, name) do
      assert {:error, message} = execute(build), "#{use} by #{name} is answered"
      assert message =~ ~r/not found|Ambiguous/, "#{use}: #{message}"
    end
  end

  defp refute_selectable(query, name) do
    refute is_map_key(Selecto.available_fields(query), name)
    assert {:error, message} = execute(fn -> Selecto.select(query, [name]) end)
    assert message =~ ~r/not found|Ambiguous/
  end

  defp execute(build) do
    case Selecto.execute(build.()) do
      {:ok, _} = ok -> ok
      {:error, error} -> {:error, Exception.message(error)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.order_by(["id"]) |> Selecto.execute()

    rows
  end

  defp redact(domain, fields), do: Map.put(domain, :redact_fields, fields)

  defp column(relation, name, column) do
    relation
    |> Map.update!(:fields, &(&1 ++ [name]))
    |> put_in([:columns, name], column)
  end

  defp configure(domain, db, opts \\ []),
    do: Selecto.configure!(domain, db, [adapter: Adapter] ++ opts)

  defp domain do
    %{
      name: "orders",
      source:
        relation("hp_orders", [title: :string, buyer_id: :integer, seller_id: :integer], %{
          buyer: one(:people, :buyer, :buyer_id),
          people: one(:people, :people, :seller_id),
          lines: many(:lines, :lines, :order_id),
          items: %{
            queryable: :items_list,
            field: :items,
            owner_key: :id,
            related_key: :id,
            through: [:lines, :item]
          }
        }),
      schemas: %{
        people:
          relation(
            "hp_people",
            [name: :string, email: :string, partner_id: :integer, last_id: :integer],
            %{
              partner: one(:people, :partner, :partner_id),
              last_order: one(:orders, :last_order, :last_id)
            }
          ),
        orders:
          relation("hp_orders", [title: :string, buyer_id: :integer], %{
            buyer: one(:people, :buyer, :buyer_id)
          }),
        lines:
          relation("hp_lines", [order_id: :integer, cost: :integer, item_id: :integer], %{
            item: one(:items_list, :item, :item_id)
          }),
        items_list: relation("hp_items", [label: :string], %{})
      },
      joins: %{
        buyer: %{
          type: :left,
          joins: %{
            partner: %{type: :left},
            last_order: %{type: :left, joins: %{buyer: %{type: :left}}}
          }
        },
        people: %{type: :left, joins: %{partner: %{type: :left}}},
        lines: %{type: :left, joins: %{item: %{type: :left}}},
        items: %{type: :left}
      }
    }
  end

  defp relation(table, columns, associations) do
    columns = [{:id, :integer} | columns]

    %{
      source_table: table,
      primary_key: :id,
      fields: Keyword.keys(columns),
      columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
      associations: associations
    }
  end

  defp one(schema, field, key),
    do: %{queryable: schema, field: field, owner_key: key, related_key: :id, cardinality: :one}

  defp many(schema, field, key),
    do: %{queryable: schema, field: field, owner_key: :id, related_key: key, cardinality: :many}
end
