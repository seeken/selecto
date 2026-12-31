defmodule Selecto.Temporal do
  @moduledoc false

  alias Selecto.Builder.ScopeRefusal

  @date_like_types [:date, :datetime, :timestamp, :utc_datetime, :naive_datetime]

  @unix_seconds_aliases [
    :unix,
    :unix_s,
    :unix_sec,
    :unix_seconds,
    :timestamp,
    :timestamp_s,
    :timestamp_seconds
  ]

  @unix_milliseconds_aliases [
    :unix_ms,
    :unix_millis,
    :unix_milliseconds,
    :timestamp_ms,
    :timestamp_millis,
    :timestamp_milliseconds,
    :javascript,
    :javascript_epoch,
    :javascript_ms,
    :js_epoch,
    :js_ms
  ]

  @spec date_like_type(map() | nil) :: atom() | nil
  def date_like_type(nil), do: nil

  def date_like_type(%{type: type, presentation_type: nil})
      when type not in @date_like_types and type not in [:utc_datetime_usec, :naive_datetime_usec],
      do: nil

  def date_like_type(conf) when is_map(conf) do
    declared_type = normalize_type(read_conf(conf, :type))

    cond do
      declared_type in @date_like_types ->
        declared_type

      presentation_type = normalize_type(read_conf(conf, :presentation_type)) ->
        if presentation_type in @date_like_types and epoch_storage(conf) != nil,
          do: presentation_type,
          else: nil

      true ->
        nil
    end
  end

  @spec date_like?(map() | nil) :: boolean()
  def date_like?(conf), do: not is_nil(date_like_type(conf))

  @spec epoch_storage(map() | nil) :: :unix_seconds | :unix_milliseconds | nil
  def epoch_storage(nil), do: nil

  def epoch_storage(%{datetime_storage: nil, epoch_storage: nil}), do: nil

  def epoch_storage(conf) when is_map(conf) do
    conf
    |> read_conf(:datetime_storage)
    |> normalize_epoch_storage()
    |> case do
      nil ->
        conf
        |> read_conf(:epoch_storage)
        |> normalize_epoch_storage()

      storage ->
        storage
    end
  end

  @spec coerce_filter_value(map() | nil, term()) :: term()
  def coerce_filter_value(conf, value) when is_map(conf) do
    case {epoch_storage(conf), date_like_type(conf)} do
      {storage, type} when storage != nil and type != nil ->
        to_epoch_value(value, storage, type)

      _ ->
        value
    end
  end

  @spec coerce_sql_param_value(map() | nil, term()) :: term()
  def coerce_sql_param_value(conf, value) when is_map(conf) do
    case {epoch_storage(conf), date_like_type(conf)} do
      {storage, type} when storage != nil and type != nil ->
        to_epoch_value(value, storage, type)

      {_storage, type} when type in [:datetime, :timestamp, :utc_datetime, :naive_datetime] ->
        to_datetime(value, type)

      _ ->
        value
    end
  end

  def coerce_sql_param_value(_conf, value), do: value

  @doc """
  The number that a comparison with an epoch column binds. A time between two whole
  units of the column is refused, as the column holds none.
  """
  @spec epoch_operand(map(), term()) :: term()
  def epoch_operand(conf, %DateTime{} = value), do: datetime_to_epoch(value, epoch_storage(conf))

  def epoch_operand(conf, value), do: coerce_filter_value(conf, value)

  @spec to_display_temporal(map() | nil, term()) :: term()
  def to_display_temporal(conf, value) when is_map(conf) do
    case {epoch_storage(conf), date_like_type(conf)} do
      {storage, type} when storage != nil and type != nil ->
        from_epoch_value(value, storage, type)

      _ ->
        value
    end
  end

  def to_display_temporal(_conf, value), do: value

  defp to_epoch_value(value, _storage, _type) when value in [nil, ""], do: value

  defp to_epoch_value(value, storage, type) do
    cond do
      is_integer(value) ->
        value

      is_binary(value) and String.match?(String.trim(value), ~r/^[-]?\d+$/) ->
        String.trim(value) |> String.to_integer()

      true ->
        value
        |> to_datetime(type)
        |> datetime_to_epoch(storage)
    end
  end

  defp from_epoch_value(value, _storage, _type) when value in [nil, ""], do: value

  defp from_epoch_value(value, storage, type) do
    case integer_value(value) do
      {:ok, integer_value} ->
        case storage do
          :unix_seconds -> DateTime.from_unix!(integer_value, :second)
          :unix_milliseconds -> DateTime.from_unix!(integer_value, :millisecond)
        end
        |> cast_display_type(type)

      :error ->
        value
    end
  end

  defp integer_value(value) when is_integer(value), do: {:ok, value}

  defp integer_value(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer_value, ""} -> {:ok, integer_value}
      _ -> :error
    end
  end

  defp integer_value(_value), do: :error

  # A datetime keeps its instant, whatever its offset: it binds in UTC.
  defp to_datetime(%DateTime{} = value, :naive_datetime),
    do: value |> utc() |> DateTime.to_naive()

  defp to_datetime(%DateTime{} = value, _type), do: utc(value)
  defp to_datetime(%NaiveDateTime{} = value, :naive_datetime), do: value
  defp to_datetime(%NaiveDateTime{} = value, _type), do: DateTime.from_naive!(value, "Etc/UTC")

  defp to_datetime(%Date{} = value, :date), do: value

  defp to_datetime(%Date{} = value, :naive_datetime) do
    NaiveDateTime.new!(value, ~T[00:00:00])
  end

  defp to_datetime(%Date{} = value, _type) do
    value
    |> NaiveDateTime.new!(~T[00:00:00])
    |> DateTime.from_naive!("Etc/UTC")
  end

  defp to_datetime(value, :date) when is_binary(value) do
    case Date.from_iso8601(String.slice(value, 0, 10)) do
      {:ok, date} -> date
      _ -> invalid_temporal!(:date)
    end
  end

  defp to_datetime(value, type) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      match?({:ok, _, _}, DateTime.from_iso8601(trimmed)) ->
        {:ok, dt, _offset} = DateTime.from_iso8601(trimmed)

        if type == :naive_datetime, do: DateTime.to_naive(dt), else: dt

      match?({:ok, _}, NaiveDateTime.from_iso8601(trimmed)) ->
        {:ok, naive} = NaiveDateTime.from_iso8601(trimmed)
        if type == :naive_datetime, do: naive, else: DateTime.from_naive!(naive, "Etc/UTC")

      String.contains?(trimmed, " ") and
          match?({:ok, _}, NaiveDateTime.from_iso8601(String.replace(trimmed, " ", "T"))) ->
        {:ok, naive} = trimmed |> String.replace(" ", "T") |> NaiveDateTime.from_iso8601()
        if type == :naive_datetime, do: naive, else: DateTime.from_naive!(naive, "Etc/UTC")

      match?({:ok, _}, Date.from_iso8601(trimmed)) ->
        {:ok, date} = Date.from_iso8601(trimmed)
        to_datetime(date, type)

      true ->
        invalid_temporal!(type)
    end
  end

  defp to_datetime(value, _type), do: value

  @offset_text ~r/\A\s*\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?\s*(?:Z|UTC|[+-]\d{2}(?::?\d{2}){0,2})|\s*(?:Z|UTC|[+-]\d{2}:\d{2}))\s*\z/i

  @doc """
  Whether the value is text that names an instant, such as one that ends in `Z` or
  `+09:00`, for a column of dates or of times without a time zone. Such a column holds
  no instant to compare it with, so a filter refuses it.
  """
  @spec misplaced_offset?(map() | nil, term()) :: boolean()
  def misplaced_offset?(%{type: type} = conf, value)
      when type in [:date, :naive_datetime, :naive_datetime_usec] and is_binary(value),
      do: epoch_storage(conf) == nil and Regex.match?(@offset_text, value)

  def misplaced_offset?(_conf, _value), do: false

  @doc "What a value says about time: an instant, or a reading without a zone."
  @spec time(term()) :: {:instant, DateTime.t()} | {:local, NaiveDateTime.t()} | :error
  def time(%DateTime{} = value), do: {:instant, utc(value)}
  def time(%NaiveDateTime{} = value), do: {:local, value}
  def time(%Date{} = value), do: {:local, NaiveDateTime.new!(value, ~T[00:00:00])}

  def time(value) when is_binary(value) do
    text = String.trim(value)

    with {:error, _} <- DateTime.from_iso8601(text),
         {:error, _} <- NaiveDateTime.from_iso8601(text),
         {:error, _} <- Date.from_iso8601(text) do
      :error
    else
      {:ok, instant, _offset} -> {:instant, instant}
      {:ok, local} -> time(local)
    end
  end

  def time(_value), do: :error

  @doc "The same instant in UTC."
  @spec utc(DateTime.t()) :: DateTime.t()
  def utc(%DateTime{} = value), do: DateTime.shift_zone!(value, "Etc/UTC")

  @doc """
  Whether a value is a date without a time. It starts at its first midnight, where a
  clock change repeats that; a reading with a time of day is the later one.
  """
  @spec day?(term()) :: boolean()
  def day?(%Date{}), do: true

  def day?(value) when is_binary(value),
    do: match?({:ok, _}, Date.from_iso8601(String.trim(value)))

  def day?(_value), do: false

  @doc "The instant at which a day starts in a zone."
  @spec day_start(NaiveDateTime.t(), String.t()) :: DateTime.t()
  def day_start(%NaiveDateTime{} = midnight, zone) do
    case DateTime.from_naive(midnight, zone, Tzdata.TimeZoneDatabase) do
      {:ambiguous, first, _second} -> utc(first)
      _once -> from_local(midnight, zone)
    end
  end

  @doc """
  The instant of a local time in a zone, chosen as PostgreSQL and DuckDB do: the
  later of two, and in a gap the one that the clock before it gives.
  """
  @spec from_local(NaiveDateTime.t(), String.t()) :: DateTime.t()
  def from_local(%NaiveDateTime{} = local, zone) do
    case DateTime.from_naive(local, zone, Tzdata.TimeZoneDatabase) do
      {:ok, value} ->
        utc(value)

      {:ambiguous, _first, second} ->
        utc(second)

      {:gap, before, _later} ->
        local
        |> NaiveDateTime.add(-(before.utc_offset + before.std_offset))
        |> DateTime.from_naive!("Etc/UTC")
    end
  end

  @doc """
  The same for a database: one without zones ends at "9999-12-31 23:59:59", which
  often stands for no end date, so there such a reading west of UTC keeps its digits.
  """
  @spec from_local(NaiveDateTime.t(), String.t() | nil, boolean()) :: DateTime.t()
  def from_local(local, zone, zones?), do: from_local(local, zone, zones?, false)

  @doc "The same for a reading that is a day (`day?/1`)."
  @spec from_local(NaiveDateTime.t(), String.t() | nil, boolean(), boolean()) :: DateTime.t()
  def from_local(local, zone, zones?, day?) do
    zone = zone || "Etc/UTC"

    case if(day?, do: day_start(local, zone), else: from_local(local, zone)) do
      %DateTime{year: 10_000} when not zones? -> DateTime.from_naive!(local, "Etc/UTC")
      instant -> instant
    end
  end

  # Text that reads as no date or datetime refuses typed, naming no value.
  @spec invalid_temporal!(term()) :: no_return()
  defp invalid_temporal!(type) do
    ScopeRefusal.unsupported!(
      Selecto.Error.validation_error("Filter value is not a valid date or datetime", %{
        type: type,
        unsupported_feature: :filter_value
      }),
      :invalid_filter_value
    )
  end

  defp datetime_to_epoch(%Date{} = value, storage) do
    value
    |> NaiveDateTime.new!(~T[00:00:00])
    |> DateTime.from_naive!("Etc/UTC")
    |> datetime_to_epoch(storage)
  end

  defp datetime_to_epoch(%NaiveDateTime{} = value, storage) do
    value
    |> DateTime.from_naive!("Etc/UTC")
    |> datetime_to_epoch(storage)
  end

  defp datetime_to_epoch(%DateTime{} = value, storage) do
    {unit, name} =
      if storage == :unix_milliseconds,
        do: {:millisecond, "milliseconds"},
        else: {:second, "seconds"}

    micros = DateTime.to_unix(value, :microsecond)
    per_unit = System.convert_time_unit(1, unit, :microsecond)

    if rem(micros, per_unit) == 0 do
      div(micros, per_unit)
    else
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "the column holds whole #{name} since 1970; a time with a part of one is refused",
          %{unit: unit, unsupported_feature: :filter_value}
        ),
        :invalid_filter_value
      )
    end
  end

  defp cast_display_type(%DateTime{} = value, :date), do: DateTime.to_date(value)
  defp cast_display_type(%DateTime{} = value, :naive_datetime), do: DateTime.to_naive(value)
  defp cast_display_type(%DateTime{} = value, _type), do: value

  defp normalize_type(value) when value in @date_like_types, do: value
  defp normalize_type(:utc_datetime_usec), do: :utc_datetime
  defp normalize_type(:naive_datetime_usec), do: :naive_datetime
  defp normalize_type(_value), do: nil

  defp normalize_epoch_storage(value) when value in @unix_seconds_aliases, do: :unix_seconds

  defp normalize_epoch_storage(value) when value in @unix_milliseconds_aliases,
    do: :unix_milliseconds

  defp normalize_epoch_storage(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> String.replace("-", "_")
    |> String.replace(" ", "_")
    |> then(fn normalized ->
      cond do
        normalized in Enum.map(@unix_seconds_aliases, &Atom.to_string/1) ->
          :unix_seconds

        normalized in Enum.map(@unix_milliseconds_aliases, &Atom.to_string/1) ->
          :unix_milliseconds

        true ->
          nil
      end
    end)
  end

  defp normalize_epoch_storage(_value), do: nil

  defp read_conf(conf, key) do
    case Map.fetch(conf, key) do
      {:ok, value} -> value
      :error -> Map.get(conf, Atom.to_string(key))
    end
  end
end
