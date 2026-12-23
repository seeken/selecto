defmodule Selecto.WithheldSecondNameTest do
  use ExUnit.Case, async: false

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE sn_regions(id INTEGER PRIMARY KEY,label TEXT)",
          "CREATE TABLE sn_makers(id INTEGER PRIMARY KEY,name TEXT,code TEXT,region_id INTEGER)",
          "CREATE TABLE sn_items(id INTEGER PRIMARY KEY,title TEXT,cost INTEGER,maker_id INTEGER)",
          "INSERT INTO sn_regions VALUES(1,'North'),(2,'South')",
          "INSERT INTO sn_makers VALUES(1,'Acme','A1',1),(2,'Beta','B2',2)",
          "INSERT INTO sn_items VALUES(1,'one',10,1),(2,'two',20,2)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  # The three places that withhold a schema's column.
  @makers_name [
    top: &__MODULE__.top/1,
    relation: &__MODULE__.relation/1,
    column: &__MODULE__.column/1
  ]

  def top(domain), do: Map.put(domain, :redact_fields, ["maker.name"])
  def relation(domain), do: put_in(domain, [:schemas, :makers, :redact_fields], [:name])

  def column(domain),
    do: put_in(domain, [:schemas, :makers, :columns, :name, :redacted], true)

  describe "a star dimension's display column" do
    test "goes with the withheld column it shows, wherever a query takes a field", %{db: db} do
      star = domain(%{maker: %{type: :star_dimension}})

      open = configure(star, db)
      assert rows(Selecto.select(open, ["id", "maker_display"])) == [[1, "Acme"], [2, "Beta"]]
      assert is_map_key(Selecto.available_fields(open), "maker_display")

      for {_place, withhold} <- @makers_name, opts <- [[], [mode: :strict]] do
        query = configure(withhold.(star), db, opts)
        refute_readable(query, "maker_display")
        refute is_map_key(Selecto.available_fields(query), "maker.maker_display")
        refute is_map_key(Selecto.available_fields(query), "maker_display")
        refute Map.has_key?(query.config.columns, "maker_display")
        refute Map.has_key?(query.config.joins.maker.config.custom_filters, "maker_facet")
      end
    end

    test "stays where another column of the dimension is withheld", %{db: db} do
      star = domain(%{maker: %{type: :star_dimension}}) |> withhold_maker([:code])

      assert star |> configure(db) |> Selecto.select(["maker_display"]) |> rows() ==
               [["Acme"], ["Beta"]]
    end

    test "goes under a fallback to the owner key and on a nested dimension", %{db: db} do
      fallback = %{maker: %{type: :star_dimension, display_fallback: :dimension_key}}
      refute_readable(fallback |> domain() |> relation() |> configure(db), "maker_display")

      nested =
        domain(%{
          maker: %{
            type: :star_dimension,
            joins: %{region: %{type: :snowflake_dimension, display_field: :label}}
          }
        })

      assert nested |> configure(db) |> Selecto.select(["region_display"]) |> rows() ==
               [["North"], ["South"]]

      withheld = put_in(nested, [:schemas, :regions, :redact_fields], [:label])
      refute_readable(configure(withheld, db), "region_display")

      assert withheld |> configure(db) |> Selecto.select(["maker_display"]) |> rows() ==
               [["Acme"], ["Beta"]]
    end
  end

  test "a tagging join's list and facet go with the withheld tag field", %{db: db} do
    tagging = domain(%{maker: %{type: :tagging}})
    assert Map.has_key?(configure(tagging, db).config.columns, "maker_list")

    query = tagging |> relation() |> configure(db)
    refute_readable(query, "maker_list")
    refute Map.has_key?(query.config.joins.maker.config.custom_filters, "maker_filter")
  end

  test "a hierarchy's paths go with a withheld key, and its level stays", %{db: db} do
    hierarchy =
      domain(%{
        maker: %{type: :hierarchical, hierarchy_type: :adjacency_list, parent_field: :region_id}
      })

    names = ["maker_path", "maker_path_array", "maker_level"]
    columns = configure(hierarchy, db).config.columns
    assert Enum.all?(names, &Map.has_key?(columns, &1))

    for key <- [:id, :region_id] do
      columns = configure(withhold_maker(hierarchy, [key]), db).config.columns
      assert Enum.filter(names, &Map.has_key?(columns, &1)) == ["maker_level"]
    end
  end

  test "a column the author declares under such a name stays", %{db: db} do
    star =
      domain(%{
        maker: %{
          type: :star_dimension,
          custom_columns: %{"maker_display" => %{name: "Maker", select: "maker.code"}}
        }
      })

    assert star |> relation() |> configure(db) |> Selecto.select(["maker_display"]) |> rows() ==
             [["A1"], ["B2"]]
  end

  defp refute_readable(query, name) do
    rows = Selecto.select(query, ["id"])

    for {place, build} <- [
          select: fn -> Selecto.select(query, [name]) end,
          filter: fn -> Selecto.filter(rows, {name, "x"}) end,
          order: fn -> Selecto.order_by(rows, [{:desc, name}]) end,
          group: fn -> query |> Selecto.select([{:count}]) |> Selecto.group_by([name]) end,
          aggregate: fn -> Selecto.select(query, [{:field, {:max, name}, "n"}]) end,
          function: fn -> Selecto.select(query, [{:field, {:upper, name}, "n"}]) end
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

      assert message =~ "'#{name}' not found", "#{place}: #{message}"
      refute message =~ ~r/redact|withh|hidden/i
    end
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.order_by(["id"]) |> Selecto.execute()

    rows
  end

  defp withhold_maker(domain, fields),
    do: put_in(domain, [:schemas, :makers, :redact_fields], fields)

  defp configure(domain, db, opts \\ []),
    do: Selecto.configure!(domain, db, [adapter: Adapter] ++ opts)

  defp domain(joins) do
    %{
      name: "items",
      source: %{
        source_table: "sn_items",
        primary_key: :id,
        fields: [:id, :title, :cost, :maker_id],
        columns: %{
          id: %{type: :integer},
          title: %{type: :string},
          cost: %{type: :integer},
          maker_id: %{type: :integer}
        },
        associations: %{maker: one(:makers, :maker, :maker_id)}
      },
      schemas: %{
        makers: %{
          source_table: "sn_makers",
          primary_key: :id,
          fields: [:id, :name, :code, :region_id],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string},
            code: %{type: :string},
            region_id: %{type: :integer}
          },
          associations: %{region: one(:regions, :region, :region_id)}
        },
        regions: %{
          source_table: "sn_regions",
          primary_key: :id,
          fields: [:id, :label],
          columns: %{id: %{type: :integer}, label: %{type: :string}},
          associations: %{}
        }
      },
      joins: joins
    }
  end

  defp one(schema, field, key),
    do: %{queryable: schema, field: field, owner_key: key, related_key: :id, cardinality: :one}
end
