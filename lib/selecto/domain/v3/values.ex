defmodule Selecto.Domain.V3.Values do
  @moduledoc """
  Domain v3 typed value validator and canonical form normalizer.

  Exact port of `selecto-protocol/internal/domainv3/values.go`.
  """

  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Types

  # 2^53 - 1
  @max_exact 9_007_199_254_740_991
  @min_int64 -9_223_372_036_854_775_808
  @max_int64 9_223_372_036_854_775_807

  @decimal_text_re ~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/
  @uuid_text_re ~r/\A[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\z/
  @time_text_re ~r/\A([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,6})?\z/
  @zone_text_re ~r/\A(.*)(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z/

  @shortcuts MapSet.new(~w(
    today yesterday tomorrow this_week last_week next_week this_month last_month next_month
    mtd mtd_all_years this_quarter last_quarter next_quarter qtd qtd_all_years this_year last_year next_year ytd
    ytd_all_years last_7_days last_14_days last_30_days last_90_days last_3_months this_and_last_month
    this_and_last_year next_7_days next_30_days
  ))

  @setting ~w(insert update upsert)

  @doc """
  Validates `value` for Domain v3 `kind` and returns `{:ok, canonical}` or `{:error, reason}`.
  Matches `written(kind, value)` in `values.go`.
  """
  @spec written(String.t(), term()) :: {:ok, term()} | {:error, String.t()}
  def written(kind, value) do
    is_num = Decode.json_number?(value)
    rat = if is_num, do: Decode.exact_rat(value), else: nil

    whole? =
      case rat do
        {n, 1} when abs(n) <= @max_exact -> true
        _ -> false
      end

    case kind do
      "" ->
        cond do
          is_list(value) or (is_map(value) and not is_struct(value)) ->
            {:error, "a list or an object needs a type"}

          is_num and not whole? ->
            {:error, "a number with a fraction, or beyond 2^53, needs a type"}

          true ->
            {:ok, value}
        end

      k when k in ["string", "citext"] ->
        if is_binary(value), do: {:ok, value}, else: {:error, "it is text"}

      "boolean" ->
        if is_boolean(value), do: {:ok, value}, else: {:error, "it is true or false"}

      k when k in ["integer", "bigint"] ->
        cond do
          whole? ->
            {n, 1} = rat
            {:ok, Integer.to_string(n)}

          is_binary(value) and Regex.match?(@decimal_text_re, value) ->
            case Integer.parse(value) do
              {large, ""} when large >= @min_int64 and large <= @max_int64 ->
                {:ok, Integer.to_string(large)}

              _ ->
                {:error, "it is a whole number of 64 bits, and beyond 2^53 it is written as text"}
            end

          true ->
            {:error, "it is a whole number of 64 bits, and beyond 2^53 it is written as text"}
        end

      "decimal" ->
        cond do
          whole? ->
            {n, 1} = rat
            {:ok, Integer.to_string(n)}

          is_binary(value) and Regex.match?(@decimal_text_re, value) ->
            word =
              if String.contains?(value, ".") do
                value |> String.trim_trailing("0") |> String.trim_trailing(".")
              else
                value
              end

            word = if word == "-0", do: "0", else: word
            {:ok, word}

          true ->
            {:error, "with a fraction it is written as text, such as \"19.90\""}
        end

      k when k in ["float", "epoch_datetime"] ->
        if is_num do
          case to_finite_float(value) do
            {:ok, f} -> {:ok, format_float_g(f)}
            :error -> {:error, "it is a number"}
          end
        else
          {:error, "it is a number"}
        end

      "uuid" ->
        if is_binary(value) and Regex.match?(@uuid_text_re, value) do
          {:ok, String.downcase(value)}
        else
          {:error, "it is a UUID with hyphens"}
        end

      "date" ->
        if is_binary(value) and valid_day?(value) do
          {:ok, value}
        else
          {:error, "it is a day, such as \"2026-12-26\""}
        end

      "time" ->
        if is_binary(value) and Regex.match?(@time_text_re, value) do
          {:ok, trim_fraction(value)}
        else
          {:error, "it is a time, such as \"17:30:00\", with at most six digits after the point"}
        end

      "naive_datetime" ->
        if is_binary(value) and valid_moment?(value) do
          {:ok, trim_fraction(value)}
        else
          {:error,
           "it is a day and a time without a zone, such as \"2026-12-26T17:30:00\", with at most six digits after the point"}
        end

      "utc_datetime" ->
        case parse_utc_datetime(value) do
          {:ok, formatted} ->
            {:ok, formatted}

          :error ->
            {:error,
             "it is a day and a time with Z or an offset, such as \"2026-12-26T17:30:00Z\", with at most six digits after the point"}
        end

      "binary" ->
        if is_binary(value) and not String.contains?(value, ["\r", "\n"]) do
          case Base.decode64(value) do
            {:ok, _} -> {:ok, value}
            :error -> {:error, "it is written in base64"}
          end
        else
          {:error, "it is written in base64"}
        end

      "date_shortcut" ->
        if is_binary(value) and MapSet.member?(@shortcuts, value) do
          {:ok, value}
        else
          {:error, "it is a word for a period, such as this_month"}
        end

      k when k in ["period", "days"] ->
        if is_binary(value) and valid_period?(value) and
             (k == "period" or byte_size(value) <= byte_size("2026-12-26")) do
          {:ok, value}
        else
          {:error,
           "it is a year, a month or a day, such as \"2026-12\", and an hour or a minute only of a time"}
        end

      k when k in ["array", "object", "collection"] ->
        {:error, "one value is no list or object"}

      _ ->
        {:ok, value}
    end
  end

  @doc "Converts a transition map key string into a typed value for checking."
  @spec keyed(String.t(), String.t()) :: term()
  def keyed("boolean", "true"), do: true
  def keyed("boolean", "false"), do: false
  def keyed(kind, key) when kind in ["float", "epoch_datetime"], do: %Decode.Number{raw: key}
  def keyed(_kind, key), do: key

  @doc "Reports whether two values represent the same value of `kind`."
  @spec alike?(String.t(), term(), term()) :: boolean()
  def alike?(kind, left, right) do
    case {written(kind, left), written(kind, right)} do
      {{:ok, a}, {:ok, b}} -> Decode.json_equal?(a, b)
      _ -> false
    end
  end

  @doc "Reports whether `left < right` as exact numbers (returns false if either is nil/non-numeric)."
  @spec less?(term(), term()) :: boolean()
  def less?(nil, _), do: false
  def less?(_, nil), do: false

  def less?(left, right) do
    case {Decode.exact_rat(left), Decode.exact_rat(right)} do
      {r1, r2} when not is_nil(r1) and not is_nil(r2) -> Decode.rat_compare(r1, r2) == :lt
      _ -> false
    end
  end

  @doc "Formats a numeric string without an exponent (delegates to `Decode.plainly/1`)."
  @spec plainly(String.t()) :: String.t()
  defdelegate plainly(word), to: Decode

  @doc "Checks all fixed values of a Domain v3 state, appending any `value_form` findings."
  @spec fixed_values(map()) :: map()
  def fixed_values(state) do
    each_value(state, fn d, kind, value, at ->
      case written(kind, value) do
        {:ok, _} ->
          d

        {:error, wrong} ->
          add_finding(
            d,
            "value_form",
            at,
            "#{format_val(value)} is no value of type #{kind}: #{wrong}"
          )
      end
    end)
  end

  @doc "Visits every fixed value in a Domain v3 state, threading the state accumulator."
  @spec each_value(map(), (map(), String.t(), term(), String.t() -> map())) :: map()
  def each_value(state, visit) do
    alias Selecto.Domain.V3.Check

    state =
      Enum.reduce(Check.ids(state), state, fn id, d ->
        table = Map.get(d.tables, id, %{})
        tptr = Check.table_pointer(id)

        d =
          table
          |> Map.get("values")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(d, fn {row, i}, acc ->
            row_obj = to_map(row)

            row_obj
            |> sorted_keys()
            |> Enum.reduce(acc, fn name, acc2 ->
              visit_one(
                acc2,
                row_obj,
                name,
                Check.column_type(acc2, id, name),
                "#{tptr}/values/#{i}",
                visit
              )
            end)
          end)

        query = to_map(Map.get(table, "query"))

        d =
          [{tptr <> "/query", query}, {tptr <> "/query/repeat", to_map(Map.get(query, "repeat"))}]
          |> Enum.reduce(d, fn {at, part}, acc ->
            from = text(Map.get(query, "from"))
            acc = visit_filters(acc, from, Map.get(part, "where"), at <> "/where", visit)

            part
            |> Map.get("select")
            |> to_list()
            |> Enum.with_index()
            |> Enum.reduce(acc, fn {entry, i}, acc2 ->
              expr_val = Map.get(to_map(entry), "value")
              visit_expression_values(acc2, from, expr_val, "#{at}/select/#{i}/value", visit)
            end)
          end)

        cols = to_map(Map.get(table, "columns"))

        cols
        |> sorted_keys()
        |> Enum.reduce(d, fn name, acc ->
          column = to_map(Map.get(cols, name))
          at = tptr <> "/columns/" <> name
          kind = text(Map.get(column, "type"))

          acc = visit_one(acc, column, "default", kind, at, visit)
          acc = visit_choices(acc, Map.get(column, "choices"), kind, at <> "/choices", visit)

          acc =
            visit_choices(acc, Map.get(column, "value_tones"), kind, at <> "/value_tones", visit)

          acc =
            visit_all(
              acc,
              to_list(Map.get(column, "value_order")),
              0,
              kind,
              at <> "/value_order",
              visit
            )

          transitions = to_map(Map.get(column, "transitions"))
          steps = sorted_keys(transitions)

          acc =
            steps
            |> Enum.with_index()
            |> Enum.reduce(acc, fn {from_key, i}, acc2 ->
              t_at = at <> "/transitions/" <> Decode.escape_pointer(from_key)
              from_val = keyed(kind, from_key)

              acc2 =
                if Enum.any?(Enum.take(steps, i), fn prev ->
                     alike?(kind, keyed(kind, prev), from_val)
                   end) do
                  Check.add(acc2, "transition_twice", t_at, "another key means the same value")
                else
                  acc2
                end

              acc2 = visit.(acc2, kind, from_val, t_at)
              visit_all(acc2, to_list(Map.get(transitions, from_key)), 0, kind, t_at, visit)
            end)

          acc =
            case Map.get(column, "refers_to") do
              refers when is_map(refers) ->
                visit_filters(
                  acc,
                  text(Map.get(refers, "schema")),
                  Map.get(refers, "where"),
                  at <> "/refers_to/where",
                  visit
                )

              _ ->
                acc
            end

          visit_computed_values(
            acc,
            id,
            to_map(Map.get(column, "computed")),
            at <> "/computed",
            visit
          )
        end)
      end)

    state =
      state.tables
      |> sorted_keys()
      |> Enum.reduce(state, fn id, d ->
        standing = Check.standing(d, id)

        standing
        |> sorted_keys()
        |> Enum.reduce(d, fn name, acc ->
          a = to_map(Map.get(standing, name))
          at = Check.table_pointer(id) <> "/associations/" <> name

          acc =
            visit_filters(
              acc,
              Check.leads_to(acc, id, name),
              Map.get(a, "where"),
              at <> "/where",
              visit
            )

          through = to_map(Map.get(a, "through"))

          visit_filters(
            acc,
            text(Map.get(through, "schema")),
            Map.get(through, "where"),
            at <> "/through/where",
            visit
          )
        end)
      end)

    state =
      visit_filters(
        state,
        "source",
        Map.get(state.raw, "required_filters"),
        "/required_filters",
        visit
      )

    segments = to_map(Map.get(to_map(Map.get(state.raw, "query_library")), "segments"))

    state =
      segments
      |> sorted_keys()
      |> Enum.reduce(state, fn id, d ->
        segment = to_map(Map.get(segments, id))
        at = "/query_library/segments/" <> id
        d = visit_filters(d, "source", Map.get(segment, "filters"), at <> "/filters", visit)
        params = to_map(Map.get(segment, "parameters"))

        params
        |> sorted_keys()
        |> Enum.reduce(d, fn name, acc ->
          param = to_map(Map.get(params, name))

          visit_one(
            acc,
            param,
            "default",
            text(Map.get(param, "type")),
            at <> "/parameters/" <> name,
            visit
          )
        end)
      end)

    visit_action_values(state, visit)
  end

  defp visit_one(d, holder, key, kind, at, visit) do
    case Map.get(holder, key) do
      nil ->
        d

      val when is_list(val) or (is_map(val) and not is_struct(val)) ->
        fits =
          kind == "json" or
            (is_list(val) and kind in ["array", "collection"]) or
            (is_map(val) and kind == "object")

        if key == "default" and not fits do
          visit.(d, kind, val, at <> "/" <> key)
        else
          d
        end

      val ->
        visit.(d, kind, val, at <> "/" <> Decode.escape_pointer(key))
    end
  end

  defp visit_choices(d, value, kind, at, visit) do
    value
    |> to_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {choice, i}, acc ->
      case choice do
        entry when is_map(entry) and not is_struct(entry) ->
          visit_one(acc, entry, "value", kind, "#{at}/#{i}", visit)

        _ ->
          acc
      end
    end)
  end

  defp visit_all(d, items, from, kind, at, visit) do
    items
    |> Enum.with_index()
    |> Enum.drop(from)
    |> Enum.reduce(d, fn {item, i}, acc ->
      cond do
        is_nil(item) -> acc
        is_list(item) -> acc
        is_map(item) and not is_struct(item) -> acc
        true -> visit.(acc, kind, item, "#{at}/#{i}")
      end
    end)
  end

  defp visit_filters(d, id, value, at, visit) do
    value
    |> to_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {filter, i}, acc ->
      visit_filter_values(acc, id, filter, "#{at}/#{i}", visit)
    end)
  end

  defp visit_computed_values(d, id, computed, at, visit) do
    alias Selecto.Domain.V3.Check

    case Map.get(computed, "kind") do
      "expression" ->
        visit_expression_values(
          d,
          id,
          Map.get(computed, "expression"),
          at <> "/expression",
          visit
        )

      "predicate" ->
        visit_filter_values(d, id, Map.get(computed, "expression"), at <> "/expression", visit)

      "bucket" ->
        col = Check.resolve(d, id, text(Map.get(computed, "field")))
        kind = text(Map.get(col || %{}, "type"))

        if Types.is_number?(kind) do
          computed
          |> Map.get("buckets")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(d, fn {bucket, i}, acc ->
            b_at = "#{at}/buckets/#{i}"
            b = to_map(bucket)
            acc = visit_one(acc, b, "min", kind, b_at, visit)
            visit_one(acc, b, "max", kind, b_at, visit)
          end)
        else
          d
        end

      "association_aggregate" ->
        to = Check.leads_to(d, id, text(Map.get(computed, "association")))
        d = visit_filters(d, to, Map.get(computed, "where"), at <> "/where", visit)

        kind =
          if Map.get(computed, "function") != "count" do
            col = Check.resolve(d, to, text(Map.get(computed, "field")))
            text(Map.get(col || %{}, "type"))
          else
            "integer"
          end

        visit_one(d, computed, "default", kind, at, visit)

      _ ->
        d
    end
  end

  defp visit_action_values(state, visit) do
    alias Selecto.Domain.V3.Check
    actions = to_map(Map.get(state.raw, "actions"))

    actions
    |> sorted_keys()
    |> Enum.reduce(state, fn id, d ->
      action = to_map(Map.get(actions, id))
      at = "/actions/" <> Decode.escape_pointer(id)
      d = visit_filters(d, "source", Map.get(action, "if"), at <> "/if", visit)

      cases = to_list(Map.get(action, "cases"))
      parts = [action | Enum.map(cases, &to_map/1)]
      places = [at | Enum.with_index(cases) |> Enum.map(fn {_, i} -> "#{at}/cases/#{i}" end)]

      d =
        parts
        |> Enum.zip(places)
        |> Enum.with_index()
        |> Enum.reduce(d, fn {{part, place}, i}, acc ->
          acc =
            Enum.reduce(@setting, acc, fn word, acc2 ->
              writes = to_map(Map.get(part, word))

              writes
              |> sorted_keys()
              |> Enum.reduce(acc2, fn col, acc3 ->
                visit_one(
                  acc3,
                  writes,
                  col,
                  Check.column_type(acc3, "source", col),
                  place <> "/" <> word,
                  visit
                )
              end)
            end)

          kinds =
            if i > 0 do
              infer_input_kinds(acc, [action, part])
            else
              infer_input_kinds(acc, parts)
            end

          when_map = to_map(Map.get(part, "when"))

          acc =
            when_map
            |> sorted_keys()
            |> Enum.reduce(acc, fn name, acc2 ->
              visit_one(acc2, when_map, name, Map.get(kinds, name, ""), place <> "/when", visit)
            end)

          visit_input_values(
            acc,
            to_map(Map.get(part, "inputs")),
            kinds,
            place <> "/inputs",
            visit
          )
        end)

      groups_inputs = to_map(Map.get(to_map(Map.get(action, "groups")), "inputs"))
      visit_input_values(d, groups_inputs, %{}, at <> "/groups/inputs", visit)
    end)
  end

  defp infer_input_kinds(d, parts) do
    alias Selecto.Domain.V3.Check

    kinds =
      Enum.reduce(parts, %{}, fn part, acc ->
        Enum.reduce(@setting, acc, fn word, acc2 ->
          writes = to_map(Map.get(part, word))

          writes
          |> sorted_keys()
          |> Enum.reduce(acc2, fn col, acc3 ->
            case Map.get(writes, col) do
              ["input", input_name] ->
                Map.put(acc3, text(input_name), Check.column_type(d, "source", col))

              _ ->
                acc3
            end
          end)
        end)
      end)

    Enum.reduce(parts, kinds, fn part, acc ->
      inputs = to_map(Map.get(part, "inputs"))

      Enum.reduce(inputs, acc, fn {name, input}, acc2 ->
        case text(Map.get(to_map(input), "type")) do
          "" -> acc2
          k -> Map.put(acc2, name, k)
        end
      end)
    end)
  end

  defp visit_input_values(d, inputs, kinds, at, visit) do
    inputs
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      input = to_map(Map.get(inputs, name))
      own = text(Map.get(input, "type"))
      kind = if own != "", do: own, else: Map.get(kinds, name, "")
      visit_input_value(acc, input, kind, at <> "/" <> Decode.escape_pointer(name), visit)
    end)
  end

  defp visit_input_value(d, input, kind, at, visit) do
    alias Selecto.Domain.V3.Check

    d = visit_one(d, input, "default", kind, at, visit)
    d = visit_choices(d, Map.get(input, "choices"), kind, at <> "/choices", visit)

    d =
      case Check.referred(Map.get(input, "refers_to")) do
        {target, limited} when is_map(limited) ->
          visit_filters(d, target, Map.get(limited, "where"), at <> "/refers_to/where", visit)

        _ ->
          d
      end

    visit_input_values(d, to_map(Map.get(input, "item")), %{}, at <> "/item", visit)
  end

  defp visit_filter_values(d, id, filter, at, visit)
       when is_list(filter) and length(filter) >= 2 do
    alias Selecto.Domain.V3.Check

    word = text(Enum.at(filter, 0))
    col = Check.resolve(d, id, text(Enum.at(filter, 1)))
    kind = text(Map.get(col || %{}, "type"))

    case Types.suits(word, kind) do
      {_what, false} ->
        d

      _ ->
        case word do
          w when w in ["and", "or"] ->
            filter
            |> Enum.at(1)
            |> to_list()
            |> Enum.with_index()
            |> Enum.reduce(d, fn {child, i}, acc ->
              visit_filter_values(acc, id, child, "#{at}/1/#{i}", visit)
            end)

          "not" ->
            visit_filter_values(d, id, Enum.at(filter, 1), at <> "/1", visit)

          "exists" ->
            to = Check.reach(d, id, text(Enum.at(filter, 1)))

            if to != "" and length(filter) == 3 do
              visit_filter_values(d, to, Enum.at(filter, 2), at <> "/2", visit)
            else
              d
            end

          w when w in ["eq", "ne", "gt", "gte", "lt", "lte", "between"] ->
            visit_all(d, filter, 2, kind, at, visit)

          w when w in ["in", "not_in", "array_contains", "array_contained", "array_overlap"] ->
            third = Enum.at(filter, 2)

            case Check.handed(third) do
              {_name, true} ->
                d

              _ ->
                elem_kind =
                  if String.starts_with?(w, "array"),
                    do: text(Map.get(col || %{}, "items")),
                    else: kind

                visit_all(d, to_list(third), 0, elem_kind, at <> "/2", visit)
            end

          "on" ->
            on_kind = if kind == "date", do: "days", else: "period"
            visit_all(d, filter, 2, on_kind, at, visit)

          "date_shortcut" ->
            visit_all(d, filter, 2, "date_shortcut", at, visit)

          w when w in ["is_null", "not_null", "json_contains"] ->
            d

          _ ->
            visit_all(d, filter, 2, "string", at, visit)
        end
    end
  end

  defp visit_filter_values(d, _id, _filter, _at, _visit), do: d

  defp visit_expression_values(d, id, value, at, visit)
       when is_list(value) and length(value) >= 2 do
    op = Enum.at(value, 0)

    cond do
      op in ["field", "json_text"] ->
        d

      op == "literal" ->
        visit_all(d, Enum.take(value, 2), 1, text(Enum.at(value, 2)), at, visit)

      true ->
        value
        |> Enum.drop(1)
        |> Enum.with_index(1)
        |> Enum.reduce(d, fn {entry, idx}, acc ->
          entry_at = "#{at}/#{idx}"

          if op == "case" and is_list(entry) and length(entry) == 2 do
            [cond_part, val_part] = entry

            acc =
              if cond_part != "else" do
                visit_filter_values(acc, id, cond_part, entry_at <> "/0", visit)
              else
                acc
              end

            visit_expression_values(acc, id, val_part, entry_at <> "/1", visit)
          else
            visit_expression_values(acc, id, entry, entry_at, visit)
          end
        end)
    end
  end

  defp visit_expression_values(d, _id, _value, _at, _visit), do: d

  # ------------------------------------------------------------------ Date/Time/Float Helpers

  defp to_finite_float(v) when is_integer(v), do: {:ok, v * 1.0}
  defp to_finite_float(v) when is_float(v), do: {:ok, v}

  defp to_finite_float(%Decode.Number{raw: raw}) do
    case Float.parse(raw) do
      {f, ""} -> {:ok, f}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp format_float_g(f) when f == 0.0, do: "0"
  defp format_float_g(f), do: :erlang.float_to_binary(f, [:short])

  defp valid_day?(word) when is_binary(word) and byte_size(word) == 10 do
    case Regex.run(~r/\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/, word) do
      [_, y, m, d] ->
        year = String.to_integer(y)
        month = String.to_integer(m)
        day = String.to_integer(d)
        year >= 1 and match?({:ok, _}, Date.new(year, month, day))

      _ ->
        false
    end
  end

  defp valid_day?(_), do: false

  defp valid_moment?(word) when is_binary(word) do
    case String.split(word, "T", parts: 2) do
      [date, clock] -> valid_day?(date) and Regex.match?(@time_text_re, clock)
      _ -> false
    end
  end

  defp valid_moment?(_), do: false

  defp valid_period?(word) when is_binary(word) do
    len = byte_size(word)

    if len in [4, 7, 10, 13, 16] do
      whole = "0001-01-01T00:00:00"

      padded =
        String.replace(word, " ", "T", global: false) <>
          binary_part(whole, len, byte_size(whole) - len)

      valid_moment?(padded)
    else
      false
    end
  end

  defp trim_fraction(word) do
    if String.contains?(word, ".") do
      word |> String.trim_trailing("0") |> String.trim_trailing(".")
    else
      word
    end
  end

  defp parse_utc_datetime(word) when is_binary(word) do
    case Regex.run(@zone_text_re, word) do
      [_, local_part, _zone] ->
        if valid_moment?(local_part) do
          case DateTime.from_iso8601(word) do
            {:ok, dt, _offset} ->
              if dt.year >= 1 and dt.year <= 9999 do
                {:ok, format_utc_rfc3339(dt)}
              else
                :error
              end

            _ ->
              :error
          end
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp parse_utc_datetime(_), do: :error

  defp format_utc_rfc3339(%DateTime{} = dt) do
    base =
      "#{pad4(dt.year)}-#{pad2(dt.month)}-#{pad2(dt.day)}T#{pad2(dt.hour)}:#{pad2(dt.minute)}:#{pad2(dt.second)}"

    case dt.microsecond do
      {0, _} ->
        base <> "Z"

      {us, _} ->
        frac =
          us
          |> Integer.to_string()
          |> String.pad_leading(6, "0")
          |> String.trim_trailing("0")

        base <> "." <> frac <> "Z"
    end
  end

  defp pad4(n), do: n |> Integer.to_string() |> String.pad_leading(4, "0")
  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp format_val(%Decode.Number{raw: raw}), do: raw
  defp format_val(v) when is_binary(v), do: v
  defp format_val(v) when is_integer(v), do: Integer.to_string(v)
  defp format_val(v) when is_float(v), do: :erlang.float_to_binary(v, [:short])
  defp format_val(v) when is_boolean(v), do: Atom.to_string(v)
  defp format_val(v), do: inspect(v)

  defp add_finding(d, code, pointer, message),
    do: Selecto.Domain.V3.Check.add(d, code, pointer, message)

  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
  defp sorted_keys(map), do: map |> Map.keys() |> Enum.sort()
end
