Code.require_file("elixir_domain.exs", __DIR__)

defmodule SelectoTest.JoinTablePairs do
  @moduledoc false
  # A join table counts as SQL counts it: a pair that it holds twice gives its target twice,
  # to a join, a list and an aggregate. A filter only asks whether a target is linked.
  #
  # Tenant 7 has product 1 with tag 1 twice and tag 2 once, and product 2 without a tag.
  # Tenant 8 shares the tags. Its product 3 has tag 1 twice, and one of its links names
  # product 1. The adapters' tests give `db`, an adapter with a connection. Each test runs
  # with the domain as Elixir code writes it, and with the same one in format 3.

  @tables [
    "CREATE TABLE products (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, name TEXT)",
    "CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE marks (id INTEGER PRIMARY KEY, tag_id INTEGER, name TEXT)",
    "CREATE TABLE links (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, product_id INTEGER, tag_id INTEGER)",
    "INSERT INTO products VALUES (1, 7, 'desk'), (2, 7, 'lamp'), (3, 8, 'chair')",
    "INSERT INTO tags VALUES (1, 'red'), (2, 'blue')",
    "INSERT INTO marks VALUES (1, 1, 'm1'), (2, 2, 'm2')",
    "INSERT INTO links VALUES (1, 7, 1, 1), (2, 7, 1, 1), (3, 7, 1, 2), (4, 8, 3, 1), (5, 8, 3, 1), (6, 8, 1, 2)"
  ]

  def create_tables(db), do: for(sql <- @tables, do: {:ok, _} = execute(db, sql))

  defp execute(db, sql), do: db.adapter.execute(db.connection, sql, [], [])

  defp relation(table, columns, extra \\ %{}) do
    Map.merge(
      %{
        "source_table" => table,
        "primary_key" => "id",
        "fields" => Enum.map(columns, &elem(&1, 0)),
        "columns" => Map.new(columns, fn {name, type} -> {name, %{"type" => type}} end),
        "associations" => %{}
      },
      extra
    )
  end

  defp aggregate(function, field) do
    %{
      "type" => "integer",
      "nullable" => true,
      "computed" => %{
        "kind" => "association_aggregate",
        "association" => "tags",
        "function" => function,
        "field" => field
      }
    }
  end

  def domain(3, join_type) do
    integer = %{"type" => "integer"}
    name = %{"type" => "string"}

    many =
      &Map.merge(%{"to" => &1, "cardinality" => "many", "join" => &2}, &3)

    through = %{
      "schema" => "links",
      "from" => %{"id" => "product_id"},
      "to" => %{"tag_id" => "id"}
    }

    document = %{
      "schema_version" => 3,
      "name" => "products",
      "source" => %{
        "source_table" => "products",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => integer,
          "tenant_id" => integer,
          "name" => name,
          "tag_count" => "count" |> aggregate("id") |> Map.delete("nullable"),
          "tag_sum" => "sum" |> aggregate("id") |> Map.delete("nullable")
        },
        "associations" => %{"tags" => many.("tags", join_type, %{"through" => through})}
      },
      "schemas" => %{
        "tags" => %{
          "source_table" => "tags",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{"id" => integer, "name" => name},
          "associations" => %{"marks" => many.("marks", "left", %{"on" => %{"id" => "tag_id"}})}
        },
        "links" => %{
          "source_table" => "links",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "columns" => Map.new(~w(id tenant_id product_id tag_id), &{&1, integer})
        },
        "marks" => %{
          "source_table" => "marks",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{"id" => integer, "tag_id" => integer, "name" => name}
        }
      }
    }

    {:ok, domain} = document |> Jason.encode!() |> Selecto.Domain.load_json()
    domain
  end

  def domain(nil, join_type) do
    products =
      relation("products", [{"id", "integer"}, {"tenant_id", "integer"}, {"name", "string"}], %{
        "tenant_field" => "tenant_id",
        "associations" => %{
          "tags" => %{
            "queryable" => "tags",
            "owner_key" => "id",
            "related_key" => "id",
            "cardinality" => "many",
            "through" => %{
              "table" => "links",
              "owner_key" => "product_id",
              "related_key" => "tag_id"
            }
          }
        }
      })
      |> Map.update!("fields", &(&1 ++ ["tag_count", "tag_sum"]))
      |> Map.update!(
        "columns",
        &Map.merge(&1, %{
          "tag_count" => aggregate("count", "id"),
          "tag_sum" => aggregate("sum", "id")
        })
      )

    tags =
      relation("tags", [{"id", "integer"}, {"name", "string"}], %{
        "associations" => %{
          "marks" => %{
            "queryable" => "marks",
            "owner_key" => "id",
            "related_key" => "tag_id",
            "cardinality" => "many"
          }
        }
      })

    links =
      relation("links", Enum.map(~w(id tenant_id product_id tag_id), &{&1, "integer"}), %{
        "tenant_field" => "tenant_id"
      })

    {:ok, domain} =
      SelectoTest.ElixirDomain.load(%{
        "name" => "products",
        "domain_version" => "1",
        "domain_fingerprint" => "sha256:" <> String.duplicate("a", 64),
        "source" => products,
        "schemas" => %{
          "tags" => tags,
          "links" => links,
          "marks" =>
            relation("marks", [{"id", "integer"}, {"tag_id", "integer"}, {"name", "string"}])
        },
        "joins" => %{
          "tags" => %{"type" => join_type, "joins" => %{"marks" => %{"type" => "left"}}}
        }
      })

    domain
  end

  def query(db, tenant, join_type \\ "left") do
    domain = domain(db[:format], join_type)
    query = Selecto.configure!(domain, db.connection, adapter: db.adapter)
    if tenant, do: Selecto.with_tenant(query, tenant), else: query
  end

  def rows(query) do
    {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    Enum.map(rows, fn row -> row |> as_list() |> Enum.map(&plain/1) end)
  end

  defp as_list(row) when is_tuple(row), do: Tuple.to_list(row)
  defp as_list(row), do: row

  # SQLite gives a list as text, and PostgreSQL a sum as a decimal.
  defp plain("[" <> _ = json), do: Jason.decode!(json)
  defp plain(%Decimal{} = value), do: Decimal.to_integer(value)
  defp plain(value), do: value

  defmacro __using__(_opts) do
    quote do
      alias SelectoTest.JoinTablePairs, as: Cases

      for {label, format} <- [{"", nil}, {"3 ", 3}] do
        @format format

        test "#{label}a join gives a target once for each of its pairs", %{db: db} do
          db = Map.put(db, :format, @format)
          select = &(&1 |> Selecto.select(["id", "tags.name"]) |> Cases.rows() |> Enum.sort())
          seven = [[1, "blue"], [1, "red"], [1, "red"]]

          assert select.(Cases.query(db, 7)) == seven ++ [[2, nil]]
          assert select.(Cases.query(db, 8)) == [[3, "red"], [3, "red"]]
          assert select.(Cases.query(db, 7, "inner")) == seven

          # Host code without a tenant: a link still belongs to the tenant of its product.
          if @format == nil,
            do:
              assert(select.(Cases.query(db, nil)) == seven ++ [[2, nil], [3, "red"], [3, "red"]])
        end

        test "#{label}a join beyond the target follows it", %{db: db} do
          db = Map.put(db, :format, @format)
          rows = db |> Cases.query(7) |> Selecto.select(["id", "tags.marks.name"]) |> Cases.rows()
          assert Enum.sort(rows) == [[1, "m1"], [1, "m1"], [1, "m2"], [2, nil]]
        end

        test "#{label}counts and groups of a join count the pairs", %{db: db} do
          db = Map.put(db, :format, @format)
          query = Cases.query(db, 7)
          assert query |> Selecto.select([{:count, "tags.id"}]) |> Cases.rows() == [[3]]

          assert query
                 |> Selecto.select(["tags.name", {:count, "tags.id"}])
                 |> Selecto.filter({"tags.name", :not_null})
                 |> Selecto.group_by(["tags.name"])
                 |> Cases.rows()
                 |> Enum.sort() == [["blue", 1], ["red", 2]]
        end

        test "#{label}a computed count and sum count the pairs", %{db: db} do
          db = Map.put(db, :format, @format)

          select =
            &(&1 |> Selecto.select(["id", "tag_count", "tag_sum"]) |> Cases.rows() |> Enum.sort())

          assert [[1, 3, 4], [2, _none, nil]] = select.(Cases.query(db, 7))
          assert [[3, 2, 2]] = select.(Cases.query(db, 8))

          if @format == nil,
            do: assert([[1, 3, 4], [2, _none, nil], [3, 2, 2]] = select.(Cases.query(db, nil)))
        end

        test "#{label}a list holds a target once for each of its pairs", %{db: db} do
          db = Map.put(db, :format, @format)

          select =
            &(&1
              |> Selecto.select(["id"])
              |> Selecto.subselect(["tags.name"])
              |> Cases.rows()
              |> Enum.sort())

          assert [[1, tags], [2, none]] = select.(Cases.query(db, 7))
          assert Enum.sort(tags) == ["blue", "red", "red"]
          assert none in [nil, []]

          if @format == nil do
            assert [[1, tags], [2, _none], [3, ["red", "red"]]] = select.(Cases.query(db, nil))
            assert Enum.sort(tags) == ["blue", "red", "red"]
          end
        end

        test "#{label}a related filter finds an owner once", %{db: db} do
          db = Map.put(db, :format, @format)

          exists =
            &(&1
              |> Selecto.select(["id"])
              |> Selecto.filter({:related_exists, "tags"})
              |> Cases.rows()
              |> Enum.sort())

          assert exists.(Cases.query(db, 7)) == [[1]]
          if @format == nil, do: assert(exists.(Cases.query(db, nil)) == [[1], [3]])
        end
      end

      test "3 host code without a tenant is refused", %{db: db} do
        query = db |> Map.put(:format, 3) |> Cases.query(nil) |> Selecto.select(["id"])
        assert {:error, %{code: :missing_tenant_scope}} = Selecto.execute(query)
      end
    end
  end
end
