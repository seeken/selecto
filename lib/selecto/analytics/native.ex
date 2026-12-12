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
end
