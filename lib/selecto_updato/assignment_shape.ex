defmodule SelectoUpdato.AssignmentShape do
  @moduledoc false
  # A map or list is a value of a JSON column, and a list one of an array column.
  # A scalar column refuses both here, before a driver sees them. An array refuses
  # an element that no database reads as one of its type, such as "x" beside integers.
  # What a scalar column takes is for the adapter, which knows its storage.

  alias Selecto.DecimalText
  alias Selecto.Domain.Contract.Shared.Core
  alias SelectoUpdato.Error

  @scalars ~w(string text citext varchar char enum id integer int bigint smallint tinyint
              serial bigserial decimal numeric float double real boolean bool date time timetz
              naive_datetime utc_datetime datetime timestamp timestamptz uuid binary_id
              binary bytea blob)

  @numbers ~w(integer int bigint smallint tinyint serial bigserial decimal numeric float
              double real)
  @number_words ~w(nan inf infinity)
  @booleans ~w(boolean bool)
  @boolean_words ~w(true false t f yes no y n on off 1 0)

  @doc "Checks a value assigned to a field with the column declaration `column`."
  @spec check(term(), String.t(), map() | nil) :: :ok | {:error, Error.t()}
  def check(value, field, column) do
    type = Core.map_value(column || %{}, :type)

    if fits?(shape(type, column), value) do
      :ok
    else
      {:error,
       Error.new(:invalid_value, "#{described(value)} is no value of type #{inspect(type)}",
         details: %{field: field, type: type}
       )}
    end
  end

  defp described(value), do: if(structured?(value), do: "a map or list", else: "the value")

  defp shape({kind, item}, _column) when kind in [:array, :list], do: {:list, shape(item, nil)}

  defp shape(type, column) when is_atom(type) or is_binary(type) do
    type = type |> to_string() |> String.downcase() |> String.trim()

    cond do
      type == "array" -> {:list, shape(Core.map_value(column || %{}, :items), nil)}
      String.ends_with?(type, "[]") -> {:list, shape(String.trim_trailing(type, "[]"), nil)}
      base(type) in @numbers -> :number
      base(type) in @booleans -> :boolean
      base(type) in @scalars -> :scalar
      true -> :any
    end
  end

  defp shape(_type, _column), do: :any

  defp base(type) do
    if String.contains?(type, "("),
      do: type |> String.split("(", parts: 2) |> hd() |> String.trim_trailing(),
      else: String.replace_suffix(type, "_usec", "")
  end

  defp fits?({:list, _item} = shape, value), do: valid?(shape, value)
  defp fits?(:any, _value), do: true
  defp fits?(_scalar, value), do: not structured?(value)

  defp valid?(:any, _value), do: true
  defp valid?(:scalar, value), do: not structured?(value)

  defp valid?(:number, value) when is_binary(value), do: number?(String.trim(value))
  defp valid?(:number, value), do: not structured?(value)

  defp valid?(:boolean, value) when is_binary(value),
    do: value |> String.trim() |> String.downcase() |> Kernel.in(@boolean_words)

  defp valid?(:boolean, value), do: not structured?(value)

  # A list of lists is an array of more dimensions.
  defp valid?({:list, item} = shape, values) when is_list(values),
    do: Enum.all?(values, &if(is_list(&1), do: valid?(shape, &1), else: valid?(item, &1)))

  # The text of an array, in the notation of some database.
  defp valid?({:list, _item}, value) when is_binary(value),
    do: String.starts_with?(String.trim_leading(value), ["[", "{"])

  defp valid?({:list, _item}, value),
    do: is_nil(value) or is_struct(value) or match?({:system, _name}, value)

  defp number?(text) do
    DecimalText.parse(text, DecimalText.limits()) != :error or
      text
      |> String.trim_leading("+")
      |> String.trim_leading("-")
      |> String.downcase()
      |> Kernel.in(@number_words)
  end

  # `{:system, _}` is the database's clock; no other tuple is a value.
  defp structured?({:system, _name}), do: false
  defp structured?(value) when is_list(value) or is_tuple(value), do: true
  defp structured?(value), do: is_map(value) and not is_struct(value)
end
