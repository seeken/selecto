defmodule Selecto.Transaction do
  @moduledoc false

  alias Selecto.Error
  alias Selecto.Runtime.Context

  @scope_stack {__MODULE__, :scopes}
  @callback_value :selecto_callback_result
  @callback_failure :selecto_callback_failure
  @rollback :selecto_explicit_rollback

  @spec run(Selecto.t(), (Selecto.t() -> term()), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def run(%Selecto{} = selecto, callback, opts) when is_function(callback, 1) do
    result =
      with :ok <- validate_scope(selecto) do
        do_run(selecto, callback, opts)
      end

    observe(result)
  end

  defp do_run(selecto, callback, opts) do
    adapter = Context.adapter(selecto)
    connection = Context.connection(selecto)
    ref = make_ref()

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
          |> finish(ref)
        catch
          kind, reason ->
            case Process.get({@callback_failure, ref}) do
              {host_kind, host_reason, host_stack} ->
                :erlang.raise(host_kind, host_reason, host_stack)

              nil ->
                adapter_failure(kind, reason, __STACKTRACE__, ref)
            end
        after
          Process.delete({@callback_failure, ref})
          Process.delete({@callback_value, ref})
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
  defp adapter_failure(:error, %DBConnection.ConnectionError{} = reason, _stack, ref),
    do: finish_result({:error, reason}, ref)

  defp adapter_failure(kind, reason, stack, _ref),
    do: :erlang.raise(kind, reason, stack)

  @spec validate_scope(Selecto.t()) :: :ok | {:error, Error.t()}
  def validate_scope(%Selecto{runtime: %Context{metadata: metadata}}) do
    case Map.get(metadata, :transaction_scope) do
      nil ->
        :ok

      {owner, ref} when owner == self() ->
        if active_scope?(ref),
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
        error = Error.normalize(reason)
        observe({:error, error})
        throw({@rollback, ref, error})

      _ ->
        raise ArgumentError, "rollback requires this process's active transaction engine"
    end
  end

  def rollback(_selecto, _reason),
    do: raise(ArgumentError, "rollback requires this process's active transaction engine")

  # Called at public result boundaries, in the caller's process. Keeping the
  # first refusal makes an ignored failure abort the transaction at its boundary.
  @spec observe(term()) :: term()
  def observe({:error, %Error{} = error} = result) do
    case Process.get(@scope_stack, []) do
      [{ref, nil} | rest] -> Process.put(@scope_stack, [{ref, error} | rest])
      _ -> :ok
    end

    result
  end

  def observe(result), do: result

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
    metadata = Map.put(runtime.metadata, :transaction_scope, {self(), ref})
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

      case outcome do
        {:returned, value} ->
          case Process.get(@scope_stack, []) do
            [{^ref, %Error{} = error} | _rest] ->
              adapter.rollback(connection, error)

            _ ->
              Process.put({@callback_value, ref}, :returned)
              {@callback_value, ref, value}
          end

        {:rollback, error} ->
          adapter.rollback(connection, error)

        {:failed, kind, reason, stack} ->
          Process.put({@callback_failure, ref}, {kind, reason, stack})
          adapter.rollback(connection, {@callback_failure, ref, kind, reason, stack})
      end
    after
      if previous == [],
        do: Process.delete(@scope_stack),
        else: Process.put(@scope_stack, previous)
    end
  end

  defp finish(result, ref) do
    case Process.get({@callback_failure, ref}) do
      {kind, reason, stack} -> :erlang.raise(kind, reason, stack)
      nil -> finish_result(result, ref)
    end
  end

  defp finish_result({:ok, {@callback_value, ref, value}}, ref), do: {:ok, value}

  defp finish_result({:error, {@callback_failure, ref, kind, reason, stack}}, ref),
    do: :erlang.raise(kind, reason, stack)

  defp finish_result({:error, reason}, ref) do
    error = Error.normalize(reason)

    if Process.get({@callback_value, ref}) == :returned and
         error.code in [:connection_error, :timeout_error] do
      # The callback completed and the adapter lost the commit response. Keep
      # existing wire fields; native callers must not assume rollback or retry.
      {:error, %{error | code: :commit_outcome_unknown}}
    else
      {:error, error}
    end
  end

  defp finish_result(_result, _ref),
    do:
      {:error,
       Error.configuration_error("Adapter returned an invalid transaction result")
       |> Error.normalize()}
end
