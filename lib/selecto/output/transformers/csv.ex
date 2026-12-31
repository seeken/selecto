defmodule Selecto.Output.Transformers.CSV do
  @moduledoc """
  CSV transformer for Selecto query results.

  Converts query results to CSV format using direct single-pass iodata encoding
  with configurable options:
  - Headers: Include/exclude column headers
  - Delimiter: Custom field separators (comma, tab, semicolon, etc.)
  - Quoting: Proper escaping for special characters
  - Null handling: Custom null value representation
  - Formula guard: Optional spreadsheet formula neutralization
  - Streaming: 64 KiB iodata chunked streaming and line-by-line streaming

  ## Options

  - `:headers` - Include headers (default: true)
  - `:delimiter` - Field separator (default: ",")
  - `:quote_char` - Quote character (default: "\"")
  - `:null_value` - Null representation (default: "")
  - `:force_quotes` - Quote all fields (default: false)
  - `:formula_guard` - Prefix spreadsheet formula-leading strings with `'` (default: false)
  - `:line_ending` - Line ending style (default: "\\n")
  - `:chunk_bytes` - Target chunk size in bytes for `stream_chunks/4` (default: 65_536)

  ## Examples

      iex> Selecto.Output.Transformers.CSV.transform(
      ...>   [["Alice", 25], ["Bob", 30]],
      ...>   ["name", "age"],
      ...>   ["name", "age"]
      ...> )
      {:ok, "name,age\\nAlice,25\\nBob,30\\n"}

      iex> Selecto.Output.Transformers.CSV.transform(
      ...>   [["John, Jr.", nil]],
      ...>   ["full_name", "age"],
      ...>   ["full_name", "age"],
      ...>   delimiter: ";", null_value: "N/A"
      ...> )
      {:ok, "full_name;age\\n\\"John, Jr.\\";N/A\\n"}
  """

  alias Selecto.Error
  alias Selecto.Output.TypeCoercion

  @default_chunk_bytes 65_536
  @default_options [
    headers: true,
    delimiter: ",",
    quote_char: "\"",
    null_value: "",
    force_quotes: false,
    formula_guard: false,
    line_ending: "\n",
    chunk_bytes: @default_chunk_bytes
  ]

  @doc """
  Transform query results to CSV format.

  Returns the complete CSV as a string with optional headers and properly escaped values.
  """
  def transform(rows, columns, aliases, opts \\ []) do
    opts = Keyword.merge(@default_options, opts)

    case validate_options(opts, columns) do
      :ok ->
        plan = build_plan(columns, aliases, opts)
        csv_content = build_csv_binary(rows, plan)
        {:ok, csv_content}

      {:error, error} ->
        {:error, error}
    end
  rescue
    error ->
      {:error,
       Error.transformation_error(
         "CSV transformation failed: #{Exception.message(error)}",
         %{rows: if(is_list(rows), do: length(rows), else: 0), columns: length(columns)}
       )}
  end

  @doc """
  Transform query results to CSV format with streaming support.

  Returns a stream that yields CSV lines (including header if configured).
  Efficient for large datasets as it processes rows one at a time via iodata.
  """
  def stream_transform(rows, columns, aliases, opts \\ []) do
    opts = Keyword.merge(@default_options, opts)

    case validate_options(opts, columns) do
      :ok ->
        plan = build_plan(columns, aliases, opts)
        csv_stream = build_csv_stream(rows, plan)
        {:ok, csv_stream}

      {:error, error} ->
        {:error, error}
    end
  rescue
    error ->
      {:error,
       Error.transformation_error(
         "CSV stream transformation failed: #{Exception.message(error)}",
         %{columns: length(columns)}
       )}
  end

  @doc """
  Transform query results into a lazy stream of ~64 KiB binary chunks using
  direct single-pass iodata encoding.

  When `:headers` is `true`, the header line is emitted immediately as the
  first chunk without touching any data row.
  """
  def stream_chunks(rows, columns, aliases, opts \\ []) do
    opts = Keyword.merge(@default_options, opts)

    case validate_options(opts, columns) do
      :ok ->
        plan = build_plan(columns, aliases, opts)
        {:ok, build_chunked_stream(rows, plan)}

      {:error, error} ->
        {:error, error}
    end
  rescue
    error ->
      {:error,
       Error.transformation_error(
         "CSV chunked stream transformation failed: #{Exception.message(error)}",
         %{columns: length(columns)}
       )}
  end

  defp build_plan(columns, aliases, opts) do
    headers = resolve_header_names(columns, aliases)
    delimiter = opts[:delimiter]
    quote_char = opts[:quote_char]
    <<delim_byte>> = delimiter
    <<quote_byte>> = quote_char
    col_types = extract_column_types(columns)

    %{
      headers: headers,
      col_count: length(columns),
      col_types: col_types,
      coerce?: Enum.any?(col_types, &(not is_nil(&1))),
      headers?: opts[:headers],
      delimiter: delimiter,
      delim_byte: delim_byte,
      quote_char: quote_char,
      quote_byte: quote_byte,
      doubled_quote: quote_char <> quote_char,
      null_value: opts[:null_value],
      force_quotes: opts[:force_quotes],
      formula_guard: opts[:formula_guard],
      line_ending: opts[:line_ending],
      chunk_bytes: opts[:chunk_bytes]
    }
  end

  defp extract_column_types(columns) do
    Enum.map(columns, fn
      col when is_map(col) -> Map.get(col, :type) || Map.get(col, "type")
      _ -> nil
    end)
  end

  # Single-pass iodata CSV assembly (zero per-row String joins or full-table copies)
  defp build_csv_binary(rows, plan) do
    header_io =
      if plan.headers? do
        [encode_row_iodata(plan.headers, plan), plan.line_ending]
      else
        []
      end

    body_io = encode_rows_iodata(rows, plan)

    case {header_io, body_io} do
      {[], []} -> ""
      {[], body} -> IO.iodata_to_binary(body)
      {hdr, body} -> IO.iodata_to_binary([hdr | body])
    end
  end

  defp encode_rows_iodata([], _plan), do: []

  defp encode_rows_iodata([row | rest], plan) do
    cells = prepare_row_strict!(row, plan)
    [encode_row_iodata(cells, plan), plan.line_ending | encode_rows_iodata(rest, plan)]
  end

  defp build_csv_stream(rows, plan) do
    header_stream =
      if plan.headers? do
        [IO.iodata_to_binary([encode_row_iodata(plan.headers, plan), plan.line_ending])]
      else
        []
      end

    row_stream =
      Stream.map(rows, fn row ->
        cells = prepare_row_streaming(row, plan)
        IO.iodata_to_binary([encode_row_iodata(cells, plan), plan.line_ending])
      end)

    Stream.concat(header_stream, row_stream)
  end

  defp build_chunked_stream(rows, plan) do
    Stream.resource(
      fn -> {:header, rows} end,
      fn
        {:header, rest} ->
          if plan.headers? do
            header =
              IO.iodata_to_binary([encode_row_iodata(plan.headers, plan), plan.line_ending])

            {[header], {:rows, rest}}
          else
            emit_next_chunk(rest, plan)
          end

        {:rows, []} ->
          {:halt, :done}

        {:rows, rest} ->
          emit_next_chunk(rest, plan)
      end,
      fn _ -> :ok end
    )
  end

  defp emit_next_chunk([], _plan), do: {:halt, :done}

  defp emit_next_chunk(rows, plan) when is_list(rows) do
    {chunk_io, rest} = collect_chunk_list(rows, plan, plan.chunk_bytes, 0, [])

    case chunk_io do
      [] -> {:halt, :done}
      io -> {[IO.iodata_to_binary(io)], {:rows, rest}}
    end
  end

  defp emit_next_chunk(enum, plan) do
    chunks =
      enum
      |> Stream.chunk_while(
        {[], 0},
        fn row, {acc, size} ->
          cells = prepare_row_streaming(row, plan)
          line_io = [encode_row_iodata(cells, plan), plan.line_ending]
          next_size = size + IO.iodata_length(line_io)
          next_acc = [line_io | acc]

          if next_size >= plan.chunk_bytes do
            {:cont, IO.iodata_to_binary(:lists.reverse(next_acc)), {[], 0}}
          else
            {:cont, {next_acc, next_size}}
          end
        end,
        fn
          {[], 0} -> {:cont, {[], 0}}
          {acc, _size} -> {:cont, IO.iodata_to_binary(:lists.reverse(acc)), {[], 0}}
        end
      )
      |> Enum.to_list()

    {chunks, {:rows, []}}
  end

  defp collect_chunk_list([], _plan, _limit, _bytes, acc), do: {:lists.reverse(acc), []}

  defp collect_chunk_list(rest, _plan, limit, bytes, acc) when bytes >= limit do
    {:lists.reverse(acc), rest}
  end

  defp collect_chunk_list([row | rest], plan, limit, bytes, acc) do
    cells = prepare_row_streaming(row, plan)
    line_io = [encode_row_iodata(cells, plan), plan.line_ending]
    next_bytes = bytes + IO.iodata_length(line_io)
    collect_chunk_list(rest, plan, limit, next_bytes, [line_io | acc])
  end

  defp prepare_row_strict!(row, %{col_count: col_count, coerce?: false}) when is_list(row) do
    if length(row) == col_count do
      row
    else
      raise RuntimeError,
        message: "Row length #{length(row)} does not match columns length #{col_count}"
    end
  end

  defp prepare_row_strict!(row, %{col_count: col_count, col_types: col_types})
       when is_list(row) do
    if length(row) == col_count do
      coerce_cells(row, col_types)
    else
      raise RuntimeError,
        message: "Row length #{length(row)} does not match columns length #{col_count}"
    end
  end

  defp prepare_row_strict!(row, %{col_count: col_count}) do
    raise RuntimeError,
      message: "Row #{inspect(row)} does not match columns length #{col_count}"
  end

  defp prepare_row_streaming(row, %{col_count: col_count, coerce?: false}) when is_list(row) do
    if length(row) == col_count, do: row, else: Enum.map(row, &safe_to_string/1)
  end

  defp prepare_row_streaming(row, %{col_count: col_count, col_types: col_types})
       when is_list(row) do
    if length(row) == col_count do
      try do
        coerce_cells(row, col_types)
      rescue
        _ -> Enum.map(row, &safe_to_string/1)
      end
    else
      Enum.map(row, &safe_to_string/1)
    end
  end

  defp prepare_row_streaming(row, _plan), do: Enum.map(List.wrap(row), &safe_to_string/1)

  defp coerce_cells([], []), do: []

  defp coerce_cells([val | vr], [nil | tr]) do
    [TypeCoercion.coerce_value(val, nil, :safe, %{}) | coerce_cells(vr, tr)]
  end

  defp coerce_cells([val | vr], [type | tr]) do
    [TypeCoercion.coerce_value(val, type, :safe, %{}) | coerce_cells(vr, tr)]
  end

  defp encode_row_iodata([], _plan), do: []
  defp encode_row_iodata([cell], plan), do: encode_cell_iodata(cell, plan)

  defp encode_row_iodata([cell | rest], plan) do
    [encode_cell_iodata(cell, plan), plan.delim_byte | encode_row_iodata(rest, plan)]
  end

  defp encode_cell_iodata(nil, plan), do: plan.null_value

  defp encode_cell_iodata(value, %{force_quotes: false, formula_guard: false})
       when is_integer(value) do
    Integer.to_string(value)
  end

  defp encode_cell_iodata(value, %{force_quotes: false, formula_guard: true})
       when is_integer(value) do
    if value < 0, do: [?', Integer.to_string(value)], else: Integer.to_string(value)
  end

  defp encode_cell_iodata(true, %{force_quotes: false}), do: "true"
  defp encode_cell_iodata(false, %{force_quotes: false}), do: "false"

  defp encode_cell_iodata(value, plan) when is_binary(value) do
    encode_binary_cell(value, plan)
  end

  # Direct single-pass JSON-to-CSV-quoted iodata for maps (non-structs) and lists:
  # avoids intermediate Jason.encode! + String.replace("\"", "\"\"") double-pass.
  defp encode_cell_iodata(value, %{quote_byte: ?"} = plan)
       when is_map(value) and not is_struct(value) do
    if map_size(value) == 0 do
      if plan.force_quotes, do: "\"{}\"", else: "{}"
    else
      case encode_json_csv_value(value) do
        {:ok, json_io} -> [?", json_io, ?"]
        :fallback -> encode_binary_cell(inspect(value), plan)
      end
    end
  end

  defp encode_cell_iodata([], %{force_quotes: false}), do: "[]"
  defp encode_cell_iodata([], %{quote_byte: ?"}), do: "\"[]\""

  defp encode_cell_iodata([_ | _] = value, %{quote_byte: ?", delim_byte: ?,} = plan) do
    case value do
      [single] when is_integer(single) or is_boolean(single) or is_nil(single) ->
        raw = [?[, encode_json_plain_scalar(single), ?]]
        if plan.force_quotes, do: [?", raw, ?"], else: raw

      _ ->
        case encode_json_csv_value(value) do
          {:ok, json_io} -> [?", json_io, ?"]
          :fallback -> encode_binary_cell(inspect(value), plan)
        end
    end
  end

  defp encode_cell_iodata(value, plan) when is_map(value) and not is_struct(value) do
    text =
      case Jason.encode(value) do
        {:ok, json_string} -> json_string
        {:error, _reason} -> inspect(value)
      end

    encode_binary_cell(text, plan)
  end

  defp encode_cell_iodata(value, plan) when is_list(value) do
    text =
      case Jason.encode(value) do
        {:ok, json_string} -> json_string
        {:error, _reason} -> inspect(value)
      end

    encode_binary_cell(text, plan)
  end

  defp encode_cell_iodata(value, plan) do
    encode_binary_cell(to_string(value), plan)
  end

  defp encode_binary_cell("", %{force_quotes: true, quote_char: q}), do: [q, q]
  defp encode_binary_cell("", _plan), do: ""

  defp encode_binary_cell(text, plan) do
    prefix? = plan.formula_guard and needs_formula_prefix?(text)

    if plan.force_quotes do
      escaped = escape_quote_bytes(text, plan.quote_byte, plan.doubled_quote, text, 0, 0)

      if prefix?,
        do: [plan.quote_byte, ?', escaped, plan.quote_byte],
        else: [plan.quote_byte, escaped, plan.quote_byte]
    else
      case scan_csv_bytes(text, plan.delim_byte, plan.quote_byte) do
        :plain ->
          if prefix?, do: [?', text], else: text

        :quote_only ->
          if prefix?,
            do: [plan.quote_byte, ?', text, plan.quote_byte],
            else: [plan.quote_byte, text, plan.quote_byte]

        :escape_and_quote ->
          escaped = escape_quote_bytes(text, plan.quote_byte, plan.doubled_quote, text, 0, 0)

          if prefix?,
            do: [plan.quote_byte, ?', escaped, plan.quote_byte],
            else: [plan.quote_byte, escaped, plan.quote_byte]
      end
    end
  end

  # Single-pass byte scanner matching delimiter, quote, CR, LF, comma
  defp scan_csv_bytes(<<b, _rest::binary>>, _delim, q) when b == q, do: :escape_and_quote

  defp scan_csv_bytes(<<b, rest::binary>>, delim, q)
       when b == delim or b == ?, or b == ?\r or b == ?\n do
    scan_for_quote(rest, q)
  end

  defp scan_csv_bytes(<<_, rest::binary>>, delim, q), do: scan_csv_bytes(rest, delim, q)
  defp scan_csv_bytes(<<>>, _delim, _q), do: :plain

  defp scan_for_quote(<<b, _rest::binary>>, q) when b == q, do: :escape_and_quote
  defp scan_for_quote(<<_, rest::binary>>, q), do: scan_for_quote(rest, q)
  defp scan_for_quote(<<>>, _q), do: :quote_only

  defp escape_quote_bytes(<<b, rest::binary>>, q, dq, orig, skip, 0) when b == q do
    [dq | escape_quote_bytes(rest, q, dq, orig, skip + 1, 0)]
  end

  defp escape_quote_bytes(<<b, rest::binary>>, q, dq, orig, skip, len) when b == q do
    [binary_part(orig, skip, len), dq | escape_quote_bytes(rest, q, dq, orig, skip + len + 1, 0)]
  end

  defp escape_quote_bytes(<<_, rest::binary>>, q, dq, orig, skip, len) do
    escape_quote_bytes(rest, q, dq, orig, skip, len + 1)
  end

  defp escape_quote_bytes(<<>>, _q, _dq, _orig, _skip, 0), do: []
  defp escape_quote_bytes(<<>>, _q, _dq, orig, skip, len), do: binary_part(orig, skip, len)

  # 1-byte fast path rejecting normal printable ASCII in 1 clause
  defp needs_formula_prefix?(<<b, _::binary>>)
       when b in [?\t, ?\r, ?\n, ?=, ?+, ?-, ?@],
       do: true

  defp needs_formula_prefix?(<<b, _::binary>>) when b > 0x20 and b < 0x80, do: false

  defp needs_formula_prefix?(text) do
    case String.trim_leading(text) do
      <<b, _::binary>> when b in [?=, ?+, ?-, ?@] -> true
      _ -> false
    end
  end

  # Direct single-pass JSON-to-CSV-quoted iodata encoder (doubles `"` inline as `""`)
  defp encode_json_plain_scalar(nil), do: "null"
  defp encode_json_plain_scalar(true), do: "true"
  defp encode_json_plain_scalar(false), do: "false"
  defp encode_json_plain_scalar(v) when is_integer(v), do: Integer.to_string(v)

  defp encode_json_csv_value(nil), do: {:ok, "null"}
  defp encode_json_csv_value(true), do: {:ok, "true"}
  defp encode_json_csv_value(false), do: {:ok, "false"}
  defp encode_json_csv_value(v) when is_integer(v), do: {:ok, Integer.to_string(v)}

  defp encode_json_csv_value(v) when is_float(v),
    do: {:ok, :erlang.float_to_binary(v, [:compact])}

  defp encode_json_csv_value(v) when is_binary(v) do
    if String.valid?(v) do
      {:ok, [~s|""|, escape_json_csv_string(v, v, 0, 0), ~s|""|]}
    else
      :fallback
    end
  end

  defp encode_json_csv_value([]), do: {:ok, "[]"}

  defp encode_json_csv_value(list) when is_list(list) do
    case encode_json_csv_list(list, []) do
      {:ok, items} -> {:ok, [?[, items, ?]]}
      :fallback -> :fallback
    end
  end

  defp encode_json_csv_value(map) when is_map(map) and not is_struct(map) do
    if map_size(map) == 0 do
      {:ok, "{}"}
    else
      entries =
        map
        |> Map.to_list()
        |> Enum.map(fn
          {k, v} when is_binary(k) -> {k, v}
          {k, v} when is_atom(k) -> {Atom.to_string(k), v}
          {k, v} -> {to_string(k), v}
        end)
        |> Enum.sort_by(&elem(&1, 0))

      case encode_json_csv_entries(entries, []) do
        {:ok, body} -> {:ok, [?{, body, ?}]}
        :fallback -> :fallback
      end
    end
  end

  defp encode_json_csv_value(_other), do: :fallback

  defp encode_json_csv_list([], acc), do: {:ok, :lists.reverse(acc)}

  defp encode_json_csv_list([h | t], acc) do
    case encode_json_csv_value(h) do
      {:ok, io} ->
        next = if acc == [], do: [io], else: [io, ?, | acc]
        encode_json_csv_list(t, next)

      :fallback ->
        :fallback
    end
  end

  defp encode_json_csv_entries([], acc), do: {:ok, :lists.reverse(acc)}

  defp encode_json_csv_entries([{k, v} | rest], acc) do
    if String.valid?(k) do
      case encode_json_csv_value(v) do
        {:ok, val_io} ->
          entry_io = [~s|""|, escape_json_csv_string(k, k, 0, 0), ~s|"":|, val_io]
          next = if acc == [], do: [entry_io], else: [entry_io, ?, | acc]
          encode_json_csv_entries(rest, next)

        :fallback ->
          :fallback
      end
    else
      :fallback
    end
  end

  defp escape_json_csv_string(<<b, rest::binary>>, orig, skip, len)
       when b >= 0x20 and b != ?" and b != ?\\ do
    escape_json_csv_string(rest, orig, skip, len + 1)
  end

  defp escape_json_csv_string(<<b, rest::binary>>, orig, skip, len) do
    esc =
      case b do
        ?" -> ~s|\\""|
        ?\\ -> ~s|\\\\|
        ?\b -> ~s|\\b|
        ?\t -> ~s|\\t|
        ?\n -> ~s|\\n|
        ?\f -> ~s|\\f|
        ?\r -> ~s|\\r|
        ctrl -> ["\\u00", hex_byte(ctrl)]
      end

    if len == 0 do
      [esc | escape_json_csv_string(rest, orig, skip + 1, 0)]
    else
      [
        binary_part(orig, skip, len),
        esc | escape_json_csv_string(rest, orig, skip + len + 1, 0)
      ]
    end
  end

  defp escape_json_csv_string(<<>>, _orig, _skip, 0), do: []
  defp escape_json_csv_string(<<>>, orig, skip, len), do: binary_part(orig, skip, len)

  defp hex_byte(b) do
    <<hi::4, lo::4>> = <<b>>
    <<hex_digit(hi), hex_digit(lo)>>
  end

  defp hex_digit(d) when d < 10, do: ?0 + d
  defp hex_digit(d), do: ?a + d - 10

  # Safe string conversion for streaming
  defp safe_to_string(value) when is_nil(value), do: nil
  defp safe_to_string(value) when is_binary(value), do: value
  defp safe_to_string(value), do: inspect(value)

  defp resolve_header_names(columns, aliases) do
    columns
    |> Enum.with_index()
    |> Enum.map(fn {column, idx} ->
      resolve_display_name(column, aliases, idx) |> to_string()
    end)
  end

  defp resolve_display_name(column, aliases, _idx) when is_map(aliases) do
    Map.get(aliases, column, column)
  end

  defp resolve_display_name(column, aliases, idx) when is_list(aliases) do
    case Enum.at(aliases, idx) do
      nil ->
        column

      alias_name when is_binary(alias_name) ->
        if looks_like_uuid?(alias_name), do: column, else: alias_name

      alias_name ->
        alias_name
    end
  end

  defp resolve_display_name(column, _aliases, _idx), do: column

  defp looks_like_uuid?(value) when is_binary(value) do
    Regex.match?(
      ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i,
      value
    )
  end

  # Validate transformation options
  defp validate_options(opts, columns) do
    cond do
      not is_boolean(opts[:headers]) ->
        {:error,
         Error.transformation_error("headers option must be a boolean", %{
           columns: length(columns)
         })}

      not is_binary(opts[:delimiter]) or String.length(opts[:delimiter]) != 1 ->
        {:error,
         Error.transformation_error("delimiter must be a single character string", %{
           columns: length(columns)
         })}

      not is_binary(opts[:quote_char]) or String.length(opts[:quote_char]) != 1 ->
        {:error,
         Error.transformation_error("quote_char must be a single character string", %{
           columns: length(columns)
         })}

      not is_binary(opts[:null_value]) ->
        {:error,
         Error.transformation_error("null_value must be a string", %{columns: length(columns)})}

      not is_boolean(opts[:force_quotes]) ->
        {:error,
         Error.transformation_error("force_quotes option must be a boolean", %{
           columns: length(columns)
         })}

      not is_boolean(opts[:formula_guard]) ->
        {:error,
         Error.transformation_error("formula_guard option must be a boolean", %{
           columns: length(columns)
         })}

      not is_binary(opts[:line_ending]) ->
        {:error,
         Error.transformation_error("line_ending must be a string", %{columns: length(columns)})}

      not (is_integer(opts[:chunk_bytes]) and opts[:chunk_bytes] > 0) ->
        {:error,
         Error.transformation_error("chunk_bytes must be a positive integer", %{
           columns: length(columns)
         })}

      opts[:delimiter] == opts[:quote_char] ->
        {:error,
         Error.transformation_error("delimiter and quote_char cannot be the same", %{
           columns: length(columns)
         })}

      true ->
        :ok
    end
  end
end
