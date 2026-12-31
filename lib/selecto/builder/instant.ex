defmodule Selecto.Builder.Instant do
  @moduledoc false

  # Instants in SQL. The effective zone of a read is the query's, else the host's
  # default, else the session's (Selecto.ReadClock.zone/1).
  #
  # A `utc_datetime` column declared `storage: :naive_utc` is a timestamp without
  # a zone. PostgreSQL and DuckDB convert it with the session's zone as soon as it
  # meets a value with one, so inside an expression it is read as an instant
  # first. A column on its own stays as it is, for its index: a value that it is
  # compared with is converted instead.

  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.TimeText
  alias Selecto.Dialect.ComputedValue
  alias Selecto.ReadClock
  alias Selecto.Temporal
  alias Selecto.Window

  @instant_types [:utc_datetime, :utc_datetime_usec]
  @naive_storage [:naive_utc, "naive_utc"]

  @type kind :: :zoned | :zoneless | nil
  @type joined_kind :: kind() | {:text, Selecto.Dialect.TimeText.kind()}

  @doc "Whether the adapter has timestamps with and without a zone."
  @spec zones?(Selecto.t()) :: boolean()
  def zones?(selecto),
    do: Selecto.AdapterSupport.adapter_name(selecto.adapter) in [:postgresql, :duckdb]

  @doc "How the selector's instants come out in SQL; nil for any other value."
  @spec kind(Selecto.t(), term()) :: kind()
  def kind(selecto, {:ref, field}), do: kind(selecto, field)
  def kind(selecto, {:field, field}), do: kind(selecto, field)
  def kind(selecto, {:field, field, _alias}), do: kind(selecto, field)
  def kind(selecto, {:as, selector, _alias}), do: kind(selecto, selector)

  def kind(selecto, {function, selector}) when function in [:min, :max],
    do: kind(selecto, selector)

  def kind(selecto, {function, selector, _filter}) when function in [:min, :max],
    do: kind(selecto, selector)

  def kind(selecto, {function, selectors})
      when function in [:coalesce, :greatest, :least] and is_list(selectors),
      do: common_kind(selecto, selectors)

  def kind(selecto, {:nullif, [value | _] = selectors}) do
    if kind(selecto, value), do: common_kind(selecto, selectors)
  end

  def kind(selecto, {:case, pairs}) when is_list(pairs),
    do: common_kind(selecto, results(pairs, nil))

  def kind(selecto, {:case, pairs, else_clause}) when is_list(pairs),
    do: common_kind(selecto, results(pairs, else_clause))

  def kind(selecto, {:computed_value, value}), do: value_kind(selecto, value)

  def kind(_selecto, {tag, %DateTime{}}) when tag in [:instant, :stored_instant, :param],
    do: :zoned

  # These return one of their operand's values, as it is stored.
  def kind(selecto, %Window.Spec{function: function, arguments: [value | _rest]})
      when function in [:lag, :lead, :first_value, :last_value, :nth_value, :min, :max],
      do: kind(selecto, value)

  def kind(selecto, {:date_trunc, _unit, value}), do: kind(selecto, value)
  def kind(selecto, {:date_trunc, _unit, value, _options}), do: kind(selecto, value)
  def kind(selecto, {:mode, order}), do: order_kind(selecto, order)
  def kind(selecto, {:mode, order, _options}), do: order_kind(selecto, order)

  def kind(selecto, {:percentile_disc, fraction, order}) when not is_list(fraction),
    do: order_kind(selecto, order)

  def kind(selecto, {:percentile_disc, fraction, order, _options}) when not is_list(fraction),
    do: order_kind(selecto, order)

  def kind(selecto, selector) when is_tuple(selector) do
    case Selecto.TypeSystem.infer_type(selecto, selector) do
      {:ok, type} when type in @instant_types -> :zoned
      _other -> nil
    end
  end

  def kind(selecto, field) when is_binary(field) or (is_atom(field) and field != nil),
    do: selecto |> Selecto.field(field) |> column_kind()

  def kind(_selecto, _value), do: nil

  defp order_kind(selecto, {value, direction}) when is_atom(direction), do: kind(selecto, value)
  defp order_kind(selecto, value), do: kind(selecto, value)

  @doc "How a column holds its instants, by its declaration."
  @spec column_kind(term()) :: kind()
  def column_kind(%{type: type} = column) when type in @instant_types do
    cond do
      Temporal.epoch_storage(column) -> nil
      Map.get(column, :storage) in @naive_storage -> :zoneless
      true -> :zoned
    end
  end

  def column_kind(_column), do: nil

  defp common_kind(selecto, selectors),
    do: selecto |> operands(selectors) |> Enum.map(&kind(selecto, &1)) |> common_kind()

  defp common_kind(kinds), do: Enum.find([:zoned, :zoneless], &(&1 in kinds))

  @doc "How a computed value comes out: without a zone if all its instants are stored so."
  @spec value_kind(Selecto.t(), list()) :: kind()
  def value_kind(selecto, ["field", path]), do: kind(selecto, path)

  def value_kind(_selecto, [op, _value, type])
      when op in ["cast", "literal"] and type in ["utc_datetime", "stored_instant"],
      do: :zoned

  def value_kind(selecto, ["nullif", value, _null] = nullif) do
    if value_kind(selecto, value), do: common_value_kind(selecto, tl(nullif))
  end

  def value_kind(selecto, ["coalesce" | values]), do: common_value_kind(selecto, values)

  # Beside instants, the current time has a zone.
  def value_kind(selecto, ["temporal_coalesce" | values]) do
    kind = common_value_kind(selecto, values)
    if kind && ["now"] in values, do: :zoned, else: kind
  end

  def value_kind(selecto, ["case" | branches]),
    do: common_value_kind(selecto, Enum.map(branches, &List.last/1))

  def value_kind(_selecto, _value), do: nil

  defp common_value_kind(selecto, values),
    do: selecto |> value_operands(values) |> Enum.map(&value_kind(selecto, &1)) |> common_kind()

  @doc "Whether a computed value is an instant."
  @spec instant_value?(Selecto.t(), list()) :: boolean()
  def instant_value?(selecto, value), do: value_kind(selecto, value) != nil

  @doc "A computed column with its storage, which is that of the columns it is made of."
  @spec declare_storage(Selecto.t(), term()) :: term()
  def declare_storage(selecto, %{type: type, select: {:computed_value, expression}} = column)
      when type in @instant_types do
    if selecto |> Provenance.declared_body() |> value_kind(expression) == :zoneless,
      do: Map.put(column, :storage, :naive_utc),
      else: column
  end

  def declare_storage(_selecto, column), do: column

  @doc "The declaration that a query's column gives a reader of the query, when it is an instant."
  @spec declaration(Selecto.t(), term()) :: map()
  def declaration(query, selector) do
    case (zones?(query) && kind(query, selector)) || TimeText.kind(query, selector) do
      kind when kind in [:zoned, :instant] -> %{type: :utc_datetime}
      :zoneless -> %{type: :utc_datetime, storage: :naive_utc}
      :clock -> %{type: :naive_datetime}
      _other -> %{}
    end
  end

  @doc "The values a CASE can return."
  @spec results([{term(), term()}], term()) :: [term()]
  def results(pairs, else_clause),
    do: Enum.map(pairs, fn {_condition, result} -> result end) ++ [else_clause]

  @doc """
  The operands of one expression. Beside an instant, a date or time given as text
  or without a zone is a reading in the effective zone, so it is bound as one.
  """
  @spec operands(Selecto.t(), [term()]) :: [term()]
  def operands(selecto, selectors) do
    case Enum.filter(selectors, &kind(selecto, &1)) do
      [] -> selectors
      instants -> Enum.map(selectors, &operand(selecto, &1, stored?(instants)))
    end
  end

  # Whether a column gives the operands its type, not only values of the query.
  defp stored?(selectors) do
    not Enum.all?(selectors, fn selector ->
      match?({tag, _value} when tag in [:literal, :param], selector) or
        match?({:computed_value, ["literal" | _rest]}, selector)
    end)
  end

  defp operand(selecto, {tag, value} = selector, stored?) when tag in [:literal, :param] do
    case reading(selecto, value) do
      {:ok, instant} ->
        cond do
          # SQLite takes the same parameter twice in a group key.
          tag == :param or sqlite?(selecto) -> {:param, instant}
          stored? -> {:stored_instant, instant}
          true -> {:instant, instant}
        end

      :error ->
        selector
    end
  end

  defp operand(selecto, {:computed_value, ["literal", value, "utc_datetime"]} = selector, true) do
    case operand(selecto, {:literal, value}, true) do
      {:literal, _unreadable} -> selector
      instant -> instant
    end
  end

  defp operand(_selecto, selector, _stored?), do: selector

  @doc "The same for the operands of a computed value."
  @spec value_operands(Selecto.t(), [list()]) :: [list()]
  def value_operands(selecto, values) do
    case Enum.filter(values, &value_kind(selecto, &1)) do
      [] ->
        values

      instants ->
        stored? = not Enum.all?(instants, &match?(["literal" | _rest], &1))
        Enum.map(values, &value_operand(&1, stored?))
    end
  end

  defp value_operand(["literal", value, type | _inferred] = literal, stored?)
       when is_binary(value) and type in ["string", "date", "naive_datetime", "utc_datetime"] do
    cond do
      Temporal.time(value) == :error -> literal
      stored? -> ["literal", value, "stored_instant"]
      true -> ["literal", value, "utc_datetime"]
    end
  end

  defp value_operand(["cast", ["literal", value | _type], "utc_datetime" = type], true),
    do: value_operand(["literal", value, type], true)

  defp value_operand(value, _stored?), do: value

  @doc "The instant that a value names, read in the effective zone when it has none."
  @spec reading(Selecto.t(), term()) :: {:ok, DateTime.t()} | :error
  def reading(selecto, value) do
    case Temporal.time(value) do
      {:instant, instant} ->
        {:ok, instant}

      {:local, local} ->
        zone = ReadClock.zone(selecto)
        {:ok, Temporal.from_local(local, zone, zones?(selecto), Temporal.day?(value))}

      :error ->
        :error
    end
  end

  @doc """
  Whether a column compares as an instant: it is declared as one, or holds the
  seconds or milliseconds of one.
  """
  @spec column?(term()) :: boolean()
  def column?(%{type: type, datetime_storage: nil, epoch_storage: nil})
      when type not in @instant_types and type not in [:epoch_datetime, "epoch_datetime"],
      do: false

  def column?(%{type: type} = column),
    do: type in @instant_types or epoch?(column)

  def column?(_column), do: false

  @doc "Whether a column holds the seconds or milliseconds of an instant."
  @spec epoch?(term()) :: boolean()
  def epoch?(%{type: type}) when type in [:epoch_datetime, "epoch_datetime"], do: true

  def epoch?(%{datetime_storage: nil, epoch_storage: nil}), do: false

  def epoch?(column),
    do: Temporal.epoch_storage(column) != nil and Temporal.date_like_type(column) != nil

  @doc """
  A value that stands in for the selector's, or is compared with its result,
  in the form that the result has.
  """
  @spec like(Selecto.t(), term(), term()) :: term()
  def like(selecto, selector, value) do
    column = if is_binary(selector) or is_atom(selector), do: Selecto.field(selecto, selector)
    epoch? = epoch?(column)
    kind = kind(selecto, selector)

    case if(epoch? or kind != nil, do: reading(selecto, value), else: :error) do
      {:ok, instant} when epoch? -> Temporal.coerce_filter_value(column, instant)
      {:ok, instant} when kind == :zoneless -> DateTime.to_naive(instant)
      {:ok, instant} -> instant
      :error -> value
    end
  end

  @doc """
  The operand that a typed literal stands for. While a query is only compiled for
  PostgreSQL or DuckDB its zone is unknown, and the cast reads the text.
  """
  @spec literal(Selecto.t(), String.t(), boolean()) ::
          {:instant | :stored_instant, DateTime.t()} | {:param, DateTime.t() | String.t()}
  def literal(selecto, value, stored?) do
    with {:error, _reason} <- DateTime.from_iso8601(value),
         true <- zones?(selecto) and is_nil(ReadClock.context(selecto)[:timezone]) do
      {:param, value}
    else
      _known -> selecto |> operand({:literal, value}, stored?) |> literal_operand()
    end
  end

  defp literal_operand({:literal, value}), do: {:param, value}
  defp literal_operand(operand), do: operand

  @doc """
  The SQL of a literal operand. Its text stays in the statement, so the same
  expression is the same group key in SELECT and GROUP BY.
  """
  @spec operand_sql(Selecto.t(), DateTime.t()) :: iodata()
  def operand_sql(selecto, instant) do
    case Selecto.AdapterSupport.adapter_name(selecto.adapter) do
      name when name in [:mysql, :mariadb] ->
        ["TIMESTAMP'", instant |> DateTime.to_naive() |> NaiveDateTime.to_string(), "'"]

      _name ->
        text = ["'", DateTime.to_iso8601(instant), "'"]
        render(selecto, :cast, text, "utc_datetime", [])
    end
  end

  @doc """
  The same beside a column. PostgreSQL then reads a text of no type as the
  column's: an instant, or its UTC for a timestamp without a zone.
  """
  @spec stored_operand_sql(Selecto.t(), DateTime.t()) :: iodata()
  def stored_operand_sql(selecto, instant) do
    if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :postgresql,
      do: ["'", DateTime.to_iso8601(instant), "'"],
      else: operand_sql(selecto, instant)
  end

  @doc "Whether the operands of one expression mix both kinds, and the adapter tells them apart."
  @spec mixed?(Selecto.t(), [term()]) :: boolean()
  def mixed?(selecto, selectors) do
    selectors = Enum.reject(selectors, &is_nil/1)
    kinds = if zones?(selecto), do: Enum.map(selectors, &kind(selecto, &1)), else: []

    (:zoned in kinds and :zoneless in kinds) or
      (length(kinds) > 1 and
         Enum.any?(Enum.zip(selectors, kinds), fn {selector, kind} ->
           kind == :zoned and undeclared?(selecto, selector)
         end))
  end

  @doc "The SQL of the selector as an instant."
  @spec read(Selecto.t(), term(), iodata()) :: iodata()
  def read(selecto, {:computed_value, ["field", path]}, sql), do: read(selecto, path, sql)

  def read(selecto, selector, sql) do
    case zones?(selecto) && kind(selecto, selector) do
      :zoneless ->
        from_utc(selecto, sql)

      :zoned ->
        if undeclared?(selecto, selector),
          do: render(selecto, :stored_instant, sql, nil, []),
          else: sql

      _other ->
        sql
    end
  end

  # A DuckDB table read from a file often has UTC timestamps without a zone that
  # the domain does not declare as such. DuckDB can look at the type.
  defp undeclared?(selecto, field) when is_binary(field) or is_atom(field) do
    duckdb?(selecto) and is_nil(computed_expression(selecto, field))
  end

  defp undeclared?(selecto, {tag, field}) when tag in [:field, :ref],
    do: undeclared?(selecto, field)

  defp undeclared?(_selecto, _selector), do: false

  @doc "The SQL of two compared values, both as instants when one of them has a zone."
  @spec align(Selecto.t(), {term(), iodata()}, {term(), iodata()}) :: {iodata(), iodata()}
  def align(selecto, {left, left_sql}, {right, right_sql}) do
    if mixed?(selecto, [left, right]),
      do: {read(selecto, left, left_sql), read(selecto, right, right_sql)},
      else: {left_sql, right_sql}
  end

  @doc "The SQL of two joined columns, both as instants when they store them differently."
  @spec align_columns(Selecto.t(), {joined_kind(), iodata()}, {joined_kind(), iodata()}) ::
          {iodata(), iodata()}
  def align_columns(selecto, {{:text, _} = left, left_sql}, {right, right_sql}),
    do: TimeText.align_columns(selecto, {left, left_sql}, {right, right_sql})

  def align_columns(selecto, {left, left_sql}, {right, right_sql}) do
    if zones?(selecto) and left != nil and right != nil and
         (left != right or (left == :zoned and duckdb?(selecto))),
       do: {joined(selecto, left, left_sql), joined(selecto, right, right_sql)},
       else: {left_sql, right_sql}
  end

  # The domain of a DuckDB table may not declare how it stores them (undeclared?/2).
  defp joined(selecto, :zoneless, sql), do: from_utc(selecto, sql)

  defp joined(selecto, :zoned, sql),
    do: if(duckdb?(selecto), do: render(selecto, :stored_instant, sql, nil, []), else: sql)

  @doc "How a column of a joined relation holds its instants; `relation` declares it, if known."
  @spec joined_kind(Selecto.t(), term(), term(), map() | nil) :: joined_kind()
  def joined_kind(selecto, join, field, relation \\ nil) do
    columns = (is_map(relation) && Map.get(relation, :columns)) || %{}

    case Enum.find(columns, fn {name, _column} -> to_string(name) == to_string(field) end) do
      {_name, column} when not is_map_key(column, :computed) -> stored_kind(selecto, column)
      _other when join in [:selecto_root, "selecto_root", nil] -> query_column(selecto, field)
      _other -> query_column(selecto, "#{join}.#{field}")
    end
  end

  defp query_column(selecto, name) do
    column = selecto.config |> Map.get(:columns, %{}) |> Map.get(to_string(name))
    stored_kind(selecto, declare_storage(selecto, column))
  end

  defp stored_kind(selecto, column) do
    case TimeText.column_kind(selecto, column) do
      nil -> column_kind(column)
      kind -> {:text, kind}
    end
  end

  @doc "The SQL of a value compared with the column that a nested query returns."
  @spec align_query(Selecto.t(), term(), iodata(), Selecto.t()) :: iodata()
  def align_query(selecto, selector, sql, %{set: %{selected: [column]}} = query),
    do: convert(selecto, sql, kind(selecto, selector), kind(query, column))

  def align_query(_selecto, _selector, sql, _query), do: sql

  @doc "The SQL of a value of one kind as the other."
  @spec convert(Selecto.t(), iodata(), kind(), kind()) :: iodata()
  def convert(selecto, sql, from, to) do
    case zones?(selecto) and {from, to} do
      {:zoneless, :zoned} -> from_utc(selecto, sql)
      {:zoned, :zoneless} -> render(selecto, :calendar_bound, sql, "naive_utc", [])
      _same -> sql
    end
  end

  @doc "Timestamp SQL that holds UTC, as an instant."
  @spec from_utc(Selecto.t(), iodata()) :: iodata()
  def from_utc(selecto, sql), do: from_zone(selecto, sql, ["'UTC'"])

  defp from_zone(selecto, sql, zone), do: render(selecto, :calendar_bound, sql, "instant", zone)

  @doc "SQL of a date, a local timestamp or text as an instant, read in the effective zone."
  @spec cast(Selecto.t(), list(), iodata()) :: iodata()
  def cast(selecto, value, sql) do
    zone = if not instant_value?(selecto, value), do: zone(selecto)

    cond do
      # MariaDB's own cast ignores the offset of a text.
      mariadb_text?(selecto, value) -> render(selecto, :text_instant, sql, "utc_datetime", [])
      is_nil(zone) -> render(selecto, :cast, sql, "utc_datetime", [])
      local?(selecto, value) -> from_zone(selecto, sql, [zone])
      true -> render(selecto, :text_instant, sql, "utc_datetime", [zone])
    end
  end

  @doc "Whether a computed value is a date or a local time; nil for any other value."
  @spec local_kind(Selecto.t(), list()) :: :date | :time | nil
  def local_kind(selecto, ["field", path]) do
    column = Selecto.field(selecto, path)

    cond do
      column?(column) or not Temporal.date_like?(column) -> nil
      to_string(column.type) == "date" -> :date
      true -> :time
    end
  end

  def local_kind(_selecto, ["cast", _value, "date"]), do: :date
  def local_kind(_selecto, ["literal", _value, "date" | _inferred]), do: :date
  def local_kind(selecto, ["nullif", value, _null]), do: local_kind(selecto, value)
  def local_kind(selecto, ["coalesce" | values]), do: common_local_kind(selecto, values)

  def local_kind(selecto, ["case" | branches]),
    do: common_local_kind(selecto, Enum.map(branches, &List.last/1))

  def local_kind(_selecto, _value), do: nil

  defp common_local_kind(selecto, values),
    do: Enum.find_value(values, &local_kind(selecto, &1))

  @doc """
  The SQL and parameters of a date or local time as the instant at which it
  starts in the effective zone. Any other value stays as it is, and so does
  every value in UTC, where it holds that instant already.

  A day starts at its first midnight, or where a clock change skips midnight,
  with the change. SQL reads a midnight that occurs twice as the later one, so
  the end of the day before is read too, and the earlier of both is taken.
  """
  @spec local_start(Selecto.t(), list(), iodata(), list()) :: {iodata(), list()}
  def local_start(selecto, value, sql, params) do
    kind = local_kind(selecto, value)
    zone = if kind, do: zone_path(selecto)

    cond do
      is_nil(kind) or utc?(selecto, zone) ->
        {sql, params}

      kind == :time ->
        {from_zone(selecto, sql, zone), params}

      true ->
        midnight = ["CAST(", sql, " AS TIMESTAMP)"]
        before = ["CAST(", midnight, " - INTERVAL '1 microsecond' AS TIMESTAMP)"]

        {[
           ["LEAST(", from_zone(selecto, midnight, zone), ", "],
           [from_zone(selecto, before, zone), " + INTERVAL '1 microsecond')"]
         ], params ++ params}
    end
  end

  @doc "How `local_start/4` returns a date or a local time; nil for any other value."
  @spec local_start_kind(Selecto.t(), list()) :: kind()
  def local_start_kind(selecto, value) do
    if local_kind(selecto, value),
      do: if(utc?(selecto, zone_path(selecto)), do: :zoneless, else: :zoned)
  end

  defp zone_path(selecto) do
    case zone(selecto) do
      nil -> []
      zone -> [zone]
    end
  end

  defp utc?(selecto, zone),
    do: not zones?(selecto) or IO.iodata_to_binary(zone) in ["'UTC'", "'Etc/UTC'"]

  defp mariadb_text?(selecto, value) do
    Selecto.AdapterSupport.adapter_name(selecto.adapter) == :mariadb and
      not instant_value?(selecto, value) and not local?(selecto, value)
  end

  defp local?(_selecto, ["cast", _value, "date"]), do: true

  defp local?(selecto, ["field", path]),
    do: Temporal.date_like?(Selecto.field(selecto, path))

  defp local?(_selecto, _value), do: false

  @doc "Instant SQL as a date in the effective zone."
  @spec date(Selecto.t(), iodata()) :: iodata()
  def date(selecto, sql) do
    case {zone(selecto), Selecto.AdapterSupport.adapter_name(selecto.adapter)} do
      # SQLite keeps both as text, so a cast would leave the time.
      {nil, :sqlite} ->
        render(selecto, :instant_date, sql, "date", [])

      {nil, _name} ->
        render(selecto, :cast, sql, "date", [])

      {zone, _name} ->
        local = render(selecto, :local_clock, sql, nil, [zone])
        render(selecto, :cast, local, "date", [])
    end
  end

  @doc "Instant SQL as text in the effective zone, with its offset when `offset` holds."
  @spec text(Selecto.t(), iodata(), boolean() | iodata()) :: iodata()
  def text(selecto, sql, offset) do
    zone = zone(selecto)

    if not zones?(selecto) or (is_nil(zone) and offset == true),
      do: render(selecto, :cast, sql, "string", []),
      else: render(selecto, :instant_text, sql, "string", [zone, offset])
  end

  @doc """
  What an instant is made of, to tell whether its text has an offset: true for a
  value with a zone, false for one without, or the name of a DuckDB field whose
  storage the domain does not declare.
  """
  @spec parts(Selecto.t(), term()) :: [boolean() | String.t()]
  def parts(selecto, {:computed_value, value}), do: value_parts(selecto, value)
  def parts(selecto, {:nullif, [value | _null]}), do: parts(selecto, value)

  def parts(selecto, {function, selectors})
      when function in [:coalesce, :greatest, :least] and is_list(selectors),
      do: Enum.flat_map(selectors, &parts(selecto, &1))

  def parts(selecto, {:case, pairs}), do: parts(selecto, {:case, pairs, nil})

  def parts(selecto, {:case, pairs, else_clause}),
    do: pairs |> results(else_clause) |> Enum.flat_map(&parts(selecto, &1))

  def parts(selecto, {tag, field}) when tag in [:field, :ref, :min, :max],
    do: parts(selecto, field)

  def parts(selecto, field) when is_binary(field) or (is_atom(field) and field != nil) do
    case {kind(selecto, field), computed_expression(selecto, field)} do
      {nil, _expression} -> []
      {_kind, [_ | _] = expression} -> value_parts(Provenance.declared_body(selecto), expression)
      {:zoneless, nil} -> [false]
      {:zoned, nil} -> [if(duckdb?(selecto), do: to_string(field), else: true)]
    end
  end

  def parts(selecto, selector), do: if(kind(selecto, selector), do: [true], else: [])

  defp value_parts(selecto, ["field", path]), do: parts(selecto, path)
  defp value_parts(selecto, ["nullif", value, _null]), do: value_parts(selecto, value)

  defp value_parts(selecto, [op | values]) when op in ["coalesce", "temporal_coalesce"],
    do: Enum.flat_map(values, &value_parts(selecto, &1))

  defp value_parts(selecto, ["case" | branches]),
    do: Enum.flat_map(branches, fn [_condition, value] -> value_parts(selecto, value) end)

  # DuckDB wrote the text of a typed literal or a cast without an offset.
  defp value_parts(selecto, value),
    do: if(instant_value?(selecto, value), do: [not duckdb?(selecto)], else: [])

  defp computed_expression(selecto, field) do
    case Selecto.field(selecto, field) do
      %{computed: %{expression: expression}} -> expression
      _stored -> nil
    end
  end

  defp sqlite?(selecto), do: Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite
  defp duckdb?(selecto), do: Selecto.AdapterSupport.adapter_name(selecto.adapter) == :duckdb

  # None while a query is only compiled, or read without a clock sample: the
  # session that runs it then decides. The other databases keep UTC, and convert
  # to no other zone.
  defp zone(selecto) do
    zone = if not ReadClock.unresolved?(selecto), do: ReadClock.context(selecto)[:timezone]

    cond do
      zones?(selecto) -> zone && ReadClock.zone_literal(zone)
      zone in [nil, "UTC", "Etc/UTC"] -> nil
      true -> ScopeRefusal.unsupported!(no_zones(selecto))
    end
  end

  defp no_zones(selecto) do
    Selecto.Error.validation_error(
      "This database cannot cast between instants and local times in the query's time zone",
      %{
        unsupported_feature: :computed_value,
        adapter: Selecto.AdapterSupport.adapter_name(selecto.adapter)
      }
    )
  end

  defp render(selecto, operation, sql, type, path) do
    fragment = %ComputedValue{operation: operation, expression: sql, type: type, path: path}

    case Selecto.DialectSupport.render_computed_value(selecto.adapter, fragment, selecto) do
      {:ok, rendered} -> rendered
      {:error, error} -> ScopeRefusal.unsupported!(error)
    end
  end
end
