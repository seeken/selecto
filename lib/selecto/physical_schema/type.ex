defmodule Selecto.PhysicalSchema.Type do
  @moduledoc """
  The portable column types of a physical schema, and how they compare.

  Canonical types are strings: `smallint`, `integer`, `bigint`, `decimal`,
  `float`, `string`, `text`, `boolean`, `date`, `time`, `naive_datetime`,
  `utc_datetime`, `uuid`, `json`, `binary`, and `array:<type>`. A native type
  outside the vocabulary is kept as `unknown:<type>` and matches nothing.
  """

  @canonical ~w(smallint integer bigint decimal float string text boolean date time
                naive_datetime utc_datetime uuid json binary)

  # What a `selecto-domain-store/v1` manifest may store.
  @store_types ~w(integer bigint string text date datetime utc_datetime uuid float decimal
                  boolean json binary)

  @aliases %{
    "id" => "integer",
    "int" => "integer",
    "varchar" => "string",
    "char" => "string",
    "citext" => "string",
    "numeric" => "decimal",
    "datetime" => "naive_datetime",
    "timestamp" => "naive_datetime",
    "naive_datetime_usec" => "naive_datetime",
    "utc_datetime_usec" => "utc_datetime",
    "time_usec" => "time",
    "binary_id" => "uuid",
    "map" => "json",
    "jsonb" => "json"
  }

  @integers ~w(smallint integer bigint)
  @texts ~w(string text)

  # Conversions every value survives, though the stored form changes.
  @lossless %{
    "smallint" => ~w(decimal float string text),
    "integer" => ~w(decimal float string text),
    "bigint" => ~w(decimal string text),
    "float" => ~w(decimal string text),
    "decimal" => ~w(string text),
    "boolean" => ~w(string text),
    "uuid" => ~w(string text),
    "date" => ~w(naive_datetime utc_datetime string text),
    "naive_datetime" => ~w(utc_datetime string text),
    "utc_datetime" => ~w(naive_datetime string text),
    "json" => ~w(string text)
  }

  @doc "Whether a type is in the `selecto-domain-store/v1` vocabulary."
  @spec store_type?(term()) :: boolean()
  def store_type?(type) when is_atom(type) or is_binary(type), do: to_string(type) in @store_types
  def store_type?(_type), do: false

  @doc "The canonical name of a domain or adapter type."
  @spec canonical(term()) :: {:ok, String.t()} | :error
  def canonical({:array, inner}), do: canonical_array(inner)
  def canonical(["array", inner]), do: canonical_array(inner)
  def canonical("array:" <> inner), do: canonical_array(inner)
  def canonical(nil), do: :error
  def canonical(type) when is_atom(type), do: type |> Atom.to_string() |> canonical()

  def canonical(type) when is_binary(type) do
    type = String.downcase(type)
    type = Map.get(@aliases, type, type)
    if type in @canonical, do: {:ok, type}, else: :error
  end

  def canonical(_type), do: :error

  @doc "The canonical name, or `unknown:<type>` for a type outside the vocabulary."
  @spec canonical_or_unknown(term()) :: String.t()
  def canonical_or_unknown(type) do
    case canonical(type) do
      {:ok, canonical} -> canonical
      :error when is_binary(type) -> "unknown:" <> type
      :error -> "unknown:" <> inspect(type)
    end
  end

  defp canonical_array(inner) do
    with {:ok, inner} <- canonical(inner), do: {:ok, "array:" <> inner}
  end

  @doc "Whether a type is a whole number."
  @spec integer?(String.t()) :: boolean()
  def integer?(type), do: type in @integers

  @doc """
  Whether an existing column's type satisfies the declared one.

  A domain's `integer` declares no width, so `bigint` satisfies it; the reverse
  does not hold. `string` and `text` differ only by length, which is compared
  separately. SQLite compares by storage class, all it records reliably.
  """
  @spec satisfies?(String.t(), String.t(), atom()) :: boolean()
  def satisfies?(same, same, _dialect), do: true

  def satisfies?(desired, actual, :sqlite) do
    storage = sqlite(desired)
    not is_nil(storage) and storage == sqlite(actual)
  end

  def satisfies?("array:" <> desired, "array:" <> actual, dialect),
    do: satisfies?(desired, actual, dialect)

  def satisfies?("integer", "bigint", _dialect), do: true
  def satisfies?(desired, actual, _dialect), do: desired in @texts and actual in @texts

  @doc "SQLite's storage declaration for a type, as the domain store writes it."
  @spec sqlite(String.t()) :: String.t() | nil
  def sqlite(type) when type in ~w(smallint integer bigint boolean), do: "INTEGER"
  def sqlite(type) when type in ~w(decimal float), do: "REAL"
  def sqlite("binary"), do: "BLOB"

  def sqlite(type)
      when type in ~w(string text date time naive_datetime utc_datetime uuid json),
      do: "TEXT"

  def sqlite(_type), do: nil

  @doc """
  Classifies changing one column's type, length, precision or scale into
  another's, with the reason.
  """
  @spec change(map(), map()) :: {:compatible | :review_required | :breaking, String.t()}
  def change(%{type: from} = current, %{type: to} = desired) do
    cond do
      from in @texts and to in @texts ->
        widening(text_fits?(text_limit(current), text_limit(desired)))

      from == "decimal" and to == "decimal" ->
        widening(decimal_fits?(current, desired))

      from in @integers and to in @integers ->
        widening(integer_rank(from) <= integer_rank(to))

      from == to ->
        {:compatible, "the type is unchanged"}

      to in Map.get(@lossless, from, []) ->
        {:review_required, "#{from} values are converted to #{to}"}

      true ->
        {:breaking, "#{from} values may not convert to #{to}"}
    end
  end

  defp widening(true), do: {:compatible, "the type is widened"}

  defp widening(false),
    do: {:review_required, "the type is narrowed; existing values may not fit"}

  defp integer_rank(type), do: Enum.find_index(@integers, &(&1 == type))

  defp text_limit(%{type: "text"}), do: nil
  defp text_limit(column), do: column.max_length

  defp text_fits?(_current, nil), do: true
  defp text_fits?(nil, _desired), do: false
  defp text_fits?(current, desired), do: current <= desired

  defp decimal_fits?(_current, %{precision: nil}), do: true
  defp decimal_fits?(%{precision: nil}, _desired), do: false

  defp decimal_fits?(current, desired) do
    current_scale = current.scale || 0
    desired_scale = desired.scale || 0

    desired_scale >= current_scale and
      desired.precision - desired_scale >= current.precision - current_scale
  end
end
