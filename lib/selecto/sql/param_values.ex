defmodule Selecto.SQL.ParamValues do
  @moduledoc false

  # Values a dialect would get wrong. Bound anyway, the server stores or
  # compares something else: MySQL and MariaDB take a NaN Decimal as 0, and
  # compare a Decimal needing more than nine 9-digit words (more than 81 integer
  # digits, or 72 after the point; measured live) as another number; MariaDB stores a year past 9999 as
  # a zero date; SQLite keeps a NaN as text and takes a Decimal that overflows
  # a double as an infinity, and a nonzero one that underflows as 0. Every other value binds as it always did: a
  # Decimal.div result or a 20-digit decimal keeps working. An adapter refuses
  # such a value typed before it is bound, in reads (parameter_placeholder/2)
  # and in writes (where a server rounding a value to its column's scale is
  # the column's own behaviour, so only :finite applies).
  #
  # Rules (keyword list):
  #   decimal: :finite  - finite
  #   decimal: :mysql   - finite, its integer and fraction parts within nine 9-digit words
  #   decimal: :double  - finite, neither overflowing a double nor a nonzero value underflowing to 0
  #   years: true       - Date, NaiveDateTime and DateTime years in 0..9999
  #   float_atoms: true - :nan, :inf and :"-inf" (PostgreSQL's float specials)
  #   uuid_text: true   - writes only: a :uuid field's text must read as a UUID
  #   scalars: true     - writes only: a value must be one of its field's type
  #                       (Selecto.SQL.ScalarTypes)

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.SQL.ScalarTypes

  @float_atoms [:nan, :inf, :"-inf"]

  @doc false
  @spec check(term(), keyword()) :: :ok | {:error, String.t(), atom()}
  def check(%Decimal{coef: coef} = decimal, rules) do
    case Keyword.get(rules, :decimal) do
      nil -> :ok
      _rule when not is_integer(coef) -> non_finite()
      :finite -> :ok
      :mysql -> mysql_decimal(decimal)
      :double -> double_decimal(decimal)
    end
  end

  def check(%module{year: year}, rules) when module in [Date, NaiveDateTime, DateTime] do
    if Keyword.get(rules, :years, false) and year not in 0..9999,
      do: {:error, "cannot bind a date or datetime outside the years 0 to 9999", :date_range},
      else: :ok
  end

  def check(value, rules) when value in @float_atoms do
    if Keyword.get(rules, :float_atoms, false),
      do: {:error, "cannot bind a NaN or infinite float parameter", :float_non_finite},
      else: :ok
  end

  def check(_value, _rules), do: :ok

  @doc false
  # Raises the read-side refusal (typed through every execute entry point).
  def refuse!(value, rules, adapter) do
    case check(value, rules) do
      :ok -> :ok
      {:error, message, feature} -> refusal!(adapter, message, feature)
    end
  end

  @doc false
  # The first value of a write (its assignments, predicate, batch commands or
  # graph nodes, walked through) the dialect cannot bind, as a write error.
  # `opts[:context]` resolves `{:context, key}` assignments for the :uuid rule.
  @spec write_refusal(term(), keyword(), atom(), keyword()) ::
          :ok | {:error, Selecto.Write.Error.t()}
  def write_refusal(write, rules, adapter, opts \\ []) do
    found =
      find(write, rules) ||
        if(rules[:uuid_text] || rules[:scalars],
          do: field_refusal(write, Keyword.get(opts, :context) || %{}, rules)
        )

    case found do
      nil ->
        :ok

      {:scalar, field, type} ->
        {:error,
         Selecto.Write.Error.new(:invalid_value, "the value is not one of the column's type",
           details: %{field: to_string(field), type: type}
         )}

      {message, feature} ->
        {:error,
         Selecto.Write.Error.new(:invalid_value, adapter_label(adapter) <> " " <> message,
           details: %{
             adapter: adapter,
             unsupported_feature: feature,
             reason: :parameter_unbindable
           }
         )}
    end
  end

  # The first value that its field does not take. A :uuid field (by the
  # command's metadata field_types, or its graph node's) written as text,
  # literal or from the write's context, must read as a UUID, as a read
  # filter's text must; 16 bytes are a raw UUID (BINARY(16) or BLOB storage)
  # and bind as given.
  defp field_refusal(%Selecto.Write.Batch{commands: commands}, context, rules),
    do: Enum.find_value(commands, &field_refusal(&1, context, rules))

  defp field_refusal(%Selecto.Write.Graph{nodes: nodes}, context, rules) do
    Enum.find_value(nodes, fn
      %Selecto.Write.Graph.Node{rows: rows, field_types: types} when is_list(rows) ->
        commands =
          for %Selecto.Write.Graph.Row{command: %Selecto.Write.Command{} = command} <- rows,
              do: command

        # The rows of a node mostly have the same types, which are named once for all.
        commands
        |> Enum.chunk_by(&field_types/1)
        |> Enum.find_value(fn [command | _] = alike ->
          named = named_types(types, field_types(command))
          Enum.find_value(alike, &command_refusal(&1, named, context, rules))
        end)

      _node ->
        nil
    end)
  end

  defp field_refusal(%Selecto.Write.Command{} = command, context, rules),
    do: command_refusal(command, named_types(%{}, field_types(command)), context, rules)

  defp field_refusal(_write, _context, _rules), do: nil

  defp field_types(%Selecto.Write.Command{metadata: metadata}),
    do: Map.get(metadata || %{}, :field_types) || %{}

  defp named_types(node_types, types) do
    (node_types || %{})
    |> Map.merge(types)
    |> Map.new(fn {field, type} -> {to_string(field), type} end)
  end

  defp command_refusal(%Selecto.Write.Command{assignments: assignments}, types, context, rules) do
    Enum.find_value(assignments, fn
      %{field: field, value: value} ->
        assigned_refusal(value, context, types, field, rules)

      _assignment ->
        nil
    end)
  end

  defp assigned({:literal, value}, _context), do: {:ok, value}

  defp assigned({:context, key}, context) when is_map(context) and not is_struct(context) do
    Enum.find_value(context, :none, fn {context_key, value} ->
      if to_string(context_key) == to_string(key), do: {:ok, value}
    end)
  end

  defp assigned(_value, _context), do: :none

  defp uuid_text?(value) when byte_size(value) == 16, do: true

  defp uuid_text?(value) do
    String.valid?(value) and match?({:ok, _}, UUID.info(value))
  end

  defp find(%Decimal{} = value, rules), do: found(value, rules)
  defp find(%Date{} = value, rules), do: found(value, rules)
  defp find(%NaiveDateTime{} = value, rules), do: found(value, rules)
  defp find(%DateTime{} = value, rules), do: found(value, rules)
  defp find(value, rules) when is_atom(value), do: found(value, rules)
  defp find(value, rules) when is_struct(value), do: value |> Map.from_struct() |> find(rules)
  defp find(value, rules) when is_map(value), do: Enum.find_value(value, &find(&1, rules))
  defp find(value, rules) when is_tuple(value), do: value |> Tuple.to_list() |> find(rules)

  defp find(value, rules) when is_list(value) do
    if List.improper?(value), do: nil, else: Enum.find_value(value, &find(&1, rules))
  end

  defp find(_value, _rules), do: nil

  defp found(value, rules) do
    case check(value, rules) do
      :ok -> nil
      {:error, message, feature} -> {message, feature}
    end
  end

  @doc false
  # The read-side refusal for a value an adapter finds unbindable itself
  # (MariaDB's comparison_operand/2).
  @spec refusal!(module(), String.t(), term()) :: no_return()
  def refusal!(adapter, message, feature) do
    ScopeRefusal.unsupported!(
      Selecto.Error.validation_error(adapter_label(adapter) <> " " <> message, %{
        adapter: adapter,
        unsupported_feature: feature
      }),
      :parameter_unbindable
    )
  end

  defp non_finite,
    do: {:error, "cannot bind a NaN or infinite decimal parameter", :decimal_non_finite}

  defp adapter_label(:mysql), do: "MySQL"
  defp adapter_label(:mariadb), do: "MariaDB"
  defp adapter_label(:sqlite), do: "SQLite"
  defp adapter_label(:duckdb), do: "DuckDB"
  defp adapter_label(adapter), do: to_string(adapter)

  # DECIMAL(65,30): at most 65 digits, 30 of them after the point.
  # MySQL and MariaDB read a decimal into nine 9-digit words, its integer and
  # fraction parts each in whole words (an integer part of at least one). A
  # value that needs more is cut, and compares as another number (measured
  # live: 30 integer digits hold 45 after the point, 20 hold 54, none 72; a
  # large negative value compared as positive).
  defp mysql_decimal(decimal) do
    {precision, scale} = digits(decimal)
    words = max(ceil_div(precision - scale, 9), 1) + ceil_div(scale, 9)

    if words > 9,
      do: {:error, "cannot bind a decimal of that many digits", :decimal_range},
      else: :ok
  end

  defp ceil_div(n, d), do: div(n + d - 1, d)

  # SQLite reads a number's text keeping 19 significant digits (the rest is
  # cut, not rounded) before it converts it to a double (measured live on
  # 3.53: 1.7976931348623158079e308 stores the largest double,
  # 1.797693134862315808e308 an infinity; 2.470328229206232721e-324 the
  # smallest subnormal, 2.4703282292062327209e-324 0.0). The rule models that
  # read: a value whose 19-digit cut reaches the overflow bound becomes an
  # infinity, a nonzero one whose cut is at or below the underflow bound 0.0;
  # every other value converts to a finite, nonzero double, as SQLite has
  # always stored and compared it.
  @sqlite_digits 19
  @double_overflow %Decimal{sign: 1, coef: 1_797_693_134_862_315_808, exp: 290}
  @double_underflow %Decimal{sign: 1, coef: 2_470_328_229_206_232_720, exp: -342}

  defp double_decimal(%Decimal{coef: 0}), do: :ok

  defp double_decimal(%Decimal{coef: coef, exp: exp}) do
    # Exact: Decimal.abs/1 rounds to the context precision (28 digits).
    count = length(Integer.digits(coef))
    cut = max(count - @sqlite_digits, 0)
    magnitude = %Decimal{sign: 1, coef: div(coef, Integer.pow(10, cut)), exp: exp + cut}

    cond do
      Decimal.compare(magnitude, @double_overflow) != :lt ->
        {:error, "cannot bind a decimal that overflows a double", :decimal_range}

      Decimal.compare(magnitude, @double_underflow) != :gt ->
        {:error, "cannot bind a nonzero decimal that underflows a double to 0", :decimal_range}

      true ->
        :ok
    end
  end

  defp digits(%Decimal{coef: 0}), do: {1, 0}

  defp digits(decimal) do
    {coefficient, exponent} = stripped(decimal)
    count = length(Integer.digits(coefficient))
    scale = max(-exponent, 0)
    integer_digits = max(count + exponent, 0)
    {max(integer_digits + scale, 1), scale}
  end

  defp stripped(%Decimal{coef: coefficient, exp: exponent}), do: strip(coefficient, exponent)

  defp strip(coefficient, exponent) when coefficient != 0 and rem(coefficient, 10) == 0,
    do: strip(div(coefficient, 10), exponent + 1)

  defp strip(coefficient, exponent), do: {coefficient, exponent}

  defp assigned_refusal(value, context, types, field, rules) do
    with {:ok, value} <- assigned(value, context),
         type when not is_nil(type) <- Map.get(types, to_string(field)) do
      cond do
        rules[:uuid_text] && type in [:uuid, "uuid"] && is_binary(value) && not uuid_text?(value) ->
          {"cannot write text that is no UUID to a :uuid field", :uuid_text}

        rules[:scalars] && not ScalarTypes.valid?(type, value) ->
          {:scalar, field, type}

        true ->
          nil
      end
    else
      _undeclared -> nil
    end
  end
end
