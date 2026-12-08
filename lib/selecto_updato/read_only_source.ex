defmodule SelectoUpdato.ReadOnlySource do
  @moduledoc false

  # One definition of a read-only source for every write route: the governing
  # domain's root source carries `readonly: true`. The domain validator admits
  # only a boolean there, so a string or number never reaches this check; a
  # domain carrying one does not compile and is refused as an invalid domain.
  #
  # The answers for a write that has no write policy or is not enabled come
  # first, so a read-only domain keeps them; the read-only refusal comes next,
  # before field checks, the tenant boundary and any SQL.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.WriteContract
  alias SelectoUpdato.Error

  @spec readonly?(term()) :: boolean()
  def readonly?(%WriteContract{source: source}), do: readonly?(source)
  def readonly?(%{} = source), do: Core.map_value(source, :readonly) === true
  def readonly?(_source), do: false

  @doc false
  # Refuses `operation` on a compiled contract whose source is read-only. A
  # domain that does not compile is left to the step that reports it.
  @spec check(WriteContract.t() | nil, atom()) :: :ok | {:error, Error.t()}
  def check(%WriteContract{} = contract, operation) do
    if readonly?(contract) do
      with :ok <- write_policy(contract, operation),
           :ok <- enabled(contract, operation),
           do: {:error, error(contract.source, operation)}
    else
      :ok
    end
  end

  def check(_contract, _operation), do: :ok

  @doc false
  # The raw domain's own flag decides whether a contract is compiled at all,
  # so an unflagged write fetches no contract here and a malformed domain is
  # left to the step that reports it.
  @spec check_domain(term(), atom(), WriteContract.known() | nil) :: :ok | {:error, Error.t()}
  def check_domain(domain, operation, known \\ nil) do
    if flagged?(domain) do
      case WriteContract.compile(domain, known) do
        {:ok, contract} -> check(contract, operation)
        {:error, _error} -> :ok
      end
    else
      :ok
    end
  end

  @doc false
  # The whole write an operation names: its root and, for a nested payload,
  # every child source it reaches. Run before a write opens a transaction or
  # reads protected state; the compiler refuses the same write again.
  @spec check_operation(SelectoUpdato.Operation.t()) :: :ok | {:error, Error.t()}
  def check_operation(%SelectoUpdato.Operation{domain: domain, type: type} = operation) do
    with :ok <- check_domain(domain, type),
         do: children(domain, payload(operation), type, 0)
  end

  @doc false
  # A creation graph: its root and every child source its payload reaches,
  # refused before the adapter reads the catalog to infer the graph.
  @spec check_graph(term(), term()) :: :ok | {:error, Error.t()}
  def check_graph(domain, values) do
    with :ok <- check_domain(domain, :insert),
         do: children(domain, values, :insert, 0)
  end

  defp flagged?(%{} = domain) when not is_struct(domain),
    do: readonly?(Core.map_value(domain, :source))

  defp flagged?(_domain), do: false

  defp payload(%{type: type, attrs: attrs}) when type in [:insert, :upsert], do: attrs
  defp payload(%{type: :update, changes: changes}), do: changes
  defp payload(_operation), do: nil

  @max_depth 16

  defp children(%{} = domain, %{} = payload, type, depth)
       when not is_struct(domain) and not is_struct(payload) and depth < @max_depth do
    domain
    |> Core.map_value(:writes)
    |> Core.map_value(:relationships)
    |> relationships()
    |> Enum.reduce_while(:ok, fn {name, spec}, :ok ->
      case child(spec, payload, name) do
        nil -> {:cont, :ok}
        {child, value} -> child_result(child, value, name, type, depth)
      end
    end)
  end

  defp children(_domain, _payload, _type, _depth), do: :ok

  defp relationships(%{} = relationships) when not is_struct(relationships),
    do: Map.to_list(relationships)

  defp relationships(_relationships), do: []

  defp child_result(child, value, name, type, depth) do
    if flagged?(child) do
      {:halt, {:error, error(Core.map_value(child, :source), type, %{relationship: name})}}
    else
      value
      |> entries()
      |> Enum.reduce_while(:ok, fn entry, :ok ->
        case children(child, entry, type, depth + 1) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
      |> then(&if(&1 == :ok, do: {:cont, :ok}, else: {:halt, &1}))
    end
  end

  defp child(%{} = spec, %{} = payload, name) do
    with {:ok, value} <- fetch(payload, name),
         %{} = domain <- Core.map_value(spec, :domain) do
      {domain, value}
    else
      _ -> nil
    end
  end

  defp child(_spec, _payload, _name), do: nil

  defp fetch(payload, name) do
    case Map.fetch(payload, name) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(payload, to_string(name))
    end
  end

  # Child rows as maps, in any of the nested representations.
  defp entries(value) when is_list(value), do: Enum.flat_map(value, &entries/1)

  defp entries(%{} = value) when not is_struct(value) do
    nested = value |> Map.values() |> Enum.filter(&(is_list(&1) or is_map(&1)))
    [value | Enum.flat_map(nested, &entries/1)]
  end

  defp entries(_value), do: []

  @doc false
  @spec error(map(), atom() | String.t(), map()) :: Error.t()
  def error(source, operation, extra \\ %{}) do
    relation = relation(source)

    Error.new(:write_operation_not_enabled, "the #{relation} source is read-only",
      details: Map.merge(%{relation: relation, operation: operation, readonly: true}, extra)
    )
  end

  @doc false
  @spec relation(map()) :: String.t()
  def relation(source) when is_map(source) do
    to_string(Core.map_value(source, :source_table) || Core.map_value(source, :table) || "")
  end

  defp write_policy(contract, operation) do
    case WriteContract.require_write_policy(contract, operation) do
      :ok -> :ok
      {:error, error} -> {:error, Error.new(error.type, error.message, details: error.details)}
    end
  end

  defp enabled(contract, operation) when operation in [:insert, :update, :delete, :upsert] do
    if WriteContract.operation_enabled?(contract, operation),
      do: :ok,
      else:
        {:error,
         Error.new(
           :write_operation_not_enabled,
           "operation is not enabled by the domain write contract",
           details: %{operation: operation}
         )}
  end

  defp enabled(_contract, _operation), do: :ok
end
