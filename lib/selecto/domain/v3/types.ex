defmodule Selecto.Domain.V3.Types do
  @moduledoc """
  Domain v3 type compatibility, expression typing, computed column typing, and
  filter comparison checks.

  Exact port of `selecto-protocol/internal/domainv3/types.go`.
  """

  alias Selecto.Domain.V3.Values

  @numbers %{"integer" => 1, "bigint" => 1, "decimal" => 2, "float" => 3}

  @units %{
    "day" => "days_between",
    "hour" => "hours_between",
    "fractional_day" => "fractional_days_between"
  }

  @spec is_number?(String.t()) :: boolean()
  def is_number?(kind), do: Map.get(@numbers, kind, 0) > 0

  @spec is_text?(String.t()) :: boolean()
  def is_text?(kind), do: kind in ["string", "citext"]

  @spec is_day?(String.t()) :: boolean()
  def is_day?(kind), do: kind == "date" or String.ends_with?(kind, "_datetime")

  @doc "Reports a day or a time on one, as the database keeps it and compares it with others."
  @spec is_moment?(String.t()) :: boolean()
  def is_moment?(kind), do: is_day?(kind) and kind != "epoch_datetime"

  @spec is_array?(String.t()) :: boolean()
  def is_array?(kind), do: String.starts_with?(kind, "array")

  @spec is_json?(String.t()) :: boolean()
  def is_json?(kind), do: kind == "json"

  @doc "Reports whether a number of `kind` is exact (not float)."
  @spec is_exact?(String.t()) :: boolean()
  def is_exact?(kind), do: is_number?(kind) and kind != "float"

  @doc "Reports whether two values of `kind` have an ordering."
  @spec has_order?(String.t()) :: boolean()
  def has_order?(kind), do: kind != "unknown" and not is_json?(kind) and not is_array?(kind)

  @doc "Reports whether each value of `kind` has a single text form."
  @spec is_written?(String.t()) :: boolean()
  def is_written?(kind), do: has_order?(kind) and kind != "binary"

  @doc "Collapses integer/bigint for key comparison checks."
  @spec key_kind(String.t()) :: String.t()
  def key_kind(kind) when kind in ["integer", "bigint"], do: "integer"
  def key_kind(kind), do: kind

  @doc "Reports whether a value of type `kind` may stand where `meant` is expected."
  @spec stands_for?(String.t(), String.t()) :: boolean()
  def stands_for?(kind, meant) do
    kind == "" or meant == "" or kind == meant or
      (is_text?(kind) and is_text?(meant)) or
      (is_number?(kind) and Map.get(@numbers, kind, 0) <= Map.get(@numbers, meant, 0))
  end

  @doc "Returns the type string of a column map (including `array of <items>`)."
  @spec kind_of(map() | nil) :: String.t()
  def kind_of(%{"type" => "array"} = column), do: "array of " <> text(Map.get(column, "items"))
  def kind_of(%{"type" => t}) when is_binary(t), do: t
  def kind_of(_), do: ""

  @doc "Returns the type of the column at `path` from table `id`, or `\"\"`."
  @spec kind_at(map(), String.t(), String.t()) :: String.t()
  def kind_at(d, id, path) do
    kind_of(Selecto.Domain.V3.Check.resolve(d, id, path))
  end

  @doc """
  Computes `{d, type}` for an expression value over table `from` (with `before`
  for `previous`), recording any `value_type_mismatch` findings on `d`.
  """
  @spec type_of(map(), String.t(), String.t(), term(), String.t()) :: {map(), String.t()}
  def type_of(d, from, before, value, at) when is_list(value) and length(value) >= 1 do
    name = text(Enum.at(value, 0))

    case name do
      "field" ->
        {d, kind_at(d, from, text(Enum.at(value, 1)))}

      "previous" ->
        col =
          d.tables
          |> Map.get(before, %{})
          |> Map.get("columns", %{})
          |> Map.get(text(Enum.at(value, 1)))

        {d, kind_of(col)}

      "now" ->
        {d, "utc_datetime"}

      "literal" ->
        {d, fixed_type(Enum.at(value, 1), text(Enum.at(value, 2)))}

      "json_text" ->
        kind = kind_at(d, from, text(Enum.at(value, 1)))

        d =
          if kind != "" and kind != "json" do
            Selecto.Domain.V3.Check.add(
              d,
              "value_type_mismatch",
              at,
              "json_text takes json, and gets #{kind}"
            )
          else
            d
          end

        {d, "string"}

      _ ->
        op = operation_spec(name)
        entries = Enum.drop(value, 1)
        parts = if name in ["cast", "round"], do: Enum.take(entries, 1), else: entries
        init_common = if name == "avg", do: "decimal", else: ""

        {d, common} =
          Enum.reduce(parts, {d, init_common}, fn raw_part, {acc_d, acc_common} ->
            part =
              if name == "case" and is_list(raw_part), do: Enum.at(raw_part, 1), else: raw_part

            {acc_d, kind} = type_of(acc_d, from, before, part, at)

            cond do
              kind == "" ->
                {acc_d, acc_common}

              op.takes != nil and not op.takes.(kind) ->
                {Selecto.Domain.V3.Check.add(
                   acc_d,
                   "value_type_mismatch",
                   at,
                   "#{name} takes #{op.what}, and gets #{kind}"
                 ), acc_common}

              op.takes == nil and not stands_for?(acc_common, kind) and
                  not stands_for?(kind, acc_common) ->
                {Selecto.Domain.V3.Check.add(
                   acc_d,
                   "value_type_mismatch",
                   at,
                   "#{name} gives values of one type, and here of #{acc_common} and #{kind}"
                 ), acc_common}

              stands_for?(acc_common, kind) ->
                {acc_d, kind}

              true ->
                {acc_d, acc_common}
            end
          end)

        result_kind =
          cond do
            name == "cast" -> text(Enum.at(value, 2))
            op.gives != "" -> op.gives
            true -> common
          end

        {d, result_kind}
    end
  end

  def type_of(d, _from, _before, _value, _at), do: {d, ""}

  @doc "Determines the type of a literal value."
  @spec fixed_type(term(), String.t()) :: String.t()
  def fixed_type(nil, _named), do: ""

  def fixed_type(value, named) do
    case Values.written(named, value) do
      {:error, _} ->
        ""

      {:ok, _} ->
        cond do
          named != "" -> named
          is_binary(value) -> "string"
          is_boolean(value) -> "boolean"
          true -> "integer"
        end
    end
  end

  @doc "Checks that a computed column's declared type matches its expression/value type."
  @spec computed_type(map(), String.t(), map(), String.t()) :: map()
  def computed_type(d, id, column, at) do
    computed = to_map(Map.get(column, "computed"))
    here = kind_of(column)

    case Map.get(computed, "kind") do
      "expression" ->
        {d, kind} = type_of(d, id, id, Map.get(computed, "expression"), at)
        check_computed_stands_for(d, kind, here, at)

      "call" ->
        form = Selecto.Domain.V3.Check.form_of(d, id, computed) || %{}

        func =
          d.raw
          |> Map.get("functions")
          |> to_map()
          |> Map.get(text(Map.get(computed, "function")))
          |> to_map()

        kind = text(Map.get(form, "returns") || Map.get(func, "returns"))
        check_computed_stands_for(d, kind, here, at)

      "bucket" ->
        {d, kind} = type_of(d, id, id, ["bucket", ["field", Map.get(computed, "field")]], at)
        check_computed_stands_for(d, kind, here, at)

      "temporal_delta" ->
        to_expr =
          if Map.get(computed, "to") == "now",
            do: ["now"],
            else: ["field", Map.get(computed, "to")]

        unit_op = Map.get(@units, Map.get(computed, "unit"), "")

        {d, kind} =
          type_of(d, id, id, [unit_op, ["field", Map.get(computed, "from")], to_expr], at)

        check_computed_stands_for(d, kind, here, at)

      "association_aggregate" ->
        func = text(Map.get(computed, "function"))
        field = text(Map.get(computed, "field"))
        to = Selecto.Domain.V3.Check.leads_to(d, id, text(Map.get(computed, "association")))

        case kind_at(d, to, field) do
          "" ->
            d

          "unknown" ->
            unordered(d, "unknown", field, at)

          _ ->
            {d, kind} = type_of(d, to, id, [func, ["field", field]], at)
            check_computed_stands_for(d, kind, here, at)
        end

      _ ->
        # predicate -> boolean
        check_computed_stands_for(d, "boolean", here, at)
    end
  end

  defp check_computed_stands_for(d, kind, here, at) do
    if stands_for?(kind, here) do
      d
    else
      Selecto.Domain.V3.Check.add(
        d,
        "value_type_mismatch",
        at,
        "the value is of type #{kind}, and the column of type #{here}"
      )
    end
  end

  @doc "Refuses comparison/ordering of a column whose type has no order."
  @spec unordered(map(), String.t(), String.t(), String.t()) :: map()
  def unordered(d, "unknown", path, at) do
    Selecto.Domain.V3.Check.add(
      d,
      "unknown_type_compared",
      at,
      "nothing says how #{path} compares, because its type is unknown"
    )
  end

  def unordered(d, kind, path, at) do
    Selecto.Domain.V3.Check.add(
      d,
      "value_type_mismatch",
      at,
      "#{path} is of type #{kind}, which has no order"
    )
  end

  @doc "Reports `{what, fits?}` for a filter operator and column type."
  @spec suits(String.t(), String.t()) :: {String.t(), boolean()}
  def suits(word, kind) do
    op = operation_spec(String.trim_trailing(word, "_ci"))

    if op.takes == nil do
      {"", has_order?(kind)}
    else
      {op.what, kind == "" or op.takes.(kind)}
    end
  end

  @doc "Checks that every comparison in `filter` suits the types of its operands."
  @spec fits(map(), String.t(), String.t(), term(), String.t()) :: map()
  def fits(d, id, this, filter, at) when is_list(filter) and length(filter) >= 2 do
    op = Enum.at(filter, 0)

    cond do
      op in ["exists", "is_null", "not_null"] ->
        d

      op in ["and", "or"] ->
        filter
        |> Enum.at(1)
        |> to_list()
        |> Enum.reduce(d, fn child, acc -> fits(acc, id, this, child, at) end)

      op == "not" ->
        inner = Enum.at(filter, 1)
        d = denies(d, id, inner, at)
        fits(d, id, this, inner, at)

      true ->
        word = text(op)
        path = text(Enum.at(filter, 1))
        kind = kind_at(d, id, path)

        if kind == "" do
          d
        else
          d =
            case suits(word, kind) do
              {what, false} when kind == "unknown" or what == "" ->
                unordered(d, kind, path, at)

              {what, false} ->
                Selecto.Domain.V3.Check.add(
                  d,
                  "value_type_mismatch",
                  at,
                  "#{word} takes #{what}, and #{path} is of type #{kind}"
                )

              _ ->
                d
            end

          Selecto.Domain.V3.Check.walk_filter(
            filter,
            d,
            fn acc, _ -> acc end,
            fn acc, source, name ->
              table =
                case source do
                  "field" -> id
                  "this" -> this
                  _ -> ""
                end

              other = kind_at(acc, table, name)

              cond do
                other == "unknown" ->
                  unordered(acc, other, name, at)

                kind != "unknown" and not stands_for?(kind, other) and
                    not stands_for?(other, kind) ->
                  Selecto.Domain.V3.Check.add(
                    acc,
                    "value_type_mismatch",
                    at,
                    "#{path} is of type #{kind}, and #{name} of type #{other}"
                  )

                true ->
                  acc
              end
            end,
            fn acc, _, _ -> acc end
          )
        end
    end
  end

  def fits(d, _id, _this, _filter, _at), do: d

  @doc "Checks that each comparator in `comparators` suits the type `kind` of its column."
  @spec suited(map(), term(), String.t(), String.t(), String.t()) :: map()
  def suited(d, comparators, kind, path, at) do
    comparators
    |> Selecto.Domain.V3.Check.str_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {word, i}, acc ->
      if kind == "" or word in ["is_null", "not_null"] do
        acc
      else
        ptr = "#{at}/#{i}"

        case suits(word, kind) do
          {what, false} when kind == "unknown" or what == "" ->
            unordered(acc, kind, path, ptr)

          {what, false} ->
            Selecto.Domain.V3.Check.add(
              acc,
              "value_type_mismatch",
              ptr,
              "#{word} takes #{what}, and #{path} is of type #{kind}"
            )

          _ ->
            acc
        end
      end
    end)
  end

  @doc """
  Checks that each `["param", name]` in `filter` has a type compatible with the
  column beside it (or array/period/JSON as appropriate).
  """
  @spec parameter_types(map(), String.t(), term(), String.t(), map()) :: map()
  def parameter_types(d, id, filter, at, parameters)
      when is_list(filter) and length(filter) >= 2 do
    word = text(Enum.at(filter, 0))

    case word do
      w when w in ["and", "or"] ->
        filter
        |> Enum.at(1)
        |> to_list()
        |> Enum.reduce(d, fn child, acc -> parameter_types(acc, id, child, at, parameters) end)

      "not" ->
        parameter_types(d, id, Enum.at(filter, 1), at, parameters)

      "exists" ->
        to = Selecto.Domain.V3.Check.reach(d, id, text(Enum.at(filter, 1)))

        if to != "" and length(filter) == 3 do
          parameter_types(d, to, Enum.at(filter, 2), at, parameters)
        else
          d
        end

      _ ->
        column = Selecto.Domain.V3.Check.resolve(d, id, text(Enum.at(filter, 1))) || %{}
        kind = text(Map.get(column, "type"))

        case suits(word, kind_of(column)) do
          {_what, false} ->
            d

          _ ->
            {kind, whole?} =
              case word do
                w when w in ["in", "not_in"] ->
                  {_, w?} = Selecto.Domain.V3.Check.handed(Enum.at(filter, 2))
                  {kind, w?}

                w when w in ["array_contains", "array_contained", "array_overlap"] ->
                  {_, w?} = Selecto.Domain.V3.Check.handed(Enum.at(filter, 2))
                  {text(Map.get(column, "items")), w?}

                w when w in ["on", "date_shortcut"] ->
                  {"string", false}

                _ ->
                  {kind, false}
              end

            Selecto.Domain.V3.Check.walk_filter(
              filter,
              d,
              fn acc, _ -> acc end,
              fn acc, source, name ->
                given = text(Map.get(to_map(Map.get(parameters, name)), "type"))

                if source != "param" or given == "" or (whole? and given == "array") do
                  acc
                else
                  if not stands_for?(given, kind) and not stands_for?(kind, given) do
                    Selecto.Domain.V3.Check.add(
                      acc,
                      "value_type_mismatch",
                      at,
                      "the parameter #{name} is of type #{given}, and stands for #{kind}"
                    )
                  else
                    acc
                  end
                end
              end,
              fn acc, _, _ -> acc end
            )
        end
    end
  end

  def parameter_types(d, _id, _filter, _at, _parameters), do: d

  defp denies(d, id, filter, at) do
    {d, _found} =
      Selecto.Domain.V3.Check.walk_filter(
        filter,
        {d, MapSet.new()},
        fn {acc, found}, path ->
          if Selecto.Domain.V3.Check.many?(acc, id, path) and not MapSet.member?(found, path) do
            acc =
              Selecto.Domain.V3.Check.add(
                acc,
                "not_along_many",
                at,
                "not beside #{path}: say whether no row is so, with not around an exists, or that some row is not so, with ne, not_in or not_null"
              )

            {acc, MapSet.put(found, path)}
          else
            {acc, found}
          end
        end,
        fn state, kind, name ->
          if kind == "field" do
            {acc, found} = state

            if Selecto.Domain.V3.Check.many?(acc, id, name) and not MapSet.member?(found, name) do
              acc =
                Selecto.Domain.V3.Check.add(
                  acc,
                  "not_along_many",
                  at,
                  "not beside #{name}: say whether no row is so, with not around an exists, or that some row is not so, with ne, not_in or not_null"
                )

              {acc, MapSet.put(found, name)}
            else
              {acc, found}
            end
          else
            state
          end
        end,
        fn state, _path, _inner -> state end
      )

    d
  end

  defp operation_spec("add"), do: %{takes: &is_number?/1, what: "numbers", gives: ""}
  defp operation_spec("subtract"), do: %{takes: &is_number?/1, what: "numbers", gives: ""}
  defp operation_spec("multiply"), do: %{takes: &is_number?/1, what: "numbers", gives: ""}
  defp operation_spec("divide"), do: %{takes: &is_number?/1, what: "numbers", gives: "decimal"}

  defp operation_spec("round"),
    do: %{takes: &is_exact?/1, what: "integer, bigint or decimal", gives: "decimal"}

  defp operation_spec("lower"), do: %{takes: &is_text?/1, what: "a text", gives: "string"}
  defp operation_spec("upper"), do: %{takes: &is_text?/1, what: "a text", gives: "string"}

  defp operation_spec("concat"),
    do: %{takes: &is_written?/1, what: "what has one form as a text", gives: "string"}

  defp operation_spec("cast"),
    do: %{takes: &is_written?/1, what: "what has one form as a text", gives: ""}

  defp operation_spec("days_between"),
    do: %{takes: &is_day?/1, what: "dates, with a time or without", gives: "integer"}

  defp operation_spec("hours_between"),
    do: %{takes: &is_day?/1, what: "dates, with a time or without", gives: "decimal"}

  defp operation_spec("fractional_days_between"),
    do: %{takes: &is_day?/1, what: "dates, with a time or without", gives: "decimal"}

  defp operation_spec("bucket"), do: %{takes: &is_number?/1, what: "a number", gives: "string"}
  defp operation_spec("count"), do: %{takes: nil, what: "", gives: "bigint"}

  defp operation_spec("count_distinct"),
    do: %{takes: &has_order?/1, what: "a type that has an order", gives: "bigint"}

  defp operation_spec("min"),
    do: %{takes: &has_order?/1, what: "a type that has an order", gives: ""}

  defp operation_spec("max"),
    do: %{takes: &has_order?/1, what: "a type that has an order", gives: ""}

  defp operation_spec("sum"), do: %{takes: &is_number?/1, what: "numbers", gives: ""}
  defp operation_spec("avg"), do: %{takes: &is_number?/1, what: "numbers", gives: ""}
  defp operation_spec("starts_with"), do: %{takes: &is_text?/1, what: "a text", gives: ""}
  defp operation_spec("ends_with"), do: %{takes: &is_text?/1, what: "a text", gives: ""}
  defp operation_spec("text_contains"), do: %{takes: &is_text?/1, what: "a text", gives: ""}

  defp operation_spec("on"),
    do: %{takes: &is_day?/1, what: "a date, with a time or without", gives: ""}

  defp operation_spec("date_shortcut"),
    do: %{takes: &is_day?/1, what: "a date, with a time or without", gives: ""}

  defp operation_spec("array_contains"), do: %{takes: &is_array?/1, what: "an array", gives: ""}
  defp operation_spec("array_contained"), do: %{takes: &is_array?/1, what: "an array", gives: ""}
  defp operation_spec("array_overlap"), do: %{takes: &is_array?/1, what: "an array", gives: ""}
  defp operation_spec("json_contains"), do: %{takes: &is_json?/1, what: "json", gives: ""}
  defp operation_spec(_), do: %{takes: nil, what: "", gives: ""}

  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
end
