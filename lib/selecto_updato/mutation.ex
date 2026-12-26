defmodule SelectoUpdato.Mutation do
  @moduledoc """
  Closed, portable write expressions. Operands are bound data, never SQL.

  Expressions may read declared root fields on updates. Inserts and upserts
  may use literal expressions only. Trees have at most 32 levels, 256 nodes,
  and 16 coalesce operands. The governed compiler validates types and ownership,
  and refuses an expression that reads a field the domain withholds.

  Only the structs that these functions build are expressions. A map such as
  `%{"$mutation" => "field", "name" => "cost"}` is plain data, since request
  parameters can hold one: a column of a scalar type refuses it. Where the caller
  is trusted to write expressions, turn its map into one with `from_map/1`.
  """

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Redaction
  alias SelectoUpdato.Error

  @enforce_keys [:node]
  defstruct [:node]

  @operators %{
    "add" => :add,
    "subtract" => :subtract,
    "multiply" => :multiply,
    "divide" => :divide,
    "coalesce" => :coalesce
  }

  def null(type), do: %__MODULE__{node: {:null, type}}

  def literal(value) do
    if literal_type(value, :string) == :unsupported,
      do: raise(ArgumentError, "Mutation literals must be scalar data"),
      else: %__MODULE__{node: {:literal, value}}
  end

  def field(name), do: %__MODULE__{node: {:field, name}}
  def add(left, right), do: binary(:add, left, right)
  def subtract(left, right), do: binary(:subtract, left, right)
  def multiply(left, right), do: binary(:multiply, left, right)
  def divide(left, right), do: binary(:divide, left, right)
  def increment(name, amount \\ 1), do: add(field(name), amount)
  def decrement(name, amount \\ 1), do: subtract(field(name), amount)
  def coalesce(values), do: %__MODULE__{node: {:coalesce, Enum.map(values, &operand/1)}}

  def expression?(%__MODULE__{}), do: true
  def expression?(_), do: false

  @doc """
  Reads the JSON form of an expression.

  The forms are `%{"$mutation" => "literal", "value" => value}`,
  `%{"$mutation" => "field", "name" => name}` and
  `%{"$mutation" => operator, "args" => args}`, where the operator is `"add"`,
  `"subtract"`, `"multiply"`, `"divide"` or `"coalesce"`. Call this only for
  input whose author may compute a value from other fields of the row.

      {:ok, quantity} = SelectoUpdato.Mutation.from_map(params["quantity"])
      SelectoUpdato.update(operation, %{quantity: quantity})
  """
  @spec from_map(term()) :: {:ok, %__MODULE__{}} | {:error, Error.t()}
  def from_map(%__MODULE__{} = expression), do: {:ok, expression}
  def from_map(map), do: from_map(map, 0)

  defp from_map(_map, depth) when depth >= 32,
    do: invalid("Mutation expression exceeds its depth or node bound")

  defp from_map(%{"$mutation" => kind} = map, depth) when not is_struct(map) do
    case {kind, map |> Map.keys() |> Enum.sort()} do
      {"literal", ["$mutation", "value"]} ->
        from_literal(map["value"])

      {"field", ["$mutation", "name"]} ->
        {:ok, field(map["name"])}

      {kind, ["$mutation", "args"]} when is_map_key(@operators, kind) ->
        with {:ok, args} <- from_args(map["args"], depth),
             do: {:ok, %__MODULE__{node: {Map.fetch!(@operators, kind), args}}}

      _other ->
        invalid("Unsupported mutation operator; DEFAULT and SQL fragments are unavailable")
    end
  end

  defp from_map(_value, _depth), do: invalid("A mutation expression needs a \"$mutation\" key")

  defp from_args(args, depth) when is_list(args) and length(args) <= 16 do
    args
    |> Enum.reduce_while({:ok, []}, fn arg, {:ok, parsed} ->
      result = if reserved?(arg), do: from_map(arg, depth + 1), else: from_literal(arg)

      case result do
        {:ok, node} -> {:cont, {:ok, [node | parsed]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  defp from_args(_args, _depth), do: invalid("Mutation operator has invalid operand count")

  defp from_literal(value) do
    if literal_type(value, :string) == :unsupported,
      do: invalid("Mutation literals must be scalar data"),
      else: {:ok, %__MODULE__{node: {:literal, value}}}
  end

  defp reserved?(%{"$mutation" => _}), do: true
  defp reserved?(_value), do: false

  @doc false
  def input(%__MODULE__{node: {:literal, value}})
      when is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value),
      do: value

  def input(%__MODULE__{node: {:literal, %Decimal{} = value}}), do: value

  def input(value), do: value

  @doc false
  # No expression may read a field that the contract's source or `domain` withholds.
  def assignment(value, operation, contract, target, domain \\ nil) do
    if expression?(value) or reserved?(value) do
      columns = Core.map_value(contract.source, :columns) || %{}

      # A computed field has no column to read a value from.
      computed =
        for {field, spec} <- columns,
            Core.map_value(spec, :computed) || Core.map_value(spec, :select),
            do: to_string(field)

      fields = contract.source |> Core.relation_fields() |> Enum.reject(&(&1 in computed))

      types =
        Map.new(columns, fn {field, spec} ->
          {to_string(field), category(Core.map_value(spec, :type))}
        end)

      withheld =
        MapSet.union(
          Redaction.root_fields(%{source: contract.source}),
          Redaction.root_fields(domain)
        )

      expression(value, {operation, withheld}, fields, types, Map.get(types, target))
    else
      {:ok, {:literal, value}}
    end
  end

  # A JSON column stores the map as the data it is.
  defp expression(value, scope, fields, types, target_type) do
    target_type = target_type || :unsupported

    if expression?(value) do
      with {:ok, ast, type, _count} <- parse(value, scope, fields, types, target_type, 0, 0),
           true <- compatible?(type, target_type) do
        case ast do
          {:literal, literal, _type} when not is_nil(literal) -> {:ok, {:literal, literal}}
          _ -> {:ok, {:mutation, ast}}
        end
      else
        {:error, _} = error -> error
        _ -> invalid("Mutation result does not match its target field type")
      end
    else
      if target_type == :unsupported,
        do: {:ok, {:literal, value}},
        else:
          invalid("A \"$mutation\" map is data; build an expression with SelectoUpdato.Mutation")
    end
  end

  @doc false
  def input_value({:literal, value}), do: value
  def input_value({:mutation, ast}), do: %__MODULE__{node: untyped(ast)}

  defp binary(kind, left, right), do: %__MODULE__{node: {kind, [operand(left), operand(right)]}}
  defp operand(%__MODULE__{} = value), do: value
  defp operand(value), do: literal(value)

  defp parse(_node, _operation, _fields, _types, _target, depth, count)
       when depth >= 32 or count >= 256,
       do: invalid("Mutation expression exceeds its depth or node bound")

  defp parse(%__MODULE__{node: node}, operation, fields, types, target, depth, count),
    do: parse_node(node, operation, fields, types, target, depth, count + 1)

  defp parse(value, operation, fields, types, target, depth, count),
    do: parse_node({:literal, value}, operation, fields, types, target, depth, count + 1)

  defp parse_node({:null, declared}, _operation, _fields, _types, _target, _depth, count) do
    type = category(declared)

    if type == :unsupported,
      do: invalid("Typed NULL requires a supported scalar type"),
      else: {:ok, {:literal, nil, type}, type, count}
  end

  defp parse_node({:literal, value}, _operation, _fields, _types, target, _depth, count) do
    type = literal_type(value, target)

    if type == :unsupported,
      do: invalid("Mutation literals must be scalar data"),
      else: {:ok, {:literal, value, type}, type, count}
  end

  defp parse_node({:field, name}, {operation, withheld}, fields, types, _target, _depth, count) do
    cond do
      not (is_atom(name) or is_binary(name)) ->
        invalid("Mutation field must be a root identifier")

      not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, to_string(name)) ->
        invalid("Mutation field must be a root identifier")

      to_string(name) not in fields ->
        {:error,
         Error.new(:unknown_field, "Mutation source field is not a stored field",
           details: %{field: name}
         )}

      MapSet.member?(withheld, to_string(name)) ->
        {:error,
         Error.new(:invalid_operation, "Mutation source field is withheld by the domain",
           details: %{
             code: :redacted_write_field,
             identifier_kind: :mutation,
             fields: [to_string(name)]
           }
         )}

      operation != :update ->
        invalid("Mutation field references require an update")

      Map.get(types, to_string(name), :unsupported) == :unsupported ->
        invalid("Mutation source field has an unsupported type")

      true ->
        type = Map.fetch!(types, to_string(name))
        {:ok, {:field, to_string(name), type}, type, count}
    end
  end

  defp parse_node({kind, args}, operation, fields, types, target, depth, count)
       when kind in [:add, :subtract, :multiply, :divide, :coalesce] and is_list(args) do
    valid_size = if kind == :coalesce, do: length(args) in 2..16, else: length(args) == 2

    if valid_size do
      Enum.reduce_while(args, {:ok, [], [], count}, fn value, {:ok, asts, categories, next} ->
        parse_operand(value, {operation, fields, types, target, depth}, next, asts, categories)
      end)
      |> case do
        {:ok, asts, categories, nodes} ->
          type = common(categories)

          if type != :unsupported and (kind == :coalesce or type in [:integer, :decimal]),
            do: {:ok, {kind, asts, type}, type, nodes},
            else: invalid("Mutation operands have incompatible types")

        error ->
          error
      end
    else
      invalid("Mutation operator has invalid operand count")
    end
  end

  defp parse_node(_node, _operation, _fields, _types, _target, _depth, _count),
    do: invalid("Unsupported mutation operator; DEFAULT and SQL fragments are unavailable")

  defp untyped({kind, value, _type}) when kind in [:literal, :field], do: {kind, value}
  defp untyped({kind, args, _type}), do: {kind, Enum.map(args, &%__MODULE__{node: untyped(&1)})}

  defp literal_type(nil, type), do: type
  defp literal_type(value, _) when is_integer(value), do: :integer
  defp literal_type(value, _) when is_float(value), do: :decimal
  defp literal_type(%Decimal{}, _), do: :decimal
  defp literal_type(value, _) when is_binary(value), do: :string
  defp literal_type(value, _) when is_boolean(value), do: :boolean
  defp literal_type(_, _), do: :unsupported

  defp category(type) when type in [:integer, "integer", :id, "id", :bigint, "bigint"],
    do: :integer

  defp category(type) when type in [:decimal, "decimal", :float, "float", :numeric, "numeric"],
    do: :decimal

  defp category(type) when type in [:string, "string", :text, "text", :uuid, "uuid"], do: :string
  defp category(type) when type in [:boolean, "boolean"], do: :boolean
  defp category(_), do: :unsupported

  defp common(types) do
    cond do
      Enum.all?(types, &(&1 == hd(types))) -> hd(types)
      Enum.all?(types, &(&1 in [:integer, :decimal])) -> :decimal
      true -> :unsupported
    end
  end

  defp compatible?(type, target),
    do: type == target or (type in [:integer, :decimal] and target in [:integer, :decimal])

  defp invalid(message),
    do: {:error, Error.new(:invalid_write, message, details: %{code: :invalid_write})}

  defp parse_operand(value, {operation, fields, types, target, depth}, next, asts, categories) do
    case parse(value, operation, fields, types, target, depth + 1, next) do
      {:ok, ast, type, nodes} -> {:cont, {:ok, asts ++ [ast], categories ++ [type], nodes}}
      error -> {:halt, error}
    end
  end
end
