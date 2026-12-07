defmodule Selecto.ReadClockIndependenceTest do
  use ExUnit.Case, async: true

  alias Selecto.Expr, as: X
  alias Selecto.ReadClock

  defmodule Dialect do
    for {name, arity} <- Selecto.TestDialect.PostgreSQL.__info__(:functions),
        {name, arity} != {:render_computed_value, 2} do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: apply(Selecto.TestDialect.PostgreSQL, unquote(name), [unquote_splicing(args)])
    end

    def render_computed_value(fragment, _query), do: {:ok, ["(", fragment.expression || "1", ")"]}
  end

  defmodule Recording do
    defmacro __using__(opts) do
      quote do
        defdelegate connect(connection), to: SelectoDBPostgreSQL.Adapter
        defdelegate placeholder(index), to: SelectoDBPostgreSQL.Adapter
        defdelegate quote_identifier(name), to: SelectoDBPostgreSQL.Adapter
        def dialect, do: Selecto.ReadClockIndependenceTest.Dialect
        def name, do: :postgresql

        unquote(opts[:do])
        def supports?(_feature), do: true

        # The test process is the connection: streams run in another process.
        def transaction(test, fun, _opts) do
          send(test, :begin)
          {:ok, fun.(test)}
        catch
          {:rollback, reason} -> {:error, reason}
        end

        def rollback(_test, reason), do: throw({:rollback, reason})

        def execute(test, "SELECT current_setting('TimeZone'), CURRENT_DATE", [], _opts) do
          send(test, :sample)
          {:ok, %{rows: [["America/Denver", ~D[2026-03-15]]]}}
        end

        def execute(test, sql, params, _opts) do
          send(test, {:statement, sql, params})
          {:ok, %{rows: [[1]], columns: ["id"]}}
        end

        def stream(test, sql, params, _opts) do
          send(test, {:statement, sql, params})
          {:ok, [[1], [2]], ["id"]}
        end
      end
    end
  end

  defmodule Adapter do
    use Recording, do: def(read_clock_independence, do: __MODULE__)
  end

  defmodule SilentAdapter do
    use Recording, []
  end

  defmodule TruthyAdapter do
    use Recording, do: def(read_clock_independence, do: true)
  end

  # Wraps Adapter, and delegates everything but the transaction, which the host
  # relies on to run before each read.
  defmodule WrappingAdapter do
    for {name, arity} <- Adapter.__info__(:functions), {name, arity} != {:transaction, 3} do
      args = Macro.generate_arguments(arity, __MODULE__)
      defdelegate unquote(name)(unquote_splicing(args)), to: Adapter
    end

    def transaction(test, fun, opts) do
      send(test, :tenant_set)
      Adapter.transaction(test, fun, opts)
    end
  end

  # Meets the contract itself, and says so.
  defmodule DeclaringWrapper do
    for {name, arity} <- Adapter.__info__(:functions), name != :read_clock_independence do
      args = Macro.generate_arguments(arity, __MODULE__)
      defdelegate unquote(name)(unquote_splicing(args)), to: Adapter
    end

    def read_clock_independence, do: __MODULE__
  end

  defmodule PoolAdapter do
    use Recording, do: def(read_clock_independence, do: __MODULE__)
    def stream_scope(_connection), do: :producer
  end

  @age ["days_between", ["field", "day"], ["now"]]

  defp relation do
    %{
      source_table: "events",
      primary_key: :id,
      fields: [:id, :parent_id, :name, :day, :at, :age],
      associations: %{},
      columns: %{
        id: %{type: :integer},
        parent_id: %{type: :integer},
        name: %{type: :string},
        day: %{type: :date},
        at: %{type: :utc_datetime},
        age: %{type: :integer, computed: %{kind: :expression, expression: @age}}
      }
    }
  end

  defp domain do
    parent = %{
      queryable: :parents,
      field: :parent,
      owner_key: :parent_id,
      related_key: :id,
      cardinality: :one
    }

    %{
      name: "Independence",
      source: %{relation() | associations: %{parent: parent}},
      schemas: %{parents: relation()},
      joins: %{parent: %{type: :left, name: "parent"}}
    }
  end

  defp with_function do
    Map.put(domain(), :functions, %{
      "host_day" => %{
        kind: :scalar,
        sql_name: "host_day",
        args: [%{name: :day, type: :date, source: :selector}],
        returns: :date,
        allowed_in: [:select]
      }
    })
  end

  defp query(domain \\ domain(), adapter \\ Adapter),
    do: Selecto.configure!(domain, self(), adapter: adapter) |> Selecto.select(["id"])

  # What reached the connection, in order.
  defp sent(acc \\ []) do
    receive do
      :begin -> sent([:begin | acc])
      :sample -> sent([:sample | acc])
      {:statement, _sql, _params} -> sent([:statement | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a primary-key read is one statement, with no transaction" do
    original = query() |> Selecto.filter([{"id", 1}])
    assert {:ok, {[[1]], _, _}} = Selecto.execute(original)
    assert_received {:statement, _sql, [1]}
    assert sent() == []
    refute Map.has_key?(original.set, :read_clock_resolved)
  end

  test "reads that never ask for the zone or today skip the sample" do
    base = query()

    independent = %{
      dates: Selecto.filter(base, [{"day", {:>, ~D[2026-01-01]}}]),
      aggregates:
        base
        |> Selecto.select(["name", {:count, "*"}, {:sum, "id"}, {:max, "day"}])
        |> Selecto.group_by(["name"]),
      join: Selecto.select(base, ["id", "parent.name"]),
      set: Selecto.union(base, Selecto.filter(base, [{"id", {:>, 3}}]))
    }

    for {name, query} <- independent do
      assert {name, {:ok, _}} = {name, Selecto.execute(query)}
      assert {name, sent()} == {name, [:statement]}
    end
  end

  test "a clock hidden anywhere in the read is sampled once, before the statement" do
    base = query()
    aged = Selecto.filter(base, [{"age", {:>, 0}}])

    nested =
      Selecto.join_subquery(base, :dated, Selecto.select(base, ["id", "age"]),
        on: [%{left: "id", right: "id"}]
      )

    dependent = %{
      computed: Selecto.select(base, ["age"]),
      policy: query(Map.put(domain(), :required_filters, [{"age", {:>, 0}}])),
      tenant: Selecto.Tenant.require_tenant_filter(base, {"age", {:>, 0}}),
      joined: Selecto.select(base, ["id", "parent.age"]),
      joined_filter: Selecto.filter(base, [{"parent.age", {:>, 0}}]),
      nested: Selecto.select(nested, ["id", "dated.age"]),
      set_right: Selecto.union(base, aged),
      set_left: Selecto.union(aged, base),
      cte: Selecto.with_cte(base, "aged", fn -> aged end),
      # A builder is host code, whatever it returns.
      cte_builder: Selecto.with_cte(base, "plain", fn -> base end),
      order: Selecto.order_by(base, ["age"]),
      group: base |> Selecto.select(["age"]) |> Selecto.group_by(["age"]),
      aggregate: Selecto.select(base, [{:max, "age"}]),
      shortcut: Selecto.filter(base, [X.date_shortcut("day", "today")]),
      token: Selecto.as_of(base, "yesterday"),
      lateral: Selecto.lateral_join(base, :left, fn _ -> base end, "host"),
      lateral_function:
        Selecto.lateral_join(base, :left, {:function, :generate_series, [1, 2]}, "series"),
      registered_function:
        query(with_function()) |> Selecto.select([{:udf, "host_day", ["day"]}]),
      native_function: Selecto.select(base, [{:func, :current_date, []}]),
      raw_sql: Selecto.select(base, [{:raw_sql, "CURRENT_DATE"}]),
      date_part: Selecto.select(base, [{:extract, "day", "month"}]),
      date_part_filter: Selecto.filter(base, [{"day", {:datetime_part, :month, 3}}])
    }

    for {name, query} <- dependent do
      assert {name, {:ok, _}} = {name, Selecto.execute(query)}
      assert {name, sent()} == {name, [:begin, :sample, :statement]}
    end
  end

  # Each shape reads while its CTE is built. The clock read comes first, so an
  # attempt without a clock would fail it, and the plain read would hide that.
  defp builders(base) do
    run = fn engine, fields -> Selecto.execute(Selecto.select(engine, fields)) end

    %{
      plain: fn -> run.(base, ["id"]) end,
      clock: fn -> run.(base, ["age"]) end,
      clock_then_plain: fn -> [run.(base, ["age"]), run.(base, ["id"])] end,
      rescued: fn ->
        aged =
          try do
            run.(base, ["age"])
          catch
            _kind, _reason -> :caught
          end

        [aged, run.(base, ["id"])]
      end,
      transaction: fn -> Selecto.transaction(base, &run.(&1, ["age"])) end
    }
  end

  defp built(acc \\ []) do
    receive do
      {:built, result} -> built([result | acc])
    after
      0 -> acc
    end
  end

  test "reads a CTE builder runs see what they see when every read samples" do
    for shape <- Map.keys(builders(query())), joined? <- [false, true] do
      [skipping, sampling] =
        for adapter <- [Adapter, SilentAdapter] do
          read = fn base ->
            build = builders(base)[shape]

            base
            |> Selecto.with_cte("built", fn ->
              send(self(), {:built, build.()})
              base
            end)
            |> Selecto.execute()
          end

          base = query(domain(), adapter)
          result = if joined?, do: Selecto.transaction(base, read), else: read.(base)
          sent()
          {result, built()}
        end

      assert {shape, {:ok, _}} = {shape, elem(skipping, 0)}
      assert {shape, skipping} == {shape, sampling}
    end
  end

  test "a read inside a builder drops a compile without a clock, even if caught" do
    unresolved = put_in(query().set[:read_clock_resolved], false)

    attempt = fn fields ->
      try do
        ReadClock.builder(fn -> Selecto.execute(Selecto.select(query(), fields)) end)
      catch
        :throw, _ -> :caught
      end
    end

    for reads <- [[["id"]], [["age"]], [["age"], ["id"]]] do
      assert catch_throw(ReadClock.compile(unresolved, fn -> Enum.each(reads, attempt) end)) ==
               {ReadClock, :clock_required}

      assert sent() == []
    end

    # A compile inside the attempt is part of it, and keeps what it recorded.
    assert catch_throw(
             ReadClock.compile(unresolved, fn ->
               attempt.(["age"])
               ReadClock.compile(unresolved, fn -> :built end)
             end)
           ) == {ReadClock, :clock_required}
  end

  test "CTE bodies compared on their own use the read's clock, not another session's" do
    base = query()
    march = Selecto.filter(base, [{"at", {:on, "2026-03"}}])
    read = Selecto.with_cte(base, "march", fn -> march end)

    assert {:ok, _} = Selecto.execute(read)
    assert sent() == [:begin, :sample, :statement]
    assert {:ok, _} = Selecto.execute(Selecto.timezone(read, "Asia/Tokyo"))
    assert sent() == [:statement]
  end

  test "counts, sums and single rows decide for themselves" do
    plain = query()
    aged = Selecto.filter(plain, [{"age", {:>, 0}}])
    total = &Selecto.select(&1, [{:field, "id", "total"}])

    for {query, expected} <- [
          {plain, [:statement]},
          {aged, [:begin, :sample, :statement]}
        ] do
      assert {:ok, _, _} = Selecto.Executor.execute_count_with_metadata(query, [])
      assert sent() == expected
      assert {:ok, _, _} = Selecto.execute_with_metadata(query)
      assert sent() == expected
      assert {:ok, _} = Selecto.execute_one(query)
      assert sent() == expected

      assert {:ok, _, _} =
               Selecto.Executor.execute_projection_sum_with_metadata(total.(query), "total", [])

      assert sent() == expected
    end
  end

  test "a stream samples only when it must, in the transaction it already has" do
    for {adapter, transaction} <- [{PoolAdapter, [:begin]}, {Adapter, []}],
        {fields, sample} <- [{["id"], []}, {["age"], [:sample]}] do
      read = query(domain(), adapter) |> Selecto.select(fields)
      assert {:ok, stream} = Selecto.execute_stream(read)
      assert length(Enum.to_list(stream)) == 2
      assert {adapter, sent()} == {adapter, transaction ++ sample ++ [:statement]}
    end
  end

  test "a caller's transaction is joined, sampled or not" do
    assert {:ok, :done} =
             Selecto.transaction(query(), fn scoped ->
               assert {:ok, _} = Selecto.execute(scoped)
               assert sent() == [:begin, :statement]
               assert {:ok, _} = Selecto.execute(Selecto.select(scoped, ["age"]))
               assert sent() == [:sample, :statement]
               :done
             end)
  end

  test "an adapter that does not declare independence keeps the sample" do
    for adapter <- [SilentAdapter, TruthyAdapter, WrappingAdapter] do
      read = query(domain(), adapter)
      assert {:ok, _} = Selecto.execute(read)
      assert {adapter, sent()} == {adapter, [:begin, :sample, :statement]}
    end

    assert_received :tenant_set
    assert {:ok, _} = Selecto.execute(query(domain(), DeclaringWrapper))
    assert sent() == [:statement]
  end

  test "a read with no zone stays out of the result cache, sampled or not" do
    opts = [cache: true, cache_namespace: "independence_#{System.unique_integer([:positive])}"]
    aged = Selecto.select(query(), ["age"])

    for {read, first, again} <- [
          {query(), [:statement], [:statement]},
          {aged, [:begin, :sample, :statement], [:begin, :sample, :statement]},
          {Selecto.timezone(aged, "UTC"), [:statement], []}
        ] do
      assert {:ok, _} = Selecto.execute(read, opts)
      assert sent() == first
      assert {:ok, _} = Selecto.execute(read, opts)
      assert sent() == again
    end
  end

  test "a response that reports its zone, and a configured clock, keep the sample" do
    assert {:ok, "America/Denver"} =
             ReadClock.with_read(query(), [], &{:ok, ReadClock.metadata(&1)["timezone"]})

    assert sent() == [:begin, :sample]
    assert {:ok, _} = Selecto.execute(query(), clock: ~U[2026-03-15 12:00:00Z])
    assert sent() == [:begin, :sample, :statement]
  end

  test "explicit and host zones still send one statement" do
    for {query, opts} <- [
          {Selecto.timezone(query(), "Asia/Tokyo"), []},
          {Selecto.select(query(), ["age"]), [default_timezone: "Asia/Tokyo"]}
        ] do
      assert {:ok, _} = Selecto.execute(query, opts)
      assert sent() == [:statement]
    end
  end

  test "a refusal is the sampled read's refusal, and sends no statement" do
    for field <- ["day", "age"] do
      [refusal, sampled] =
        for adapter <- [Adapter, SilentAdapter] do
          read = query(domain(), adapter) |> Selecto.select([field])
          refused = put_in(read.set.filtered, [{"missing", 1}])
          error = assert_raise RuntimeError, fn -> Selecto.execute(refused) end
          refute :statement in sent()
          error
        end

      assert refusal == sampled
    end
  end

  test "without a clock every accessor refuses, even where a builder swallows it" do
    unresolved = put_in(query().set[:read_clock_resolved], false)

    accessors = [
      fn -> ReadClock.context(unresolved) end,
      fn -> ReadClock.zone(unresolved) end,
      fn -> ReadClock.date(unresolved) end,
      fn -> ReadClock.date_sql(unresolved) end,
      fn -> ReadClock.now_sql(unresolved) end,
      fn -> ReadClock.calendar_context?(unresolved) end,
      fn -> ReadClock.current_date() end,
      fn -> ReadClock.current_zone() end,
      fn -> ReadClock.resolve(Selecto.as_of(unresolved, "yesterday")) end
    ]

    for accessor <- accessors do
      swallow = fn ->
        try do
          accessor.()
        catch
          :throw, _ -> :swallowed
        end
      end

      for build <- [accessor, swallow] do
        assert catch_throw(ReadClock.compile(unresolved, build)) == {ReadClock, :clock_required}
      end
    end

    assert ReadClock.compile(unresolved, fn -> :built end) == :built

    # Outside the read's own compile the marked query still has no clock.
    assert catch_throw(Selecto.to_sql(Selecto.select(unresolved, ["age"]))) ==
             {ReadClock, :clock_required}

    assert {_sql, _params} =
             unresolved |> ReadClock.release() |> Selecto.select(["age"]) |> Selecto.to_sql()
  end

  # Runs `outer` with a handler that reads `inner` at each compile event.
  defp handled(event, outer, inner) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:selecto, :telemetry, :compile, event],
      fn _, _, _, _ ->
        if self() == test and is_nil(Process.put(:handling, true)) do
          result = Selecto.execute(inner)
          Process.delete(:handling)
          send(test, {:handled, result, statements()})
        end
      end,
      nil
    )

    sent()
    result = Selecto.execute(outer)
    kept? = Enum.any?(:telemetry.list_handlers([:selecto]), &(&1.id == handler))
    :telemetry.detach(handler)
    {result, statements(), kept?, handled()}
  end

  defp handled do
    receive do
      {:handled, result, statements} -> [{result, statements} | handled()]
    after
      0 -> []
    end
  end

  defp statements do
    receive do
      {:statement, sql, params} -> [{sql, params} | statements()]
      event when event in [:begin, :sample] -> statements()
    after
      0 -> []
    end
  end

  test "a telemetry handler's own read keeps its own clock, and the handler stays attached" do
    march = Selecto.filter(query(), [{"at", {:on, "2026-03"}}])

    reads = [
      plain: query(),
      session: march,
      zoned: Selecto.timezone(march, "America/Los_Angeles"),
      other_zone: Selecto.timezone(march, "Asia/Tokyo"),
      token: Selecto.as_of(march, "yesterday"),
      cte: Selecto.with_cte(march, "march", fn -> march end)
    ]

    alone = fn read ->
      sent()
      {Selecto.execute(read), statements()}
    end

    for event <- [:start, :stop], {outer_name, outer} <- reads, {inner_name, inner} <- reads do
      name = {event, outer_name, inner_name}
      {result, statements, kept?, handled} = handled(event, outer, inner)
      assert {name, true} == {name, kept?}
      assert {name, {result, statements}} == {name, alone.(outer)}
      assert {name, handled} == {name, [alone.(inner)]}
    end
  end

  test "a read other host code starts during a compile is not part of it" do
    unresolved = put_in(query().set[:read_clock_resolved], false)

    tokyo =
      query() |> Selecto.filter([{"at", {:on, "2026-03"}}]) |> Selecto.timezone("Asia/Tokyo")

    denver = put_in(query().set[:read_clock_resolved], true) |> Selecto.timezone("America/Denver")
    assert {:ok, _} = Selecto.execute(tokyo)
    expected = statements()

    for outer <- [unresolved, denver] do
      assert {:ok, _} = ReadClock.compile(outer, fn -> Selecto.execute(tokyo) end)
      assert statements() == expected
    end

    # What the compile itself consulted is still known after it.
    assert catch_throw(
             ReadClock.compile(unresolved, fn ->
               catch_throw(ReadClock.zone(unresolved))
               Selecto.execute(tokyo)
             end)
           ) == {ReadClock, :clock_required}
  end

  test "a compile dropped for want of a clock does not count towards the filter limit" do
    filters = List.duplicate({"name", nil}, 25_000) ++ [{"age", {:>, 0}}]
    nested = put_in(query().set[:filtered], filters)

    read =
      Selecto.with_cte(query(), "nested", fn ->
        assert {:ok, _} = Selecto.execute(nested)
        query()
      end)

    assert {:ok, _} = Selecto.execute(read)
  end

  test "an abandoned compile is not reported" do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      handler,
      for(phase <- [:start, :stop, :exception], do: [:selecto, :telemetry, :compile, phase]),
      fn [_, _, _, phase], _, _, _ -> if self() == test, do: send(test, {:compile, phase}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    for query <- [query(), Selecto.select(query(), ["age"])] do
      assert {:ok, _} = Selecto.execute(query)
      assert_received {:compile, :start}
      assert_received {:compile, :stop}
      refute_received {:compile, _}
    end
  end
end
