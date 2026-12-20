defmodule Selecto.DateTrunc do
  @moduledoc false

  # Core side of `{:date_trunc, unit, value}` and `{:date_trunc, unit, value,
  # %{timezone: zone}}`: which values can be truncated, in which zone, and the
  # type of the result. The adapter dialect writes the SQL.

  alias Selecto.Builder.Instant
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Dialect.DateTime.Operation
  alias Selecto.{Error, ReadClock, Temporal, TypeSystem}

  @instant_types ~w(utc_datetime utc_datetime_usec timestamptz)a
  @local_types ~w(naive_datetime naive_datetime_usec timestamp)a
  @timezone ~r/\A[A-Za-z0-9_+\-]+(?:\/[A-Za-z0-9_+\-]+)*\z/

  @doc "Checks the unit and options of a selector, raising `ArgumentError`."
  @spec validate!(term(), map()) :: :ok
  def validate!(unit, options) do
    _unit = unit!(unit)
    _timezone = timezone!(options)
    :ok
  end

  @doc "The type of a truncated operand: its own timestamp type, or midnight of a date."
  @spec result_type(atom()) :: atom()
  def result_type(:date), do: :naive_datetime
  def result_type(type) when type in @instant_types or type in @local_types, do: type
  def result_type(_type), do: :unknown

  @doc "The dialect fragment for one truncation of a compiled expression."
  @spec fragment!(Selecto.t(), term(), term(), map(), iodata()) :: Operation.t()
  def fragment!(selecto, unit, value, options, expression) do
    # Without a zone the result follows the database session's zone.
    :ok = ReadClock.require_clock!()
    unit = unit!(unit)
    {type, conf} = operand(selecto, value)
    refuse_unsupported!(selecto, type, conf)

    %Operation{
      operation: :truncate,
      clause: :select,
      expression: expression,
      part: unit,
      options: options(selecto, type, conf, timezone!(options))
    }
  end

  # An instant is truncated in the named zone, else in the zone of the read,
  # else in the session's. A wall-clock value has no zone to convert from.
  defp options(selecto, type, conf, timezone) when type in @instant_types do
    zone = timezone || ReadClock.context(selecto)[:timezone]

    source_type =
      if Map.get(conf, :storage) in [:naive_utc, "naive_utc"],
        do: :naive_datetime,
        else: :utc_datetime

    if is_binary(zone),
      do: %{source_type: source_type, timezone: zone},
      else: %{source_type: source_type}
  end

  defp options(_selecto, type, _conf, nil), do: %{source_type: type}

  defp options(_selecto, type, _conf, _timezone) do
    raise ArgumentError,
          "date_trunc takes a timezone only for an instant (utc_datetime), not #{inspect(type)}"
  end

  defp operand(selecto, value) when is_atom(value) and not is_nil(value),
    do: operand(selecto, Atom.to_string(value))

  defp operand(selecto, value) when is_binary(value) do
    conf = Selecto.field(selecto, value) || %{}
    {Map.get(conf, :type, :unknown), conf}
  end

  defp operand(selecto, {:field, value}), do: operand(selecto, value)

  defp operand(selecto, value) do
    case TypeSystem.infer_type(selecto, value) do
      {:ok, type} -> {type, storage(selecto, value)}
      _unknown -> {:unknown, %{}}
    end
  end

  defp storage(selecto, value) do
    if Instant.kind(selecto, value) == :zoneless, do: %{storage: :naive_utc}, else: %{}
  end

  defp refuse_unsupported!(selecto, type, conf) do
    if Temporal.epoch_storage(conf) do
      raise ArgumentError, "date_trunc requires a stored timestamp, not epoch numbers"
    end

    unless type in @instant_types or type in @local_types or type in [:date, :unknown] do
      raise ArgumentError, "date_trunc requires a date or timestamp, not #{inspect(type)}"
    end

    # SQLite has no timestamp type: its result would be text, whose spelling
    # need not match the stored values it is compared with.
    if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite do
      ScopeRefusal.unsupported!(
        Error.validation_error("date_trunc is not supported by the sqlite adapter", %{
          unsupported_feature: :date_trunc,
          adapter: :sqlite
        })
      )
    end

    :ok
  end

  defp unit!(unit) do
    case Operation.normalize_truncate_unit(unit) do
      {:ok, unit} ->
        unit

      {:error, _reason} ->
        raise ArgumentError,
              "invalid datetime part: date_trunc takes second, minute, hour, day, week, month, quarter or year, " <>
                "got: #{inspect(unit)}"
    end
  end

  defp timezone!(options) when map_size(options) == 0, do: nil

  defp timezone!(%{timezone: zone} = options) when map_size(options) == 1 and is_binary(zone) do
    if zone =~ @timezone,
      do: zone,
      else: raise(ArgumentError, "date_trunc timezone is not a zone name: #{inspect(zone)}")
  end

  defp timezone!(options) do
    raise ArgumentError, "date_trunc accepts only a :timezone name, got: #{inspect(options)}"
  end
end
