defmodule Selecto.Domain.V3.Decode.Number do
  @moduledoc "The original numeric token of a Domain v3 JSON document, before conversion."
  @enforce_keys [:raw]
  defstruct [:raw]

  @type t :: %__MODULE__{raw: String.t()}
end

defmodule Selecto.Domain.V3.Decode do
  @moduledoc """
  Strict JSON decoding, exact rational number helpers, RFC 8785 JCS
  canonicalization, Domain v3 fingerprinting, and RFC 7386 JSON Merge Patch.
  """

  alias Selecto.Domain.V3.Decode.Number, as: JsonNumber

  @max_bytes 16_777_216
  @max_depth 64
  @max_string 65_536
  @exponent_re ~r/[eE][+-]?0*([0-9]*)\z/
  @decimal_text_re ~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/
  @number_parts_re ~r/\A(-?)([0-9]+)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/

  @type finding :: %{code: String.t(), pointer: String.t(), message: String.t()}

  @doc "Escapes a single RFC 6901 JSON Pointer reference token."
  @spec escape_pointer(String.t() | integer()) :: String.t()
  def escape_pointer(token) when is_binary(token) do
    if needs_pointer_escape?(token) do
      token
      |> String.replace("~", "~0")
      |> String.replace("/", "~1")
    else
      token
    end
  end

  def escape_pointer(token) when is_integer(token), do: Integer.to_string(token)

  def escape_pointer(token) do
    escape_pointer(to_string(token))
  end

  defp needs_pointer_escape?(<<?~, _::binary>>), do: true
  defp needs_pointer_escape?(<<?/, _::binary>>), do: true
  defp needs_pointer_escape?(<<_, rest::binary>>), do: needs_pointer_escape?(rest)
  defp needs_pointer_escape?(<<>>), do: false

  @doc "Decodes a JSON binary or validates an already-decoded map as a Domain v3 object."
  @spec decode(binary() | map()) :: {:ok, map()} | {:error, finding()}
  def decode(input) when is_binary(input) do
    with {:ok, value} <- decode_any(input) do
      if is_map(value) and not is_struct(value) do
        {:ok, value}
      else
        {:error, err("domain must be an object")}
      end
    end
  end

  def decode(input) when is_map(input) and not is_struct(input) do
    with :ok <- check_tree(input) do
      {:ok, input}
    end
  end

  def decode(_input), do: {:error, err("domain must be an object")}

  @doc "Like `decode/1`, raising `ArgumentError` on failure."
  @spec decode!(binary() | map()) :: map()
  def decode!(input) do
    case decode(input) do
      {:ok, doc} -> doc
      {:error, %{message: msg}} -> raise ArgumentError, msg
    end
  end

  @doc "Decodes any JSON value strictly (rejecting duplicate object keys at any depth)."
  @spec decode_any(binary()) :: {:ok, term()} | {:error, finding()}
  def decode_any(input) when is_binary(input) do
    if byte_size(input) > @max_bytes do
      {:error, err("domain exceeds #{@max_bytes} bytes")}
    else
      decoders = %{
        object_start: fn {_parent, depth} ->
          next_depth = depth + 1
          if next_depth > @max_depth, do: throw(:depth_exceeded)
          {%{}, next_depth}
        end,
        object_push: fn key, val, {map, depth} ->
          if Map.has_key?(map, key), do: throw({:repeated_key, key})
          {Map.put(map, key, val), depth}
        end,
        object_finish: fn {map, _depth}, old_acc -> {map, old_acc} end,
        array_start: fn {_parent, depth} ->
          next_depth = depth + 1
          if next_depth > @max_depth, do: throw(:depth_exceeded)
          {[], next_depth}
        end,
        array_push: fn elem, {list, depth} -> {[elem | list], depth} end,
        array_finish: fn {list, _depth}, old_acc -> {:lists.reverse(list), old_acc} end,
        string: fn s ->
          if byte_size(s) > @max_string, do: throw(:string_too_long)
          s
        end,
        null: nil,
        integer: fn raw -> String.to_integer(raw) end,
        float: fn raw -> decode_float_raw(raw) end
      }

      try do
        case :json.decode(input, {nil, 0}, decoders) do
          {value, _acc, rest} ->
            if String.trim(rest) == "" do
              {:ok, value}
            else
              {:error, err("domain JSON is malformed")}
            end
        end
      catch
        :throw, :depth_exceeded ->
          {:error, err("domain exceeds maximum nesting depth")}

        :throw, :string_too_long ->
          {:error, err("domain string exceeds #{@max_string} bytes")}

        :throw, {:repeated_key, fallback_key} ->
          ptr = find_duplicate_key_pointer(input) || "/" <> escape_pointer(fallback_key)
          {:error, %{code: "invalid_domain", pointer: ptr, message: "#{ptr} stands there twice"}}

        _, _ ->
          {:error, err("domain JSON is malformed")}
      end
    end
  end

  def decode_any(_), do: {:error, err("domain JSON is malformed")}

  @doc "Applies an RFC 7386 JSON Merge Patch without mutating the base."
  @spec merge_patch(map() | nil, map() | nil) :: map()
  def merge_patch(base, nil) when is_map(base), do: base
  def merge_patch(nil, nil), do: %{}

  def merge_patch(base, patch) when is_map(patch) do
    base = if is_map(base) and not is_struct(base), do: base, else: %{}

    Enum.reduce(patch, base, fn
      {key, nil}, acc ->
        Map.delete(acc, key)

      {key, value}, acc when is_map(value) and not is_struct(value) ->
        existing =
          case Map.get(acc, key) do
            m when is_map(m) and not is_struct(m) -> m
            _ -> %{}
          end

        Map.put(acc, key, merge_patch(existing, value))

      {key, value}, acc ->
        Map.put(acc, key, value)
    end)
  end

  # ------------------------------------------------------------------ Numbers

  @doc "Returns true for integer, float, or exact JsonNumber wrapper."
  @spec json_number?(term()) :: boolean()
  def json_number?(v) when is_integer(v) or is_float(v), do: true
  def json_number?(%JsonNumber{}), do: true
  def json_number?(_), do: false

  @doc "Returns the raw numeric text for a JSON number."
  @spec number_raw(integer() | float() | JsonNumber.t()) :: String.t()
  def number_raw(v) when is_integer(v), do: Integer.to_string(v)
  def number_raw(v) when is_float(v), do: :erlang.float_to_binary(v, [:short])
  def number_raw(%JsonNumber{raw: raw}), do: raw

  @doc """
  Parses a number or numeric string into an exact reduced rational `{num, den}`
  with `den > 0`, or returns `nil` if invalid, too long (> 4096 chars), or
  exponent has > 3 significant digits.
  """
  @spec exact_rat(term()) :: {integer(), pos_integer()} | nil
  def exact_rat(v) when is_integer(v), do: {v, 1}
  def exact_rat(v) when is_float(v), do: exact_rat(:erlang.float_to_binary(v, [:short]))
  def exact_rat(%JsonNumber{raw: raw}), do: exact_rat(raw)

  def exact_rat(word) when is_binary(word) do
    if byte_size(word) > 4096 do
      nil
    else
      exp_too_big? =
        case Regex.run(@exponent_re, word) do
          [_, digits] when byte_size(digits) > 3 -> true
          _ -> false
        end

      if exp_too_big? do
        nil
      else
        case Regex.run(@number_parts_re, word) do
          [_, sign, whole, frac, exp_str] ->
            build_rat(sign, whole, frac, exp_str)

          [_, sign, whole, frac] ->
            build_rat(sign, whole, frac, "")

          [_, sign, whole] ->
            build_rat(sign, whole, "", "")

          _ ->
            nil
        end
      end
    end
  end

  def exact_rat(_), do: nil

  defp build_rat(sign, whole, frac, exp_str) do
    exp = if exp_str == "", do: 0, else: String.to_integer(exp_str)
    digits = whole <> frac
    total_exp = exp - byte_size(frac)
    int_val = String.to_integer(digits)
    signed_val = if sign == "-", do: -int_val, else: int_val

    {num, den} =
      cond do
        signed_val == 0 -> {0, 1}
        total_exp >= 0 -> {signed_val * pow10(total_exp), 1}
        true -> {signed_val, pow10(-total_exp)}
      end

    reduce_rat(num, den)
  end

  defp reduce_rat(0, _den), do: {0, 1}

  defp reduce_rat(num, den) do
    g = Integer.gcd(abs(num), den)
    {div(num, g), div(den, g)}
  end

  defp pow10(0), do: 1

  defp pow10(n) when n > 0 do
    half = pow10(div(n, 2))
    if rem(n, 2) == 0, do: half * half, else: half * half * 10
  end

  @doc "Compares two exact rationals, returning `:lt`, `:eq`, or `:gt`."
  @spec rat_compare({integer(), pos_integer()}, {integer(), pos_integer()}) :: :lt | :eq | :gt
  def rat_compare({n1, d1}, {n2, d2}) do
    lhs = n1 * d2
    rhs = n2 * d1

    cond do
      lhs < rhs -> :lt
      lhs > rhs -> :gt
      true -> :eq
    end
  end

  @doc "Formats a numeric string without an exponent when representable as a terminating decimal."
  @spec plainly(String.t()) :: String.t()
  def plainly(word) when is_binary(word) do
    if Regex.match?(@decimal_text_re, word) do
      word
    else
      case exact_rat(word) do
        nil ->
          word

        {0, 1} ->
          "0"

        {num, 1} ->
          Integer.to_string(num)

        {num, den} ->
          format_terminating_decimal(num, den, word)
      end
    end
  end

  defp format_terminating_decimal(num, den, fallback) do
    {c2, rem2} = factor_out(den, 2, 0)
    {c5, rem5} = factor_out(rem2, 5, 0)

    if rem5 != 1 do
      fallback
    else
      prec = max(c2, c5)
      scaled = abs(num) * div(pow10(prec), den)
      digits = Integer.to_string(scaled)
      sign = if num < 0, do: "-", else: ""

      padded =
        if byte_size(digits) <= prec do
          String.pad_leading(digits, prec + 1, "0")
        else
          digits
        end

      split_at = byte_size(padded) - prec
      whole = binary_part(padded, 0, split_at)
      frac = binary_part(padded, split_at, prec)
      sign <> whole <> "." <> frac
    end
  end

  defp factor_out(n, p, count) when rem(n, p) == 0, do: factor_out(div(n, p), p, count + 1)
  defp factor_out(n, _p, count), do: {count, n}

  defp decode_float_raw(raw) do
    case Float.parse(raw) do
      {f, ""} ->
        if exact_double_raw?(raw, f) do
          f
        else
          %JsonNumber{raw: raw}
        end

      _ ->
        %JsonNumber{raw: raw}
    end
  rescue
    _ -> %JsonNumber{raw: raw}
  end

  @doc """
  Reports whether a decoded JSON number is represented identically by its
  IEEE-754 double shortest decimal form (RFC 8785). Mirrors `doubles` in
  `selecto-protocol/internal/domainv3/check.go`.
  """
  @spec exact_double?(term()) :: boolean()
  def exact_double?(0), do: true

  def exact_double?(v) when is_integer(v) do
    try do
      double = :erlang.float(v)
      again = exact_rat(:erlang.float_to_binary(double, [:short]))
      again != nil and {v, 1} == again
    rescue
      ArgumentError -> false
    end
  end

  def exact_double?(v) when is_float(v), do: true

  def exact_double?(%JsonNumber{raw: raw}) do
    case Float.parse(raw) do
      {double, ""} -> exact_double_raw?(raw, double)
      _ -> false
    end
  rescue
    _ -> false
  end

  def exact_double?(_), do: false

  defp exact_double_raw?(raw, double) do
    digits = raw |> String.downcase() |> String.split("e", parts: 2) |> hd()

    cond do
      double == 0.0 and not Regex.match?(~r/[1-9]/, digits) ->
        true

      double == 0.0 ->
        false

      true ->
        written = exact_rat_for_double(raw)
        again = exact_rat(:erlang.float_to_binary(double, [:short]))
        written != nil and again != nil and written == again
    end
  end

  defp exact_rat_for_double(word) when is_binary(word) do
    case exact_rat(word) do
      nil ->
        # Allow a valid IEEE-754 double with a >3-digit exponent that cancels out
        # leading/trailing digits (e.g. 0.000...1e1000).
        if byte_size(word) <= 4096 do
          case Regex.run(@number_parts_re, word) do
            [_, sign, whole, frac, exp_str] ->
              exp = String.to_integer(exp_str)
              total_exp = exp - byte_size(frac)
              if abs(total_exp) <= 4500, do: build_rat(sign, whole, frac, exp_str), else: nil

            _ ->
              nil
          end
        else
          nil
        end

      rat ->
        rat
    end
  end

  @doc "JSON value equality (treats mathematically equal numbers as equal, e.g. `1` and `1.0`)."
  @spec json_equal?(term(), term()) :: boolean()
  def json_equal?(a, b) when is_boolean(a) or is_boolean(b), do: a === b
  def json_equal?(nil, nil), do: true
  def json_equal?(nil, _), do: false
  def json_equal?(_, nil), do: false

  def json_equal?(a, b) when is_list(a) and is_list(b) do
    length(a) == length(b) and Enum.zip_with(a, b, &json_equal?/2) |> Enum.all?()
  end

  def json_equal?(a, b)
      when is_map(a) and not is_struct(a) and is_map(b) and not is_struct(b) do
    map_size(a) == map_size(b) and
      Enum.all?(a, fn {k, v} -> Map.has_key?(b, k) and json_equal?(v, Map.get(b, k)) end)
  end

  def json_equal?(a, b) do
    cond do
      json_number?(a) and json_number?(b) ->
        case {exact_rat(a), exact_rat(b)} do
          {r1, r2} when not is_nil(r1) and not is_nil(r2) -> r1 == r2
          _ -> number_raw(a) == number_raw(b)
        end

      json_number?(a) or json_number?(b) ->
        false

      true ->
        a === b
    end
  end

  # ------------------------------------------------------------------ RFC 8785 JCS & Fingerprint

  @max_safe_jcs_int 9_007_199_254_740_992

  @doc "Returns the RFC 8785 canonical JSON representation of a JSON value."
  @spec jcs(term()) :: String.t()
  def jcs(value), do: value |> encode_jcs() |> IO.iodata_to_binary()

  @doc """
  Computes the Domain v3 fingerprint: lowercase hex SHA-256 of the RFC 8785
  canonical JSON serialization of the document without `annotations`.
  """
  @spec fingerprint(map()) :: String.t()
  def fingerprint(document) when is_map(document) do
    body = Map.delete(document, "annotations")
    :crypto.hash(:sha256, jcs(body)) |> Base.encode16(case: :lower)
  end

  defp encode_jcs(nil), do: "null"
  defp encode_jcs(true), do: "true"
  defp encode_jcs(false), do: "false"

  defp encode_jcs(v) when is_integer(v) do
    cond do
      abs(v) <= @max_safe_jcs_int ->
        Integer.to_string(v)

      exact_double?(v) ->
        jcs_float(:erlang.float(v))

      true ->
        raise ArgumentError, "integer #{v} is outside RFC 8785 safe range"
    end
  end

  defp encode_jcs(v) when is_float(v), do: jcs_float(v)

  defp encode_jcs(%JsonNumber{raw: raw}) do
    case Float.parse(raw) do
      {f, ""} -> jcs_float(f)
      _ -> raise ArgumentError, "number #{raw} is not representable in RFC 8785"
    end
  end

  defp encode_jcs(v) when is_binary(v), do: jcs_string(v)

  defp encode_jcs(v) when is_list(v) do
    ["[", v |> Enum.map(&encode_jcs/1) |> Enum.intersperse(","), "]"]
  end

  defp encode_jcs(v) when is_map(v) and not is_struct(v) do
    members =
      v
      |> Enum.map(fn {k, m} -> {k, m} end)
      |> Enum.sort_by(fn {k, _m} -> :unicode.characters_to_binary(k, :utf8, {:utf16, :big}) end)
      |> Enum.map(fn {k, m} -> [jcs_string(k), ":", encode_jcs(m)] end)
      |> Enum.intersperse(",")

    ["{", members, "}"]
  end

  defp encode_jcs(other), do: raise(ArgumentError, "not a JSON value: #{inspect(other)}")

  defp jcs_float(v) when v == 0, do: "0"

  defp jcs_float(v) do
    {digits, n} = shortest_digits(abs(v))
    sign = if v < 0, do: "-", else: ""
    k = byte_size(digits)

    cond do
      k <= n and n <= 21 ->
        sign <> digits <> String.duplicate("0", n - k)

      0 < n and n <= 21 ->
        sign <> binary_part(digits, 0, n) <> "." <> binary_part(digits, n, k - n)

      -6 < n and n <= 0 ->
        sign <> "0." <> String.duplicate("0", -n) <> digits

      true ->
        exp = n - 1
        exp_sign = if exp >= 0, do: "+", else: "-"
        exp_str = Integer.to_string(abs(exp))

        mantissa =
          if k == 1,
            do: digits,
            else: binary_part(digits, 0, 1) <> "." <> binary_part(digits, 1, k - 1)

        sign <> mantissa <> "e" <> exp_sign <> exp_str
    end
  end

  defp shortest_digits(v) do
    text = :erlang.float_to_binary(v, [:short])

    {mantissa, exponent} =
      case String.split(text, ["e", "E"]) do
        [m, e] -> {m, String.to_integer(e)}
        [m] -> {m, 0}
      end

    {whole, fraction} =
      case String.split(mantissa, ".") do
        [w, f] -> {w, f}
        [w] -> {w, ""}
      end

    all = whole <> fraction
    trimmed = String.trim_leading(all, "0")
    point = byte_size(whole) + exponent - (byte_size(all) - byte_size(trimmed))

    digits =
      case String.trim_trailing(trimmed, "0") do
        "" -> "0"
        d -> d
      end

    {digits, point}
  end

  defp jcs_string(value) do
    escaped =
      for <<byte <- value>>, into: "" do
        case byte do
          ?" ->
            "\\\""

          ?\\ ->
            "\\\\"

          ?\b ->
            "\\b"

          ?\f ->
            "\\f"

          ?\n ->
            "\\n"

          ?\r ->
            "\\r"

          ?\t ->
            "\\t"

          b when b < 0x20 ->
            "\\u00" <>
              (b |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0"))

          b ->
            <<b::8>>
        end
      end

    "\"" <> escaped <> "\""
  end

  # ------------------------------------------------------------------ Tree Validation

  defp check_tree(value) do
    try do
      _ = walk_tree(value, 0, 0)
      :ok
    catch
      :throw, {:tree_error, msg} -> {:error, err(msg)}
    end
  end

  defp walk_tree(_val, depth, _bytes) when depth > @max_depth do
    throw({:tree_error, "domain exceeds maximum nesting depth"})
  end

  defp walk_tree(nil, _depth, bytes), do: check_bytes(bytes + 4)
  defp walk_tree(true, _depth, bytes), do: check_bytes(bytes + 4)
  defp walk_tree(false, _depth, bytes), do: check_bytes(bytes + 5)

  defp walk_tree(s, _depth, bytes) when is_binary(s) do
    if byte_size(s) > @max_string,
      do: throw({:tree_error, "domain string exceeds #{@max_string} bytes"})

    check_bytes(bytes + byte_size(s) + 2)
  end

  defp walk_tree(n, _depth, bytes) when is_integer(n) or is_float(n) do
    check_bytes(bytes + byte_size(number_raw(n)))
  end

  defp walk_tree(%JsonNumber{raw: raw}, _depth, bytes) do
    check_bytes(bytes + byte_size(raw))
  end

  defp walk_tree(list, depth, bytes) when is_list(list) do
    bytes = check_bytes(bytes + 2)

    Enum.reduce(list, bytes, fn elem, acc ->
      walk_tree(elem, depth + 1, acc + 1)
    end)
  end

  defp walk_tree(map, depth, bytes) when is_map(map) and not is_struct(map) do
    bytes = check_bytes(bytes + 2)

    Enum.reduce(map, bytes, fn {k, v}, acc ->
      unless is_binary(k), do: throw({:tree_error, "domain object keys must be strings"})

      if byte_size(k) > @max_string,
        do: throw({:tree_error, "domain object key exceeds #{@max_string} bytes"})

      walk_tree(v, depth + 1, check_bytes(acc + byte_size(k) + 4))
    end)
  end

  defp walk_tree(_other, _depth, _bytes) do
    throw({:tree_error, "domain must contain plain JSON values only"})
  end

  defp check_bytes(bytes) when bytes > @max_bytes do
    throw({:tree_error, "domain exceeds #{@max_bytes} bytes"})
  end

  defp check_bytes(bytes), do: bytes

  # ------------------------------------------------------------------ Exact Duplicate Key Pointer Scanner
  # Invoked only after `:json.decode/3` has already detected a duplicate key.

  defp find_duplicate_key_pointer(bin) do
    case scan_value(skip_ws(bin), "") do
      {:dup, ptr} -> ptr
      _ -> nil
    end
  end

  defp skip_ws(<<c, rest::binary>>) when c in [?\s, ?\t, ?\r, ?\n], do: skip_ws(rest)
  defp skip_ws(rest), do: rest

  defp scan_value(<<"{", rest::binary>>, ptr) do
    scan_object(skip_ws(rest), ptr, MapSet.new([], & &1))
  end

  defp scan_value(<<"[", rest::binary>>, ptr) do
    scan_array(skip_ws(rest), ptr, 0)
  end

  defp scan_value(<<"\"", _::binary>> = bin, _ptr) do
    case scan_string(bin) do
      {:ok, _str, rest} -> {:ok, rest}
      :error -> :error
    end
  end

  defp scan_value(bin, _ptr) do
    case Regex.run(
           ~r/\A(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)/,
           bin
         ) do
      [match] -> {:ok, binary_part(bin, byte_size(match), byte_size(bin) - byte_size(match))}
      _ -> :error
    end
  end

  defp scan_object(<<"}", rest::binary>>, _ptr, _seen), do: {:ok, rest}

  defp scan_object(<<"\"", _::binary>> = bin, ptr, seen) do
    with {:ok, raw_key, rest} <- scan_string(bin),
         key <- decode_json_string(raw_key),
         next_ptr <- ptr <> "/" <> escape_pointer(key) do
      if MapSet.member?(seen, key) do
        {:dup, next_ptr}
      else
        case skip_ws(rest) do
          <<":", after_colon::binary>> ->
            case scan_value(skip_ws(after_colon), next_ptr) do
              {:dup, dup_ptr} ->
                {:dup, dup_ptr}

              {:ok, after_val} ->
                case skip_ws(after_val) do
                  <<",", after_comma::binary>> ->
                    scan_object(skip_ws(after_comma), ptr, MapSet.put(seen, key))

                  <<"}", after_close::binary>> ->
                    {:ok, after_close}

                  _ ->
                    :error
                end

              :error ->
                :error
            end

          _ ->
            :error
        end
      end
    end
  end

  defp scan_object(_, _, _), do: :error

  defp scan_array(<<"]", rest::binary>>, _ptr, _idx), do: {:ok, rest}

  defp scan_array(bin, ptr, idx) do
    case scan_value(bin, "#{ptr}/#{idx}") do
      {:dup, dup_ptr} ->
        {:dup, dup_ptr}

      {:ok, after_val} ->
        case skip_ws(after_val) do
          <<",", after_comma::binary>> -> scan_array(skip_ws(after_comma), ptr, idx + 1)
          <<"]", after_close::binary>> -> {:ok, after_close}
          _ -> :error
        end

      :error ->
        :error
    end
  end

  defp scan_string(<<"\"", rest::binary>> = full) do
    case scan_string_end(rest, 1) do
      {:ok, len} ->
        {:ok, binary_part(full, 0, len), binary_part(full, len, byte_size(full) - len)}

      :error ->
        :error
    end
  end

  defp scan_string_end(<<"\"", _rest::binary>>, pos), do: {:ok, pos + 1}
  defp scan_string_end(<<"\\", _, rest::binary>>, pos), do: scan_string_end(rest, pos + 2)
  defp scan_string_end(<<_, rest::binary>>, pos), do: scan_string_end(rest, pos + 1)
  defp scan_string_end(<<>>, _pos), do: :error

  defp decode_json_string(raw) do
    if String.contains?(raw, "\\") do
      :json.decode(raw)
    else
      binary_part(raw, 1, byte_size(raw) - 2)
    end
  end

  defp err(message), do: %{code: "invalid_domain", pointer: "", message: message}
end
