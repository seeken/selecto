defmodule Selecto.Transaction do
  @moduledoc false

  alias Selecto.Error
  alias Selecto.Runtime.Context

  @scope_stack {__MODULE__, :scopes}
  @callback_value :selecto_callback_result
  @callback_failure :selecto_callback_failure
  @rollback :selecto_explicit_rollback
  @streams :selecto_transaction_streams
  @teardown :selecto_transaction_teardown
  @closed_streams :selecto_transaction_closed_streams

  @spec run(Selecto.t(), (Selecto.t() -> term()), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def run(%Selecto{} = selecto, callback, opts) when is_function(callback, 1) do
    result =
      with {:ok, opts} <- admit(selecto, opts) do
        do_run(selecto, callback, Keyword.delete(opts, :prefix))
      end

    observe(selecto, result)
  catch
    kind, reason ->
      observe(selecto, {:error, nested_failure(reason)})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc false
  # What run/3 refuses before it opens anything, in that order.
  def admit(selecto, opts) do
    with :ok <- validate_scope(selecto),
         :ok <- Selecto.Tenant.Prefix.execution(selecto, opts),
         :ok <- Selecto.Tenant.Prefix.read(selecto),
         do: Selecto.DBContext.prepare(selecto, opts)
  end

  defp do_run(selecto, callback, opts) do
    adapter = Context.adapter(selecto)
    connection = Context.connection(selecto)
    ref = make_ref()
    commits? = commits?(selecto, opts)

    result =
      if transaction_adapter?(adapter) do
        try do
          adapter.transaction(
            connection,
            fn transaction_connection ->
              scoped = bind_scope(selecto, transaction_connection, ref)
              invoke(adapter, transaction_connection, scoped, callback, ref)
            end,
            opts
          )
          |> finish(ref, commits?)
        catch
          kind, reason ->
            case Process.get({@callback_failure, ref}) do
              {host_kind, host_reason, host_stack} ->
                :erlang.raise(host_kind, host_reason, host_stack)

              nil ->
                adapter_failure(kind, reason, __STACKTRACE__, ref, commits?)
            end
        after
          Process.delete({@callback_failure, ref})
          Process.delete({@callback_value, ref})
          Process.delete({@rollback, ref})
          Process.delete({@teardown, ref})
          Process.delete({@closed_streams, ref})
        end
      else
        {:error,
         Error.validation_error("Adapter does not support transactions", %{
           code: :unsupported_transaction
         })
         |> Error.normalize()}
      end

    result
  end

  # Pool checkout can raise before the callback starts; a lost connection can
  # also raise after it returns. Recorded callback failures take precedence in
  # the catch above, even when the host raised this same driver exception.
  defp adapter_failure(:error, %DBConnection.ConnectionError{} = reason, _stack, ref, commits?),
    do: finish_result({:error, reason}, ref, commits?)

  defp adapter_failure(:exit, reason, stack, ref, commits?) do
    if Process.get({@callback_value, ref}) == :returned,
      do: finish_result({:error, {:exit, reason}}, ref, commits?),
      else: :erlang.raise(:exit, reason, stack)
  end

  defp adapter_failure(kind, reason, stack, _ref, _commits?),
    do: :erlang.raise(kind, reason, stack)

  # Whether the end of this scope is a COMMIT that can save something. A scope inside
  # another one ends with a savepoint at most, and a read clock's has nothing to save.
  defp commits?(%Selecto{runtime: %Context{metadata: metadata}}, opts),
    do:
      not Map.has_key?(metadata, :transaction_scope) and
        opts[:selecto_read_transaction] != true

  # SQLSTATEs that do not say what became of a COMMIT: the connection (08), 40003
  # (statement_completion_unknown), a log that could not be written (53100, 58030), and
  # a server that ends the session.
  @unanswered_sqlstates ~w(40003 53100 58030 57P01 57P02 57P03 57P04 57P05 25P03 25P04)

  @doc false
  # The error of a COMMIT that failed: the server's refusal as it is, or that the
  # outcome is unknown.
  @spec commit_error(term()) :: term()
  def commit_error(reason) do
    if reason |> Error.normalize() |> commit_refused?(),
      do: reason,
      else: Error.transaction_outcome_unknown()
  end

  @doc false
  # Whether the error of a COMMIT is an answer: the server refused it, and nothing was
  # saved. Anything else leaves the outcome unknown.
  @spec commit_refused?(Error.t()) :: boolean()
  def commit_refused?(%Error{code: code})
      when code in [:connection_error, :timeout_error, :transaction_outcome_unknown],
      do: false

  def commit_refused?(%Error{details: %{sqlstate: "08" <> _rest}}), do: false

  def commit_refused?(%Error{details: %{sqlstate: sqlstate}})
      when sqlstate in @unanswered_sqlstates,
      do: false

  def commit_refused?(%Error{}), do: true

  @spec validate_scope(Selecto.t()) :: :ok | {:error, Error.t()}
  def validate_scope(%Selecto{runtime: %Context{metadata: metadata}}) do
    case Map.get(metadata, :transaction_scope) do
      nil ->
        :ok

      {owner, ref} when owner == self() ->
        if active_scope?(ref) and not Process.get({@teardown, ref}, false),
          do: :ok,
          else: stale_scope()

      _ ->
        stale_scope()
    end
  end

  def validate_scope(_selecto), do: :ok

  @spec rollback(Selecto.t(), term()) :: no_return()
  def rollback(%Selecto{runtime: %Context{metadata: metadata}}, reason) do
    case {Map.get(metadata, :transaction_scope), Process.get(@scope_stack, [])} do
      {{owner, ref}, [{ref, _error} | _rest]} when owner == self() ->
        error = rollback_reason(reason)
        Process.put({@rollback, ref}, error)
        observe_scope(ref, error)
        throw({@rollback, ref, error})

      _ ->
        raise ArgumentError, "rollback requires this process's active transaction engine"
    end
  end

  def rollback(_selecto, _reason),
    do: raise(ArgumentError, "rollback requires this process's active transaction engine")

  @doc false
  @spec join(Selecto.t(), Selecto.t()) :: {:ok, Selecto.t()} | {:error, Error.t()}
  def join(
        %Selecto{runtime: %Context{} = target_runtime} = target,
        %Selecto{runtime: %Context{} = tx_runtime} = tx_selecto
      ) do
    target_adapter = Context.adapter(target)
    tx_adapter = Context.adapter(tx_selecto)

    cond do
      target_adapter != tx_adapter ->
        {:error,
         Error.validation_error(
           "Cannot join transaction across different database adapters",
           %{
             code: :transaction_adapter_mismatch,
             target_adapter: target_adapter,
             transaction_adapter: tx_adapter
           }
         )
         |> Error.normalize()}

      not is_nil(Map.get(target_runtime.metadata, :transaction_scope)) and
          validate_scope(target) != :ok ->
        validate_scope(target)

      true ->
        case Map.get(tx_runtime.metadata, :transaction_scope) do
          {_owner, ref} ->
            with :ok <- validate_scope(tx_selecto) do
              {:ok, bind_scope(target, Context.connection(tx_selecto), ref)}
            end

          nil ->
            if host?(tx_selecto) do
              joined = Selecto.with_runtime_connection(target, Context.connection(tx_selecto))
              runtime = joined.runtime

              metadata =
                Map.drop(runtime.metadata, [:read_clock_owned, :read_clock_stream_owned])

              {:ok, %{joined | runtime: %{runtime | metadata: metadata}}}
            else
              {:error,
               Error.validation_error("Transaction engine has no active transaction", %{
                 code: :transaction_not_active
               })
               |> Error.normalize()}
            end
        end
    end
  end

  def join(_target, _tx_selecto) do
    {:error,
     Error.validation_error(
       "join_transaction requires two configured Selecto engines",
       %{code: :configured_selecto_required}
     )
     |> Error.normalize()}
  end

  @doc false
  @spec join!(Selecto.t(), Selecto.t()) :: Selecto.t()
  def join!(target, tx_selecto) do
    case join(target, tx_selecto) do
      {:ok, joined} -> joined
      {:error, error} -> raise error
    end
  end

  # Only an engine carrying this process's active scope can poison that scope.
  # A call on an outer engine during a nested callback marks the outer frame.
  @spec observe(term(), term()) :: term()
  def observe(
        %Selecto{runtime: %Context{metadata: %{transaction_scope: {owner, ref}}}},
        {:error, %Error{} = error} = result
      )
      when owner == self() do
    observe_scope(ref, error)
    result
  end

  def observe(
        %Selecto{runtime: %Context{metadata: %{transaction_scope: {owner, ref}}}},
        {:error, reason} = result
      )
      when owner == self() do
    observe_scope(ref, Error.normalize(reason))
    result
  end

  def observe(_selecto, result), do: result

  # Application entry points normalize refusals; adapter protocol ports can
  # retain their diagnostics while observe/2 records a normalized copy.
  @doc false
  def public_operation(selecto, callback) do
    result = with :ok <- validate_scope(selecto), do: callback.()
    Error.public_result(selecto, result)
  rescue
    error in Error ->
      Error.public_result(selecto, {:error, error})

    error in Selecto.Builder.ScopeRefusal ->
      Error.public_result(selecto, {:error, Error.from_reason(error)})
  end

  defp observe_scope(ref, error) do
    scopes = Process.get(@scope_stack, [])

    if List.keymember?(scopes, ref, 0) do
      Process.put(
        @scope_stack,
        Enum.map(scopes, fn
          {^ref, nil} -> {ref, error}
          frame -> frame
        end)
      )
    end
  end

  defp rollback_reason(%Error{} = reason), do: reason

  defp rollback_reason(reason),
    do:
      Error.new(:transaction_rollback, "Transaction rolled back",
        code: :rolled_back,
        details: %{reason: reason}
      )

  defp nested_failure(%Error{} = reason), do: reason

  defp nested_failure(_reason),
    do: Error.new(:transaction_rollback, "Nested transaction failed", code: :transaction_rollback)

  # Rows read inside any open transaction, Selecto's or the host's, must stay
  # out of the shared result cache.
  @doc false
  def active?(%Selecto{runtime: %Context{metadata: %{transaction_scope: _scope}}}), do: true
  def active?(selecto), do: host?(selecto)

  # Query only the adapter's held connection, including an aborted host frame.
  # Adapters without the callback report no host transaction.
  @doc false
  def host?(%Selecto{runtime: %Context{}} = selecto) do
    adapter = Context.adapter(selecto)

    Selecto.AdapterSupport.callback_available?(adapter, :in_transaction?, 1) and
      adapter.in_transaction?(Context.connection(selecto))
  end

  def host?(_selecto), do: false

  @doc false
  def scope_stream(selecto, {:ok, enumerable}) do
    case selecto do
      %Selecto{runtime: %Context{metadata: %{transaction_scope: _scope}}} ->
        {:ok, %Selecto.Transaction.Stream{selecto: selecto, enumerable: enumerable}}

      _ ->
        {:ok, enumerable}
    end
  end

  def scope_stream(_selecto, result), do: result

  @doc false
  def reserve_stream(selecto, lease), do: suspend_stream(selecto, lease, nil, nil)

  @doc false
  def suspend_stream(
        %Selecto{runtime: %Context{metadata: metadata}},
        lease,
        continuation,
        accumulator
      ) do
    {owner, ref} = Map.fetch!(metadata, :transaction_scope)
    true = owner == self()
    key = {@streams, ref}
    # A resumed cursor retains its acquisition position, so native guards
    # restore in reverse acquisition order during teardown.
    streams = Process.get(key, [])
    suspended = {lease, continuation, accumulator}

    streams =
      if List.keymember?(streams, lease, 0),
        do: List.keyreplace(streams, lease, 0, suspended),
        else: [suspended | streams]

    Process.put(key, streams)
    :ok
  end

  @doc false
  def complete_stream(%Selecto{runtime: %Context{metadata: metadata}}, lease) do
    {owner, ref} = Map.fetch!(metadata, :transaction_scope)
    true = owner == self()
    key = {@streams, ref}

    case Process.get(key, []) |> List.keydelete(lease, 0) do
      [] -> Process.delete(key)
      remaining -> Process.put(key, remaining)
    end

    :ok
  end

  @doc false
  def closed_stream?(%Selecto{runtime: %Context{metadata: metadata}}, lease) do
    case Map.get(metadata, :transaction_scope) do
      {owner, ref} when owner == self() ->
        closed = Process.get({@closed_streams, ref})

        active_scope?(ref) and Process.get({@teardown, ref}, false) and
          not is_nil(closed) and MapSet.member?(closed, lease)

      _ ->
        false
    end
  end

  defp mark_stream_closed(ref, lease) do
    key = {@closed_streams, ref}
    Process.put(key, MapSet.put(Process.get(key, MapSet.new()), lease))
  end

  defp close_streams(ref) do
    Process.put({@teardown, ref}, true)
    # Remove ownership before invoking finalizers: even a failing finalizer
    # is attempted once, and the remaining resources are still closed.
    streams = Process.delete({@streams, ref}) || []

    Enum.reduce(streams, nil, fn
      {_lease, nil, _accumulator}, first_failure ->
        first_failure

      {lease, continuation, accumulator}, first_failure ->
        mark_stream_closed(ref, lease)

        try do
          continuation.({:halt, accumulator})
          first_failure
        catch
          kind, reason -> first_failure || {:failed, kind, reason, __STACKTRACE__}
        end
    end)
  end

  defp finish_streams(ref, outcome) do
    primary_failure? =
      case outcome do
        {:returned, _value} ->
          Enum.any?(Process.get(@scope_stack, []), fn
            {^ref, %Error{}} -> true
            _frame -> false
          end)

        _failure ->
          true
      end

    case close_streams(ref) do
      nil -> outcome
      cleanup_failure -> if primary_failure?, do: outcome, else: cleanup_failure
    end
  end

  defp active_scope?(ref),
    do: Enum.any?(Process.get(@scope_stack, []), fn {active, _error} -> active == ref end)

  defp stale_scope do
    {:error,
     Error.validation_error("Transaction engine is outside its owning callback", %{
       code: :stale_transaction
     })
     |> Error.normalize()}
  end

  defp transaction_adapter?(adapter) when is_atom(adapter) and not is_nil(adapter) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, :transaction, 3) and
      function_exported?(adapter, :rollback, 2)
  end

  defp transaction_adapter?(_adapter), do: false

  defp bind_scope(selecto, connection, ref) do
    scoped = Selecto.with_runtime_connection(selecto, connection)
    runtime = scoped.runtime

    metadata =
      runtime.metadata
      |> Map.drop([:read_clock_owned, :read_clock_stream_owned])
      |> Map.put(:transaction_scope, {self(), ref})

    %{scoped | runtime: %{runtime | metadata: metadata}}
  end

  defp invoke(adapter, connection, scoped, callback, ref) do
    previous = Process.get(@scope_stack, [])
    Process.put(@scope_stack, [{ref, nil} | previous])

    try do
      # The adapter's native rollback is deliberately outside this try/catch:
      # callback control flow is captured; driver rollback control flow is not.
      outcome =
        try do
          {:returned, callback.(scoped)}
        catch
          :throw, {@rollback, ^ref, error} -> {:rollback, error}
          kind, reason -> {:failed, kind, reason, __STACKTRACE__}
        end

      outcome = finish_streams(ref, outcome)

      case outcome do
        {:returned, value} ->
          case Process.get(@scope_stack, []) do
            [{^ref, %Error{} = error} | _rest] ->
              rollback_failure(adapter, connection, error, ref)

            _ ->
              Process.put({@callback_value, ref}, :returned)
              {@callback_value, ref, value}
          end

        {:rollback, error} ->
          adapter.rollback(connection, {@rollback, ref, error})

        {:failed, kind, reason, stack} ->
          Process.put({@callback_failure, ref}, {kind, reason, stack})
          adapter.rollback(connection, {@callback_failure, ref, kind, reason, stack})
      end
    after
      Process.delete({@streams, ref})
      # Retain failures recorded on outer engines while the inner frame ran.
      remaining =
        Enum.reject(Process.get(@scope_stack, []), fn {active, _error} -> active == ref end)

      if remaining == [],
        do: Process.delete(@scope_stack),
        else: Process.put(@scope_stack, remaining)
    end
  end

  defp rollback_failure(adapter, connection, error, ref) do
    reason =
      case Process.get({@rollback, ref}) do
        %Error{} = explicit -> {@rollback, ref, explicit}
        nil -> {@rollback, ref, error}
      end

    adapter.rollback(connection, reason)
  end

  defp finish(result, ref, commits?) do
    case Process.get({@callback_failure, ref}) do
      {kind, reason, stack} -> :erlang.raise(kind, reason, stack)
      nil -> finish_result(result, ref, commits?)
    end
  end

  defp finish_result({:ok, {@callback_value, ref, value}}, ref, _commits?), do: {:ok, value}

  defp finish_result({:error, {@callback_failure, ref, kind, reason, stack}}, ref, _commits?),
    do: :erlang.raise(kind, reason, stack)

  defp finish_result({:error, {@rollback, ref, %Error{} = reason}}, ref, _commits?),
    do: {:error, reason}

  defp finish_result({:error, :rollback}, _ref, _commits?),
    do: {:error, Error.new(:transaction_rollback, "Transaction rolled back")}

  # The callback had returned, so the failure is the COMMIT's.
  defp finish_result({:error, reason}, ref, commits?) do
    error = Error.normalize(reason)

    if commits? and Process.get({@callback_value, ref}) == :returned,
      do: {:error, commit_error(error)},
      else: {:error, error}
  end

  defp finish_result(_result, _ref, _commits?),
    do:
      {:error,
       Error.configuration_error("Adapter returned an invalid transaction result")
       |> Error.normalize()}
end
