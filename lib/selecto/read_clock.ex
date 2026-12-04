defmodule Selecto.ReadClock do
  @moduledoc """
  A validated immutable clock for relative reads. It never changes the database snapshot
  or the clock used by writes. The outer compile owns the clock for nested/set queries.
  """

  alias Selecto.Builder.OwnerKey
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Runtime.Context, as: RuntimeContext
  @context_key {__MODULE__, :context}

  @tokens ~w(yesterday end_of_last_week end_of_last_month end_of_last_quarter end_of_last_year)

  @doc "The closed set of symbolic read-clock dates."
  def tokens, do: @tokens
  def token?(value), do: value in @tokens

  def bind(query, value) do
    validate!(value)
    %{query | set: query.set |> Map.delete(:as_of_input) |> Map.put(:as_of, value)}
  end

  def validate!(value) when value in @tokens, do: value

  def validate!(value) when is_binary(value) do
    valid =
      byte_size(value) <= 45 and
        Regex.match?(
          ~r/\A(?!0000)\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})?)?\z/,
          value
        ) and
        if byte_size(value) == 10 do
          match?({:ok, _}, Date.from_iso8601(value))
        else
          match?({:ok, _, _}, DateTime.from_iso8601(with_offset(value)))
        end

    if valid,
      do: value,
      else: invalid!("as_of must be a valid ISO date, timestamp or supported token")
  end

  def validate!(_), do: invalid!("as_of must be a valid ISO date, timestamp or supported token")

  @doc "Resolve a symbolic clock once, before compiling or branching a read. Clock is trusted host input."
  def resolve(query, clock \\ nil) do
    value = Map.get(query.set, :as_of)

    if token?(value) do
      zone = Map.get(query.set, :timezone) || "Etc/UTC"
      date = resolve_token!(value, zone, clock)

      # Keep the dated read's timezone policy, including absolute period bounds.
      # UTC is the default for resolving the token, not a new query timezone.
      %{query | set: Map.merge(query.set, %{as_of: date, as_of_input: value})}
    else
      query
    end
  end

  @doc "Resolve a token against the host clock's calendar date in the query timezone (UTC by default)."
  def resolve_token!(token, zone \\ "Etc/UTC", clock \\ nil) do
    today = today(clock, zone)

    date =
      case token do
        "yesterday" ->
          Date.add(today, -1)

        "end_of_last_week" ->
          Date.add(today, -Date.day_of_week(today))

        "end_of_last_month" ->
          today |> Date.beginning_of_month() |> Date.add(-1)

        "end_of_last_quarter" ->
          Date.new!(today.year, div(today.month - 1, 3) * 3 + 1, 1) |> Date.add(-1)

        "end_of_last_year" ->
          Date.new!(today.year - 1, 12, 31)

        _ ->
          invalid!("unsupported as_of token")
      end

    text = Date.to_iso8601(date)
    validate!(text)
  end

  @doc "The trusted clock's date; never reads a database session clock."
  def today(clock, zone) do
    instant =
      case clock do
        fun when is_function(fun, 0) -> fun.()
        %DateTime{} = dt -> dt
        text when is_binary(text) -> elem(DateTime.from_iso8601(text), 1)
        nil -> DateTime.utc_now()
      end

    instant |> DateTime.shift_zone!(zone, Tzdata.TimeZoneDatabase) |> DateTime.to_date()
  end

  @doc "Wire metadata for an already resolved read clock."
  def metadata(query) do
    case Map.get(query.set, :as_of) do
      nil ->
        %{}

      value ->
        meta = %{"as_of" => Map.get(query.set, :as_of_input, value)}

        if Map.has_key?(query.set, :as_of_input),
          do: Map.put(meta, "as_of_date", value),
          else: meta
    end
  end

  defp with_offset(value) do
    if Regex.match?(~r/(?:Z|[+-]\d{2}:\d{2})\z/, value), do: value, else: value <> "Z"
  end

  def with_context(query, fun) do
    previous = Process.get(@context_key)

    context =
      previous || Map.take(resolve(query).set, [:as_of, :timezone])

    Process.put(@context_key, context)

    try do
      OwnerKey.with_context(fun)
    after
      if previous, do: Process.put(@context_key, previous), else: Process.delete(@context_key)
    end
  end

  def context(query),
    do: Process.get(@context_key) || Map.take(resolve(query).set, [:as_of, :timezone])

  def zone(query) do
    case Map.get(context(query), :timezone) do
      nil -> validate_zone!(session_zone(query))
      zone -> validate_zone!(zone)
    end
  end

  defp session_zone(query) do
    connection = RuntimeContext.connection(query)

    if Selecto.AdapterSupport.adapter_name(query.adapter) == :postgresql and
         connection not in [nil, :compile_only, :mock_connection] do
      case query.adapter.execute(connection, "SHOW TIME ZONE", [], []) do
        {:ok, %{rows: [[zone]]}} -> zone
        {:ok, {[[zone]], _columns}} -> zone
        _ -> invalid!("cannot resolve PostgreSQL session timezone")
      end
    else
      "Etc/UTC"
    end
  end

  defp validate_zone!(zone) do
    case DateTime.now(zone, Tzdata.TimeZoneDatabase) do
      {:ok, _} -> zone
      _ -> invalid!("unknown query or session timezone")
    end
  end

  def timezone(query, zone) when is_binary(zone),
    do: put_in(query.set[:timezone], validate_zone!(zone))

  def timezone(_, _), do: invalid!("timezone must be an IANA zone")

  def calendar_context?(query),
    do:
      not is_nil(Map.get(context(query), :as_of)) or
        not is_nil(Map.get(context(query), :timezone))

  def database_clock?(query),
    do: Selecto.AdapterSupport.adapter_name(query.adapter) in [:postgresql, :duckdb]

  # Calendar computations consume a zone-derived DATE, never the UTC date of
  # the bound instant. Unbound database clocks stay dynamic when SQL is reused.
  def date_sql(query) do
    if is_nil(Map.get(context(query), :as_of)) and database_clock?(query) do
      if Map.get(context(query), :timezone),
        do: render!(query, :cast, now_sql(query), "date"),
        else: "CURRENT_DATE"
    else
      render!(query, :period_bound, {:param, Date.to_iso8601(date(query))}, "date")
    end
  end

  def now_sql(query, local? \\ true) do
    case Map.get(context(query), :as_of) do
      nil ->
        zone = Map.get(context(query), :timezone)

        if local? and zone do
          if database_clock?(query) do
            local_clock_sql(query, "CURRENT_TIMESTAMP", zone)
          else
            local = DateTime.now!(zone, Tzdata.TimeZoneDatabase) |> DateTime.to_naive()
            render!(query, :period_bound, {:param, NaiveDateTime.to_iso8601(local)}, "datetime")
          end
        else
          "CURRENT_TIMESTAMP"
        end

      value ->
        instant = instant(value, zone(query))

        if local? do
          local =
            DateTime.shift_zone!(instant, zone(query), Tzdata.TimeZoneDatabase)
            |> DateTime.to_naive()

          render!(query, :period_bound, {:param, NaiveDateTime.to_iso8601(local)}, "datetime")
        else
          render!(query, :read_clock, {:param, DateTime.to_iso8601(instant)}, "datetime")
        end
    end
  end

  defp local_clock_sql(query, expression, zone) do
    fragment = %Selecto.Dialect.ComputedValue{
      operation: :local_clock,
      expression: expression,
      path: [{:param, zone}]
    }

    case Selecto.DialectSupport.render_computed_value(query.adapter, fragment, query) do
      {:ok, sql} -> sql
      {:error, error} -> ScopeRefusal.unsupported!(error)
    end
  end

  def date(query) do
    case Map.get(context(query), :as_of) do
      nil ->
        DateTime.now!(zone(query), Tzdata.TimeZoneDatabase) |> DateTime.to_date()

      value when byte_size(value) == 10 ->
        Date.from_iso8601!(value)

      value ->
        value
        |> instant(zone(query))
        |> DateTime.shift_zone!(zone(query), Tzdata.TimeZoneDatabase)
        |> DateTime.to_date()
    end
  end

  def instant(value, zone) when byte_size(value) == 10 do
    naive = NaiveDateTime.new!(Date.from_iso8601!(value), ~T[00:00:00])

    case DateTime.from_naive(naive, zone, Tzdata.TimeZoneDatabase) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, after_gap} -> after_gap
      _ -> invalid!("cannot resolve read clock timezone")
    end
    |> DateTime.shift_zone!("Etc/UTC", Tzdata.TimeZoneDatabase)
  end

  def instant(value, _zone) do
    {:ok, dt, _} = DateTime.from_iso8601(with_offset(value))
    dt
  end

  def render!(query, operation, expression, type) do
    fragment = %Selecto.Dialect.ComputedValue{
      operation: operation,
      expression: expression,
      type: type
    }

    case Selecto.DialectSupport.render_computed_value(query.adapter, fragment, query) do
      {:ok, sql} -> sql
      {:error, error} -> ScopeRefusal.unsupported!(error)
    end
  end

  @spec invalid!(String.t()) :: no_return()
  def invalid!(message) do
    ScopeRefusal.unsupported!(
      Selecto.Error.validation_error(message, %{code: :invalid_query}),
      :invalid_query
    )
  end
end
