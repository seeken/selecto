defmodule SelectoUpdato.AssignmentShape do
  @moduledoc false
  # A map or list is a value of a JSON column, and a list one of an array column.
  # A scalar column refuses both here, before a driver sees them.

  alias Selecto.Domain.Contract.Shared.Core
  alias SelectoUpdato.Error

  @scalars ~w(string text citext varchar char enum id integer int bigint smallint tinyint
              serial bigserial decimal numeric float double real boolean bool date time timetz
              naive_datetime utc_datetime datetime timestamp timestamptz uuid binary_id
              binary bytea blob)

  @doc "Checks a value assigned to a field with the column declaration `column`."
  @spec check(term(), String.t(), map() | nil) :: :ok | {:error, Error.t()}
  def check(value, field, column) do
    type = Core.map_value(column || %{}, :type)

    if valid?(shape(type, column), value) do
      :ok
    else
      {:error,
       Error.new(:invalid_value, "a map or list is no value of type #{inspect(type)}",
         details: %{field: field, type: type}
       )}
    end
  end

  defp shape({kind, item}, _column) when kind in [:array, :list], do: {:list, shape(item, nil)}

  defp shape(type, column) when is_atom(type) or is_binary(type) do
    type = type |> to_string() |> String.downcase() |> String.trim()

    cond do
      type == "array" -> {:list, shape(Core.map_value(column || %{}, :items), nil)}
      String.ends_with?(type, "[]") -> {:list, shape(String.trim_trailing(type, "[]"), nil)}
      scalar?(type) -> :scalar
      true -> :any
    end
  end

  defp shape(_type, _column), do: :any

  defp scalar?(type),
    do: type |> String.replace(~r/(_usec|\(.*\))\z/, "") |> Kernel.in(@scalars)

  defp valid?(:any, _value), do: true
  defp valid?(:scalar, value), do: not structured?(value)

  # A list of lists is an array of more dimensions.
  defp valid?({:list, item} = shape, values) when is_list(values),
    do: Enum.all?(values, &if(is_list(&1), do: valid?(shape, &1), else: valid?(item, &1)))

  defp valid?({:list, _item}, value), do: not structured?(value)

  # `{:system, _}` is the database's clock; no other tuple is a value.
  defp structured?({:system, _name}), do: false
  defp structured?(value) when is_list(value) or is_tuple(value), do: true
  defp structured?(value), do: is_map(value) and not is_struct(value)
end
