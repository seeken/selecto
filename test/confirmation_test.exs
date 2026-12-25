Code.require_file("support/confirmation_cases.exs", __DIR__)

defmodule SelectoUpdato.ConfirmationTest do
  # What does not need a database. The rest is in test/support/confirmation_cases.exs, which
  # the PostgreSQL and SQLite adapters run.
  use ExUnit.Case, async: true

  import SelectoTest.ConfirmationCases, except: [domain: 0]
  alias SelectoTest.ConfirmationCases

  defmodule Unlocked do
    # An adapter that writes, but cannot lock and read a row before it does.
    def name, do: :mysql
    def connect(connection), do: {:ok, connection}
    def execute(_, _, _, _), do: {:ok, %{rows: [], columns: []}}
    def placeholder(_index), do: "?"
    def quote_identifier(value), do: "`#{value}`"
    def supports?(_feature), do: false

    def write_capabilities(_connection),
      do: %{
        protocol_version: 1,
        insert: true,
        update: true,
        delete: true,
        transactions: true,
        typed_insert_admission: true
      }

    def preview_write(_, command, _), do: {:ok, %{command: command}}

    def execute_write(_, command, _) do
      send(self(), {:write, command})
      {:ok, %Selecto.Write.Result{operation: command.operation, affected_rows: 1}}
    end
  end

  @token "sc1_" <> String.duplicate("A", 43)
  @db %{adapter: Unlocked, connection: :none}

  test "a declaration is checked when the domain is loaded" do
    for {confirmation, valid?} <- [
          {%{required: true}, true},
          {%{required: false}, true},
          {%{message: "Really?"}, true},
          {%{"required" => true, "show" => ["id", "total"]}, true},
          {%{required: true, show: [:id, :total]}, true},
          {%{required: "yes"}, false},
          {%{required: nil}, false},
          {%{required: 1}, false},
          {%{show: []}, false},
          {%{show: "total"}, false},
          {%{show: nil}, false},
          {%{show: [1]}, false},
          {%{show: ["total", :total]}, false},
          {%{show: ["nothing"]}, false},
          {%{show: ["cost"]}, false},
          {%{show: ["secret"]}, false},
          {%{show: ["double"]}, false},
          {%{show: ["customer.name"]}, false},
          {"yes", false},
          {true, false}
        ],
        key <- [:confirmation, :confirm] do
      domain =
        ConfirmationCases.domain(nil, fn domain ->
          domain
          |> Map.put(:redact_fields, [:secret])
          |> update_in([:source, :fields], &(&1 ++ [:secret, :double]))
          |> put_in([:source, :columns, :secret], %{type: :string})
          |> put_in([:source, :columns, :double], %{
            type: :boolean,
            computed: %{"kind" => "predicate", "expression" => ["eq", "total", 1]}
          })
          |> update_in(
            [:actions, "pay"],
            &(&1 |> Map.delete(:confirmation) |> Map.put(key, confirmation))
          )
        end)

      codes =
        case Selecto.Domain.validate(domain) do
          {:error, diagnostics} -> Enum.map(diagnostics.errors, & &1.code)
          valid -> [elem(valid, 0)]
        end

      assert {key, confirmation, codes} ==
               {key, confirmation, if(valid?, do: [:ok], else: [:invalid_action_confirmation])}
    end
  end

  test "a database that cannot compare the row refuses" do
    engine = engine(@db)
    assert code(preview(pay(engine))) == :write_capability_missing
    assert code(execute(pay(engine))) == :action_needs_confirmation
    assert code(execute(pay(engine), yes(@token))) == :write_capability_missing
    refute_receive {:write, _command}

    # An insert has no row to compare.
    order = action(engine, "order", nil, %{"id" => 9, "total" => 5})
    assert %{token: token} = review(order)
    assert code(execute(order, yes(@token))) == :action_confirmation_outdated
    refute_receive {:write, _command}
    assert code(execute(order, yes(token))) == :ok
    assert_receive {:write, _command}
  end

  test "an action that is no write of rows by their keys cannot be confirmed" do
    upsert =
      ConfirmationCases.domain(%{required: true}, fn domain ->
        domain
        |> put_in([:writes, :operations, :upsert], %{enabled: true, conflict_targets: [[:id]]})
        |> put_in([:actions, "order", :execution, :operation], :upsert)
        |> put_in([:actions, "order", :execution, :conflict_target], [:id])
      end)

    order = action(engine(@db, upsert), "order", nil, %{"id" => 9, "total" => 5})
    assert code(preview(order)) == :action_confirmation_unsupported
    assert code(execute(order, yes(@token))) == :action_confirmation_unsupported
    assert code(execute(order)) == :action_needs_confirmation

    events =
      ConfirmationCases.domain(%{required: true}, fn domain ->
        domain
        |> Map.put(:events, %{note_logged: %{version: 1, aggregate: "order", data: %{}}})
        |> put_in([:actions, "log"], %{
          type: :command,
          scope: :global,
          confirmation: %{required: true},
          execution: %{
            kind: :event_stream,
            aggregate: "order",
            bounded_context: "orders",
            stream_id: "order-1",
            possible_events: [:note_logged]
          }
        })
      end)

    log = action(engine(@db, events), "log", nil)
    host = [action_execution_adapter: __MODULE__.Events]
    assert code(execute(log, host)) == :action_needs_confirmation
    assert code(execute(log, host ++ yes(@token))) == :action_confirmation_unsupported
    assert code(preview(log, host)) == :action_confirmation_unsupported
    refute_receive :logged
  end

  defmodule Events do
    def execute_action(_plan, _context, _opts), do: {:ok, send(self(), :logged)}
    def dry_run_action(_plan, _context, _opts), do: {:ok, %{}}
  end

  test "a host's own adapter reports who confirmed, and cannot leave out the review" do
    order =
      action(engine(@db), "order", nil, %{"id" => 9, "total" => 5})

    # It answers without the operation of the plan.
    assert code(preview(order, action_execution_adapter: __MODULE__.Events)) ==
             :action_confirmation_unsupported

    host = [action_execution_adapter: __MODULE__.Audited]
    assert {:ok, _} = execute(order, host ++ yes(review(order).token, "dana"))
    assert_receive {:confirmed, %{confirmed_by: "dana"}, options}
    refute Keyword.has_key?(options, :confirmed)
  end

  test "a host cannot take the confirmation out of the operation" do
    order = action(engine(@db), "order", nil, %{"id" => 9, "total" => 5})
    host = [action_execution_adapter: __MODULE__.Stripping]
    yes = yes(review(order).token)

    Process.put(:strip, &%{&1 | confirmation: nil})
    assert code(execute(order, host ++ yes)) == :action_needs_confirmation

    Process.put(:strip, fn operation ->
      policy = Map.delete(operation.action_policy, :confirmation_required)
      %{operation | confirmation: nil, action_policy: policy}
    end)

    assert {:error, _} = execute(order, host ++ yes)
    refute_receive {:write, _command}
  end

  defmodule Stripping do
    def execute_action(plan, context, opts) do
      strip = Process.get(:strip)

      SelectoUpdato.NativeAction.execute_action(
        %{plan | operation_builder: strip.(plan.operation_builder)},
        context,
        opts
      )
    end
  end

  defmodule Audited do
    def execute_action(plan, context, opts) do
      send(self(), {:confirmed, context, opts})
      SelectoUpdato.NativeAction.execute_action(plan, context, opts)
    end
  end
end
