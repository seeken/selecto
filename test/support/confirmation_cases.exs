defmodule SelectoTest.ConfirmationCases do
  @moduledoc false
  # A person's yes to an action, on a real database. The tests of an adapter load these cases
  # and give `db`: `adapter`, `connection`, `time`, the type of an instant, and `second`, another
  # connection to the same rows,
  # or nil if the database takes one writer at a time.

  @orders [
    %{id: 1, tenant_id: 42, total: 100, state: "open"},
    %{id: 2, tenant_id: 42, total: 100, state: "open"},
    %{id: 3, tenant_id: 7, total: 100, state: "open"},
    %{id: 4, tenant_id: 42, total: 40, state: "open"}
  ]

  def create(db) do
    sql(
      db,
      "CREATE TABLE confirm_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, " <>
        "total INTEGER, state VARCHAR(20), note VARCHAR(50), cost INTEGER, paid_at #{db.time}, " <>
        "site_id INTEGER)"
    )

    sql(
      db,
      "CREATE TABLE IF NOT EXISTS confirm_given " <>
        "(token VARCHAR(60) PRIMARY KEY, tenant_id INTEGER, confirmed_by VARCHAR(50))"
    )
  end

  def reset(db) do
    sql(db, "DELETE FROM confirm_orders")
    sql(db, "DELETE FROM confirm_given")

    for row <- @orders,
        do:
          sql(
            db,
            "INSERT INTO confirm_orders VALUES (#{row.id}, #{row.tenant_id}, #{row.total}, '#{row.state}', NULL, 5, NULL, 1)"
          )
  end

  def sql(db, statement, connection \\ nil) do
    {:ok, result} = db.adapter.execute(connection || db.connection, statement, [], [])
    result.rows
  end

  def states(db), do: sql(db, "SELECT state FROM confirm_orders ORDER BY id") |> List.flatten()

  # An order is paid only when a person confirms it.
  def domain(confirmation \\ %{required: true, show: ["total", "state"]}, more \\ & &1) do
    updato = fn operation, set ->
      %{kind: :updato, operation: operation, set: set}
    end

    more.(%{
      name: "orders",
      source: %{
        source_table: "confirm_orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :total, :state, :note, :cost],
        redact_fields: [:cost],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          total: %{type: :integer},
          state: %{type: :string},
          note: %{type: :string},
          cost: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      capabilities: %{"orders.pay" => %{operations: [:action, :update]}},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true, bulk: true},
          delete: %{enabled: true, bulk: true}
        },
        fields: %{
          id: %{insertable: true},
          state: %{insertable: true, updatable: true},
          note: %{insertable: true, updatable: true},
          total: %{insertable: true}
        }
      },
      actions: %{
        "pay" => %{
          type: :update,
          scope: :row,
          capability: "orders.pay",
          confirmation: confirmation,
          preconditions: [["state", "open"]],
          inputs: %{"why" => %{type: :string}},
          execution: updato.(:update, %{state: "paid", note: {:input, "why"}})
        },
        "pay_all" => %{
          type: :update,
          scope: :bulk,
          confirmation: confirmation,
          preconditions: [["state", "open"]],
          execution: updato.(:update, %{state: "paid"})
        },
        "drop" => %{
          type: :delete,
          scope: :row,
          confirmation: confirmation,
          inputs: %{"why" => %{type: :string}},
          execution: updato.(:delete, %{})
        },
        "order" => %{
          type: :create,
          scope: :global,
          confirmation: confirmation,
          inputs: %{"id" => %{type: :integer}, "total" => %{type: :integer}},
          execution:
            updato.(:insert, %{id: {:input, "id"}, total: {:input, "total"}, state: "open"})
        },
        "note" => %{
          type: :update,
          scope: :row,
          inputs: %{"why" => %{type: :string}},
          execution: updato.(:update, %{note: {:input, "why"}})
        }
      }
    })
  end

  # The host's record of every yes that was used: a table with a unique key on the token.
  def given do
    %{
      name: "given",
      source: %{
        source_table: "confirm_given",
        primary_key: :token,
        tenant_field: :tenant_id,
        fields: [:token, :tenant_id, :confirmed_by],
        columns: %{
          token: %{type: :string},
          tenant_id: %{type: :integer},
          confirmed_by: %{type: :string}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{insert: %{enabled: true}},
        fields: %{token: %{insertable: true}, confirmed_by: %{insertable: true}}
      }
    }
  end

  # The example of docs/confirmation.md.
  def execute_once(engine, given, build, %{by: by, token: token} = confirmed) do
    Selecto.transaction(engine, fn tx ->
      with {:ok, given} <- Selecto.join_transaction(given, tx),
           {:ok, _used} <-
             given.domain
             |> SelectoUpdato.new()
             |> SelectoUpdato.insert(%{token: token, confirmed_by: by})
             |> SelectoUpdato.execute(given),
           {:ok, done} <- execute(build.(tx), confirmed: confirmed) do
        done
      else
        {:error, reason} -> Selecto.rollback(tx, reason)
      end
    end)
  end

  def positive_total do
    %{
      schema: "selecto.data_rules.v1",
      normalizers: %{},
      definitions: %{positive: %{version: 1, test: %{op: "number.gt", bound: "0"}}},
      bindings: %{
        total: %{
          subject: %{scope: "candidate", path: ["total"]},
          rule: %{id: :positive, version: 1}
        }
      }
    }
  end

  def engine(db, domain \\ domain(), tenant \\ 42, connection \\ nil) do
    {:ok, engine} = Selecto.configure(domain, connection || db.connection, adapter: db.adapter)

    Selecto.with_tenant(engine, %{tenant_id: tenant, tenant_field: :tenant_id, required: true})
  end

  def action(engine, name, target, inputs \\ %{}) do
    engine
    |> Selecto.action(name)
    |> then(&if(target, do: SelectoUpdato.target(&1, target), else: &1))
    |> SelectoUpdato.inputs(inputs)
  end

  def pay(engine, id \\ 1, why \\ "sent"), do: action(engine, "pay", %{id: id}, %{"why" => why})

  def allow, do: [capability_resolver: fn _, _, _ -> :enabled end]
  def yes(token, by \\ "dana"), do: [confirmed: %{by: by, token: token}]

  def preview(action, opts \\ []), do: SelectoUpdato.preview(action, opts ++ allow())
  def execute(action, opts \\ []), do: SelectoUpdato.execute(action, opts ++ allow())

  def review(action, opts \\ []) do
    {:ok, %{review: review}} = preview(action, opts)
    review
  end

  def code({:ok, _result}), do: :ok
  def code({:error, %Selecto.Error{} = error}), do: error.details[:code] || error.code

  defmacro __using__(_opts) do
    quote do
      import SelectoTest.ConfirmationCases

      setup %{db: db} do
        reset(db)
        :ok
      end

      test "nothing is done until a person confirms what they were shown", %{db: db} do
        action = pay(engine(db))
        assert code(execute(action)) == :action_needs_confirmation

        assert %{row: %{"total" => 100, "state" => "open"} = row, token: token} = review(action)
        assert map_size(row) == 2
        assert review(action).token == token

        # The same request after a trip through JSON.
        again = action(engine(db), "pay", %{"id" => "1"}, %{"why" => "sent"})
        assert review(again).token == token
        assert states(db) == ~w(open open open open)

        assert {:ok, _result} = execute(action, yes(token))
        assert states(db) == ~w(paid open open open)
        assert code(execute(action, yes(token))) == :action_confirmation_outdated
      end

      test "a confirmation is for one action, on one row, of one tenant", %{db: db} do
        engine = engine(db)
        token = review(pay(engine)).token

        for {what, other} <- [
              row: pay(engine, 2),
              inputs: pay(engine, 1, "other"),
              action: action(engine, "drop", %{id: 1}),
              tenant: pay(engine(db, domain(), 7), 1),
              own_row_of_another_tenant: pay(engine(db, domain(), 7), 3)
            ] do
          assert {what, code(execute(other, yes(token)))} == {what, :action_confirmation_outdated}
        end

        assert states(db) == ~w(open open open open)
      end

      test "a confirmation is for one site too, where the domain has sites", %{db: db} do
        sites =
          domain(%{required: true, show: ["total"]}, fn domain ->
            domain
            |> put_in([:source, :columns, :site_id], %{type: :integer})
            |> update_in([:source, :fields], &(&1 ++ [:site_id]))
            |> put_in([:writes, :scope], %{tenant: %{field: :site_id, required: true}})
          end)

        order = fn site ->
          engine = db |> engine(sites) |> Selecto.Tenant.host_filter({"site_id", site})
          action(engine, "order", nil, %{"id" => 9, "total" => 5})
        end

        token = review(order.(1)).token
        assert review(order.(1)).token == token
        assert code(execute(order.(2), yes(token))) == :action_confirmation_outdated
        assert length(states(db)) == 4
        assert code(execute(order.(1), yes(token))) == :ok
        assert sql(db, "SELECT site_id FROM confirm_orders WHERE id = 9") == [[1]]
      end

      test "a host that records each yes takes it once, and keeps it if the action fails", %{
        db: db
      } do
        engine = engine(db)
        given = engine(db, given())
        order = &action(&1, "order", nil, %{"id" => 9, "total" => 5})
        confirmed = %{by: "dana", token: review(order.(engine)).token}
        used = fn -> sql(db, "SELECT token, tenant_id, confirmed_by FROM confirm_given") end

        # Another order has the key, so this one fails, and the yes is not used.
        sql(db, "INSERT INTO confirm_orders (id, tenant_id, state) VALUES (9, 42, 'other')")
        assert {:error, _taken} = execute_once(engine, given, order, confirmed)
        assert used.() == []
        sql(db, "DELETE FROM confirm_orders WHERE id = 9")

        assert {:ok, _done} = execute_once(engine, given, order, confirmed)
        assert used.() == [[confirmed.token, 42, "dana"]]
        assert length(states(db)) == 5

        # The order is gone again, so the action alone would do it a second time.
        sql(db, "DELETE FROM confirm_orders WHERE id = 9")
        assert {:error, _used} = execute_once(engine, given, order, confirmed)
        assert length(states(db)) == 4
        assert used.() == [[confirmed.token, 42, "dana"]]
      end

      test "a row that changed is shown again", %{db: db} do
        action = pay(engine(db))
        token = review(action).token
        sql(db, "UPDATE confirm_orders SET total = 101 WHERE id = 1")
        assert code(execute(action, yes(token))) == :action_confirmation_outdated

        # What the person was not shown does not matter.
        token = review(action).token
        sql(db, "UPDATE confirm_orders SET cost = 9 WHERE id = 1")
        assert code(execute(action, yes(token))) == :ok
      end

      test "an action that no longer applies is outdated, whatever was shown", %{db: db} do
        rules = &Map.put(&1, :rules, positive_total())

        for more <- [& &1, rules] do
          reset(db)
          action = pay(engine(db, domain(%{required: true, show: ["total"]}, more)))
          token = review(action).token
          sql(db, "UPDATE confirm_orders SET state = 'done' WHERE id = 1")
          assert code(execute(action, yes(token))) == :action_confirmation_outdated
          sql(db, "DELETE FROM confirm_orders WHERE id = 1")
          assert code(execute(action, yes(token))) == :action_confirmation_outdated
          assert code(preview(action)) == :cardinality_mismatch
        end
      end

      test "a yes does not lift a limit of the domain", %{db: db} do
        # The action names another order in `total`: 2 is this tenant's, 3 is not.
        domain = fn limit ->
          domain(%{required: true, show: ["state"]}, fn domain ->
            domain
            |> put_in([:writes, :fields, :total, :updatable], true)
            |> put_in([:actions, "pay", :inputs, "of"], %{type: :integer})
            |> put_in([:actions, "pay", :execution, :set, :total], {:input, "of"})
            |> limit.()
          end)
        end

        refers = fn tenant_field ->
          &put_in(&1, [:writes, :constraints], %{
            foreign_keys: %{
              total: %{
                source: :input,
                references: %{relation: "confirm_orders", field: :id, tenant_field: tenant_field}
              }
            }
          })
        end

        pay = fn limit, of ->
          action(engine(db, domain.(limit)), "pay", %{id: 1}, %{"why" => "sent", "of" => of})
        end

        for {name, limit, code} <- [
              {:shared, refers.(false), :foreign_key_tenant_field_conflict},
              {:scopes, &put_in(&1, [:writes, :scopes], false), :invalid_domain},
              {:fields, &put_in(&1, [:writes, :operations, :update, :fields], [:state]),
               :write_field_not_writable}
            ] do
          action = pay.(limit, 2)
          assert {name, code(preview(action))} == {name, code}

          # A yes to the same action, given before the domain had the limit.
          token = review(pay.(& &1, 2)).token
          assert {name, code(execute(action, yes(token)))} == {name, code}
        end

        foreign = pay.(refers.(nil), 3)
        assert code(execute(foreign, yes(review(foreign).token))) == :cardinality_mismatch
        assert states(db) == ~w(open open open open)

        own = pay.(refers.(nil), 2)
        assert code(execute(own, yes(review(own).token))) == :ok
        assert states(db) == ~w(paid open open open)
      end

      test "a row revision is checked beside the data rules", %{db: db} do
        domain =
          domain(%{required: true, show: ["state"]}, fn domain ->
            domain
            |> Map.put(:rules, positive_total())
            |> put_in([:writes, :row_revision], %{columns: ["total"]})
          end)

        revision = Selecto.RowRevision.token(domain, db.adapter, %{"id" => 2, "total" => 100})

        note =
          domain
          |> SelectoUpdato.new()
          |> SelectoUpdato.filter({"id", 2})
          |> SelectoUpdato.update(%{note: "x"})
          |> SelectoUpdato.row_revision(revision)

        assert code(SelectoUpdato.execute(note, engine(db, domain))) == :ok
        sql(db, "UPDATE confirm_orders SET total = 99 WHERE id = 2")
        assert code(SelectoUpdato.execute(note, engine(db, domain))) == :stale_revision
      end

      test "the token does not depend on the limits of whoever asks", %{db: db} do
        narrow =
          domain(
            %{required: true, show: ["total", "state"]},
            &Map.put(&1, :required_filters, [{"total", {:gt, 1}}])
          )

        assert review(pay(engine(db, narrow))).token == review(pay(engine(db))).token

        limited = engine(db) |> Selecto.Tenant.host_filter({"id", {:in, [1, 2]}})
        assert review(pay(limited)).token == review(pay(engine(db))).token
      end

      test "nobody is shown the row of another tenant or outside a limit", %{db: db} do
        assert code(preview(pay(engine(db), 3))) == :cardinality_mismatch

        narrow =
          domain(%{required: true}, &Map.put(&1, :required_filters, [{"total", {:gt, 50}}]))

        assert code(preview(pay(engine(db, narrow), 4))) == :cardinality_mismatch
        assert code(preview(pay(engine(db, narrow), 1))) == :ok
      end

      test "without a list of fields, all that the domain shows", %{db: db} do
        %{row: row} = review(pay(engine(db, domain(%{required: true}))))
        assert Enum.sort(Map.keys(row)) == ~w(id note state tenant_id total)

        # A field can be hidden from an interface only, or from everybody.
        for hide <- [
              &put_in(&1, [:source, :columns, :note, :hidden], true),
              &put_in(&1, [:source, :columns, :note, :internal], true),
              &Map.put(&1, :redact_fields, ["note"])
            ] do
          %{row: row} = review(pay(engine(db, domain(%{required: true}, hide))))
          assert Enum.sort(Map.keys(row)) == ~w(id state tenant_id total)

          assert {:error, _} =
                   Selecto.Domain.validate(domain(%{required: true, show: ["note"]}, hide))
        end
      end

      test "a confirmation is well formed and at its place", %{db: db} do
        action = pay(engine(db))
        token = review(action).token

        for given <- [
              %{token: token},
              %{by: " ", token: token},
              %{by: "dana"},
              %{by: "dana", token: "yes"},
              true
            ] do
          assert {given, code(execute(action, confirmed: given))} ==
                   {given, :invalid_action_confirmation}
        end

        assert code(preview(action, yes(token))) == :invalid_action_confirmation
        assert code(execute(action, [review: true] ++ yes(token))) == :invalid_action_confirmation

        plain =
          domain()
          |> SelectoUpdato.new()
          |> SelectoUpdato.filter({"id", 1})
          |> SelectoUpdato.update(%{note: "x"})

        assert code(SelectoUpdato.execute(plain, engine(db), yes(token))) ==
                 :invalid_action_confirmation

        assert states(db) == ~w(open open open open)
      end

      test "a host asks although the domain does not", %{db: db} do
        action = action(engine(db), "note", %{id: 1}, %{"why" => "x"})
        assert {:ok, shown} = preview(action)
        assert is_nil(shown.review)

        token = review(action, review: true).token
        sql(db, "UPDATE confirm_orders SET total = 1 WHERE id = 1")
        assert code(execute(action, yes(token))) == :action_confirmation_outdated
        assert code(execute(action, yes(review(action, review: true).token))) == :ok
        assert code(execute(action)) == :ok
      end

      test "an insert has no row, and a delete has one", %{db: db} do
        engine = engine(db)
        order = &action(engine, "order", nil, %{"id" => &1, "total" => 5})
        assert code(execute(order.(9))) == :action_needs_confirmation
        assert %{token: token} = shown = review(order.(9))
        assert Map.keys(shown) == [:token]
        assert code(execute(order.(8), yes(token))) == :action_confirmation_outdated

        other = action(engine(db, domain(), 7), "order", nil, %{"id" => 9, "total" => 5})
        assert code(execute(other, yes(token))) == :action_confirmation_outdated
        assert code(execute(order.(9), yes(token))) == :ok

        drop = action(engine, "drop", %{id: 1})
        assert %{row: %{"state" => "open"}, token: token} = review(drop)

        # An input that changes no column was confirmed too.
        because = action(engine, "drop", %{id: 1}, %{"why" => "lost"})
        assert code(execute(because, yes(token))) == :action_confirmation_outdated
        assert code(execute(drop, yes(token))) == :ok
        assert length(states(db)) == 4
      end

      test "a list is confirmed as a whole", %{db: db} do
        engine = engine(db, domain(%{required: true, show: ["id", "total", "state"]}))
        all = &action(engine, "pay_all", %{ids: &1})
        assert %{rows: rows, token: token} = shown = review(all.([4, 1]))
        refute Map.has_key?(shown, :row)
        assert Enum.map(rows, & &1["id"]) == [1, 4]
        assert %{rows: [%{"id" => 2}]} = review(all.([2]))

        # Part of a list is never shown, also where a limit on the key leaves the rest out.
        limited = engine |> Selecto.Tenant.host_filter({"id", {:in, [1, 2]}})
        assert code(preview(action(limited, "pay_all", %{ids: [4, 1]}))) == :cardinality_mismatch

        assert code(execute(all.([4, 1]))) == :action_needs_confirmation
        assert code(execute(all.([1, 2]), yes(token))) == :action_confirmation_outdated

        sql(db, "UPDATE confirm_orders SET total = 41 WHERE id = 4")
        assert code(execute(all.([4, 1]), yes(token))) == :action_confirmation_outdated
        assert states(db) == ~w(open open open open)

        token = review(all.([4, 1])).token
        assert code(execute(all.([4, 1]), yes(token))) == :ok
        assert states(db) == ~w(paid open open paid)
      end

      test "rows of a list that swapped their values are not what was shown", %{db: db} do
        engine = engine(db, domain(%{required: true, show: ["total"]}))
        all = action(engine, "pay_all", %{ids: [1, 4]})
        token = review(all).token
        sql(db, "UPDATE confirm_orders SET total = 140 - total WHERE id IN (1, 4)")
        assert code(execute(all, yes(token))) == :action_confirmation_outdated
      end

      test "a list with a row of another tenant shows and changes nothing", %{db: db} do
        all = action(engine(db), "pay_all", %{ids: [1, 3]})
        assert code(preview(all)) == :cardinality_mismatch

        token = review(action(engine(db), "pay_all", %{ids: [1, 2]})).token
        assert code(execute(all, yes(token))) == :action_confirmation_outdated
        assert states(db) == ~w(open open open open)
      end

      test "a condition on the key is not the target", %{db: db} do
        only =
          domain(%{required: true, show: ["total"]}, fn domain ->
            put_in(domain, [:actions, "pay", :preconditions], [["id", 1]])
          end)

        assert %{row: %{"total" => 100}} = review(pay(engine(db, only)))
        assert code(preview(pay(engine(db, only), 4))) == :cardinality_mismatch
      end

      test "data rules look at the row of a confirmed action too", %{db: db} do
        show = %{required: true, show: ["total"]}
        engine = engine(db, domain(show, &Map.put(&1, :rules, positive_total())))
        assert code(execute(pay(engine), yes(review(pay(engine)).token))) == :ok
        sql(db, "UPDATE confirm_orders SET total = -1 WHERE id = 2")
        assert code(preview(pay(engine, 2))) == :data_rule_failed
        assert states(db) == ~w(paid open open open)
      end

      test "a confirmation is no row revision", %{db: db} do
        revision = &put_in(&1, [:writes, :row_revision], %{column: :total, required: true})
        engine = engine(db, domain(%{required: true, show: ["state"]}, revision))
        plain = engine(db, domain(%{required: true, show: ["state"]}))
        token = review(pay(plain)).token
        assert code(execute(pay(engine), yes(token))) == :row_revision_required
        assert states(db) == ~w(open open open open)
      end

      test "the time of the change is not part of what is confirmed", %{db: db} do
        timed = fn domain ->
          domain
          |> put_in([:source, :columns, :paid_at], %{type: :utc_datetime})
          |> update_in([:source, :fields], &(&1 ++ [:paid_at]))
          |> put_in([:writes, :fields, :paid_at], %{updatable: true})
          |> put_in([:actions, "pay", :inputs, "at"], %{
            type: :utc_datetime,
            default: {:system, :now}
          })
          |> put_in([:actions, "pay", :execution, :set, :paid_at], {:input, "at"})
        end

        engine = engine(db, domain(%{required: true, show: ["total"]}, timed))
        token = review(pay(engine)).token
        Process.sleep(5)
        assert code(execute(pay(engine), yes(token))) == :ok
        assert [[paid_at]] = sql(db, "SELECT paid_at FROM confirm_orders WHERE id = 1")
        assert paid_at
      end

      test "a host that runs the authorized operation itself needs the yes too", %{db: db} do
        engine = engine(db)

        assert {:error, error} =
                 SelectoUpdato.execute(
                   pay(engine),
                   [action_execution_adapter: SelectoTest.ConfirmationCases.Forgetful] ++
                     yes(review(pay(engine)).token) ++ allow()
                 )

        assert code({:error, error}) == :action_needs_confirmation
        assert states(db) == ~w(open open open open)
      end

      test "a confirmed action waits for a row that another session changes", %{db: db} do
        if db.second do
          for {action, target} <- [{"pay", %{id: 1}}, {"pay_all", %{ids: [1, 2]}}] do
            reset(db)

            action =
              action(
                engine(db),
                action,
                target,
                if(action == "pay", do: %{"why" => "x"}, else: %{})
              )

            token = review(action).token
            sql(db, "BEGIN", db.second)
            sql(db, "UPDATE confirm_orders SET total = 7 WHERE id = 1", db.second)
            # Somebody who only looks does not wait.
            assert review(action).token == token
            task = Task.async(fn -> execute(action, yes(token)) end)
            assert Task.yield(task, 300) == nil
            sql(db, "COMMIT", db.second)
            assert code(Task.await(task)) == :action_confirmation_outdated
            assert states(db) == ~w(open open open open)
          end
        end
      end
    end
  end

  defmodule Forgetful do
    @moduledoc false
    # A host adapter that takes the operation apart.
    def execute_action(plan, context, opts) do
      SelectoUpdato.execute(
        %{plan.operation_builder | confirmation: nil},
        context.query_target,
        Keyword.put(opts, :context, context)
      )
    end
  end
end
