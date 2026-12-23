defmodule Selecto.SQL.ScalarTypes do
  @moduledoc false
  # The scalars that a column of a declared type takes on MySQL and MariaDB. The
  # server converts any other: 1.5 to 2, "abc" to 0 without strict mode, and a map to
  # JSON text in a text column. Every value that it stores as the same value is taken.

  alias Selecto.DecimalText

  # A BIGINT may be unsigned.
  @integers -9_223_372_036_854_775_808..18_446_744_073_709_551_615
  @datetimes ~w(datetime naive_datetime utc_datetime timestamp timestamptz)
  @text_structs [Date, Time, NaiveDateTime, DateTime, Decimal]

  @spec valid?(term(), term()) :: boolean()
  def valid?(_type, nil), do: true

  # The database's clock, and a preview's value of another row.
  def valid?(_type, value) when is_tuple(value) and elem(value, 0) in [:system, :generated],
    do: true

  def valid?(_type, %Selecto.SQL.TypedParam{}), do: true

  def valid?(type, value) when is_atom(type) or is_binary(type),
    do: type |> to_string() |> String.replace_suffix("_usec", "") |> scalar?(value)

  def valid?(_type, _value), do: true

  defp scalar?(kind, value) when kind in ["integer", "bigint"], do: integer?(value)

  defp scalar?(kind, value) when kind in ["decimal", "numeric"], do: decimal?(value)

  defp scalar?(kind, value) when kind in ["float", "double", "real"] and is_binary(value),
    do: match?({_, ""}, Float.parse(value))

  defp scalar?(kind, %Decimal{coef: coef}) when kind in ["float", "double", "real"],
    do: is_integer(coef)

  defp scalar?(kind, value) when kind in ["float", "double", "real"], do: is_number(value)

  defp scalar?("boolean", %Decimal{coef: coef} = value) when is_integer(coef),
    do: Decimal.equal?(value, 0) or Decimal.equal?(value, 1)

  defp scalar?("boolean", value),
    do: is_boolean(value) or value in ["0", "1"] or (is_number(value) and value in [0, 1])

  defp scalar?(kind, value) when kind in ["uuid", "binary_id"], do: is_binary(value)

  defp scalar?(kind, value) when kind in ["string", "text"] and is_binary(value),
    do: String.valid?(value)

  defp scalar?(kind, value) when kind in ["string", "text"],
    do: is_struct(value) and value.__struct__ in @text_structs

  defp scalar?("date", value) when is_binary(value),
    do: match?({:ok, _}, Date.from_iso8601(value))

  defp scalar?("date", value), do: is_struct(value, Date)

  defp scalar?("time", value) when is_binary(value),
    do: match?({:ok, _}, Time.from_iso8601(value))

  defp scalar?("time", value), do: is_struct(value, Time)

  defp scalar?(kind, value) when kind in @datetimes and is_binary(value),
    do:
      match?({:ok, _}, NaiveDateTime.from_iso8601(value)) or
        match?({:ok, _}, Date.from_iso8601(value))

  defp scalar?(kind, value) when kind in @datetimes,
    do: is_struct(value, NaiveDateTime) or is_struct(value, DateTime) or is_struct(value, Date)

  defp scalar?(_kind, _value), do: true

  defp integer?(value) when is_integer(value), do: value in @integers
  defp integer?(value) when is_float(value), do: trunc(value) == value and integer?(trunc(value))

  defp integer?(%Decimal{coef: coef, exp: exp} = value) when is_integer(coef) and exp in -40..20,
    do: Decimal.integer?(value) and integer?(Decimal.to_integer(value))

  defp integer?(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer?(integer)
      _other -> false
    end
  end

  defp integer?(_value), do: false

  defp decimal?(%Decimal{coef: coef}), do: is_integer(coef)

  defp decimal?(value) when is_binary(value),
    do: match?({:ok, _}, DecimalText.parse(value, DecimalText.limits()))

  defp decimal?(value), do: is_number(value)
end
