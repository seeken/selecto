defmodule Selecto.ReadClock do
  @moduledoc """
  A validated immutable clock for relative reads. It never changes the database snapshot
  or the clock used by writes. The outer compile owns the clock for nested/set queries.
  """

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.OwnerKey
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Runtime.Context, as: RuntimeContext
  @context_key {__MODULE__, :context}
  @consulted_key {__MODULE__, :consulted}
  @builder_key {__MODULE__, :builder}
  @session_timezone_key {__MODULE__, :session_timezone}
  @clock_required {__MODULE__, :clock_required}

  @tokens ~w(yesterday end_of_last_week end_of_last_month end_of_last_quarter end_of_last_year)

  @doc "The closed set of symbolic read-clock dates."
  def tokens, do: @tokens
  def token?(value), do: value in @tokens

  def bind(query, value) do
    validate!(value)
    %{query | set: query.set |> Map.delete(:as_of_input) |> Map.put(:as_of, value)}
  end

  def validate!(value) when value in @tokens, do: value

  def validate!(value) when is_binary(value) do
    valid =
      byte_size(value) <= 45 and
        Regex.match?(
          ~r/\A(?!0000)\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})?)?\z/,
          value
        ) and
        if byte_size(value) == 10 do
          match?({:ok, _}, Date.from_iso8601(value))
        else
          match?({:ok, _, _}, DateTime.from_iso8601(with_offset(value)))
        end

    if valid,
      do: value,
      else: invalid!("as_of must be a valid ISO date, timestamp or supported token")
  end

  def validate!(_), do: invalid!("as_of must be a valid ISO date, timestamp or supported token")

  @doc """
  Resolves clock values for inspection. The returned query retains its original
  runtime; use `with_read/3` to keep sampling, compilation and execution together.
  """
  def prepare(query, opts \\ []) do
    Selecto.DBContext.preview(query, opts, fn scoped, _opts ->
      with {:ok, prepared} <- snapshot(scoped, opts),
           do: {:ok, Selecto.with_runtime_connection(prepared, RuntimeContext.connection(query))}
    end)
  end

  # A disposable compilation preview: validate without sampling, checking out a
  # connection or invoking a host clock. Its placeholder date/zone never execute.
  @doc false
  def preview_stream(query, opts) do
    with {:ok, _opts} <- Selecto.DBContext.prepare(query, opts) do
      preview = Selecto.with_runtime_connection(query, :compile_only)
      preview = scope_set_branches(preview, query.runtime, preview.runtime)

      snapshot(
        preview,
        Keyword.merge(opts,
          default_timezone: opts[:default_timezone] || "UTC",
          clock: ~D[2000-01-01]
        )
      )
    end
  end

  @doc "Runs compilation and every read on the clock's owning connection."
  def with_read(query, opts, fun), do: with_read(query, opts, fun, :sample)

  @doc false
  # For a `fun` that compiles and runs `query` itself and returns nothing that
  # names the zone. The read first compiles without a clock (compile/2). If
  # nothing consults one, the statement is the same for every zone and date and
  # runs as it is. If anything does, the attempt ends before its statement is
  # sent, and the read samples its clock and compiles again.
  def with_query_read(query, opts, fun), do: with_read(query, opts, fun, :on_demand)

  @doc false
  # The same for a lazy stream on a connection its caller holds: the sample
  # (prepare/2) opens no transaction, which would end before the rows are read.
  def with_prepared_read(query, opts, fun),
    do: as_own_read(fn -> do_with_prepared_read(release(query), opts, fun) end)

  defp do_with_prepared_read(query, opts, fun) do
    if samples?(query, opts) and on_demand?(query, opts) do
      with @clock_required <- attempt(query, fun),
           {:ok, prepared} <- prepare(query, opts),
           do: fun.(prepared)
    else
      with {:ok, prepared} <- prepare(query, opts), do: fun.(prepared)
    end
  end

  defp with_read(query, opts, fun, clock),
    do: as_own_read(fn -> do_with_read(release(query), opts, fun, clock) end)

  defp do_with_read(query, opts, fun, clock) do
    if Map.get(query.set, :group_by, []) != [] and
         Selecto.GroupingSets.mode(query) in [:cube, :grouping_sets] do
      # Ordering equivalence may compile selected clock expressions. Validate on
      # a disposable connection-free query so that even that path cannot issue
      # a session-zone lookup before a structural refusal.
      # A query without a runtime has no connection to protect; the read itself
      # reports it as an execution error rather than raising here.
      structural =
        if match?(%Selecto.Runtime.Context{}, query.runtime),
          do: Selecto.with_runtime_connection(query, :compile_only),
          else: query

      :ok = with_context(structural, fn -> Selecto.GroupingSets.check!(structural) end)
    end

    adapter = RuntimeContext.adapter(query)
    session_clock? = adapter_session_clock?(adapter)
    samples? = session_clock? and samples_without_session_check?(query, opts)

    caller_owned? =
      match?(%{metadata: %{transaction_scope: _}}, query.runtime) or
        Selecto.Transaction.host?(query)

    # These need one connection for the whole read, sampled or not.
    framed? = opts[:read_clock_stream] == true or not is_nil(opts[:db_context])

    clock =
      if clock == :on_demand and samples? and on_demand?(query, opts, adapter),
        do: :on_demand,
        else: :sample

    owns_transaction? =
      session_clock? and not caller_owned? and (samples? or framed?) and
        callback_exported?(adapter, :transaction, 3) and
        callback_exported?(adapter, :rollback, 2)

    cond do
      owns_transaction? and (framed? or clock == :sample) ->
        read_in_transaction(query, opts, fun, clock)

      owns_transaction? ->
        # Only the sample would need the transaction, so try without either. The
        # statement may hold its connection as long as the transaction could.
        bounded_set =
          query.set
          |> Map.put(:read_checkout_timeout, checkout_timeout(opts))
          |> Map.put(:read_clock_resolved, false)

        bounded = %{query | set: bounded_set}

        with {:ok, _opts} <- Selecto.Transaction.admit(query, opts),
             @clock_required <- attempt_prepared(bounded, fun),
             do: read_in_transaction(query, opts, fun, :sample)

      true ->
        read = fn ->
          Selecto.DBContext.preview(query, opts, fn scoped, _opts ->
            read_clocked(scoped, opts, fun, clock)
          end)
        end

        if caller_owned? and session_clock?,
          do: Selecto.Executor.with_read_timeout(opts, read),
          else: read.()
    end
  end

  # Whether the zone and today come from the connection's session.
  defp samples?(query, opts) do
    session_clock?(query) and samples_without_session_check?(query, opts)
  end

  defp samples_without_session_check?(query, opts) do
    is_nil(Map.get(query.set, :timezone)) and is_nil(opts[:default_timezone]) and
      opts[:timezones] != "utc"
  end

  defp session_clock?(query), do: query |> RuntimeContext.adapter() |> adapter_session_clock?()

  defp adapter_session_clock?(adapter) when is_atom(adapter) and not is_nil(adapter) do
    if callback_exported?(adapter, :name, 0) do
      adapter.name() in [:postgresql, :duckdb]
    else
      false
    end
  end

  defp adapter_session_clock?(_adapter), do: false

  # A configured clock still needs the sampled zone, and a symbolic date needs
  # today. A provider compiles out of sight. The adapter must declare that its
  # own rendering, encoding and decoding never use the read's clock.
  defp on_demand?(query, opts), do: on_demand?(query, opts, RuntimeContext.adapter(query))

  defp on_demand?(query, opts, adapter) do
    is_nil(query.provider) and is_nil(opts[:clock]) and
      Map.get(query.set, :read_clock_resolved) != true and not token?(Map.get(query.set, :as_of)) and
      declares_independence?(adapter)
  end

  # The adapter names itself: an adapter that wraps another and delegates this
  # to it answers with the other's name, and so has not declared anything.
  defp declares_independence?(adapter) do
    callback_exported?(adapter, :read_clock_independence, 0) and
      adapter.read_clock_independence() == adapter
  end

  defp callback_exported?(adapter, fun, arity) when is_atom(adapter) and not is_nil(adapter) do
    function_exported?(adapter, fun, arity) or
      (not :erlang.module_loaded(adapter) and
         Selecto.AdapterSupport.callback_available?(adapter, fun, arity))
  end

  defp callback_exported?(_adapter, _fun, _arity), do: false

  # `fun` on the query with no clock: its result, or @clock_required. A dropped
  # attempt leaves nothing in the counts of a compile around it.
  defp attempt(query, fun),
    do: attempt_prepared(%{query | set: Map.put(query.set, :read_clock_resolved, false)}, fun)

  defp attempt_prepared(query, fun) do
    counts = Provenance.counts()
    owning_capture? = is_nil(Process.get(@session_timezone_key))
    if owning_capture?, do: Process.put(@session_timezone_key, :capture)

    try do
      fun.(query)
    catch
      :throw, @clock_required ->
        Provenance.restore_counts(counts)
        @clock_required
    after
      if owning_capture?, do: Process.delete(@session_timezone_key)
    end
  end

  @doc false
  def record_session_timezone(zone) when is_binary(zone) do
    if Process.get(@session_timezone_key) != nil do
      Process.put(@session_timezone_key, {:ok, zone})
    end

    :ok
  end

  def record_session_timezone(_), do: :ok

  @doc false
  def consume_session_timezone do
    case Process.get(@session_timezone_key) do
      {:ok, zone} when is_binary(zone) ->
        Process.put(@session_timezone_key, :capture)
        {:ok, if(valid_zone?(zone), do: zone, else: "UTC")}

      _ ->
        :none
    end
  end

  @doc false
  @spec demand_clock!() :: no_return()
  def demand_clock!, do: clock_required!()

  defp read_clocked(query, opts, fun, :sample),
    do: with({:ok, prepared} <- snapshot(query, opts), do: fun.(prepared))

  defp read_clocked(query, opts, fun, :on_demand) do
    with @clock_required <- attempt(query, fun),
         do: read_clocked(query, opts, fun, :sample)
  end

  defp read_in_transaction(query, opts, fun, clock) do
    # Transaction rollback normalizes its reason to Selecto.Error. The read
    # callback's own refusal (an API 4xx, a typed refusal) must reach the
    # caller unchanged, so it travels beside the rollback, keyed per call.
    failure = {__MODULE__, :read_failure, make_ref()}

    Selecto.Executor.with_read_timeout(opts, fn ->
      try do
        do_read_in_transaction(query, opts, fun, failure, clock)
      after
        Process.delete(failure)
      end
    end)
  end

  defp do_read_in_transaction(query, opts, fun, failure, clock) do
    case Selecto.Transaction.run(
           query,
           fn scoped ->
             scoped = put_in(scoped.runtime.metadata[:read_clock_owned], true)

             scoped =
               if opts[:read_clock_stream],
                 do: put_in(scoped.runtime.metadata[:read_clock_stream_owned], true),
                 else: scoped

             scoped = scope_set_branches(scoped, query.runtime, scoped.runtime)

             read = fn prepared ->
               with {:error, error} <- fun.(prepared) do
                 Process.put(failure, {:error, error})
                 Selecto.Transaction.rollback(scoped, Selecto.Error.from_reason(error))
               end
             end

             # `read` rolls back its own errors: one returned here is the sample's.
             with {:error, error} <- read_clocked(scoped, opts, read, clock),
                  do: Selecto.Transaction.rollback(scoped, Selecto.Error.from_reason(error))
           end,
           opts |> checkout_opts() |> Keyword.put(:selecto_read_transaction, true)
         ) do
      {:ok, result} -> result
      {:error, error} -> Process.get(failure) || {:error, error}
    end
  end

  # The checkout's watchdog must cover the statement plus reply cleanup,
  # including the executor's default budget, not the driver's 15s default.
  # Its allowance never extends the shared statement deadline.
  defp checkout_opts(opts) do
    case checkout_timeout(opts) do
      nil -> opts
      timeout -> Keyword.put(opts, :timeout, timeout)
    end
  end

  defp checkout_timeout(opts) do
    timeout = opts[:timeout] || 30_000
    timeout = if opts[:read_clock_stream], do: timeout, else: min(timeout, 300_000)
    if is_integer(timeout) and timeout >= 0, do: timeout + 5_000
  end

  # Set validation compares retained operands with the outer query. Rebind
  # matching authorized runtimes together; unrelated caller mutations still
  # differ and are refused by the existing comparison.
  defp scope_set_branches(query, original, scoped) do
    query =
      if query.runtime == original,
        do: %{query | runtime: scoped, connection: scoped.connection},
        else: query

    case Selecto.Builder.SetOperations.latest(query) do
      nil ->
        query

      operation ->
        left = scope_set_branches(operation.left_query, original, scoped)
        right = scope_set_branches(operation.right_query, original, scoped)
        preceding = Map.get(left.set, :set_operations, [])

        put_in(
          query.set[:set_operations],
          preceding ++ [%{operation | left_query: left, right_query: right}]
        )
    end
  end

  defp snapshot(%{set: %{read_clock_resolved: true}} = query, _opts), do: {:ok, query}

  defp snapshot(query, opts) do
    query = release(query)
    named = Map.get(query.set, :timezone)
    zone = named || opts[:default_timezone]

    with {:ok, zone, sampled_date} <- effective_zone(query, zone, opts) do
      clock = opts[:clock]
      query = query |> timezone(zone) |> put_host_clock(named, zone, opts)
      value = query.set[:as_of]

      today =
        cond do
          not is_nil(value) and not token?(value) -> date(query)
          is_nil(clock) and sampled_date -> sampled_date
          true -> today(clock, zone)
        end

      query = put_in(query.set[:read_today], today)
      query = put_in(query.set[:read_clock_resolved], true)
      record_session_timezone(zone)
      # The dated-clock path owns token arithmetic and its wire echo.
      {:ok, resolve(query, today)}
    end
  end

  # The zone of the host's own filters. Where the caller named another, and the
  # host no default, it is the session's, and only sampled if a filter needs it.
  defp put_host_clock(query, named, zone, opts) do
    host = if named, do: host_zone(opts), else: zone

    %{
      query
      | set: Map.merge(query.set, %{host_timezone: host || :session, host_clock: opts[:clock]})
    }
  end

  @doc false
  # The zone that the host gives a read or a write; nil leaves it to the session.
  def host_zone(opts) do
    case opts[:default_timezone] do
      nil -> if(opts[:timezones] == "utc", do: "UTC")
      zone -> validate_zone!(zone)
    end
  end

  defp effective_zone(_query, zone, _opts) when is_binary(zone),
    do: {:ok, validate_zone!(zone), nil}

  defp effective_zone(query, nil, opts) do
    backend = Selecto.AdapterSupport.adapter_name(query.adapter)
    connection = RuntimeContext.connection(query)

    if backend in [:postgresql, :duckdb] and opts[:timezones] != "utc" and connected?(query) do
      case sample(query.adapter, connection) do
        {:ok, %{rows: [[zone, date]]}} -> sampled(zone, date)
        {:ok, {[[zone, date]], _columns}} -> sampled(zone, date)
        {:error, reason} -> {:error, sample_error(query.adapter, reason)}
        _ -> {:error, Selecto.Error.connection_error("Invalid database clock sample")}
      end
    else
      {:ok, "UTC", nil}
    end
  end

  defp connected?(query),
    do: RuntimeContext.connection(query) not in [nil, :compile_only, :mock_connection]

  defp sample_error(adapter, reason),
    do: Selecto.Error.from_driver(reason, Selecto.AdapterSupport.normalize_error(adapter, reason))

  defp sample(adapter, connection) do
    adapter.execute(
      connection,
      "SELECT current_setting('TimeZone'), CURRENT_DATE",
      [],
      Selecto.Executor.clock_sample_options()
    )
  rescue
    error -> {:error, Selecto.Error.from_reason(error)}
  catch
    :exit, reason ->
      {:error,
       Selecto.Error.connection_error(
         "Database clock sampling failed",
         Selecto.Error.exit_details(reason)
       )}
  end

  defp sampled(zone, date) do
    zone = session_zone_name(zone)

    case date do
      %Date{} ->
        {:ok, zone, date}

      {year, month, day} ->
        case Date.new(year, month, day) do
          {:ok, date} -> {:ok, zone, date}
          _ -> {:error, Selecto.Error.connection_error("Invalid database clock date")}
        end

      text when is_binary(text) ->
        case Date.from_iso8601(text) do
          {:ok, date} -> {:ok, zone, date}
          _ -> {:error, Selecto.Error.connection_error("Invalid database clock date")}
        end

      _ ->
        {:error, Selecto.Error.connection_error("Invalid database clock date")}
    end
  end

  @doc false
  # The zone that a read takes a session to have: UTC if its name is no IANA zone.
  def session_zone_name(zone), do: if(valid_zone?(zone), do: zone, else: "UTC")

  defp valid_zone?("UTC"), do: true
  defp valid_zone?("Etc/UTC"), do: true

  defp valid_zone?(zone) when is_binary(zone),
    do: match?({:ok, _}, DateTime.now(zone, Tzdata.TimeZoneDatabase))

  defp valid_zone?(_), do: false

  @doc "Resolve a symbolic clock once, before compiling or branching a read. Clock is trusted host input."
  def resolve(query, clock \\ nil)

  def resolve(%{set: %{as_of: value}} = query, clock) when value in @tokens do
    if unresolved?(query), do: clock_required!()
    zone = Map.get(query.set, :timezone) || "Etc/UTC"
    date = resolve_token!(value, zone, clock)

    %{query | set: Map.merge(query.set, %{as_of: date, as_of_input: value})}
  end

  def resolve(query, _clock), do: query

  @doc "Resolve a token against the host clock's calendar date in the effective query timezone."
  def resolve_token!(token, zone \\ "Etc/UTC", clock \\ nil) do
    today = today(clock, zone)

    date =
      case token do
        "yesterday" ->
          Date.add(today, -1)

        "end_of_last_week" ->
          Date.add(today, -Date.day_of_week(today))

        "end_of_last_month" ->
          today |> Date.beginning_of_month() |> Date.add(-1)

        "end_of_last_quarter" ->
          Date.new!(today.year, div(today.month - 1, 3) * 3 + 1, 1) |> Date.add(-1)

        "end_of_last_year" ->
          Date.new!(today.year - 1, 12, 31)

        _ ->
          invalid!("unsupported as_of token")
      end

    text = Date.to_iso8601(date)
    validate!(text)
  end

  @doc "The trusted clock's date in the effective zone. A sampled date is already local."
  def today(%Date{} = date, _zone), do: date

  def today(clock, zone) do
    instant =
      case clock do
        fun when is_function(fun, 0) -> fun.()
        %DateTime{} = dt -> dt
        text when is_binary(text) -> elem(DateTime.from_iso8601(text), 1)
        nil -> DateTime.utc_now()
      end

    instant |> DateTime.shift_zone!(zone, Tzdata.TimeZoneDatabase) |> DateTime.to_date()
  end

  @doc "Today's date for a date helper inside the current read compilation."
  def current_date do
    context = context(%{set: %{}})
    date(%{set: Map.put_new(context, :timezone, "UTC"), adapter: nil})
  end

  @doc false
  def current_zone, do: context(%{set: %{}})[:timezone] || "UTC"

  @doc "Wire metadata for an already resolved read clock."
  def metadata(query) do
    zone_meta =
      if query.set[:read_clock_resolved], do: %{"timezone" => query.set.timezone}, else: %{}

    case Map.get(query.set, :as_of) do
      nil ->
        zone_meta

      value ->
        meta = Map.put(zone_meta, "as_of", Map.get(query.set, :as_of_input, value))

        if Map.has_key?(query.set, :as_of_input),
          do: Map.put(meta, "as_of_date", value),
          else: meta
    end
  end

  defp with_offset(value) do
    if Regex.match?(~r/(?:Z|[+-]\d{2}:\d{2})\z/, value), do: value, else: value <> "Z"
  end

  def with_context(query, fun) do
    if Process.get(@context_key) != nil do
      OwnerKey.with_context(fun)
    else
      in_context(initial_context(query), fn ->
        OwnerKey.with_context(fun)
      end)
    end
  end

  defp in_context(context, fun) do
    previous = Process.get(@context_key)
    Process.put(@context_key, context)

    try do
      fun.()
    after
      if previous, do: Process.put(@context_key, previous), else: Process.delete(@context_key)
    end
  end

  defp initial_context(query) do
    if unresolved?(query),
      do: :unresolved,
      else: query |> resolve() |> clock()
  end

  defp clock(query) do
    query.set
    |> Map.take([:as_of, :timezone, :read_today, :host_timezone, :host_clock])
    |> Map.put(:query, query)
  end

  # Every zone, date or instant the compiler uses comes through here.
  def context(query) do
    case Process.get(@context_key) || initial_context(query) do
      :unresolved -> clock_required!()
      context -> if ExactCompare.in_scope?(), do: host_context(query, context), else: context
    end
  end

  # A required or trusted filter does not move with a zone that the caller names.
  defp host_context(_query, %{host_context: host}), do: host
  defp host_context(_query, %{timezone: zone, host_timezone: zone} = context), do: context
  defp host_context(_query, %{timezone: nil} = context), do: context
  defp host_context(_query, context) when not is_map_key(context, :timezone), do: context

  defp host_context(query, context) do
    query = Map.get(context, :query, query)
    host = host_clock(query, context)

    if is_map(Process.get(@context_key)),
      do: Process.put(@context_key, Map.put(context, :host_context, host))

    host
  end

  defp host_clock(query, context) do
    cond do
      is_binary(context[:host_timezone]) ->
        host_clock(context, context.host_timezone, nil)

      database_clock?(query) and not connected?(query) ->
        # Only compiled: the session that runs it decides.
        Map.delete(context, :timezone)

      true ->
        case effective_zone(query, nil, []) do
          {:ok, zone, date} -> host_clock(context, zone, date)
          {:error, error} -> ScopeRefusal.unsupported!(error)
        end
    end
  end

  defp host_clock(context, zone, date) do
    context = %{context | timezone: zone}
    clock = context[:host_clock]

    if context[:read_today],
      do: %{context | read_today: if(is_nil(clock) && date, do: date, else: today(clock, zone))},
      else: context
  end

  @doc false
  # Whether this read is compiling without a clock. `false`, unlike a missing
  # key, says so: there is no zone or date to fall back on, only a refusal.
  def unresolved?(%{set: %{read_clock_resolved: false}}), do: true
  def unresolved?(_query), do: false

  @doc false
  # `query` as its caller gave it, for code outside the read it came from.
  def release(query) do
    if unresolved?(query),
      do: %{query | set: Map.drop(query.set, [:read_clock_resolved, :read_checkout_timeout])},
      else: query
  end

  @doc false
  # Runs everything that compiles a read (its scopes, adapter preparation and
  # statement). Without a clock, a consultation anywhere inside discards the
  # whole outcome, even where a builder caught it and went on. With one, every
  # part compiles under it: a CTE body compared on its own asks no session.
  def compile(query, fun) do
    cond do
      query.set[:read_clock_resolved] == true ->
        in_context(Process.get(@context_key) || initial_context(query), fun)

      not unresolved?(query) ->
        fun.()

      # Part of a compile that already runs without a clock, which checks it.
      Process.get(@context_key) == :unresolved ->
        fun.()

      true ->
        compile_without_clock(fun)
    end
  end

  defp compile_without_clock(fun) do
    Process.delete(@consulted_key)

    outcome =
      try do
        {:ok, in_context(:unresolved, fun)}
      catch
        kind, reason -> {kind, reason, __STACKTRACE__}
      end

    case {Process.delete(@consulted_key), outcome} do
      {true, _outcome} -> throw(@clock_required)
      {nil, {:ok, result}} -> result
      {nil, {kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  @doc false
  # Runs `span` around `fun`, the compile it reports. Telemetry handlers are host
  # code: they run outside the compile's clock, and `fun` runs inside it. Without
  # a clock, a compile that consults one throws, so its span is never finished.
  def observe(span, fun) do
    case Process.get(@context_key) do
      nil ->
        span.(fun)

      :unresolved ->
        # Already consulted, and caught: this compile will be dropped.
        if Process.get(@consulted_key), do: clock_required!()
        isolated(fn -> span.(fn -> compile_without_clock(fun) end) end)

      context ->
        isolated(fn -> span.(fn -> in_context(context, fun) end) end)
    end
  end

  @doc false
  # Runs a CTE or LATERAL builder. It is host code: it could use the zone or date
  # of the query it receives, so the read needs its clock first. The reads it runs
  # itself take that clock too, because the statement holds what they find.
  def builder(fun) do
    require_clock!()
    previous = Process.put(@builder_key, true)

    try do
      Selecto.Tenant.Nested.apart(fun)
    after
      restore({@builder_key, previous})
    end
  end

  # A read that other host code starts while a read compiles, such as a telemetry
  # or log handler, is not part of that read and takes nothing from its clock.
  defp as_own_read(fun) do
    if Process.get(@builder_key) || is_nil(Process.get(@context_key)),
      do: Selecto.Tenant.Nested.apart(fun),
      else: isolated(fun)
  end

  defp isolated(fun) do
    outer =
      for key <- [@context_key, @consulted_key, @builder_key, @session_timezone_key],
          do: {key, Process.delete(key)}

    try do
      Selecto.Tenant.Nested.apart(fun)
    after
      Enum.each(outer, &restore/1)
    end
  end

  defp restore({key, nil}), do: Process.delete(key)
  defp restore({key, value}), do: Process.put(key, value)

  @doc false
  # For builders of text or callbacks that could depend on the zone or today
  # without asking for them: such a read keeps its sample. Called before host
  # code runs, so host code never runs in an attempt that may be dropped.
  def require_clock! do
    if Process.get(@context_key) == :unresolved, do: clock_required!()
    :ok
  end

  @spec clock_required!() :: no_return()
  defp clock_required! do
    Process.put(@consulted_key, true)
    throw(@clock_required)
  end

  def zone(query) do
    case Map.get(context(query), :timezone) do
      nil -> validate_zone!(session_zone(query))
      zone -> validate_zone!(zone)
    end
  end

  defp session_zone(query) do
    connection = RuntimeContext.connection(query)

    if Selecto.AdapterSupport.adapter_name(query.adapter) == :postgresql and
         connection not in [nil, :compile_only, :mock_connection] do
      case query.adapter.execute(connection, "SHOW TIME ZONE", [], []) do
        {:ok, %{rows: [[zone]]}} -> zone
        {:ok, {[[zone]], _columns}} -> zone
        _ -> invalid!("cannot resolve PostgreSQL session timezone")
      end
    else
      "Etc/UTC"
    end
  end

  defp validate_zone!(zone) do
    case DateTime.now(zone, Tzdata.TimeZoneDatabase) do
      {:ok, _} -> zone
      _ -> invalid!("unknown query or session timezone")
    end
  end

  def timezone(query, zone) when is_binary(zone),
    do: put_in(query.set[:timezone], validate_zone!(zone))

  def timezone(_, _), do: invalid!("timezone must be an IANA zone")

  @doc false
  def zone_named?(query), do: is_binary(query.set[:timezone])

  def calendar_context?(query),
    do:
      not is_nil(Map.get(context(query), :as_of)) or
        not is_nil(Map.get(context(query), :timezone))

  def database_clock?(query),
    do: Selecto.AdapterSupport.adapter_name(query.adapter) in [:postgresql, :duckdb]

  # Calendar computations consume a zone-derived DATE, never the UTC date of
  # the bound instant. Unbound database clocks stay dynamic when SQL is reused.
  def date_sql(query) do
    if is_nil(Map.get(context(query), :as_of)) and
         is_nil(Map.get(context(query), :read_today)) and database_clock?(query) do
      if Map.get(context(query), :timezone),
        do: render!(query, :cast, now_sql(query), "date"),
        else: "CURRENT_DATE"
    else
      render!(query, :period_bound, clock_literal(date(query)), "date")
    end
  end

  def now_sql(query, local? \\ true) do
    case Map.get(context(query), :as_of) do
      nil ->
        zone = Map.get(context(query), :timezone)

        if local? and zone do
          if database_clock?(query) do
            local_clock_sql(query, "CURRENT_TIMESTAMP", zone)
          else
            local =
              query
              |> context()
              |> local_now()
              |> DateTime.shift_zone!(zone, Tzdata.TimeZoneDatabase)
              |> DateTime.to_naive()

            render!(query, :period_bound, clock_literal(local), "datetime")
          end
        else
          "CURRENT_TIMESTAMP"
        end

      value ->
        instant = instant(value, zone(query))

        if local? do
          local =
            DateTime.shift_zone!(instant, zone(query), Tzdata.TimeZoneDatabase)
            |> DateTime.to_naive()

          render!(query, :period_bound, clock_literal(local), "datetime")
        else
          render!(query, :read_clock, clock_literal(instant), "datetime")
        end
    end
  end

  # Whether the instant of now_sql(query, false) has a zone. A bound one is UTC
  # without it.
  def now_zoned?(query), do: is_nil(Map.get(context(query), :as_of))

  # Only parsed clock structs reach here, never caller-supplied SQL or strings.
  # The dialect supplies the type conversion. A literal keeps repeated GROUP BY
  # and GROUPING expressions identical even with positional `?` adapters and
  # after nested SQL has been finalized/rebound. User values remain parameters.
  defp clock_literal(%Date{} = value), do: ["'", Date.to_iso8601(value), "'"]
  defp clock_literal(%NaiveDateTime{} = value), do: ["'", NaiveDateTime.to_iso8601(value), "'"]
  defp clock_literal(%DateTime{} = value), do: ["'", DateTime.to_iso8601(value), "'"]

  @doc false
  def zone_literal(zone), do: ["'", zone |> validate_zone!() |> String.replace("'", "''"), "'"]

  defp local_clock_sql(query, expression, zone) do
    fragment = %Selecto.Dialect.ComputedValue{
      operation: :local_clock,
      expression: expression,
      # This finite IANA zone has been validated against the timezone database;
      # it too must be identical when a local clock is a grouping expression.
      path: [zone_literal(zone)]
    }

    case Selecto.DialectSupport.render_computed_value(query.adapter, fragment, query) do
      {:ok, sql} -> sql
      {:error, error} -> ScopeRefusal.unsupported!(error)
    end
  end

  def date(query) do
    ctx = context(query)

    case Map.get(ctx, :as_of) do
      nil ->
        Map.get(ctx, :read_today) ||
          today(local_now(ctx), zone(query))

      value when byte_size(value) == 10 ->
        Date.from_iso8601!(value)

      value ->
        value
        |> instant(zone(query))
        |> DateTime.shift_zone!(zone(query), Tzdata.TimeZoneDatabase)
        |> DateTime.to_date()
    end
  end

  defp local_now(ctx) do
    case Map.get(Process.get(@context_key) || ctx, :local_now) do
      nil ->
        now = DateTime.utc_now()

        if is_map(Process.get(@context_key)) do
          Process.put(@context_key, Map.put(Process.get(@context_key), :local_now, now))
        end

        now

      now ->
        now
    end
  end

  def instant(value, zone) when byte_size(value) == 10 do
    naive = NaiveDateTime.new!(Date.from_iso8601!(value), ~T[00:00:00])

    case DateTime.from_naive(naive, zone, Tzdata.TimeZoneDatabase) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, after_gap} -> after_gap
      _ -> invalid!("cannot resolve read clock timezone")
    end
    |> DateTime.shift_zone!("Etc/UTC", Tzdata.TimeZoneDatabase)
  end

  def instant(value, _zone) do
    {:ok, dt, _} = DateTime.from_iso8601(with_offset(value))
    dt
  end

  def render!(query, operation, expression, type) do
    fragment = %Selecto.Dialect.ComputedValue{
      operation: operation,
      expression: expression,
      type: type
    }

    case Selecto.DialectSupport.render_computed_value(query.adapter, fragment, query) do
      {:ok, sql} -> sql
      {:error, error} -> ScopeRefusal.unsupported!(error)
    end
  end

  @spec invalid!(String.t()) :: no_return()
  def invalid!(message) do
    ScopeRefusal.unsupported!(
      Selecto.Error.validation_error(message, %{code: :invalid_query}),
      :invalid_query
    )
  end
end
