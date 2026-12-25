defmodule SelectoUpdato.Multi do
  @moduledoc false

  alias Selecto.Domain.WriteContract, as: DomainWriteContract
  alias Selecto.Write.Batch
  alias SelectoUpdato.{Error, GovernedWrite, Operation, PortableCommand}

  defstruct operations: []

  def multi, do: %__MODULE__{}

  def multi_insert(%__MODULE__{} = multi, name, domain, attrs),
    do: append(multi, name, SelectoUpdato.insert(SelectoUpdato.new(domain), attrs))

  def multi_update(%__MODULE__{} = multi, name, domain, opts) do
    operation =
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.filters(Keyword.get(opts, :filters, []))
      |> SelectoUpdato.update(Keyword.fetch!(opts, :changes))

    append(multi, name, operation)
  end

  def run(multi, selecto, opts \\ [])

  def run(%__MODULE__{} = multi, %Selecto{} = selecto, opts) do
    opts = Operation.with_timeout(opts, Enum.map(multi.operations, &elem(&1, 1)))

    Selecto.Rule.Budget.with_scope(fn ->
      Selecto.Executor.with_call_limit(opts, fn -> run_scoped(multi, selecto, opts) end)
    end)
  end

  def run(%__MODULE__{}, _target, _opts),
    do:
      {:error, Error.new(:configured_selecto_required, "multi writes require configured Selecto")}

  defp run_scoped(%__MODULE__{operations: operations}, selecto, opts) do
    opts = PortableCommand.public_options(opts)
    opts = PortableCommand.public_options(opts)

    compile_opts =
      opts
      |> Keyword.put(:action_phase, :execute)
      |> Keyword.put(:storage_backend, Selecto.AdapterSupport.adapter_name(selecto.adapter))

    # The batch is one write transaction: one catalog scope, so each table's
    # catalog is read at most once for all of its operations.
    SelectoUpdato.ColumnCatalog.scoped(fn ->
      with :ok <- write_inputs(operations, selecto, opts),
           :ok <- Selecto.Tenant.Prefix.write(selecto, opts),
           {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
           :ok <- validate_operation_names(operations),
           :ok <- readonly_sources(operations),
           {:ok, results} <- execute_operations(operations, selecto, compile_opts, opts),
           {:ok, named_results} <- map_results(operations, results) do
        {:ok, named_results}
      else
        {:error, %Selecto.Write.Error{} = error} ->
          {:error, Error.new(error.type, error.message, details: error.details)}

        {:error, %Selecto.Error{} = error} ->
          {:error, error}

        {:error, %Error{} = error} ->
          {:error, error}
      end
    end)
  end

  # Every member is refused before the batch opens its transaction.
  defp readonly_sources(operations) do
    Enum.reduce_while(operations, :ok, fn {_name, op}, :ok ->
      case SelectoUpdato.ReadOnlySource.check_operation(op) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp write_inputs(operations, selecto, opts) do
    Enum.reduce_while(operations, :ok, fn {_name, op}, :ok ->
      case Selecto.Tenant.Prefix.write_operation(op, selecto, opts) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Walks the operations in order until `stop?` picks one, and returns whether
  # it did and the members before it. A member travels with the contract
  # compiled for it or, when the walk needed none (a delete), for a member
  # before it. That contract is all members share, and it is used only for an
  # operation on exactly its domain.
  defp walk(operations, known, stop?) do
    {stopped?, members, known} =
      Enum.reduce_while(operations, {false, [], known}, fn {name, operation},
                                                           {false, members, known} ->
        {nested?, known} = nested_member(operation, known)

        if stop?.(operation, nested?, known),
          do: {:halt, {true, members, known}},
          else: {:cont, {false, [{name, operation, known} | members], known}}
      end)

    {stopped?, Enum.reverse(members), known}
  end

  defp nested_member(operation, known) do
    case SelectoUpdato.NestedGraph.detect_nested(operation, known) do
      {:ok, contract, nested?} -> {nested?, {operation.domain, contract}}
      :error -> {false, known}
    end
  end

  defp execute_operations(operations, selecto, compile_opts, opts) do
    {protected?, _members, known} =
      walk(operations, nil, fn operation, nested?, known ->
        nested? or PortableCommand.requires_prepared_record_state?(operation, known) or
          native_storage_rules?(operation, known, compile_opts)
      end)

    capabilities = prepared_capabilities(selecto)
    prepared? = protected? and capabilities != nil

    compile_opts =
      SelectoUpdato.ColumnCatalog.options(
        compile_opts,
        Enum.map(operations, &elem(&1, 1)),
        selecto,
        prepared?
      )

    {nested?, members, _known} =
      walk(operations, known, fn _operation, nested?, _known -> nested? end)

    cond do
      nested? or (protected? and length(operations) > 1) ->
        {:error,
         Error.new(
           :unsupported_operation,
           "atomic batches cannot compile dependent protected candidates or nested graphs; execute governed operations separately in a transaction",
           details: %{code: :batch_rule_strategy_unsupported}
         )}

      prepared? ->
        prepare = fn loader ->
          prepared_opts =
            compile_opts
            |> Keyword.put(:candidate_state_provider, loader)
            |> Keyword.put(:record_state_provider, loader)
            |> Keyword.put(:rule_candidate_provider, loader)
            |> Keyword.put(:upsert_candidate_provider, loader)
            |> Keyword.put(
              :native_rule_candidate?,
              Map.get(capabilities, :native_rule_candidates) == true
            )
            |> Keyword.put(
              :protected_upsert_candidates?,
              Map.get(capabilities, :protected_upsert_candidates) == true
            )
            |> Keyword.put(:require_protected_record_state, true)

          prepare_batch(members, selecto, prepared_opts)
        end

        Selecto.Write.execute_prepared(
          selecto,
          prepare,
          Keyword.drop(opts, [
            :authorization,
            :candidate_state_provider,
            :record_state_provider,
            :rule_candidate_provider,
            :upsert_candidate_provider
          ])
        )

      true ->
        with {:ok, commands, context} <-
               compile_operations(members, selecto, compile_opts, false),
             {:ok, batch} <- Batch.new(commands) do
          GovernedWrite.execute(selecto, batch, Keyword.put(opts, :context, context))
        else
          error ->
            if Selecto.Executor.out_of_time?(),
              do: {:error, Selecto.Executor.call_timeout(opts)},
              else: error
        end
    end
  end

  defp prepared_capabilities(%Selecto{adapter: adapter, connection: connection}) do
    if is_atom(adapter) and Code.ensure_loaded?(adapter) and
         function_exported?(adapter, :execute_prepared_write, 3) and
         function_exported?(adapter, :write_capabilities, 1) do
      capabilities = adapter.write_capabilities(connection)
      if Map.get(capabilities, :prepared_candidate_state) == true, do: capabilities, else: nil
    end
  rescue
    _ -> nil
  end

  defp append(%__MODULE__{operations: operations} = multi, name, %Operation{} = operation)
       when is_atom(name),
       do: %{multi | operations: operations ++ [{name, operation}]}

  defp validate_operation_names(operations) do
    duplicates =
      operations
      |> Enum.map(&elem(&1, 0))
      |> Enum.frequencies()
      |> Enum.filter(fn {_name, count} -> count > 1 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    case duplicates do
      [] ->
        :ok

      names ->
        {:error,
         Error.new(:invalid_operation, "Atomic write batch operation names must be unique",
           details: %{code: :duplicate_batch_operation_name, names: names}
         )}
    end
  end

  defp map_results(operations, results) when is_list(results) do
    names = Enum.map(operations, &elem(&1, 0))

    if length(names) == length(results) do
      {:ok, names |> Enum.zip(results) |> Map.new()}
    else
      batch_result_count_mismatch(length(names), length(results))
    end
  end

  defp map_results(operations, _results) do
    batch_result_count_mismatch(length(operations), :invalid)
  end

  defp batch_result_count_mismatch(expected, actual) do
    {:error,
     Error.new(:adapter_failure, "Atomic write batch returned an unexpected result count",
       details: %{
         code: :batch_result_count_mismatch,
         expected_result_count: expected,
         actual_result_count: actual
       }
     )}
  end

  defp compile_operations(members, selecto, opts, protected?) do
    members
    |> Enum.reduce_while({:ok, [], %{}}, fn {name, operation, known}, {:ok, commands, context} ->
      # A trusted engine tenant on the target bounds every batch member.
      case SelectoUpdato.Executor.bind_engine_tenant(operation, selecto, opts) do
        {:ok, operation, opts} ->
          operation = SelectoUpdato.Tenant.apply_execution_scope(operation, opts)
          compile_member(name, operation, known, opts, protected?, commands, context)

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp compile_member(name, operation, known, opts, protected?, commands, context) do
    case compile_batch_operation(name, operation, known, opts, protected?) do
      {:ok, write, operation_context} ->
        with {:ok, command} <- batch_command(write) do
          case merge_context(context, operation_context) do
            {:ok, context} -> {:cont, {:ok, commands ++ [command], context}}
            {:error, error} -> {:halt, {:error, error}}
          end
        else
          {:error, error} -> {:halt, {:error, error}}
        end

      {:error, error} ->
        {:halt, {:error, error}}
    end
  end

  defp batch_command(%Selecto.Write.Command{} = command), do: {:ok, command}

  defp batch_command(%Selecto.Write.Graph{nodes: [%{rows: [%{command: command}]}]}),
    do: {:ok, command}

  defp batch_command(%Selecto.Write.Graph{}),
    do: {:error, Error.new(:unsupported_operation, "Atomic batches require flat operations")}

  # Only our prepared callback can select this path. Caller-supplied providers
  # cannot claim that a batch has an adapter-owned protected loader.
  defp compile_batch_operation(_name, operation, known, opts, true),
    do: PortableCommand.compile_internal(operation, opts, known)

  defp compile_batch_operation(name, operation, known, opts, false) do
    if PortableCommand.requires_prepared_record_state?(operation, known) or
         native_storage_rules?(operation, known, opts) do
      {:error,
       Error.new(
         :unsupported_operation,
         "atomic write batches cannot establish the protected storage these data rules require",
         details: %{
           code: :batch_rule_strategy_unsupported,
           name: name,
           operation: operation.type
         }
       )}
    else
      PortableCommand.compile_internal(operation, opts, known)
    end
  end

  defp native_storage_rules?(operation, known, opts) do
    Keyword.get(opts, :storage_backend) == :sqlite and
      case DomainWriteContract.compile(operation.domain, known) do
        {:ok, contract} ->
          SelectoUpdato.RuleValidation.requires_storage_candidate?(operation.type, contract)

        _ ->
          false
      end
  end

  defp merge_context(left, right) when is_map(left) and is_map(right) do
    conflicts =
      left
      |> Map.keys()
      |> Enum.filter(&(Map.has_key?(right, &1) and Map.fetch!(left, &1) != Map.fetch!(right, &1)))
      |> Enum.sort()

    case conflicts do
      [] ->
        {:ok, Map.merge(left, right)}

      keys ->
        # Each operation is governed against its own domain, so a batch may
        # span domains, but only under one trusted context.
        type =
          if Enum.any?(keys, &(&1 in [:tenant_id, "tenant_id", :tenant, "tenant"])),
            do: :tenant_mismatch,
            else: :invalid_operation

        {:error,
         Error.new(type, "Atomic write batch has conflicting trusted context",
           details: %{code: :batch_context_conflict, keys: keys}
         )}
    end
  end

  defp prepare_batch(members, selecto, prepared_opts) do
    with {:ok, commands, context} <-
           compile_operations(members, selecto, prepared_opts, true),
         {:ok, batch} <- Batch.new(commands) do
      GovernedWrite.prepared(batch, context)
    else
      {:error, %Error{} = error} ->
        {:error, Selecto.Write.Error.new(error.type, error.message, details: error.details)}

      other ->
        other
    end
  end
end
