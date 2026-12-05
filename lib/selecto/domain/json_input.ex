defmodule Selecto.Domain.JsonInput do
  @moduledoc false
  @max_bytes 16_777_216
  @max_depth 64
  @max_string 65_536

  # Bound text before decoding and walk parsed values before any copying,
  # canonicalization or semantic validation. BEAM terms cannot contain cycles.
  def read(input) do
    try do
      {value, measure?} = decode(input)
      walk(value, [], 0, 0, measure?)
      unless is_map(value) and not is_struct(value), do: refuse(:invalid_domain, [])
      {:ok, value}
    catch
      {:json_input, code, path} -> {:error, [%{code: code, path: path}]}
      :json_decode_error -> {:error, [%{code: :invalid_domain, path: [], reason: :invalid_json}]}
    end
  end

  defp decode(text) when is_binary(text) do
    if byte_size(text) > @max_bytes, do: refuse(:domain_input_too_large, [])
    unless String.valid?(text), do: throw(:json_decode_error)
    # Jason's parser is iterative. The bounded byte input is decoded before
    # the depth walk; a lexical depth scan prevents deeply nested allocation.
    scan(text, 0, false, false)

    case Jason.decode(text) do
      {:ok, value} -> {value, false}
      {:error, _} -> throw(:json_decode_error)
    end
  end

  defp decode(value), do: {value, true}

  defp scan(<<>>, _depth, _quoted, _escape), do: :ok
  defp scan(<<_c, rest::binary>>, depth, true, true), do: scan(rest, depth, true, false)
  defp scan(<<?\\, rest::binary>>, depth, true, false), do: scan(rest, depth, true, true)
  defp scan(<<?", rest::binary>>, depth, quoted, false), do: scan(rest, depth, not quoted, false)

  defp scan(<<c, rest::binary>>, depth, false, false) when c in [?{, ?[] do
    if depth > @max_depth, do: refuse(:domain_input_too_deep, [])
    scan(rest, depth + 1, false, false)
  end

  defp scan(<<c, rest::binary>>, depth, false, false) when c in [?}, ?]],
    do: scan(rest, depth - 1, false, false)

  defp scan(<<_c, rest::binary>>, depth, quoted, escape), do: scan(rest, depth, quoted, escape)

  defp walk(_value, _path, depth, _bytes, _measure?) when depth > @max_depth,
    do: refuse(:domain_input_too_deep, [])

  defp walk(value, path, depth, bytes, measure?) when is_map(value) and not is_struct(value) do
    bytes = add(bytes, 2 + max(0, map_size(value) - 1), measure?)

    Enum.reduce(value, bytes, fn {key, child}, count ->
      unless is_binary(key) and String.valid?(key), do: refuse(:invalid_domain, path)
      string(key)
      count = add(count, byte_size(Jason.encode!(key)) + 1, measure?)
      walk(child, path ++ [key], depth + 1, count, measure?)
    end)
  end

  defp walk(value, path, depth, bytes, measure?) when is_list(value) do
    bytes = add(bytes, 2 + max(0, length(value) - 1), measure?)

    value
    |> Enum.with_index()
    |> Enum.reduce(bytes, fn {child, index}, count ->
      walk(child, path ++ [index], depth + 1, count, measure?)
    end)
  end

  defp walk(value, path, _depth, bytes, measure?) do
    unless is_binary(value) or is_number(value) or value in [nil, true, false],
      do: refuse(:invalid_domain, path)

    if is_binary(value), do: string(value)
    add(bytes, if(measure?, do: byte_size(Jason.encode!(value)), else: 0), measure?)
  end

  defp string(value) do
    unless String.valid?(value), do: refuse(:invalid_domain, [])
    if byte_size(value) > @max_string, do: refuse(:domain_string_too_long, [])
  end

  defp add(bytes, _count, false), do: bytes

  defp add(bytes, count, true) do
    if bytes + count > @max_bytes, do: refuse(:domain_input_too_large, [])
    bytes + count
  end

  defp refuse(code, path), do: throw({:json_input, code, path})
end
