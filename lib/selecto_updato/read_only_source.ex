defmodule SelectoUpdato.ReadOnlySource do
  @moduledoc false

  # One definition of a read-only source for every write route: the governing
  # domain's root source carries `readonly: true`. The domain validator admits
  # only a boolean there, so a string or number never reaches this check; a
  # domain carrying one does not compile and is refused as an invalid domain.
  # A source that carries the flag under both the atom and the string key is
  # read-only when either is true.
  #
  # The answers for a write that has no write policy or is not enabled come
  # first, so a read-only domain keeps them; the read-only refusal comes next,
  # before field checks, the tenant boundary and any SQL.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.WriteContract
  alias SelectoUpdato.{DomainInput, Error, NestedGraph}

  # Wrapper keys a nested relationship value may carry around its rows (mode
  # payloads, delta operations and upsert entries). Rows are found under them
  # unless the child domain names a relationship the same way.
  @wrapper_keys ~w(value items set create update delete upsert link unlink values)

  @spec readonly?(term()) :: boolean()
  def readonly?(%WriteContract{source: source}), do: readonly?(source)

  def readonly?(%{} = source),
    do: Map.get(source, :readonly) === true or Map.get(source, "readonly") === true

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
         {:ok, _visits} <- walk(domain, payload(operation), type),
         do: :ok
  end

  @doc false
  # A creation graph's root. A declared creation graph may not compile until
  # the adapter infers its relationships, so a flagged root that does not
  # compile is answered from the raw write contract, in the same order.
  @spec check_graph_root(term()) :: :ok | {:error, Error.t()}
  def check_graph_root(domain) do
    if flagged?(domain) do
      case WriteContract.compile(domain) do
        {:ok, contract} -> check(contract, :insert)
        {:error, _error} -> raw_insert_check(canonical(domain))
      end
    else
      :ok
    end
  end

  @doc false
  # Every child source a creation graph's payload reaches.
  @spec check_graph_children(term(), term()) :: :ok | {:error, Error.t()}
  def check_graph_children(domain, values) do
    with {:ok, _visits} <- walk(domain, values, :insert), do: :ok
  end

  @doc false
  # The early child walk. Each payload map is visited at most once, so the
  # walk is linear in the payload; `{:ok, visits}` counts the maps visited.
  # It stops at the nesting depth the graph compiler admits.
  @spec walk(term(), term(), atom()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def walk(domain, payload, type) do
    case walk_row(canonical(domain), payload, type, [], 1, 0) do
      {:stop, visits} -> {:ok, visits}
      result -> result
    end
  end

  defp walk_row(%{} = domain, %{} = row, type, path, depth, visits)
       when not is_struct(domain) and not is_struct(row) do
    visits = visits + 1

    if depth > NestedGraph.max_nesting_depth() do
      {:ok, visits}
    else
      relationships = relationships(domain)

      if map_size(relationships) == 0 do
        {:ok, visits}
      else
        row
        |> Enum.flat_map(fn {key, value} ->
          case Map.fetch(relationships, to_string(key)) do
            {:ok, specs} -> [{key, value, specs}]
            :error -> []
          end
        end)
        |> Enum.sort_by(fn {key, _value, _specs} -> to_string(key) end)
        |> Enum.reduce_while({:ok, visits}, fn {key, value, specs}, {:ok, visits} ->
          case walk_relationship(specs, key, value, type, path ++ [key], depth, visits) do
            {:ok, visits} -> {:cont, {:ok, visits}}
            stop_or_error -> {:halt, stop_or_error}
          end
        end)
      end
    end
  end

  defp walk_row(_domain, _row, _type, _path, _depth, visits), do: {:ok, visits}

  # A relationship whose rows are shared is refused here, before the parent is
  # read. A name declared both under `writes.relationships` and beside its
  # association is refused when either child is read-only; rows are walked
  # once, under the first child, so the walk stays linear. A read-only child
  # the compiler answers otherwise (no write contract, an edge that admits no
  # writes, a value that is not a collection) stops the walk: the compiler's
  # answer for it comes first, as it walks in the same order.
  defp walk_relationship(specs, key, value, type, path, depth, visits) do
    children = for spec <- specs, child = child_domain(spec), not is_nil(child), do: {spec, child}

    cond do
      Enum.any?(specs, &(NestedGraph.shared_relationship?(&1) and written?(&1, value))) ->
        {:error, NestedGraph.shared_relationship_error(key, path)}

      found = Enum.find(children, fn {_spec, child} -> flagged?(child) end) ->
        {spec, child} = found

        if written?(spec, value) and raw_operations(child) != %{},
          do: {:error, error(source(child), type, %{relationship: key, path: path})},
          else: {:stop, visits}

      true ->
        case children do
          [{_spec, child} | _rest] -> walk_rows(child, value, type, path, depth, visits)
          [] -> {:ok, visits}
        end
    end
  end

  defp walk_rows(child, value, type, path, depth, visits) do
    names = child |> relationships() |> Map.keys() |> MapSet.new()

    value
    |> rows(names)
    |> Enum.reduce_while({:ok, visits}, fn row, {:ok, visits} ->
      case walk_row(child, row, type, path, depth + 1, visits) do
        {:ok, visits} -> {:cont, {:ok, visits}}
        stop_or_error -> {:halt, stop_or_error}
      end
    end)
  end

  # Refused only where the compiler would reach the same check: the
  # relationship declares writes and the value is a collection, and, for a
  # read-only child, the child has a write contract. Otherwise the compiler's
  # own answer stands.
  defp written?(spec, value) do
    (is_list(value) or is_map(value)) and NestedGraph.relationship_admits_writes?(spec)
  end

  # The rows of a relationship value: list elements and maps, plus rows under
  # wrapper keys the child does not use as relationship names. A wrapper map is
  # also walked as a row; it carries no relationship keys of its own.
  defp rows(value, names) when is_list(value), do: Enum.flat_map(value, &rows(&1, names))

  defp rows(%{} = value, names) when not is_struct(value) do
    wrapped =
      Enum.flat_map(value, fn {key, inner} ->
        key = to_string(key)

        if key in @wrapper_keys and not MapSet.member?(names, key) and
             (is_list(inner) or is_map(inner)),
           do: rows(inner, names),
           else: []
      end)

    [value | wrapped]
  end

  defp rows(_value, _names), do: []

  # Relationship specs by name, from `writes.relationships` and from writes
  # authored beside the association (`source.associations.<name>.write`).
  defp relationships(domain) do
    declared =
      domain
      |> Core.map_value(:writes)
      |> Core.map_value(:relationships)
      |> entries()

    colocated =
      domain
      |> Core.map_value(:source)
      |> Core.map_value(:associations)
      |> entries()
      |> Enum.flat_map(fn {name, association} ->
        case Core.map_value(association, :write) do
          %{} = write -> [{name, write}]
          _write -> []
        end
      end)

    Enum.reduce(declared ++ colocated, %{}, fn {name, spec}, acc ->
      Map.update(acc, to_string(name), [spec], &(&1 ++ [spec]))
    end)
  end

  defp entries(%{} = registry) when not is_struct(registry), do: Map.to_list(registry)
  defp entries(_registry), do: []

  defp child_domain(%{} = spec) do
    case Core.map_value(spec, :domain) do
      %{} = domain when not is_struct(domain) -> canonical(domain)
      _domain -> nil
    end
  end

  defp child_domain(_spec), do: nil

  defp canonical(%{} = domain) when not is_struct(domain),
    do: DomainInput.canonical_domain(domain)

  defp canonical(domain), do: domain

  defp flagged?(%{} = domain) when not is_struct(domain),
    do: domain |> canonical() |> source() |> readonly?()

  defp flagged?(_domain), do: false

  defp source(domain) do
    case Core.map_value(domain, :source) do
      %{} = source -> source
      _source -> %{}
    end
  end

  defp payload(%{type: type, attrs: attrs}) when type in [:insert, :upsert], do: attrs
  defp payload(%{type: :update, changes: changes}), do: changes
  defp payload(_operation), do: nil

  # The raw write contract of a flagged creation graph that does not compile,
  # for its insert, in the order `check/2` answers.
  defp raw_insert_check(domain) do
    writes = Core.map_value(domain, :writes)
    operations = raw_operations(domain)
    fields = if is_map(writes), do: Core.map_value(writes, :fields)

    cond do
      not is_map(writes) ->
        policy_missing("domain does not declare a write contract", %{
          required: [:writes, :operations]
        })

      operations == %{} ->
        policy_missing("domain declares no writes.operations", %{required: [:writes, :operations]})

      not (is_map(fields) and map_size(fields) > 0) ->
        policy_missing("domain declares no writes.fields", %{
          operation: :insert,
          required: [:writes, :fields]
        })

      not raw_enabled?(operations, :insert) ->
        {:error, not_enabled(:insert)}

      true ->
        {:error, error(source(domain), :insert)}
    end
  end

  defp raw_operations(domain) do
    case Core.map_value(domain, :writes) do
      %{} = writes ->
        case Core.map_value(writes, :operations) do
          %{} = operations when not is_struct(operations) -> operations
          _operations -> %{}
        end

      _writes ->
        %{}
    end
  end

  defp raw_enabled?(operations, operation) do
    Enum.any?(operations, fn {name, spec} ->
      to_string(name) == to_string(operation) and is_map(spec) and
        Core.map_value(spec, :enabled) == true
    end)
  end

  defp policy_missing(message, details),
    do: {:error, Error.new(:write_policy_missing, message, details: details)}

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
      else: {:error, not_enabled(operation)}
  end

  defp enabled(_contract, _operation), do: :ok

  defp not_enabled(operation) do
    Error.new(
      :write_operation_not_enabled,
      "operation is not enabled by the domain write contract",
      details: %{operation: operation}
    )
  end
end
