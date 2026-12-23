defmodule Selecto.Builder.TimeText do
  @moduledoc false

  # Timestamps that the database keeps as text compare as times
  # (Selecto.Dialect.TimeText). On every other database `kind/2` is nil and the
  # SQL stays as it is.

  alias Selecto.AdapterSupport
  alias Selecto.Builder.Instant
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Dialect.TimeText
  alias Selecto.DialectSupport
  alias Selecto.Temporal

  @instants ~w(utc_datetime utc_datetime_usec timestamptz)
  @clocks ~w(naive_datetime naive_datetime_usec datetime timestamp)
  @functions [:coalesce, :nullif, :greatest, :least, :case, :min, :max]
  @unguarded {__MODULE__, :unguarded}

  @type kind :: TimeText.kind() | nil

  @doc "How a column of this configuration holds its times as text; nil for any other."
  @spec column_kind(Selecto.t(), term()) :: kind()
  def column_kind(selecto, %{type: type} = column) when not is_nil(type) do
    with kind when kind != nil <- type_kind(type),
         false <- Instant.epoch?(column),
         true <- text_times?(selecto) do
      kind
    else
      _other -> nil
    end
  end

  def column_kind(_selecto, _column), do: nil

  @doc "The same for a type alone."
  @spec type_kind(term()) :: kind()
  def type_kind(type) when is_atom(type) or is_binary(type) do
    case to_string(type) do
      name when name in @instants -> :instant
      name when name in @clocks -> :clock
      _other -> nil
    end
  end

  def type_kind(_type), do: nil

  @doc "The same for a selector."
  @spec kind(Selecto.t(), term()) :: kind()
  def kind(selecto, {tag, selector}) when tag in [:field, :ref], do: kind(selecto, selector)

  def kind(selecto, {tag, selector, _alias}) when tag in [:field, :as],
    do: kind(selecto, selector)

  def kind(selecto, selector)
      when is_binary(selector) or (is_atom(selector) and selector not in [nil, true, false]),
      do: if(text_times?(selecto), do: column_kind(selecto, Selecto.field(selecto, selector)))

  def kind(selecto, {function, _argument} = selector) when function in @functions,
    do: expression_kind(selecto, selector)

  def kind(selecto, {:computed_value, _expression} = selector),
    do: expression_kind(selecto, selector)

  def kind(_selecto, _selector), do: nil

  defp expression_kind(selecto, selector) do
    with true <- text_times?(selecto),
         nil <- if(Instant.kind(selecto, selector), do: :instant),
         {:ok, type} <- Selecto.TypeSystem.infer_type(selecto, selector) do
      type_kind(type)
    else
      :instant -> :instant
      _other -> nil
    end
  end

  @doc "Whether the database keeps timestamps as text."
  @spec text_times?(Selecto.t()) :: boolean()
  def text_times?(selecto) do
    AdapterSupport.adapter_name(selecto.adapter) == :sqlite and
      DialectSupport.time_text?(selecto.adapter)
  end

  @doc """
  The comparison of a column or expression with values that a filter took, or nil
  when it compares as before. Text that is no time is refused.
  """
  @spec compare(Selecto.t(), map(), iodata(), String.t(), [term()]) :: iodata() | nil
  def compare(selecto, conf, sql, operator, values) do
    if kind = column_kind(selecto, conf) do
      render(selecto, %TimeText{
        operation: :compare,
        kind: kind,
        expression: sql,
        operator: operator,
        values: Enum.map(values, &time(&1, conf)),
        column?: stored?(conf) and not Process.get(@unguarded, false)
      })
    end
  end

  defp stored?(conf),
    do: conf[:expression] != true and is_nil(conf[:select]) and not is_nil(conf[:field])

  defp time(nil, _conf), do: nil
  defp time(%Selecto.SQL.TypedParam{value: value}, conf), do: time(value, conf)

  defp time(value, conf) do
    case Temporal.time(value) do
      {_kind, time} ->
        time

      :error ->
        ScopeRefusal.unsupported!(
          Selecto.Error.validation_error("Filter value is not a valid date or datetime", %{
            type: Map.get(conf, :type),
            unsupported_feature: :filter_value
          }),
          :invalid_filter_value
        )
    end
  end

  @doc """
  Builds without the conditions that help an index: under a NOT they would hold
  for text that is no time.
  """
  @spec unguarded((-> result)) :: result when result: term()
  def unguarded(fun) do
    before = Process.put(@unguarded, true)

    try do
      fun.()
    after
      if before, do: Process.put(@unguarded, before), else: Process.delete(@unguarded)
    end
  end

  @doc "The SQL of a selector as a value that sorts and groups by time."
  @spec key(Selecto.t(), term(), iodata()) :: iodata()
  def key(selecto, selector, sql), do: key_sql(selecto, kind(selecto, selector), sql)

  @spec key_sql(Selecto.t(), kind(), Selecto.SQL.Params.fragment()) :: iodata()
  def key_sql(_selecto, nil, sql), do: sql

  def key_sql(selecto, kind, sql),
    do: render(selecto, %TimeText{operation: :key, kind: kind, expression: sql})

  @doc "The SQL of two compared selectors, by time when both are times or one is a date; else nil."
  @spec align(Selecto.t(), {term(), iodata()}, {term(), iodata()}) :: {iodata(), iodata()} | nil
  def align(selecto, {left, left_sql}, {right, right_sql}) do
    if text_times?(selecto),
      do:
        keys(
          selecto,
          {kind(selecto, left) || date_kind(selecto, left), left_sql},
          {kind(selecto, right) || date_kind(selecto, right), right_sql}
        )
  end

  defp keys(_selecto, {left, _left_sql}, {right, _right_sql})
       when is_nil(left) or is_nil(right) or (left == :date and right == :date),
       do: nil

  defp keys(selecto, {left, left_sql}, {right, right_sql}),
    do: {key_sql(selecto, as_time(left), left_sql), key_sql(selecto, as_time(right), right_sql)}

  defp as_time(:date), do: :clock
  defp as_time(kind), do: kind

  defp date_kind(selecto, {tag, field}) when tag in [:field, :ref], do: date_kind(selecto, field)

  defp date_kind(selecto, field) when is_binary(field) or is_atom(field) do
    if match?(%{type: type} when type in [:date, "date"], Selecto.field(selecto, field)),
      do: :date
  end

  defp date_kind(_selecto, _selector), do: nil

  @doc "The SQL of a selector as a value that is the same text for the same time."
  @spec canonical(Selecto.t(), term(), iodata()) :: iodata()
  def canonical(selecto, selector, sql) do
    case kind(selecto, selector) do
      nil -> sql
      kind -> render(selecto, %TimeText{operation: :canonical, kind: kind, expression: sql})
    end
  end

  @doc "`NULLIF` of two times, or of a time and a value or a date; else nil."
  @spec nullif(Selecto.t(), [term()], [iodata()]) :: iodata() | nil
  def nullif(selecto, [left, right], [left_sql, right_sql]) do
    if text_times?(selecto) do
      kinds = {kind(selecto, left), kind(selecto, right)}

      case kinds do
        {nil, nil} ->
          nil

        {left_kind, right_kind} ->
          left_kind = left_kind || operand_kind(selecto, left, right_kind)
          right_kind = right_kind || operand_kind(selecto, right, left_kind)

          if left_kind && right_kind do
            [
              ["(CASE WHEN ", key_sql(selecto, left_kind, left_sql), " = "],
              [key_sql(selecto, right_kind, right_sql), " THEN NULL ELSE ", left_sql, " END)"]
            ]
          end
      end
    end
  end

  def nullif(_selecto, _selectors, _parts), do: nil

  defp operand_kind(selecto, {:computed_value, ["field", field]}, kind),
    do: operand_kind(selecto, field, kind)

  defp operand_kind(_selecto, {:computed_value, ["literal", value | _type]}, kind),
    do: value_kind(value, kind)

  defp operand_kind(_selecto, {tag, value}, kind) when tag in [:literal, :param],
    do: value_kind(value, kind)

  defp operand_kind(selecto, selector, _kind),
    do: if(date_kind(selecto, selector), do: :clock)

  defp value_kind(value, kind) do
    _time = time(value, %{type: kind})
    kind
  end

  @doc "A time beside the values that it is compared with, all as keys; nil for another selector."
  @spec simple_case(Selecto.t(), term(), iodata()) :: {iodata(), (term() -> iodata())} | nil
  def simple_case(selecto, selector, sql) do
    if kind = kind(selecto, selector) do
      {key_sql(selecto, kind, sql),
       fn value ->
         _time = time(value, %{type: kind})
         key_sql(selecto, kind, {:param, value})
       end}
    end
  end

  @doc "Two joined columns by time, when both hold times; else as they are."
  @spec align_columns(Selecto.t(), {term(), iodata()}, {term(), iodata()}) ::
          {iodata(), iodata()}
  def align_columns(selecto, {{:text, left}, left_sql}, {{:text, right}, right_sql}),
    do: {key_sql(selecto, left, left_sql), key_sql(selecto, right, right_sql)}

  def align_columns(_selecto, {_left, left_sql}, {_right, right_sql}), do: {left_sql, right_sql}

  @doc """
  What follows from the equality of two joined columns, so that each can be looked
  up by its index: ` AND ...`, or nothing when they are not times as text.
  """
  @spec join_guard(Selecto.t(), {term(), iodata()}, {term(), iodata()}) :: iodata()
  def join_guard(selecto, {{:text, left}, left_sql}, {{:text, right}, right_sql}) do
    kind = if :instant in [left, right], do: :instant, else: :clock

    guard =
      render(selecto, %TimeText{operation: :guard, kind: kind, values: [left_sql, right_sql]})

    [" AND ", guard]
  end

  def join_guard(_selecto, _left, _right), do: []

  @doc "A nested query's column by time, beside the value that is looked up in it."
  @spec align_query(Selecto.t(), term(), iodata(), Selecto.t(), (-> iodata()), String.t()) ::
          {iodata(), iodata()} | nil
  def align_query(selecto, selector, sql, %{set: %{selected: [column]}} = query, named, name) do
    with left when left != nil <- kind(selecto, selector),
         right when right != nil <- kind(query, column) do
      name = selecto.adapter.quote_identifier(name)

      {key_sql(selecto, left, sql),
       ["(SELECT ", key_sql(selecto, right, name), " FROM (", named.(), ") AS selecto_times)"]}
    else
      _other -> nil
    end
  end

  def align_query(_selecto, _selector, _sql, _query, _named, _name), do: nil

  @doc """
  The arguments of a function that returns the least or greatest of them, each
  behind its time, and what takes the time off the result again.
  """
  @spec extreme(Selecto.t(), atom(), [term()], [iodata()]) ::
          {[iodata()], (iodata() -> iodata())}
  def extreme(selecto, function, selectors, parts)
      when function in [:min, :max, :greatest, :least] do
    case Enum.find_value(selectors, &kind(selecto, &1)) do
      nil ->
        {parts, &Function.identity/1}

      kind ->
        {Enum.map(
           parts,
           &render(selecto, %TimeText{operation: :tag, kind: kind, expression: &1})
         ), &render(selecto, %TimeText{operation: :untag, kind: kind, expression: &1})}
    end
  end

  def extreme(_selecto, _function, _selectors, parts), do: {parts, &Function.identity/1}

  defp render(selecto, fragment) do
    case DialectSupport.render_time_text(selecto.adapter, fragment, selecto) do
      {:ok, sql} -> sql
      {:error, %Selecto.Error{} = error} -> ScopeRefusal.unsupported!(error)
      {:error, reason} -> raise ArgumentError, "unsupported time as text: #{inspect(reason)}"
    end
  end
end
