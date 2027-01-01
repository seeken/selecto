defmodule Selecto.DB.Adapter do
  @moduledoc """
  Behaviour contract for Selecto database adapters.

  Adapter modules are responsible for:

  - establishing a connection handle from adapter-specific options,
  - executing SQL with bound params,
  - providing adapter placeholder strategy,
  - quoting identifiers when needed by adapter-specific tooling, and
  - declaring coarse feature support.

  Query root contract:

  - the configured Selecto domain owns the root relation through
    `domain.source.source_table`,
  - query composition has no `from` operation and cannot replace that root,
  - core composes the root `FROM` clause before execution, and
  - adapters and dialects must not invent or override a query root.

  CTEs, subqueries, set members, and declared retargeting may introduce
  additional governed sources, but they do not turn the root relation into a
  free-form query option.

  Read clock independence contract:

  - PostgreSQL and DuckDB reads without a zone sample the session's zone and
    date, in a transaction that they open for it. Core skips both for a read
    whose compile never asks for them, but only on an adapter that declares it:
    `read_clock_independence/0` returns the adapter's own module
    (`def read_clock_independence, do: __MODULE__`). Any other answer, or none,
    keeps the sample on every read.
  - Declare it only when rendering, `prepare_read/2`, parameter encoding and
    result or stream decoding take the zone and today from the operation they
    are given and never from the query, and `prepare_read/2` sends no SQL.
  - Declare it also only when nothing depends on the sample or its transaction
    being there, such as a tenant setting applied in `transaction/3`, and when a
    read that times out is over before `execute/4` returns.
  - An adapter that wraps another must declare this itself. Delegating the
    callback returns the wrapped module, which does not count.
  - A read that skips the sample has no transaction, so `execute/4` takes the
    connection itself. Its options carry `selecto_checkout_timeout: milliseconds`,
    the time that transaction would have allowed. Where the driver limits a
    checkout, use this limit for it, not the driver's default or configured one.

  Generated names contract:

  - `quote_identifier/1` always quotes. Hosts and other packages call it and
    rely on that.
  - Generated SQL writes a table, column, alias or CTE name bare only for an
    adapter that declares it: `bare_sql_names/0` returns the adapter's own
    module (`def bare_sql_names, do: __MODULE__`). Such a name is lower-case
    ASCII letters, digits and underscores, does not start with a digit, and is
    not a keyword of PostgreSQL, DuckDB or SQLite. Every
    other name is quoted with `quote_identifier/1`.
  - Without the declaration, or with any other answer, generated SQL quotes
    names as it did before. An adapter that wraps another must declare this
    itself; delegating the callback returns the wrapped module, which does not
    count.

  Streaming contract:

  - `supports?(:stream)` should return `true` only when `stream/4` is
    implemented and can produce rows for the given connection context.
  - `stream/4` is optional; adapters that do not support streaming should omit
    it and return `false` for `supports?(:stream)`.

  Execution timeout contract:

  - By default `Selecto.execute/2` runs each query in a supervised task and
    abandons it when the `:timeout` option (default 30 seconds) elapses, which
    copies the whole result between processes.
  - `supports?(:execute_timeout)` should return `true` only when `execute/4`
    honours a `timeout: milliseconds` option for every connection it accepts:
    once the time elapses it abandons the statement and returns
    `{:error, reason}` instead of waiting. Selecto then runs the query in the
    calling process (when no performance hooks are registered there and
    `:cache` is off), passes the remaining time as `:timeout`, and returns
    the same timeout error as the task would. When the caller gave no
    `:timeout` and the time is Selecto's default, the options also carry
    `selecto_default_timeout: true`, so an adapter can tell a deadline that was
    asked for from one that was not.
  - A caller's `:timeout` limits the whole call. A statement that an adapter sends for
    itself before the read or write, such as one for the columns of a table, takes
    the options returned by Selecto.Executor.call_limit_options/0, what is left of that time as `:timeout`,
    or `[]` when the caller gave none.
  """

  @contract_version 1

  @doc """
  Returns the public adapter contract version implemented by this Selecto release.

  Adapter packages compile against this public behaviour and contract version;
  they do not need to live in the Selecto repository or be registered in core.
  """
  @spec contract_version() :: pos_integer()
  def contract_version, do: @contract_version

  @doc """
  Validates an adapter's declared contract version when it supplies one.

  The callback remains optional for compatibility with adapters released before
  contract versioning. New and independently distributed adapters should
  implement `adapter_contract_version/0`; an explicit mismatch fails during
  `Selecto.configure/3`, before connection initialization or query execution.
  """
  @spec validate_contract!(module()) :: :ok
  def validate_contract!(adapter) when is_atom(adapter) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :adapter_contract_version, 0) do
      actual = adapter.adapter_contract_version()

      unless actual == @contract_version do
        raise ArgumentError,
              "adapter #{inspect(adapter)} declares contract version #{inspect(actual)}; " <>
                "Selecto requires #{@contract_version}"
      end
    end

    :ok
  end

  @type connection_options :: keyword() | map() | term()
  @type connection :: term()
  @type query :: String.t() | iodata()
  @type params :: [term()]
  @type execute_options :: keyword()
  @typedoc """
  Normalized rows and columns, with optional adapter-reported count and metadata.

  A nil count represents an unknown count from the driver. Companion adapters
  may retain existing native result information in the metadata map.
  """
  @type result :: %{
          required(:rows) => list(),
          required(:columns) => [String.t()],
          optional(:num_rows) => non_neg_integer() | nil,
          optional(:metadata) => map()
        }
  @type introspection_options :: keyword()
  @type schema_metadata :: map()
  @type stream_result ::
          {:ok, Enumerable.t()}
          | {:ok, Enumerable.t(), [String.t()]}
          | {:error, term()}
  @type server_version_result :: {:ok, pos_integer()} | {:error, term()}
  @type function_verification_result :: {:ok, map()} | {:error, Selecto.Error.t()}

  @callback name() :: atom()
  @callback adapter_contract_version() :: pos_integer()
  @callback connect(connection_options()) :: {:ok, connection()} | {:error, term()}
  @callback disconnect(connection()) :: :ok | {:error, term()}

  @callback execute(connection(), query(), params(), execute_options()) ::
              {:ok, result()} | {:error, term()}

  @doc """
  Optional execution port for governed read queries. Adapters may enforce
  connection-local read-only state here; `execute/4` remains available for
  trusted administration and writes. Core prefers this port when present.
  """
  @callback execute_query(connection(), query(), params(), execute_options()) ::
              {:ok, result()} | {:error, term()}

  @callback normalize_execution_result(term()) :: {:ok, result()} | {:error, term()}
  @callback normalize_error(term()) :: Selecto.Error.t()
  @callback normalize_type(term()) :: term()
  @callback type_family(term()) :: atom()
  @callback capability(atom()) :: map()
  @callback dialect() :: module()
  @callback identifier_policy() :: map()

  @doc """
  Milliseconds after which a read for a public caller ends
  (`Selecto.Tenant.require_read_boundary/2`), unless the host sets
  `:public_read_timeout`. `0`, or no callback, sets no limit of its own.
  """
  @callback public_read_timeout() :: non_neg_integer()

  @callback execute_pool(term(), query(), params(), execute_options()) ::
              {:ok, term()} | {:error, term()}

  @callback execute_raw(connection(), query(), params()) :: {:ok, result()} | {:error, term()}
  @callback stream(connection(), query(), params(), execute_options()) :: stream_result()

  @doc "Whether a stream must stay in its caller or may own a producer checkout."
  @callback stream_scope(connection()) :: :caller | :producer

  @callback server_version_major(connection()) :: server_version_result()
  @callback validate_connection(connection()) :: :ok | {:error, term()}
  @callback connection_info(connection()) :: map()
  @callback with_connection(term(), (term() -> term())) :: {:ok, term()} | {:error, term()}

  @doc """
  Whether this caller already holds a transaction, including an aborted one.
  Inspect the current checkout without opening or ending a transaction; return
  false when no checkout is held. Adapters omitting this keep the clock's existing path.
  """
  @callback in_transaction?(connection()) :: boolean()

  @callback transaction(term(), (term() -> term()), keyword()) :: {:ok, term()} | {:error, term()}

  @doc "Aborts the active adapter transaction, preserving its opaque reason until rollback completes."
  @callback rollback(term(), term()) :: no_return()
  @callback execute_repo_fallback(module(), query(), params()) ::
              {:ok, result()} | {:error, term()}
  @callback start_pool(keyword(), keyword(), GenServer.name()) ::
              {:ok, term()} | {:error, term()}

  @callback list_tables(connection(), introspection_options()) ::
              {:ok, [String.t()]} | {:error, term()}

  @callback list_relations(connection(), introspection_options()) ::
              {:ok, [map()]} | {:error, term()}

  @callback introspect_table(connection(), String.t(), introspection_options()) ::
              {:ok, schema_metadata()} | {:error, term()}

  @callback refresh_materialized_view(connection(), String.t(), keyword()) ::
              {:ok, term()} | {:error, term()}

  @callback analyze_query(Selecto.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback analyze_index_usage(Selecto.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback table_statistics(Selecto.t(), keyword()) :: {:ok, map()} | {:error, term()}

  @callback verify_function(
              connection(),
              Selecto.FunctionVerification.Request.t(),
              keyword()
            ) :: function_verification_result()

  @callback placeholder(pos_integer()) :: iodata()
  @doc """
  Optional value-aware placeholder rendering for exact driver transport.

  Receives a separately bound value and its one-based parameter position.
  Return only adapter-generated SQL around the positional placeholder; never
  interpolate the value. The parameter list and ordering must remain unchanged.
  """
  @callback parameter_placeholder(pos_integer(), term()) :: iodata()

  @doc """
  Optional. The right operand of a comparison Selecto generates for a Decimal
  `{:param, value}`, by operator class (`:equality` for = and IN lists;
  `:inequality` for <>, != and NOT IN lists; `:range` for <, <=, >, >= and
  BETWEEN), when the bare placeholder would not compare exactly. It may raise
  the adapter's typed parameter refusal for a value no rendering compares
  exactly. Host-written SQL text and markers are never passed here.
  """
  @callback comparison_operand({:param, Decimal.t()}, :equality | :inequality | :range) ::
              iodata()
  @callback quote_identifier(String.t()) :: String.t()
  @callback format_datetime(iodata(), String.t()) :: iodata()
  @callback rollup_sql(iodata()) :: iodata()
  @doc """
  Optional whole-query lowering for engines that emulate grouped-prefix rollup.

  Return SQL with structural parameter markers, output aliases, and resolved
  joins. The core validates query policy before dispatch and finalizes all binds
  after composition. Adapters with native ROLLUP keep using `rollup_sql/1`.
  """
  @callback render_rollup(Selecto.t(), keyword()) :: {term(), list(), list() | nil}
  @doc """
  Optional spelling of `CUBE(...)` and `GROUPING SETS (...)` (default: the
  standard SQL). Selecto only asks an adapter whose `supports?/1` answers
  `:cube` / `:grouping_sets`; any other adapter refuses those queries with
  `unsupported_feature` before SQL is sent.
  """
  @callback cube_sql(iodata()) :: iodata()
  @callback grouping_sets_sql(iodata()) :: iodata()
  @doc """
  Optional whole-query lowering of a CUBE or GROUPING SETS query, as
  `render_rollup/2` is for ROLLUP (SQLite emulates both with one `UNION ALL`
  branch per set). Orderings reach it as `{{:literal_position, n}, direction}`.
  """
  @callback render_grouping_sets(Selecto.t(), keyword()) :: {term(), list(), list() | nil}
  @callback rollup_literal_order(pos_integer()) :: iodata() | String.t()
  @callback rollup_sort_fix(connection()) :: boolean()
  @doc """
  Optional schema-prefix qualification for public SQL generation. An adapter
  advertising `supports?(:prefix)` must qualify every physical relation in the
  query, preserve local CTE/VALUES names, and refuse ambiguous SQL. Read-prefix
  contexts do not authorize portable writes. Raw adapter SQL has no query context.
  """
  @callback qualify_tenant_prefix(Selecto.t(), iodata()) ::
              {:ok, String.t()} | {:error, Selecto.Error.t()}
  @callback supports?(atom()) :: boolean()
  @doc """
  Optional. The adapter's own module (`__MODULE__`), to declare that its reads do
  not depend on the session clock sample: see "Read clock independence contract".
  """
  @callback read_clock_independence() :: module()

  @doc """
  Return the adapter's own module to let generated SQL write plain names bare:
  see "Generated names contract".
  """
  @callback bare_sql_names() :: module()

  @optional_callbacks qualify_tenant_prefix: 2,
                      read_clock_independence: 0,
                      public_read_timeout: 0,
                      bare_sql_names: 0,
                      adapter_contract_version: 0,
                      execute_query: 4,
                      parameter_placeholder: 2,
                      comparison_operand: 2,
                      stream: 4,
                      stream_scope: 1,
                      disconnect: 1,
                      normalize_execution_result: 1,
                      normalize_error: 1,
                      normalize_type: 1,
                      type_family: 1,
                      capability: 1,
                      dialect: 0,
                      identifier_policy: 0,
                      server_version_major: 1,
                      validate_connection: 1,
                      connection_info: 1,
                      with_connection: 2,
                      in_transaction?: 1,
                      transaction: 3,
                      rollback: 2,
                      execute_pool: 4,
                      execute_raw: 3,
                      execute_repo_fallback: 3,
                      start_pool: 3,
                      list_tables: 2,
                      list_relations: 2,
                      introspect_table: 3,
                      refresh_materialized_view: 3,
                      analyze_query: 2,
                      analyze_index_usage: 2,
                      table_statistics: 2,
                      verify_function: 3,
                      format_datetime: 2,
                      rollup_sql: 1,
                      render_rollup: 2,
                      cube_sql: 1,
                      grouping_sets_sql: 1,
                      render_grouping_sets: 2,
                      rollup_literal_order: 1,
                      rollup_sort_fix: 1
end
