defmodule Selecto.Write.ParentTenants do
  @moduledoc false

  # Two tenants may use one key, so the key of a stored row does not say whose children
  # the rows below it are. They are those of that row's own tenant. A graph takes it from
  # the row that it has found or written: each `%{field: field, from: source}` is a tenant
  # column of the child and the value of its parent, `{:generated, node, row, field}`.
  #
  # An update, a delete and the cleanup of a full set reach only rows that have the value.
  # A row that names another tenant is refused, and so is a new one that names none, as
  # the table would store null or its default there.
  #
  # The stored rows that a rule reads before the write are limited in the same way, by
  # `loader/1`. The `ownership` of its requests has the pairs as `tenants`, and as `above`
  # the ownership of the parent.

  alias Selecto.Write.{CandidateRequest, CandidateState, Command, Error}
  alias Selecto.Write.{RecordRequest, RecordState}

  @type pair :: {String.t(), String.t()}
  @type source :: %{field: String.t(), from: term()}

  @doc "The sources of a row or node, for the `pairs` of columns of a parent and its child."
  @spec sources([pair()], String.t(), String.t()) :: [source()]
  def sources(pairs, node, row) do
    for {parent, child} <- pairs, do: %{field: child, from: {:generated, node, row, parent}}
  end

  @doc "The sources in the metadata of a row or node."
  @spec of(map() | nil) :: [source()]
  def of(metadata), do: Map.get(metadata || %{}, :parent_tenants, [])

  @doc "The command of a row whose parent has these values."
  @spec bind(Command.t(), [{String.t(), term()}]) :: {:ok, Command.t()} | {:error, Error.t()}
  def bind(command, values) do
    Enum.reduce_while(values, {:ok, command}, fn {field, value}, {:ok, command} ->
      with :ok <- known(field, value, command.relation),
           :ok <- same_tenant(command, field, value) do
        {:cont, {:ok, reached(command, field, value)}}
      else
        error -> {:halt, error}
      end
    end)
  end

  @doc "`predicate`, for rows that have these values."
  @spec narrow(term(), [{String.t(), term()}], term()) :: {:ok, term()} | {:error, Error.t()}
  def narrow(predicate, values, relation) do
    Enum.reduce_while(values, {:ok, predicate}, fn {field, value}, {:ok, predicate} ->
      case known(field, value, relation) do
        :ok -> {:cont, {:ok, conjunction(predicate, equal(field, value))}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "`loader`, which reads only the children that have the tenant of their parent."
  @spec loader((term() -> term()) | nil) :: (term() -> term()) | nil
  def loader(loader) when is_function(loader, 1), do: &load(&1, loader)
  def loader(loader), do: loader

  defp load(%RecordRequest{ownership: %{tenants: [_ | _]}} = request, loader) do
    with {:ok, values} <- stored(request.ownership, request.context, loader),
         {:ok, predicate} <- narrow(request.predicate, values, request.relation),
         do: loader.(%{request | predicate: predicate})
  end

  defp load(%CandidateRequest{ownership: %{tenants: [_ | _]}} = request, loader) do
    with {:ok, values} <- stored(request.ownership, request.context, loader),
         {:ok, scope} <- narrow(request.scope_predicate, values, request.child_relation),
         {:ok, %CandidateState{} = state} <- loader.(%{request | scope_predicate: scope}) do
      case state.revision do
        # The database has compared the scope.
        %{scope_predicate: ^scope} = revision ->
          {:ok, %{state | revision: %{revision | scope_predicate: request.scope_predicate}}}

        _other ->
          {:ok, %{state | rows: Enum.filter(state.rows, &row_of?(&1, values))}}
      end
    end
  end

  defp load(request, loader), do: loader.(request)

  # The tenant columns of the stored parent. One that the graph inserts has no children.
  defp stored(%{parent_command: %Command{operation: operation} = parent} = owner, context, loader)
       when operation in [:update, :delete] do
    request = %RecordRequest{
      operation: :update,
      relation: parent.relation,
      predicate: parent.predicate,
      metadata: parent.metadata,
      context: context,
      fields: owner.tenants |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
      ownership: owner[:above],
      candidate: false
    }

    with {:ok, %RecordState{values: values}} <- load(request, loader) do
      {:ok, for({parent, child} <- owner.tenants, do: {child, field_value(values, parent)})}
    end
  end

  defp stored(_ownership, _context, _loader), do: {:ok, []}

  defp row_of?(row, values),
    do: Enum.all?(values, fn {field, value} -> same?(field_value(row, field), value) end)

  defp field_value(values, field) do
    Enum.find_value(values, fn {key, value} -> if to_string(key) == field, do: value end)
  end

  defp known(field, nil, relation) do
    refused(
      :missing_tenant_scope,
      "the parent of a nested row has no tenant",
      relation,
      field
    )
  end

  defp known(_field, _value, _relation), do: :ok

  defp same_tenant(%Command{operation: :delete}, _field, _value), do: :ok

  defp same_tenant(%Command{assignments: assignments} = command, field, value) do
    case Enum.find(assignments, &(to_string(&1.field) == field)) do
      nil when command.operation == :update ->
        :ok

      nil ->
        refused(
          :missing_tenant_scope,
          "a new nested row must name the tenant of its parent",
          command.relation,
          field
        )

      %{value: assigned} ->
        if literal?(assigned, value) do
          :ok
        else
          refused(
            :tenant_mismatch,
            "a nested row must have the tenant of its parent",
            command.relation,
            field
          )
        end
    end
  end

  # A preview knows no value of the parent.
  defp literal?(_assigned, {:generated, _node, _row, _field}), do: true
  defp literal?({:literal, assigned}, value), do: same?(assigned, value)
  defp literal?({:mutation, {:literal, assigned, _type}}, value), do: same?(assigned, value)
  defp literal?(_expression, _value), do: false

  defp reached(%Command{operation: operation} = command, field, value)
       when operation in [:update, :delete],
       do: %{command | predicate: conjunction(command.predicate, equal(field, value))}

  defp reached(command, _field, _value), do: command

  # One tenant as the caller writes it and as the database returns it.
  defp same?(nil, _value), do: false
  defp same?(left, right), do: left == right or form(left) == form(right)

  defp form(value) when is_integer(value) or is_atom(value), do: to_string(value)
  defp form(<<_::128>> = value), do: if(String.printable?(value), do: value, else: uuid(value))

  defp form(<<_::64, ?-, _::32, ?-, _::32, ?-, _::32, ?-, _::96>> = value) do
    case value |> String.replace("-", "") |> Base.decode16(case: :mixed) do
      {:ok, uuid} -> uuid(uuid)
      :error -> value
    end
  end

  defp form(value), do: value

  defp uuid(value), do: {:uuid, value}

  defp equal(field, value), do: {:eq, {:field, field}, {:literal, value}}

  defp conjunction(nil, right), do: right
  defp conjunction(left, right), do: {:and, [left, right]}

  defp refused(code, message, relation, field) do
    {:error,
     Error.new(code, message, details: %{code: code, relation: to_string(relation), field: field})}
  end
end
