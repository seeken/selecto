defmodule SelectoTest.KeyReferenceCases do
  @moduledoc """
  A column that names a row of another table is checked in a write, also where it is the
  primary key of its own row or a part of it: the row has to be there, and be the tenant's own
  or shared. Tenant 7 has account 1 and order 1, tenant 8 has account 2 and order 2.
  """

  # The tests of an adapter that writes load this file and give the `adapter`, which has to
  # open a database in memory.
  defmacro __using__(opts) do
    quote location: :keep do
      @adapter unquote(opts[:adapter])

      @setup [
        "CREATE TABLE accounts (id INTEGER PRIMARY KEY, tenant_id INT, name TEXT)",
        "CREATE TABLE profiles (id INT PRIMARY KEY, tenant_id INT, name TEXT, UNIQUE (tenant_id, id))",
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INT, name TEXT)",
        "CREATE TABLE kinds (id INTEGER PRIMARY KEY, name TEXT)",
        "CREATE TABLE places (region INT, no INT, tenant_id INT, name TEXT, PRIMARY KEY (region, no))",
        "CREATE TABLE marks (order_id INT, kind_id INT, tenant_id INT, note TEXT, PRIMARY KEY (order_id, kind_id), UNIQUE (tenant_id, order_id, kind_id))",
        "CREATE TABLE visits (id INTEGER PRIMARY KEY, tenant_id INT, firm INT, account_id INT, region INT, no INT)",
        "INSERT INTO accounts VALUES (1,7,'own'),(2,8,'other'),(3,7,'own too')",
        "INSERT INTO orders VALUES (1,7,'own'),(2,8,'other')",
        "INSERT INTO kinds VALUES (1,'red'),(2,'blue')",
        "INSERT INTO places VALUES (1,1,7,'own'),(1,2,8,'other')"
      ]

      @integer %{"type" => "integer"}
      @key %{"type" => "integer", "write" => ["insert"]}
      @given %{"type" => "integer", "write" => ["insert", "update"]}
      @text %{"type" => "string", "write" => ["insert", "update"]}
      @tenant %{"tenant" => "tenant_id"}
      @all %{
        "insert" => %{},
        "update" => %{},
        "delete" => %{},
        "upsert" => %{"conflict_targets" => [["tenant_id", "id"]]}
      }

      setup do
        {:ok, connection} = @adapter.connect(database: ":memory:")
        for sql <- @setup, do: {:ok, _} = @adapter.execute(connection, sql, [], [])
        %{connection: connection}
      end

      defp stored(connection, sql) do
        {:ok, %{rows: rows}} = @adapter.execute(connection, sql, [], [])
        rows
      end

      defp table(name, key, rows, columns, associations \\ %{}) do
        %{
          "source_table" => name,
          "primary_key" => key,
          "rows" => rows,
          "columns" => columns,
          "associations" => associations
        }
      end

      defp to_one(to, on, more \\ %{}) do
        Map.merge(%{"to" => to, "on" => on, "cardinality" => "one", "join" => "left"}, more)
      end

      defp accounts,
        do: table("accounts", "id", @tenant, %{"id" => @integer, "tenant_id" => @integer})

      defp orders,
        do: table("orders", "id", @tenant, %{"id" => @integer, "tenant_id" => @integer})

      defp kinds, do: table("kinds", "id", "shared", %{"id" => @integer})

      defp document(name, source, schemas, writes \\ @all) do
        %{
          "schema_version" => 3,
          "domain_version" => "1",
          "name" => name,
          "source" => source,
          "schemas" => schemas,
          "writes" => writes
        }
      end

      defp profiles(association) do
        document(
          "profiles",
          table(
            "profiles",
            "id",
            @tenant,
            %{"id" => @key, "tenant_id" => @integer, "name" => @text},
            %{"account" => association}
          ),
          %{"accounts" => accounts()}
        )
      end

      defp marks do
        document(
          "marks",
          table(
            "marks",
            ["order_id", "kind_id"],
            @tenant,
            %{"order_id" => @key, "kind_id" => @key, "tenant_id" => @integer, "note" => @text},
            %{
              "order" => to_one("orders", %{"order_id" => "id"}),
              "kind" => to_one("kinds", %{"kind_id" => "id"})
            }
          ),
          %{"orders" => orders(), "kinds" => kinds()},
          put_in(@all["upsert"], %{"conflict_targets" => [["tenant_id", "order_id", "kind_id"]]})
        )
      end

      defp engine(connection, document, tenant \\ 7) do
        {:ok, domain} = document |> Jason.encode!() |> Selecto.Domain.load_json()

        domain
        |> Selecto.configure!(connection, adapter: @adapter)
        |> Selecto.with_tenant(tenant)
      end

      defp insert(connection, document, values) do
        engine = engine(connection, document)
        engine |> Selecto.write() |> SelectoUpdato.insert(values) |> SelectoUpdato.execute()
      end

      defp upsert(connection, document, values, conflict) do
        connection
        |> engine(document)
        |> Selecto.write()
        |> SelectoUpdato.upsert(values)
        |> SelectoUpdato.conflict_target(conflict)
        |> SelectoUpdato.execute()
      end

      for on <- [%{"id" => "id"}, %{"tenant_id" => "tenant_id", "id" => "id"}] do
        @tag on: on
        test "a primary key that names a row, by #{Enum.join(Map.keys(on), " and ")}", context do
          %{connection: connection, on: on} = context
          document = profiles(to_one("accounts", on))
          all = "SELECT id, tenant_id FROM profiles ORDER BY id"

          for {id, name} <- [{2, "another tenant's"}, {9, "none"}] do
            assert {:error, %{type: :cardinality_mismatch}} =
                     insert(connection, document, %{"id" => id, "name" => name})

            assert {:error, _} =
                     upsert(connection, document, %{"id" => id, "name" => name}, [
                       "tenant_id",
                       "id"
                     ])
          end

          # The database would make a key that names nobody.
          assert {:error, _} = insert(connection, document, %{"name" => "without a key"})
          assert stored(connection, all) == []

          assert {:ok, _} = insert(connection, document, %{"id" => 1, "name" => "own"})

          assert {:ok, _} =
                   upsert(connection, document, %{"id" => 3, "name" => "own"}, ["tenant_id", "id"])

          assert stored(connection, all) == [[1, 7], [3, 7]]
        end
      end

      test "a primary key that names a row which it owns is no reference", context do
        %{connection: connection} = context
        owned = to_one("accounts", %{"id" => "id"}, %{"owned" => true})
        assert {:ok, _} = insert(connection, profiles(owned), %{"id" => 9, "name" => "first"})
        assert stored(connection, "SELECT id FROM profiles") == [[9]]
      end

      test "each part of a primary key that names a row", %{connection: connection} do
        all = "SELECT order_id, kind_id, tenant_id FROM marks"
        key = ["tenant_id", "order_id", "kind_id"]

        for {order, kind} <- [{2, 1}, {9, 1}, {1, 9}] do
          values = %{"order_id" => order, "kind_id" => kind, "note" => "x"}
          assert {:error, _} = insert(connection, marks(), values)
          assert {:error, _} = upsert(connection, marks(), values, key)
        end

        assert {:error, _} = insert(connection, marks(), %{"order_id" => 1, "note" => "x"})
        assert stored(connection, all) == []

        assert {:ok, _} = insert(connection, marks(), %{"order_id" => 1, "kind_id" => 1})
        assert {:ok, _} = upsert(connection, marks(), %{"order_id" => 1, "kind_id" => 2}, key)
        assert Enum.sort(stored(connection, all)) == [[1, 1, 7], [1, 2, 7]]
      end

      test "the same in rows below", %{connection: connection} do
        below = %{
          "to" => "marks",
          "on" => %{"id" => "order_id"},
          "cardinality" => "many",
          "join" => "left",
          "owned" => true,
          "write" => ["insert", "update", "delete"]
        }

        marks = marks()["source"] |> put_in(["columns", "order_id"], @integer)

        document =
          document(
            "orders",
            %{orders() | "associations" => %{"marks" => below}}
            |> put_in(["columns", "name"], @text),
            %{"marks" => marks, "kinds" => kinds(), "orders" => orders()}
          )

        write = fn changes ->
          connection
          |> engine(document)
          |> Selecto.write()
          |> SelectoUpdato.filter({"id", 1})
          |> SelectoUpdato.anchor(%{"marks" => Map.put(changes, "mode", "delta")})
          |> SelectoUpdato.execute()
        end

        all = "SELECT order_id, kind_id, tenant_id, note FROM marks ORDER BY order_id"
        {:ok, _} = @adapter.execute(connection, "INSERT INTO marks VALUES (2, 2, 8, 'x')", [], [])

        assert {:error, _} = write.(%{"create" => [%{"kind_id" => 9, "note" => "x"}]})
        assert stored(connection, all) == [[2, 2, 8, "x"]]
        assert {:ok, _} = write.(%{"create" => [%{"kind_id" => 2, "note" => "x"}]})
        assert stored(connection, all) == [[1, 2, 7, "x"], [2, 2, 8, "x"]]

        key = %{"kind_id" => 2}
        assert {:ok, _} = write.(%{"update" => [Map.put(key, "note", "y")]})
        assert stored(connection, all) == [[1, 2, 7, "y"], [2, 2, 8, "x"]]

        for other <- [%{"order_id" => 2, "kind_id" => 2}, %{"kind_id" => 1}] do
          assert {:error, _} = write.(%{"update" => [Map.put(other, "note", "y")]})
          assert {:error, _} = write.(%{"delete" => [other]})
        end

        assert stored(connection, all) == [[1, 2, 7, "y"], [2, 2, 8, "x"]]
        assert {:ok, _} = write.(%{"delete" => [key]})
        assert stored(connection, all) == [[2, 2, 8, "x"]]
      end

      test "an owned row that names its owner", %{connection: connection} do
        profile =
          to_one("profiles", %{"id" => "id"}, %{"owned" => true, "write" => ["insert", "update"]})

        profiles =
          profiles(to_one("source", %{"id" => "id"}))["source"]
          |> put_in(["columns", "id"], @integer)

        source =
          accounts()
          |> Map.put("associations", %{"profile" => profile})
          |> put_in(["columns", "id"], @key)
          |> put_in(["columns", "name"], @text)

        document = document("accounts", source, %{"profiles" => profiles})

        assert {:ok, _} =
                 insert(connection, document, %{
                   "id" => 20,
                   "name" => "new",
                   "profile" => %{"name" => "below"}
                 })

        assert stored(connection, "SELECT id, tenant_id, name FROM profiles") == [
                 [20, 7, "below"]
               ]
      end

      # Where the engine cannot check the whole key, it refuses the write.
      test "a reference by several columns", %{connection: connection} do
        places =
          table(
            "places",
            ["region", "no"],
            @tenant,
            Map.new(~w(region no tenant_id), &{&1, @integer})
          )

        columns = %{"id" => @key, "tenant_id" => @integer, "region" => @given, "no" => @given}
        place = to_one("places", %{"region" => "region", "no" => "no"})

        document =
          document("visits", table("visits", "id", @tenant, columns, %{"place" => place}), %{
            "places" => places
          })

        for {id, no} <- [{1, 2}, {2, 9}] do
          assert {:error, _} =
                   insert(connection, document, %{"id" => id, "region" => 1, "no" => no})
        end

        assert stored(connection, "SELECT id FROM visits") == []
        assert {:ok, _} = insert(connection, document, %{"id" => 3})
      end

      test "a reference that names the tenant of the other row beside its key", context do
        %{connection: connection} = context
        columns = %{"id" => @key, "firm" => @given, "account_id" => @given}
        account = to_one("accounts", %{"firm" => "tenant_id", "account_id" => "id"})

        below = %{
          "to" => "visits",
          "on" => %{"id" => "no"},
          "cardinality" => "many",
          "join" => "left",
          "owned" => true,
          "write" => ["insert"]
        }

        visits =
          table("visits", "id", "owned", Map.put(columns, "no", @integer), %{"account" => account})

        document =
          document(
            "orders",
            put_in(
              %{orders() | "associations" => %{"visits" => below}},
              ["columns", "name"],
              @text
            ),
            %{"visits" => visits, "accounts" => accounts()}
          )

        write = fn values ->
          connection
          |> engine(document)
          |> Selecto.write()
          |> SelectoUpdato.filter({"id", 1})
          |> SelectoUpdato.anchor(%{
            "visits" => %{"mode" => "delta", "create" => [Map.put(values, "id", 1)]}
          })
          |> SelectoUpdato.execute()
        end

        for {firm, account} <- [{8, 2}, {7, 2}, {8, 1}, {7, 9}] do
          assert {:error, _} = write.(%{"firm" => firm, "account_id" => account})
        end

        assert stored(connection, "SELECT id FROM visits") == []
        assert {:ok, _} = write.(%{})
        assert stored(connection, "SELECT id, no FROM visits") == [[1, 1]]
      end
    end
  end
end
