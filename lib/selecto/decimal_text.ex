defmodule Selecto.DecimalText do
  @moduledoc false
  # Reading a decimal costs up to a power of ten with as many digits as the text is
  # long, so a longer text is none.

  @max_bytes 8_192
  @coefficient_end Integer.pow(10, @max_bytes)
  # No number within the limits is rounded or overflows.
  @context %Decimal.Context{precision: @max_bytes, emax: 2 * @max_bytes, emin: -2 * @max_bytes}

  @doc """
  The decimal that `text` is as a whole. `limits` are `Decimal.parse/2`'s
  own, which refuse an exponent such as that of `1e1000000000`.
  """
  @spec parse(String.t(), keyword()) :: {:ok, Decimal.t()} | :error
  def parse(text, limits \\ []) when is_binary(text) do
    with true <- byte_size(text) <= @max_bytes,
         {decimal, ""} <- Decimal.parse(text, limits) do
      {:ok, decimal}
    else
      _other -> :error
    end
  end

  @doc """
  `decimal` without trailing zeros, or `:error` for one with more than
  #{@max_bytes} digits or an exponent beyond that. `Decimal.normalize/1` alone
  also rounds to 34 digits, which makes two longer numbers equal.
  """
  @spec normalize(Decimal.t()) :: {:ok, Decimal.t()} | :error
  def normalize(%Decimal{coef: coef, exp: exp} = decimal)
      when is_atom(coef)
      when coef < @coefficient_end and exp in -@max_bytes..@max_bytes,
      do: {:ok, Decimal.Context.with(@context, fn -> Decimal.normalize(decimal) end)}

  def normalize(%Decimal{}), do: :error

  @doc """
  A text that is the same for equal decimals, such as `1.0` and `1.00`, with the
  limits of `normalize/1`.
  """
  @spec key(Decimal.t()) :: {:ok, String.t()} | :error
  def key(%Decimal{} = decimal) do
    case normalize(decimal) do
      {:ok, %Decimal{sign: sign, coef: coef, exp: exp}} when is_integer(coef) ->
        {:ok, "#{sign * coef}E#{exp}"}

      {:ok, not_finite} ->
        {:ok, Decimal.to_string(not_finite)}

      :error ->
        :error
    end
  end

  @doc "The limits for `parse/2` of a number that `key/1` then compares."
  @spec limits() :: keyword()
  def limits, do: [max_digits: @max_bytes, max_exponent: @max_bytes]
end
