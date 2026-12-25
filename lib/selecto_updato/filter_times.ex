defmodule SelectoUpdato.FilterTimes do
  @moduledoc false

  # Dates and times in writes. In the filters of updates and deletes they bind as
  # the same filter binds in a read, so the write changes the rows that the read
  # shows. An assigned one stores what that filter then finds.

  alias Selecto.Builder.Instant
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.ReadClock
  alias Selecto.SQL.TypedParam
  alias Selecto.Temporal
  alias SelectoUpdato.Error

  @zoned_backends [:postgresql, :duckdb]
  @naive_storage [:naive_utc, "naive_utc"]

  @doc """
  The filters of a query with a time zone, with instants for its readings without
  one. The write that enforces the query does not know that zone.
  """
  @spec resolve([term()], %{String.t() => map()}, Selecto.t()) :: [term()]
  def resolve(filters, columns, %Selecto{} = selecto) do
    if ReadClock.zone_named?(selecto),
      do: Enum.map(filters, &resolve_filter(&1, columns, selecto)),
      else: filters
  end

  defp resolve_filter([operator | _] = filter, columns, selecto)
       when is_atom(operator) or is_binary(operator) do
    filter |> Selecto.Expr.normalize_filter() |> resolve_filter(columns, selecto)
  rescue
    # The write refuses it with its own error.
    _error -> filter
  end

  defp resolve_filter({operator, filters}, columns, selecto)
       when operator in [:and, :or] and is_list(filters),
       do: {operator, Enum.map(filters, &resolve_filter(&1, columns, selecto))}

  defp resolve_filter({:not, filter}, columns, selecto),
    do: {:not, resolve_filter(filter, columns, selecto)}

  defp resolve_filter(filter, columns, selecto) when is_tuple(filter) do
    if filter |> Tuple.to_list() |> Enum.any?(&instant_column?(&1, columns)),
      do: instants(filter, selecto),
      else: filter
  end

  defp resolve_filter(filter, _columns, _selecto), do: filter

  defp instant_column?(field, columns) when is_atom(field) or is_binary(field) do
    column = Map.get(columns, to_string(field))
    Instant.column?(column) and not stored_utc?(column)
  end

  defp instant_column?(_field, _columns), do: false

  defp instants(value, selecto) when is_tuple(value),
    do: value |> Tuple.to_list() |> instants(selecto) |> List.to_tuple()

  defp instants(values, selecto) when is_list(values),
    do: Enum.map(values, &instants(&1, selecto))

  defp instants(value, selecto) do
    case Instant.reading(selecto, value) do
      {:ok, instant} -> instant
      :error -> value
    end
  end

  @doc """
  The predicate with each date or time as the column's comparison takes it. A
  reading without a zone is in the host's `:default_timezone`, else in the
  session's, and the stored UTC of a column without one.
  """
  @spec bind(term(), %{String.t() => map()}, keyword()) :: {:ok, term()} | {:error, Error.t()}
  def bind(predicate, columns, opts) do
    case Keyword.get(opts, :storage_backend) do
      nil ->
        {:ok, predicate}

      backend ->
        {:ok, bind_predicate(predicate, columns, {backend, ReadClock.host_zone(opts)})}
    end
  rescue
    error in ScopeRefusal ->
      {:error, Error.new(:invalid_value, Exception.message(error))}
  end

  @doc """
  The assignments with each date or time as its column stores it. A reading
  without a zone means what it means in `bind/3`.
  """
  @spec bind_assignments([map()], %{String.t() => map()}, keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def bind_assignments(assignments, columns, opts) do
    case Keyword.get(opts, :storage_backend) do
      nil ->
        {:ok, assignments}

      backend ->
        session = {backend, Keyword.get(opts, :default_timezone)}
        {:ok, Enum.map(assignments, &bind_assignment(&1, columns, session))}
    end
  catch
    {:invalid_time, field, type} ->
      {:error,
       Error.new(:invalid_value, "invalid ISO temporal write value",
         details: %{field: field, type: type}
       )}

    {:part_of_unit, field, unit} ->
      {:error,
       Error.new(
         :invalid_value,
         "#{field} holds whole #{unit}s since 1970; a time with a part of one is refused",
         details: %{field: field, unit: unit}
       )}
  end

  defp bind_assignment(%{field: field, value: value} = assignment, columns, session) do
    field = Core.field_id(field)

    case Map.get(columns, field) do
      nil -> assignment
      conf -> %{assignment | value: assigned(value, field, conf, session)}
    end
  end

  defp assigned(value, field, conf, session) do
    case {value, Instant.epoch?(conf)} do
      {{:literal, ""}, true} ->
        throw({:invalid_time, field, Map.get(conf, :type)})

      {{:literal, value}, true} ->
        bind_operand({:literal, whole!(value, field, conf)}, conf, session)

      {value, _epoch?} ->
        bind_operand(value, conf, session)
    end
  rescue
    ScopeRefusal -> throw({:invalid_time, field, Map.get(conf, :type)})
  end

  # An epoch column holds whole units: a time with a part of one is refused.
  defp whole!(value, field, conf) do
    unit = if Temporal.epoch_storage(conf) == :unix_milliseconds, do: :millisecond, else: :second

    per_unit = System.convert_time_unit(1, unit, :microsecond)

    whole =
      case Temporal.time(value) do
        {_kind, %{microsecond: {micros, _precision}}} -> rem(micros, per_unit) == 0
        :error -> true
      end

    if whole, do: value, else: throw({:part_of_unit, field, unit})
  end

  defp bind_predicate({operator, predicates}, columns, session)
       when operator in [:and, :or] and is_list(predicates),
       do: {operator, Enum.map(predicates, &bind_predicate(&1, columns, session))}

  defp bind_predicate({:not, predicate}, columns, session),
    do: {:not, bind_predicate(predicate, columns, session)}

  defp bind_predicate({operator, {:field, field} = column, operand}, columns, session) do
    case Map.get(columns, Core.field_id(field)) do
      nil -> {operator, column, operand}
      conf -> {operator, column, operand |> refuse_offset!(conf) |> bind_operand(conf, session)}
    end
  end

  defp bind_predicate(predicate, _columns, _session), do: predicate

  defp refuse_offset!(operands, conf) when is_list(operands),
    do: Enum.map(operands, &refuse_offset!(&1, conf))

  defp refuse_offset!({:literal, value} = operand, conf) do
    if Temporal.misplaced_offset?(conf, value) do
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "A text with an offset cannot be compared with a date or a time without a time zone",
          %{type: conf.type, unsupported_feature: :filter_value}
        ),
        :invalid_filter_value
      )
    end

    operand
  end

  defp refuse_offset!(operand, _conf), do: operand

  defp bind_operand(operands, conf, session) when is_list(operands),
    do: Enum.map(operands, &bind_operand(&1, conf, session))

  defp bind_operand({:literal, value}, conf, session)
       when is_binary(value) or is_struct(value, DateTime) or is_struct(value, NaiveDateTime) or
              is_struct(value, Date),
       do: {:literal, bind_value(value, conf, session)}

  defp bind_operand(operand, _conf, _session), do: operand

  defp bind_value(value, conf, {backend, _zone} = session) do
    cond do
      stored_utc?(conf) and backend in @zoned_backends ->
        conf |> Temporal.coerce_sql_param_value(value) |> DateTime.to_naive()

      Instant.column?(conf) and not stored_utc?(conf) ->
        value |> Temporal.time() |> instant(value, conf, session)

      true ->
        conf |> Temporal.coerce_sql_param_value(value) |> in_utc()
    end
  end

  # As a read binds it.
  defp in_utc(%DateTime{} = value), do: Temporal.utc(value)
  defp in_utc(value), do: value

  defp instant({:local, local}, value, conf, {backend, nil}) when backend in @zoned_backends,
    do: %TypedParam{value: local, cast: session_cast(conf), day?: Temporal.day?(value)}

  defp instant({:local, local}, value, conf, {backend, zone}) do
    local
    |> Temporal.from_local(zone, backend in @zoned_backends, Temporal.day?(value))
    |> operand(conf)
  end

  defp instant({:instant, instant}, _value, conf, _session), do: operand(instant, conf)

  # Digits are an epoch already; any other text refuses.
  defp instant(:error, value, conf, _session), do: Temporal.coerce_sql_param_value(conf, value)

  defp operand(instant, conf),
    do: if(Instant.epoch?(conf), do: Temporal.epoch_operand(conf, instant), else: instant)

  defp session_cast(conf) do
    cond do
      not Instant.epoch?(conf) -> :session_instant
      Temporal.epoch_storage(conf) == :unix_milliseconds -> :session_milliseconds
      true -> :session_seconds
    end
  end

  defp stored_utc?(%{type: type, storage: storage}),
    do: type in [:utc_datetime, :utc_datetime_usec] and storage in @naive_storage

  defp stored_utc?(_conf), do: false
end
