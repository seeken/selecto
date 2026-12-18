defmodule Selecto.PhysicalSchema.Expression do
  @moduledoc """
  SQL expression text in a physical schema: defaults, predicates and checks.

  A database rewrites the expressions it stores (added casts, parentheses and
  quoting), so text is compared in a normalized form. Normalization is not a SQL
  parser: two different texts may still mean the same thing, and callers must
  report such a pair as unverified rather than as a change.
  """

  @doc "A SQL literal for a manifest's JSON value."
  @spec literal(term()) :: String.t()
  def literal(value) when is_binary(value), do: "'" <> String.replace(value, "'", "''") <> "'"
  def literal(true), do: "true"
  def literal(false), do: "false"
  def literal(value) when is_integer(value) or is_float(value), do: to_string(value)

  def literal(value) when is_map(value) or is_list(value),
    do: value |> Jason.encode!() |> literal()

  @doc "Whether text is one expression: balanced, with no statement separator or comment."
  @spec safe?(term()) :: boolean()
  def safe?(sql) when is_binary(sql) do
    {text, _literals} = mask(sql)

    String.trim(sql) != "" and not String.contains?(sql, <<0>>) and
      not String.contains?(text, [";", "--", "/*", "'", "\"", "$$"]) and balanced?(text, 0)
  end

  def safe?(_sql), do: false

  @doc "Normalizes an expression for comparison."
  @spec normalize(String.t() | nil) :: String.t() | nil
  def normalize(nil), do: nil

  def normalize(sql) when is_binary(sql) do
    {text, literals} = mask(sql)

    text
    |> String.downcase()
    |> strip_casts()
    |> String.replace(~r/\s+/, " ")
    |> unwrap()
    |> String.replace(~r/\s*([^\w\s])\s*/u, "\\1")
    |> unmask(literals)
  end

  @doc "Normalizes a column default, reading numbers and booleans by the column's type."
  @spec normalize_default(String.t() | nil, String.t()) :: String.t() | nil
  def normalize_default(nil, _type), do: nil

  def normalize_default(sql, type) do
    case normalize(sql) do
      "null" -> nil
      value when value in ["current_timestamp", "current_timestamp()"] -> "now()"
      value when type == "boolean" -> boolean(value)
      value when type in ~w(smallint integer bigint decimal float) -> number(value)
      value -> value
    end
  end

  defp boolean(value) when value in ["1", "'1'", "'t'", "'true'"], do: "true"
  defp boolean(value) when value in ["0", "'0'", "'f'", "'false'"], do: "false"
  defp boolean(value), do: value

  defp number(value) do
    case value |> String.trim("'") |> Decimal.parse() do
      {decimal, ""} -> decimal |> Decimal.normalize() |> Decimal.to_string(:normal)
      _ -> value
    end
  end

  # String literals keep their case and content: they are replaced by word-like
  # tokens while the rest is normalized. A quoted name that needs no quotes is
  # the same name without them.
  defp mask(sql) do
    {parts, literals} =
      ~r/'(?:[^']|'')*'|"(?:[^"]|"")*"/
      |> Regex.split(sql, include_captures: true)
      |> Enum.map_reduce(%{}, fn part, literals ->
        cond do
          part =~ ~r/\A"[a-z_][a-z0-9_]*"\z/ ->
            {String.trim(part, "\""), literals}

          part =~ ~r/\A(?:'.*'|".*")\z/s and byte_size(part) > 1 ->
            index = map_size(literals)
            {"zqlit#{index}qz", Map.put(literals, index, part)}

          true ->
            {part, literals}
        end
      end)

    {Enum.join(parts), literals}
  end

  defp unmask(text, literals) do
    Regex.replace(~r/zqlit(\d+)qz/, text, fn _match, index ->
      Map.get(literals, String.to_integer(index), "")
    end)
  end

  defp strip_casts(text) do
    String.replace(
      text,
      ~r/::\s*(?:character varying|double precision|time(?:stamp)?(?:\(\d+\))? with(?:out)? time zone|[a-z_][\w.]*)(?:\(\s*\d+\s*(?:,\s*\d+\s*)?\))?(?:\[\])*/,
      ""
    )
  end

  # Removes parentheses around a single word and around the whole expression.
  # Parentheses of a call (`lower(name)`) follow a word directly and stay.
  defp unwrap(text) do
    text = String.trim(text)

    next =
      text
      |> String.replace(~r/(?<!\w)\(\s*([\w.]+)\s*\)/, "\\1")
      |> strip_outer()

    if next == text, do: text, else: unwrap(next)
  end

  defp strip_outer("(" <> rest = text) do
    if closes_at_end?(rest, 1), do: String.slice(text, 1..-2//1), else: text
  end

  defp strip_outer(text), do: text

  defp closes_at_end?(")", 1), do: true
  defp closes_at_end?(")" <> _rest, 1), do: false
  defp closes_at_end?(")" <> rest, depth), do: closes_at_end?(rest, depth - 1)
  defp closes_at_end?("(" <> rest, depth), do: closes_at_end?(rest, depth + 1)
  defp closes_at_end?(<<_char::utf8, rest::binary>>, depth), do: closes_at_end?(rest, depth)
  defp closes_at_end?(_text, _depth), do: false

  defp balanced?("", depth), do: depth == 0
  defp balanced?(")" <> _rest, 0), do: false
  defp balanced?(")" <> rest, depth), do: balanced?(rest, depth - 1)
  defp balanced?("(" <> rest, depth), do: balanced?(rest, depth + 1)
  defp balanced?(<<_byte, rest::binary>>, depth), do: balanced?(rest, depth)
end
