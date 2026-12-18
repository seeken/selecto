defmodule Selecto.PhysicalSchema.Apply do
  @moduledoc """
  Applies a `Selecto.PhysicalSchema.Plan` to the database it was made for, and
  verifies a database when its host starts.

  ## Guards

  `apply/4` changes nothing unless:

    * the plan's hash still matches its content;
    * the live schema, read again inside the apply's transaction, still has the
      plan's `actual_fingerprint` (else `{:error, :stale_plan}`);
    * every `:breaking` operation is named in `:acceptance`
      (else `{:error, :unaccepted_breaking_operations}`).

  On PostgreSQL an advisory lock held for the transaction keeps two applies from
  overlapping.

  ## Transactions

  The operations and the ledger row commit together. The exception is a plan
  with `transactional: false`: its concurrent index builds run after that
  transaction commits, and the ledger row is written after them. If one fails,
  the earlier operations stay applied, the error says so in
  `details.committed`, and a new plan covers what is left. PostgreSQL leaves an
  invalid index behind a failed concurrent build; drop it first.

  ## Ledger

  Each apply adds a row to `_selecto_schema`: `manifest_fingerprint`,
  `plan_hash`, `dialect`, `classification`, `operations_json` and `applied_at`
  (UTC, ISO 8601). `operations_json` also records the stable ids of managed
  tables and columns, which `identities/2` returns so that a later diff can
  recognize a rename by id.
  """

  alias Selecto.PhysicalSchema

  alias Selecto.PhysicalSchema.{Error, Introspection, Plan, Verify}
  alias Selecto.PhysicalSchema.Renderer.{Postgresql, SQL, Sqlite}

  require Logger

  @ledger "_selecto_schema"
  @ledger_columns ~w(manifest_fingerprint plan_hash dialect classification operations_json
                     applied_at)

  # An arbitrary constant, shared by every apply.
  @lock_key 7_310_579_601

  @type reason :: :stale_plan | :unaccepted_breaking_operations | Error.t() | term()
  @type result :: %{
          status: :applied | :noop,
          plan_hash: String.t(),
          operations: non_neg_integer(),
          verification: Verify.report() | nil
        }

  @doc "The ledger table's name."
  @spec ledger_table() :: String.t()
  def ledger_table, do: @ledger

  @doc """
  Applies a plan.

  Options:

    * `:acceptance` - the keys of the breaking operations that may run, as a list
      or as a decoded acceptance file, `%{"operations" => keys}`. A file may also
      hold a `"plan_hash"`, which must then be this plan's.
    * `:desired` - the desired schema. The plan must lead to it
      (`:desired_mismatch`), and the result is verified against it.
  """
  @spec apply(module(), term(), Plan.t(), keyword()) :: {:ok, result()} | {:error, reason()}
  def apply(adapter, connection, %Plan{} = plan, opts) do
    with {:ok, plan} <- Plan.validate(plan),
         :ok <- check_dialect(adapter, plan),
         :ok <- check_desired(plan, opts[:desired]),
         :ok <- check_acceptance(plan, opts[:acceptance]),
         {concurrent, ordinary} = Enum.split_with(plan.operations, &Plan.concurrent?/1),
         {:ok, ordinary} <- render(plan, ordinary),
         {:ok, concurrent} <- render(plan, concurrent),
         :ok <- run_transaction(adapter, connection, plan, ordinary),
         :ok <- run_concurrent(adapter, connection, plan, concurrent) do
      {:ok,
       %{
         status: if(plan.operations == [], do: :noop, else: :applied),
         plan_hash: plan.plan_hash,
         operations: length(plan.operations),
         verification: verification(adapter, connection, opts[:desired])
       }}
    end
  end

  @doc "The keys of breaking operations an acceptance does not name."
  @spec unaccepted_operations(Plan.t(), term()) :: [String.t()]
  def unaccepted_operations(%Plan{} = plan, acceptance) do
    breaking = plan |> Plan.operations(:breaking) |> Enum.map(& &1.key)
    breaking -- accepted(acceptance, plan.plan_hash)
  end

  @doc "The stable ids recorded by the last apply, or `[]`."
  @spec identities(module(), term()) :: {:ok, [map()]} | {:error, Error.t()}
  def identities(adapter, connection) do
    with {:ok, entry} <- last_entry(adapter, connection) do
      with %{operations_json: json} when is_binary(json) <- entry,
           {:ok, %{"identities" => identities}} when is_list(identities) <- Jason.decode(json),
           {:ok, identities} <- Plan.atomize(identities) do
        {:ok, identities}
      else
        _ -> {:ok, []}
      end
    end
  end

  @doc "The last ledger row, or `nil` when there is none."
  @spec last_entry(module(), term()) :: {:ok, map() | nil} | {:error, Error.t()}
  def last_entry(adapter, connection) do
    schema = PhysicalSchema.default_schema()

    case Introspection.table_names(adapter, connection, schema) do
      {:ok, names} when is_list(names) ->
        if @ledger in names, do: read_last_entry(adapter, connection), else: {:ok, nil}

      {:ok, :unknown} ->
        {:ok, nil}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Verifies the live database against the desired schema when a host starts.

  Returns `{:ok, report}` or, by default, `{:error, report}` on any drift or when
  the database cannot be read. With `warn_only: true` a failure is logged and
  returned as `{:ok, report}`, for development.

  The report is `Selecto.PhysicalSchema.Verify`'s with a `:ledger` member:
  `:current` when the last apply was of this schema, `:stale` when it was of
  another, `:missing` when there is none. Migrations emitted for a host do not
  write the ledger, so it fails verification only with `require_ledger: true`.
  """
  @spec verify_on_boot(module(), term(), PhysicalSchema.t(), keyword()) ::
          {:ok, map()} | {:error, map()}
  def verify_on_boot(adapter, connection, %PhysicalSchema{} = desired, opts) do
    case boot_report(adapter, connection, desired, opts) do
      {:ok, report} ->
        {:ok, report}

      {:error, report} ->
        if opts[:warn_only] == true do
          Logger.warning("Selecto schema verification failed: #{boot_summary(report)}")
          {:ok, report}
        else
          {:error, report}
        end
    end
  end

  defp boot_report(adapter, connection, desired, opts) do
    with {:ok, actual} <- Introspection.introspect(adapter, connection, desired),
         {:ok, entry} <- last_entry(adapter, connection) do
      {result, report} = Verify.verify(desired, actual)
      ledger = ledger_status(entry, report.desired_fingerprint)
      report = Map.put(report, :ledger, ledger)

      if opts[:require_ledger] == true and ledger != :current,
        do: {:error, %{report | status: :drift}},
        else: {result, report}
    else
      {:error, %Error{} = error} ->
        {:error, %{status: :unverified, error: error, differences: [], warnings: []}}
    end
  end

  defp ledger_status(nil, _fingerprint), do: :missing
  defp ledger_status(%{manifest_fingerprint: same}, same), do: :current
  defp ledger_status(_entry, _fingerprint), do: :stale

  defp boot_summary(%{status: :unverified, error: error}), do: error.message

  defp boot_summary(report) do
    kinds = Enum.map_join(report.differences, ", ", &"#{&1.kind} #{&1.table}.#{&1.name}")
    "ledger #{report.ledger}; differences: #{if kinds == "", do: "none", else: kinds}"
  end

  # Guards

  defp check_dialect(adapter, plan) do
    if Introspection.dialect(adapter) == plan.dialect do
      :ok
    else
      Error.error(:dialect_mismatch, "the plan is for another database", %{dialect: plan.dialect})
    end
  end

  defp check_desired(_plan, nil), do: :ok

  defp check_desired(plan, desired) do
    if PhysicalSchema.canonical_fingerprint(desired) == plan.desired_fingerprint,
      do: :ok,
      else: Error.error(:desired_mismatch, "the plan does not lead to the desired schema")
  end

  defp check_acceptance(plan, acceptance) do
    if unaccepted_operations(plan, acceptance) == [],
      do: :ok,
      else: {:error, :unaccepted_breaking_operations}
  end

  defp accepted(keys, _hash) when is_list(keys), do: keys

  defp accepted(%{"plan_hash" => hash}, plan_hash) when hash != plan_hash, do: []
  defp accepted(%{"operations" => keys}, _hash) when is_list(keys), do: keys
  defp accepted(_acceptance, _hash), do: []

  defp check_fresh(adapter, connection, plan) do
    with {:ok, actual} <- Introspection.introspect(adapter, connection, tables: plan.tables) do
      if PhysicalSchema.canonical_fingerprint(actual) == plan.actual_fingerprint,
        do: :ok,
        else: {:error, :stale_plan}
    end
  end

  # Execution

  defp render(%Plan{dialect: :postgresql}, operations),
    do: SQL.render(operations, &Postgresql.render_operation/1)

  defp render(%Plan{dialect: :sqlite}, operations),
    do: SQL.render(operations, &Sqlite.render_operation/1)

  defp run_transaction(adapter, connection, plan, statements) do
    work = fn tx ->
      with :ok <- lock(adapter, tx, plan),
           :ok <- check_fresh(adapter, tx, plan),
           :ok <- run_all(adapter, tx, statements),
           :ok <- if(plan.transactional, do: record(adapter, tx, plan), else: :ok) do
        :ok
      else
        {:error, reason} -> adapter.rollback(tx, reason)
      end
    end

    case adapter.transaction(connection, work, time_limit(adapter)) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_concurrent(_adapter, _connection, %Plan{transactional: true}, _statements), do: :ok

  defp run_concurrent(adapter, connection, plan, statements) do
    with :ok <- run_all(adapter, connection, statements),
         :ok <- record(adapter, connection, plan) do
      :ok
    else
      {:error, %Error{} = error} ->
        {:error, %{error | details: Map.put(error.details, :committed, true)}}
    end
  end

  defp run_all(adapter, connection, statements) do
    Enum.reduce_while(statements, :ok, fn statement, :ok ->
      case run(adapter, connection, statement, []) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp run(adapter, connection, statement, params) do
    case adapter.execute(connection, statement, params, time_limit(adapter)) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Error.error(:apply_failed, "a schema statement failed", %{
          statement: statement,
          reason: reason
        })
    end
  end

  # An index build or a table rewrite can outlast a driver's default limit.
  defp time_limit(adapter) do
    if Introspection.dialect(adapter) == :postgresql, do: [timeout: :infinity], else: []
  end

  defp lock(adapter, tx, %Plan{dialect: :postgresql}),
    do: run(adapter, tx, "SELECT pg_advisory_xact_lock(#{@lock_key})", [])

  defp lock(_adapter, _tx, _plan), do: :ok

  defp verification(_adapter, _connection, nil), do: nil

  defp verification(adapter, connection, desired) do
    case Introspection.introspect(adapter, connection, desired) do
      {:ok, actual} -> desired |> Verify.verify(actual) |> elem(1)
      {:error, _reason} -> nil
    end
  end

  # Ledger

  # A plan that changes nothing leaves no trace.
  defp record(_adapter, _connection, %Plan{operations: []}), do: :ok

  defp record(adapter, connection, plan) do
    columns = Enum.map_join(@ledger_columns, ",\n", &"  #{SQL.quote_name(&1)} TEXT NOT NULL")
    placeholders = Enum.map_join(1..6, ", ", &IO.iodata_to_binary(adapter.placeholder(&1)))

    operations =
      PhysicalSchema.canonical_json(%{operations: plan.operations, identities: plan.identities})

    params = [
      plan.desired_fingerprint,
      plan.plan_hash,
      Atom.to_string(plan.dialect),
      Atom.to_string(plan.classification),
      operations,
      DateTime.to_iso8601(DateTime.utc_now())
    ]

    table = ledger(adapter)
    create = "CREATE TABLE IF NOT EXISTS #{table} (\n#{columns}\n)"
    insert = "INSERT INTO #{table} (#{SQL.names(@ledger_columns)}) VALUES (#{placeholders})"

    with :ok <- run(adapter, connection, create, []),
         do: run(adapter, connection, insert, params)
  end

  defp read_last_entry(adapter, connection) do
    statement =
      "SELECT #{SQL.names(@ledger_columns)} FROM #{ledger(adapter)} " <>
        "ORDER BY #{SQL.quote_name("applied_at")} DESC LIMIT 1"

    case adapter.execute(connection, statement, [], []) do
      {:ok, %{rows: [[fingerprint, hash, dialect, classification, operations, applied_at]]}} ->
        {:ok,
         %{
           manifest_fingerprint: fingerprint,
           plan_hash: hash,
           dialect: dialect,
           classification: classification,
           operations_json: operations,
           applied_at: applied_at
         }}

      {:ok, _none} ->
        {:ok, nil}

      {:error, reason} ->
        Error.error(:ledger_unreadable, "could not read the schema ledger", %{reason: reason})
    end
  end

  # Qualified where a search path could otherwise choose another table.
  defp ledger(adapter) do
    name = SQL.quote_name(@ledger)

    if Introspection.dialect(adapter) == :postgresql,
      do: SQL.quote_name(PhysicalSchema.default_schema()) <> "." <> name,
      else: name
  end
end
