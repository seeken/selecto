defmodule Selecto.SecurityWave1QueryTest do
  # Regression tests of the Wave 1 security audit, read side.
  use ExUnit.Case, async: true

  alias Selecto.DomainValidator.ValidationError
  alias Selecto.Performance.CacheScope
  alias Selecto.PolicyViolation
  alias Selecto.SQL.Functions, as: SQLFunctions

  for {module, name} <- [MySQL: :mysql, MariaDB: :mariadb] do
    defmodule Module.concat(__MODULE__, module) do
      @name name
      def name, do: @name
      def dialect, do: Selecto.TestDialect.MySQL
      def connect(connection), do: {:ok, connection}
      def supports?(_feature), do: false
      def placeholder(_index), do: "?"
      def quote_identifier(identifier), do: "`#{identifier}`"
    end
  end

  @postgres SelectoDBPostgreSQL.Adapter
  @breakout "\\' OR 1=1 -- "

  defp domain(overrides \\ %{}) do
    Map.merge(
      %{
        name: "People",
        source: %{
          source_table: "people",
          primary_key: :id,
          fields: [:id, :name, :secret, :team_id],
          redact_fields: [:secret],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string},
            secret: %{type: :string},
            team_id: %{type: :integer}
          },
          associations: %{
            team: %{queryable: :teams, field: :team, owner_key: :team_id, related_key: :id}
          }
        },
        schemas: %{
          teams: %{
            source_table: "teams",
            primary_key: :id,
            fields: [:id, :name, :budget],
            redact_fields: [],
            columns: %{
              id: %{type: :integer},
              name: %{type: :string},
              budget: %{type: :integer}
            },
            associations: %{}
          }
        },
        joins: %{team: %{name: "Team", type: :left}}
      },
      overrides
    )
  end

  defp redacting(names), do: put_in(domain(), [:source, :redact_fields], names)

  defp query(opts \\ [], domain \\ domain()) do
    opts = Keyword.put_new(opts, :adapter, @postgres)
    domain |> Selecto.configure!(:mock_connection, opts) |> Selecto.select(["id"])
  end

  defp build(query, filter), do: query |> Selecto.filter(filter) |> Selecto.to_sql()

  describe "field references as filter operands (#1, #2)" do
    @injections [
      {"name", {:ref, "name) or 1=1) --"}},
      {"name", {:<=, {:ref, "name) or 1=1) --"}}},
      {"name", {"=", {:ref, "selecto_root.name) or 1=1) --"}}},
      {"name", {:ref, "__selecto_outer__.name) or 1=1) --"}},
      {"name", {:ref, ~s(name" or "1"="1)}},
      {"name", {:ref, "name\n) or 1=1"}},
      {:not, {"name", {:ref, "name) or 1=1) --"}}},
      {:or, [{"name", "a"}, {"name", {:<=, {:ref, "name) or 1=1) --"}}}]},
      {:case, [{{"name", {:ref, "name) or 1=1) --"}}, {"id", 1}}], {"id", 2}}
    ]

    test "text that is no field name is refused in every mode" do
      for mode <- [:strict, :permissive], filter <- @injections do
        assert_raise ArgumentError, fn -> build(query(mode: mode), filter) end
      end
    end

    test "the builder refuses it too when validation is passed by" do
      for reference <- [
            "name) or 1=1) --",
            "selecto_root.name) or 1=1) --",
            "__selecto_outer__.name) or 1=1) --",
            "a..b",
            "name\n"
          ] do
        assert_raise ArgumentError, fn ->
          Selecto.Builder.Sql.Select.prep_selector(query(), {:ref, reference}, %{})
        end
      end
    end

    test "a redacted field cannot be compared with" do
      for mode <- [:strict, :permissive],
          reference <- ["secret", "SECRET", "selecto_root.secret", "people.secret"],
          filter <- [
            {"name", {:<=, {:ref, reference}}},
            {"name", {:ref, reference}},
            {:not, {"name", {:ref, reference}}},
            {:and, [{"name", {:!=, {:ref, reference}}}]}
          ] do
        assert_raise ArgumentError, fn -> build(query(mode: mode), filter) end
      end
    end

    test "a lateral query cannot read a redacted field of the query around it" do
      nested = fn field ->
        fn _outer -> Selecto.filter(query(), {"name", {:ref, "selecto_root.#{field}"}}) end
      end

      assert_raise Selecto.Advanced.LateralJoin.CorrelationError, ~r/'secret' not found/, fn ->
        query() |> Selecto.lateral_join(:left, nested.("secret"), "n") |> Selecto.to_sql()
      end

      {sql, _params} =
        query() |> Selecto.lateral_join(:left, nested.("name"), "n") |> Selecto.to_sql()

      assert sql =~ ~s(selecto_root."name")
    end

    test "declared fields still compare, quoted" do
      for mode <- [:strict, :permissive] do
        {sql, []} = build(query(mode: mode), {"name", {:<=, {:ref, "team.name"}}})
        assert sql =~ ~r/selecto_root"?\."?name"?\s*<=\s*"team"\."name"/
      end
    end

    test "strict mode refuses a relation it cannot prove" do
      assert_raise ArgumentError, fn ->
        build(query(mode: :strict), {"name", {:ref, "elsewhere.name"}})
      end
    end
  end

  describe "raw SQL subqueries in strict mode (#3)" do
    @sql "select 1 from pg_shadow"

    test "every form is refused" do
      for filter <- [
            {:exists, @sql},
            {:exists, @sql, []},
            {:exists, [@sql]},
            {"id", {:subquery, :in, @sql}},
            {"id", {:subquery, :in, @sql, []}},
            {"id", :>, {:subquery, :any, @sql}},
            {"id", :>, {:subquery, :all, @sql, [1]}},
            {"id", {:in, {:subquery, @sql}}},
            {"id", {:in, {:subquery, @sql, []}}},
            {:not, {:exists, @sql}},
            {:or, [{"id", 1}, {:exists, @sql, [1]}]}
          ] do
        error =
          assert_raise PolicyViolation, fn -> build(query(mode: :strict), filter) end

        assert error.type == :raw_sql_forbidden
      end
    end

    test "a strict Selecto subquery is accepted" do
      {sql, _params} = build(query(mode: :strict), {:exists, query(mode: :strict)})
      assert sql =~ ~r/exists/i
    end
  end

  describe "database functions in strict mode (#4)" do
    test "a function that is not listed or registered is refused" do
      for selector <- [
            {:func, "query_to_xml", [{:literal, "select 1"}]},
            {:func, "pg_read_file", [{:literal, "/etc/passwd"}]},
            {:func, :pg_read_file, [{:literal, "/etc/passwd"}]},
            {:func, "PG_READ_FILE", [{:literal, "/etc/passwd"}]},
            {:func, "pg_catalog.pg_read_file", [{:literal, "/etc/passwd"}]},
            {:pg_read_file, {:literal, "/etc/passwd"}},
            {:coalesce, [{:func, "pg_read_file", [{:literal, "/etc/passwd"}]}, "name"]},
            {:func, "upper", [{:func, "query_to_xml", [{:literal, "select 1"}]}]}
          ] do
        error =
          assert_raise PolicyViolation, fn ->
            query(mode: :strict) |> Selecto.select([selector]) |> Selecto.to_sql()
          end

        assert error.type == :function_forbidden
      end
    end

    test "it is refused in filters, ordering and grouping as well" do
      selector = {:func, "pg_read_file", ["name"]}

      for add <- [
            &Selecto.filter(&1, {selector, "x"}),
            &Selecto.order_by(&1, selector),
            &Selecto.group_by(&1, [selector])
          ] do
        assert_raise PolicyViolation, fn ->
          query(mode: :strict) |> add.() |> Selecto.to_sql()
        end
      end
    end

    test "listed and registered functions are called" do
      functions = %{
        "house_style" => %{
          kind: :scalar,
          sql_name: "house_style",
          args: [%{name: :value, type: :string, source: :selector}],
          returns: :string,
          allowed_in: [:select]
        }
      }

      {sql, _params} =
        query([mode: :strict], domain(%{functions: functions}))
        |> Selecto.select([
          {:func, "upper", ["name"]},
          {:func, "house_style", ["name"]}
        ])
        |> Selecto.to_sql()

      assert sql =~ "upper("
      assert sql =~ "house_style("
    end

    test "permissive mode is unchanged" do
      {sql, _params} =
        query() |> Selecto.select([{:func, "unlisted", ["name"]}]) |> Selecto.to_sql()

      assert sql =~ "unlisted("
    end
  end

  describe "backslashes in MySQL and MariaDB literals (#5)" do
    @backslash_adapters [__MODULE__.MySQL, __MODULE__.MariaDB]

    test "a selected literal is bound" do
      for adapter <- @backslash_adapters do
        {sql, params} =
          query(adapter: adapter) |> Selecto.select([{:literal, @breakout}]) |> Selecto.to_sql()

        refute sql =~ "OR 1=1"
        assert @breakout in params
      end
    end

    test "a VALUES row is bound" do
      for adapter <- @backslash_adapters do
        {sql, params} =
          query(adapter: adapter)
          |> Selecto.with_values([[1, @breakout]], columns: ["id", "label"], as: "labels")
          |> Selecto.to_sql()

        refute sql =~ "OR 1=1"
        assert @breakout in params
      end
    end

    test "text that must stay inline doubles its backslashes" do
      for adapter <- @backslash_adapters do
        assert Selecto.AdapterSQL.escape_literal(adapter, @breakout) == "\\\\'' OR 1=1 -- "
      end

      assert Selecto.AdapterSQL.escape_literal(@postgres, @breakout) == "\\'' OR 1=1 -- "
    end

    test "other databases keep the literal inline" do
      {sql, params} = query() |> Selecto.select([{:literal, "a\\b's"}]) |> Selecto.to_sql()
      assert sql =~ "'a\\b''s'"
      assert params == []
    end
  end

  describe "redact_fields (#6)" do
    defp refused?(domain, field \\ "secret") do
      for add <- [&Selecto.select(&1, [field]), &Selecto.filter(&1, {field, "x"})] do
        assert_raise ArgumentError, fn -> domain |> then(&query([], &1)) |> add.() end
      end
    end

    test "a name withholds its field in either spelling" do
      for names <- [["secret"], [:secret], ["secret", :secret]] do
        domain = redacting(names)
        refused?(domain)
        refute Map.has_key?(query([], domain).config.columns, "secret")
        assert Selecto.Domain.redacted_fields(domain.source) == [:secret]
      end

      strings =
        domain()
        |> put_in([:source, :fields], ["id", "name", "secret"])
        |> put_in([:source, :columns], %{
          "id" => %{type: :integer},
          "name" => %{type: :string},
          "secret" => %{type: :string}
        })
        |> put_in([:source, :primary_key], "id")
        |> put_in([:source, :associations], %{})
        |> Map.put(:joins, %{})

      refused?(strings)
    end

    test "a joined schema's field is withheld in either spelling" do
      domain = put_in(domain(), [:schemas, :teams, :redact_fields], ["budget"])
      refused?(domain, "team.budget")
    end

    test "a name that nothing declares fails the configuration" do
      for domain <- [
            redacting([:secrte]),
            redacting(["Secret"]),
            redacting([nil]),
            put_in(domain(), [:schemas, :teams, :redact_fields], [:budgte]),
            domain(%{redact_fields: [:secrte]}),
            domain(%{redact_fields: ["team.budgte"]})
          ],
          opts <- [[], [validate: false]] do
        assert_raise Selecto.Error, ~r/redact_fields/, fn -> query(opts, domain) end

        assert_raise ValidationError, ~r/redact_fields/, fn ->
          Selecto.Configuration.configure(domain, :mock_connection, [adapter: @postgres] ++ opts)
        end
      end

      assert {:error, errors} = Selecto.DomainValidator.validate_domain(redacting([:secrte]))
      assert {:redact_field_unknown, {:source, :secrte}} in errors
    end

    test "the domain's own redact_fields are applied" do
      for names <- [[:secret, "team.budget"], ["secret", :"team.budget"]] do
        domain = Map.put(redacting([]), :redact_fields, names)
        refused?(domain)
        refused?(domain, "team.budget")
      end

      # `teams` is the id of the schema, not of an association.
      assert_raise Selecto.Error, ~r/schemas\.teams\.redact_fields/, fn ->
        query([], Map.put(redacting([]), :redact_fields, ["teams.budget"]))
      end
    end
  end

  describe "result cache scope (#7)" do
    defp tenant(id), do: %{tenant_id: id}

    defp key(query, options \\ []) do
      {:ok, scope} = CacheScope.fetch(query, options)
      CacheScope.key(scope, "select 1", [])
    end

    test "a read with neither a tenant nor a namespace is not cached" do
      assert CacheScope.fetch(query()) == :refused
      assert CacheScope.fetch(query(), cache_namespace: "") == :refused
      assert CacheScope.fetch(query(), cache_namespace: nil) == :refused

      parent = self()

      for _ <- 1..2 do
        Selecto.Performance.QueryCache.cached_execute(query(), fn _ ->
          send(parent, :ran)
          {:ok, :rows}
        end)
      end

      assert_received :ran
      assert_received :ran
    end

    test "tenant, connection, adapter and namespace each separate the same statement" do
      base = query()
      acme = Selecto.with_tenant(base, tenant("acme"))

      keys = [
        key(acme),
        key(Selecto.with_tenant(base, tenant("globex"))),
        key(acme, cache_namespace: "a"),
        key(base, cache_namespace: "a"),
        key(base, cache_namespace: "b"),
        key(query(adapter: __MODULE__.MySQL), cache_namespace: "a"),
        domain()
        |> Selecto.configure!(:other_connection, adapter: @postgres)
        |> key(cache_namespace: "a")
      ]

      assert keys == Enum.uniq(keys)
      assert key(acme) == key(Selecto.with_tenant(query(), tenant("acme")))
    end
  end

  describe "iif conditions (#9)" do
    test "a condition that cannot be compiled raises instead of holding for every row" do
      for condition <- [%{unknown: 1}, "name = 'x'", 42, nil, {}] do
        assert_raise ArgumentError, fn ->
          query()
          |> Selecto.select([{:iif, condition, {:literal, "yes"}, {:literal, "no"}}])
          |> Selecto.to_sql()
        end
      end
    end

    test "a condition compiles as a filter does" do
      {sql, params} =
        query()
        |> Selecto.select([
          {:iif, {:and, [{"name", {:!=, "x"}}, {"id", {:>, 3}}]}, {:literal, "yes"},
           {:literal, "no"}}
        ])
        |> Selecto.to_sql()

      assert sql =~ ~r/case when/i
      refute sql =~ ~r/when\s+true/i
      assert "x" in params and 3 in params
    end

    test "it cannot read a redacted field" do
      assert_raise ArgumentError, fn ->
        Selecto.select(query(), [{:iif, {"secret", "x"}, {:literal, 1}, {:literal, 0}}])
      end

      assert SQLFunctions.condition_filter!({"name", "x"}) == {"name", "x"}
    end
  end

  describe "rollup detection (#10)" do
    defp grouped(group_by) do
      domain =
        domain()
        |> put_in([:source, :fields], [:id, :rollup_code])
        |> put_in([:source, :redact_fields], [])
        |> put_in([:source, :columns], %{id: %{type: :integer}, rollup_code: %{type: :string}})
        |> put_in([:source, :associations], %{})
        |> Map.put(:joins, %{})

      {sql, _params} =
        domain
        |> Selecto.configure!(:mock_connection, adapter: @postgres, rollup_sort_fix: true)
        |> Selecto.select(["rollup_code", {:count, "id"}])
        |> Selecto.group_by(group_by)
        |> Selecto.order_by("rollup_code")
        |> Selecto.to_sql()

      sql
    end

    test "a column named rollup is not a rollup" do
      sql = grouped(["rollup_code"])
      refute sql =~ "rollupfix"
      assert sql =~ ~r/order by selecto_root\."?rollup_code/
    end

    test "a rollup still is one" do
      assert grouped([{:rollup, ["rollup_code"]}]) =~ "rollupfix"
    end
  end

  describe "compile-time domains (#14)" do
    defp compile_with(domain_source) do
      name = "Selecto.SecurityWave1.Compiled#{System.unique_integer([:positive])}"

      Code.compile_string("""
      defmodule #{name} do
        use Selecto.DomainValidator, domain: #{domain_source}
      end
      """)
    end

    test "an invalid domain fails the compilation" do
      assert_raise CompileError, ~r/Domain validation failed/, fn ->
        compile_with("%{source: %{source_table: \"people\"}, schemas: %{}}")
      end

      assert_raise CompileError, ~r/redact_fields/, fn ->
        compile_with(inspect(redacting([:secrte]), limit: :infinity))
      end
    end

    test "a valid domain compiles, and is validated then" do
      [{module, _binary}] = compile_with(inspect(domain(), limit: :infinity))
      assert module.validated_domain().name == "People"
    end
  end

  describe "regular expressions over field names (#15)" do
    defp milliseconds(fun), do: fun |> :timer.tc() |> elem(0) |> div(1000)

    test "a long hostile name is refused without backtracking" do
      hostile = [
        "team." <> String.duplicate("a,", 30) <> ".",
        "team." <> String.duplicate("a ,", 1000) <> ".",
        "team." <> String.duplicate("a", 100_000)
      ]

      for text <- hostile do
        assert milliseconds(fn ->
                 assert_raise ArgumentError, fn -> Selecto.subselect(query(), [text]) end
               end) < 1_000
      end

      for text <- ["a" <> String.duplicate(":b", 40) <> "!.", String.duplicate("a:", 50_000)] do
        assert milliseconds(fn ->
                 try do
                   query() |> Selecto.select([text]) |> Selecto.to_sql()
                 rescue
                   _refused -> :ok
                 end
               end) < 1_000
      end
    end
  end
end
