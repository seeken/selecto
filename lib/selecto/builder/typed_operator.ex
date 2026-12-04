defmodule Selecto.Builder.TypedOperator do
  @moduledoc false

  alias Selecto.Builder.ExactCompare

  # Portable comparison composition and adapter-owned Decimal operands.
  def compare(selecto, left, operator, right, opts \\ []) do
    right = operand(selecto, operator, right)

    case Keyword.get(opts, :escape) do
      nil -> [" ", left, " ", operator, " ", right, " "]
      escape -> [" ", left, " ", operator, " ", right, " ESCAPE '", escape, "' "]
    end
  end

  def eq_aliases(
        _selecto,
        {_left_alias, _left_column, left},
        {_right_alias, _right_column, right},
        mode
      ),
      do: ExactCompare.eq(left, right, mode)

  def compare_columns(left, operator, right),
    do: [" ", left, " ", operator, " ", right, " "]

  def in_list(selecto, left, rights, negate?) do
    operator = if negate?, do: " NOT IN (", else: " IN ("
    rights = Enum.map(rights, &operand(selecto, if(negate?, do: "<>", else: "="), &1))
    [" ", left, operator, Enum.intersperse(rights, ", "), ") "]
  end

  def any_array(left, param, negate?) do
    if negate?,
      do: [" NOT (", left, " = ANY(", param, ")) "],
      else: [" ", left, " = ANY(", param, ") "]
  end

  def between(selecto, left, low, high),
    do: [
      " ",
      left,
      " between ",
      operand(selecto, ">=", low),
      " and ",
      operand(selecto, "<=", high),
      " "
    ]

  @inequality ["!=", "<>"]
  @range ["<", "<=", ">", ">="]

  @doc false
  # A Decimal param in a comparison Selecto generates, rendered as the
  # adapter compares it exactly for that operator class
  # (comparison_operand/2: MySQL wraps it for range comparisons only, MariaDB
  # for every comparison it can). Host text and host markers are never touched.
  def operand(selecto, operator, {:param, %Decimal{}} = param) do
    adapter = Map.get(selecto || %{}, :adapter)

    class =
      cond do
        operator == "=" -> :equality
        operator in @inequality -> :inequality
        operator in @range -> :range
        true -> nil
      end

    if class && Selecto.AdapterSupport.callback_available?(adapter, :comparison_operand, 2),
      do: adapter.comparison_operand(param, class),
      else: param
  end

  def operand(_selecto, _operator, right), do: right

  @doc false
  # A write predicate's operand text (`?`) for a single bound value, rendered
  # as the adapter renders the same comparison in a read (comparison_operand/2
  # by class), so a write touches the rows the read returns. A value the
  # adapter refuses returns a write error.
  @spec write_operand(module(), :equality | :inequality | :range, list(), String.t()) ::
          {:ok, String.t()} | {:error, Selecto.Write.Error.t()}
  def write_operand(adapter, class, [%Decimal{} = value], text) do
    if Selecto.AdapterSupport.callback_available?(adapter, :comparison_operand, 2) do
      rendered =
        {:param, value}
        |> adapter.comparison_operand(class)
        |> List.wrap()
        |> List.flatten()
        |> Enum.map(fn
          {:param, _} -> text
          piece -> piece
        end)
        |> IO.iodata_to_binary()

      {:ok, rendered}
    else
      {:ok, text}
    end
  rescue
    refusal in Selecto.Builder.ScopeRefusal ->
      error = Selecto.Error.from_reason(refusal)

      {:error,
       Selecto.Write.Error.new(:invalid_value, error.message,
         details: Map.put(error.details, :reason, :parameter_unbindable)
       )}
  end

  def write_operand(_adapter, _class, _params, text), do: {:ok, text}

  @doc false
  def write_class(operator) when operator in [:eq], do: :equality
  def write_class(operator) when operator in [:neq], do: :inequality
  def write_class(_operator), do: :range
end
