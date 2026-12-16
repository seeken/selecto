defmodule Selecto.Analytics.Native do
  @moduledoc """
  Optional Rust NIF accelerator for `Selecto.Analytics.Pipeline`.

  Loads `priv/native/selecto_analytics_nif.so` when built and not disabled via
  `SELECTO_ELIXIR_NO_NIF=1`. When unavailable (or when an input contains
  strings, bigints outside signed 64-bit, or non-standard decimals), every entry
  point returns `:fallback` so `Selecto.Analytics.Pipeline` transparently uses
  its pure-Elixir implementation.
  """

  @on_load :load_nif
  @dirty_threshold 10_000
  @delimited_dirty_threshold 1_000
  # Chunks above this many bytes run on a dirty scheduler (~1 ms of encoding).
  @chunk_dirty_bytes 1_048_576

  @doc false
  def load_nif do
    if System.get_env("SELECTO_ELIXIR_NO_NIF") in ["1", "true", "TRUE", "yes", "YES"] do
      :persistent_term.put({__MODULE__, :loaded}, false)
      :ok
    else
      path =
        :selecto
        |> :code.priv_dir()
        |> to_string()
        |> Path.join("native/selecto_analytics_nif")
        |> String.to_charlist()

      case :erlang.load_nif(path, 0) do
        :ok ->
          :persistent_term.put({__MODULE__, :loaded}, true)
          :ok

        {:error, {:reload, _}} ->
          :persistent_term.put({__MODULE__, :loaded}, true)
          :ok

        {:error, _reason} ->
          :persistent_term.put({__MODULE__, :loaded}, false)
          :ok
      end
    end
  end

  @doc "Returns `true` when the native Rust analytics NIF is loaded and active."
  @spec loaded?() :: boolean()
  def loaded? do
    :persistent_term.get({__MODULE__, :loaded}, false)
  end

  @doc false
  @spec apply_series(list(), list()) :: {:ok, list(), list()} | :fallback
  def apply_series(values, ops) do
    if loaded?() do
      n = length(values)

      if n > @dirty_threshold do
        run_series_dirty(values, n, ops)
      else
        run_series(values, n, ops)
      end
    else
      :fallback
    end
  end

  @doc false
  @spec apply_column(list(), non_neg_integer(), list()) :: {:ok, list(), list()} | :fallback
  def apply_column(rows, col_index, ops) do
    if loaded?() do
      n = length(rows)

      if n > @dirty_threshold do
        run_column_dirty(rows, n, col_index, ops)
      else
        run_column(rows, n, col_index, ops)
      end
    else
      :fallback
    end
  end

  @doc false
  @spec encode_delimited(list(), list(), pos_integer(), byte()) :: {:ok, binary()} | :fallback
  def encode_delimited(headers, rows, col_count, sep_byte)
      when is_list(headers) and is_list(rows) and is_integer(col_count) and col_count > 0 and
             is_integer(sep_byte) and sep_byte >= 0 and sep_byte <= 127 do
    if loaded?() do
      row_count = length(rows)

      if row_count > @delimited_dirty_threshold do
        encode_delimited_dirty(headers, rows, col_count, row_count, sep_byte)
      else
        encode_delimited_nif(headers, rows, col_count, row_count, sep_byte)
      end
    else
      :fallback
    end
  end

  def encode_delimited(_headers, _rows, _col_count, _sep_byte), do: :fallback

  @doc """
  Streaming chunk encoder: encodes body rows (no header line), each followed
  by CRLF, from the head of `rows` until at least `max_bytes` are written or
  the rows run out, and returns the encoded chunk with the unconsumed tail of
  `rows`.

  The tail is the caller's own list, so walking a large result chunk by chunk
  copies nothing onto the process heap. Concatenating
  `encode_delimited(headers, [], n, sep)` with every chunk yields exactly the
  bytes of one `encode_delimited(headers, rows, n, sep)` call.

  Returns `:fallback` when the NIF is unavailable (or predates this entry
  point) or a cell in the chunk needs the pure-Elixir encoder; the caller then
  encodes the same rows itself.
  """
  @spec encode_delimited_chunk(list(), pos_integer(), byte(), pos_integer()) ::
          {:ok, binary(), list()} | :fallback
  def encode_delimited_chunk(rows, col_count, sep_byte, max_bytes)
      when is_list(rows) and is_integer(col_count) and col_count > 0 and is_integer(sep_byte) and
             sep_byte >= 0 and sep_byte <= 127 and is_integer(max_bytes) and max_bytes > 0 do
    if loaded?() do
      if max_bytes > @chunk_dirty_bytes,
        do: encode_delimited_chunk_dirty(rows, col_count, sep_byte, max_bytes),
        else: encode_delimited_chunk_nif(rows, col_count, sep_byte, max_bytes)
    else
      :fallback
    end
  rescue
    # A NIF library built before this entry point leaves the stub in place.
    ErlangError -> :fallback
  end

  def encode_delimited_chunk(_rows, _col_count, _sep_byte, _max_bytes), do: :fallback

  @doc false
  @spec compile_rules_group(tuple()) :: {:ok, reference()} | :unsupported
  def compile_rules_group(spec) when is_tuple(spec) do
    if loaded?() do
      compile_rules_group_nif(spec)
    else
      :unsupported
    end
  rescue
    ErlangError -> :unsupported
  end

  @doc false
  @spec eval_rules_group(reference(), term(), integer(), 0 | 1, integer(), term()) :: term()
  def eval_rules_group(ref, values, auth_stage_id, skip_norm_int, start_rem, nfc_cache) do
    eval_rules_group_nif(ref, values, auth_stage_id, skip_norm_int, start_rem, nfc_cache)
  end

  @doc false
  def run_series(_values, _n, _ops), do: :erlang.nif_error(:nif_not_loaded)
  @doc false
  def run_series_dirty(_values, _n, _ops), do: :erlang.nif_error(:nif_not_loaded)
  @doc false
  def run_column(_rows, _n, _col_index, _ops), do: :erlang.nif_error(:nif_not_loaded)
  @doc false
  def run_column_dirty(_rows, _n, _col_index, _ops), do: :erlang.nif_error(:nif_not_loaded)
  @doc false
  def encode_delimited_nif(_headers, _rows, _col_count, _row_count, _sep_byte),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def encode_delimited_dirty(_headers, _rows, _col_count, _row_count, _sep_byte),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def encode_delimited_chunk_nif(_rows, _col_count, _sep_byte, _max_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def encode_delimited_chunk_dirty(_rows, _col_count, _sep_byte, _max_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def compile_rules_group_nif(_spec), do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def eval_rules_group_nif(_ref, _values, _auth_stage_id, _skip_norm_int, _start_rem, _nfc_cache),
    do: :erlang.nif_error(:nif_not_loaded)
end
