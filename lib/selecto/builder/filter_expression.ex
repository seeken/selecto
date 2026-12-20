defmodule Selecto.Builder.FilterExpression do
  @moduledoc false

  # Selector expressions a filter accepts in place of a field name, as in
  # `{{:date_trunc, "month", "placed_at"}, {:gte, month}}`. They compile as
  # `Selecto.select/2` compiles them, so field governance is the same.

  alias Selecto.AdapterSupport
  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.Instant
  alias Selecto.SQL.TypedParam

  @functions [:coalesce, :nullif]

  @doc "Whether a filter can compare this expression."
  @spec supported?(term()) :: boolean()
  def supported?({:date_trunc, _unit, _value}), do: true
  def supported?({:date_trunc, _unit, _value, options}), do: is_map(options)
  def supported?({:computed_value, expression}), do: is_list(expression)
  def supported?({:func, _name, arguments}), do: is_list(arguments)
  def supported?({function, arguments}) when function in @functions, do: is_list(arguments)
  def supported?(_expression), do: false

  @doc "The column configuration a comparison reads: a type, but no column or join."
  @spec conf!(Selecto.t(), tuple()) :: map()
  def conf!(selecto, expression) do
    unless supported?(expression) do
      raise ArgumentError,
            "unsupported expression on the left side of a filter: #{inspect(expression, limit: 5)}"
    end

    if ExactCompare.in_scope?() do
      raise ArgumentError, "a required scope filter must name a field, not an expression"
    end

    case Instant.kind(selecto, expression) do
      :zoneless -> %{type: :utc_datetime, storage: :naive_utc}
      :zoned -> %{type: :utc_datetime}
      nil -> %{type: inferred_type(selecto, expression)}
    end
    |> Map.merge(%{expression: true, requires_join: []})
  end

  defp inferred_type(selecto, expression) do
    case Selecto.TypeSystem.infer_type(selecto, expression) do
      {:ok, type} -> type
      _unknown -> :unknown
    end
  end

  @doc """
  The value compared with an expression of the type.

  SQLite gives a Decimal, which it binds as text, the affinity of the column on
  the other side. An expression has none, and a number is less than any text.
  """
  @spec operand(Selecto.t(), term(), term()) :: {:param, term()} | iodata()
  def operand(selecto, type, value) do
    if numeric_text?(type, value) and
         AdapterSupport.adapter_name(selecto.adapter) == :sqlite,
       do: ["CAST(", {:param, value}, " AS NUMERIC)"],
       else: {:param, value}
  end

  @doc "The same for a computed field that a filter names."
  @spec typed_operand(Selecto.t(), term(), term()) :: term()
  def typed_operand(selecto, type, value) do
    if numeric_text?(type, value) and
         AdapterSupport.adapter_name(selecto.adapter) == :sqlite,
       do: %TypedParam{value: value, cast: :decimal},
       else: value
  end

  defp numeric_text?(_type, %Decimal{}), do: true
  defp numeric_text?(type, value), do: type in [:decimal, :numeric, :float] and is_binary(value)
end
