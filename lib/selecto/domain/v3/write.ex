defmodule Selecto.Domain.V3.Write do
  @moduledoc """
  SQL-backed transactional Domain v3 write runtime (`insert`, `update`, `upsert`,
  `delete`).

  Enforces every Domain v3 runtime write invariant inside a real SQL transaction
  (`BEGIN` / `COMMIT` / `ROLLBACK` on refusal):
  - `returning` read guard (`returning: "all"` excludes `write_only`/`hidden`/
    non-selectable columns; explicit `returning` refuses unread columns)
  - `fill` (write-once) semantics on update and upsert (including `write_only`
    fill idempotency refusal)
  - `refers_to` & guarding-association FK reference checks including `on_scopes`
  - Owned child association writes (`insert`, `delete`, `all` with `left_out:
    "refuse"|"delete"`, `cardinality: "one"`, `max_items`, secondary scopes)
  - 2-phase owned delete guards across all owned associations (refusing parent
    delete when any held child row is undeletable, outside caller scopes/NULL,
    or withheld by `where`, respecting composite primary keys)
  - Host `value_from.context` injection, DB trigger visibility, and transactional
    `may_leave` / `required_filters` post-write verification
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Derived
  alias Selecto.Domain.V3.Query
  alias Selecto.Domain.V3.SQL
  alias Selecto.Domain.V3.Values

  @type write_error :: %{code: String.t(), message: String.t()}

  @doc """
  Executes a Domain v3 write operation inside a real SQL transaction.

  `spec` is a map with one of:
  - `%{"insert" => values}`
  - `%{"update" => key_map, "values" => values}`
  - `%{"upsert" => values}`
  - `%{"delete" => key_map}`
  plus optional `"returning"` (`"all"` or list of column names) and `"context"`
  (host context values for `value_from.context`).

  Options:
  - `:tenant` - caller tenant value
  - `:scopes` - map of secondary caller scopes (e.g. `%{"site" => 1}`)
  - `:context` - host context map (merged with `spec["context"]`)
  """
  @spec execute(Selecto.t(), map(), keyword()) ::
          {:ok, %{row: map() | nil}} | {:error, write_error()}
  def execute(
        %Selecto{domain: domain, adapter: adapter, connection: connection},
        spec,
        opts \\ []
      ) do
    v3 = v3_document!(domain)
    d = v3 |> Check.new_state() |> Check.read()
    caller = build_caller(opts)
    host_context = Map.merge(Keyword.get(opts, :context, %{}), to_map(Map.get(spec, "context")))
    returning = Map.get(spec, "returning")
    operation = detect_operation(spec)

    with :ok <- check_caller_scopes(d, v3, caller),
         :ok <- check_returning(d, v3, operation, returning) do
      in_transaction(adapter, connection, fn ->
        do_execute(adapter, connection, d, v3, caller, host_context, spec, operation, returning)
      end)
    end
  end

  defp detect_operation(spec) do
    cond do
      Map.get(spec, "insert") != nil -> "insert"
      Map.get(spec, "upsert") != nil -> "upsert"
      Map.get(spec, "delete") != nil -> "delete"
      true -> "update"
    end
  end

  defp check_caller_scopes(d, v3, caller) do
    all_tenants? = Map.get(v3, "tenants") == "all"
    src_scopes = Check.scopes(d, "source")

    missing? =
      not all_tenants? and
        Enum.any?(src_scopes, fn {sc, _col} ->
          SQL.scope_val(caller, sc) in [nil, ""]
        end)

    if missing? do
      refuse("no_tenant", :missing_tenant_scope, "tenant or scope is required")
    else
      :ok
    end
  end

  defp check_returning(_d, _v3, _operation, nil), do: :ok

  defp check_returning(d, v3, operation, returning) do
    read_check =
      if is_list(returning) do
        Query.check_readable(d, "source", returning)
      else
        :ok
      end

    with :ok <- read_check do
      declared =
        v3
        |> Map.get("writes")
        |> to_map()
        |> Map.get(operation)
        |> to_map()
        |> Map.get("returning")

      cond do
        declared == nil ->
          refuse(
            "not_returned",
            :returning_not_declared,
            "returning is not declared for this write"
          )

        is_list(declared) and is_list(returning) and
            Enum.any?(returning, fn f -> f not in declared end) ->
          refuse(
            "not_returned",
            :returning_not_declared,
            "returning is not declared for this write"
          )

        true ->
          :ok
      end
    end
  end

  defp do_execute(adapter, conn, d, v3, caller, host_context, spec, operation, returning) do
    {op, key_map, raw_values, again?} = classify_write(adapter, conn, d, caller, spec)

    case op do
      :delete ->
        with {:ok, existing} <-
               fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map),
             :ok <- check_rules(d, v3, existing, %{}, "delete"),
             :ok <-
               remove_row_recursive(adapter, conn, d, caller, host_context, "source", existing) do
          {:ok, %{row: nil}}
        end

      :update ->
        with {:ok, existing} <-
               fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map),
             {:ok, values} <-
               accepts_and_normalize(d, v3, existing, raw_values, operation, again?),
             :ok <- check_fill_columns(v3, existing, values, again?),
             {:ok, row_after_scalar} <-
               apply_source_update(adapter, conn, d, v3, caller, host_context, existing, values),
             :ok <- check_rules(d, v3, row_after_scalar, values, operation),
             :ok <-
               check_references(
                 adapter,
                 conn,
                 d,
                 caller,
                 host_context,
                 "source",
                 row_after_scalar,
                 values
               ),
             :ok <-
               apply_owned_children(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 row_after_scalar,
                 values
               ),
             {:ok, final_row} <- reload_row_by_pk(adapter, conn, d, "source", row_after_scalar),
             :ok <-
               check_post_write_filters(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 final_row,
                 values,
                 true,
                 again?
               ) do
          {:ok, %{row: format_returning(d, v3, final_row, returning)}}
        end

      :insert ->
        with {:ok, values} <- accepts_and_normalize(d, v3, %{}, raw_values, operation, false),
             {:ok, inserted_row} <-
               apply_source_insert(adapter, conn, d, v3, caller, host_context, values),
             :ok <- check_rules(d, v3, inserted_row, values, operation),
             :ok <-
               check_references(
                 adapter,
                 conn,
                 d,
                 caller,
                 host_context,
                 "source",
                 inserted_row,
                 values
               ),
             :ok <-
               apply_owned_children(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 inserted_row,
                 values
               ),
             {:ok, final_row} <- reload_row_by_pk(adapter, conn, d, "source", inserted_row),
             :ok <-
               check_post_write_filters(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 final_row,
                 values,
                 false,
                 false
               ) do
          {:ok, %{row: format_returning(d, v3, final_row, returning)}}
        end
    end
  end

  defp classify_write(adapter, conn, d, caller, spec) do
    cond do
      Map.get(spec, "upsert") != nil ->
        uvals = to_map(Map.get(spec, "upsert"))
        pk_cols = Check.row_key(d, "source")
        key = Map.new(pk_cols, fn c -> {c, Map.get(uvals, c)} end)

        case find_scoped_row(adapter, conn, d, caller, "source", key) do
          nil ->
            {:insert, %{}, uvals, false}

          _existing ->
            {:update, key, uvals, true}
        end

      Map.get(spec, "delete") != nil ->
        {:delete, to_map(Map.get(spec, "delete")), %{}, false}

      Map.get(spec, "update") != nil ->
        {:update, to_map(Map.get(spec, "update")), to_map(Map.get(spec, "values")), false}

      true ->
        {:insert, %{}, to_map(Map.get(spec, "insert")), false}
    end
  end

  # ------------------------------------------------------------------ Accepts, Normalize, Rules

  defp accepts_and_normalize(d, v3, existing, values, operation, again?) do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))
    scope_cols = Check.scopes(d, "source") |> Map.values() |> Enum.map(&to_string/1)

    res =
      cols
      |> sorted_keys()
      |> Enum.reduce_while({:ok, values}, fn name, {:ok, acc_vals} ->
        col = to_map(Map.get(cols, name))
        given? = Map.has_key?(acc_vals, name)
        raw_val = Map.get(acc_vals, name)
        permits = Check.str_list(Map.get(col, "write"))

        permitted? =
          case operation do
            "upsert" -> "insert" in permits
            "insert" -> "insert" in permits
            "update" -> "update" in permits or "fill" in permits
            _ -> false
          end

        cond do
          given? and not permitted? ->
            {:halt, refuse("not_writable", :field_not_writable, "column is not writable")}

          true ->
            {acc_vals, cur_val} =
              if given? and is_binary(raw_val) do
                norm = apply_normalize_steps(raw_val, Check.str_list(Map.get(col, "normalize")))
                {Map.put(acc_vals, name, norm), norm}
              else
                {acc_vals, raw_val}
              end

            filled_elsewhere? =
              not given? and
                (Map.has_key?(col, "default") or
                   (operation in ["insert", "upsert"] and "insert" in Check.host_writes(col)) or
                   name in scope_cols)

            required_missing? =
              Map.get(col, "required") == true and cur_val == nil and not filled_elsewhere? and
                (given? or operation != "update")

            steps = to_map_or_nil(Map.get(col, "transitions"))

            bad_transition? =
              given? and steps != nil and operation == "update" and
                not scalar_same?(Map.get(existing, name), cur_val) and
                not transition_allowed?(steps, Map.get(existing, name), cur_val)

            cond do
              required_missing? ->
                {:halt, refuse("required", :required_field_missing, "required column is missing")}

              bad_transition? ->
                {:halt, refuse("no_step", :transition_not_allowed, "transition is not declared")}

              true ->
                {:cont, {:ok, acc_vals}}
            end
        end
      end)

    with {:ok, acc_vals} <- res do
      final_vals =
        if again? do
          # For an existing row in upsert, drop columns that only insert sets.
          Enum.reject(acc_vals, fn {name, _val} ->
            case Map.get(cols, name) do
              nil ->
                false

              col ->
                permits = Check.str_list(Map.get(to_map(col), "write"))
                "update" not in permits and "fill" not in permits
            end
          end)
          |> Map.new()
        else
          acc_vals
        end

      {:ok, final_vals}
    end
  end

  defp apply_normalize_steps(word, []), do: word

  defp apply_normalize_steps(word, [step | rest]) when is_binary(word) do
    next =
      case step do
        "trim" -> ascii_trim(word)
        "uppercase" -> String.upcase(word)
        "lowercase" -> String.downcase(word)
        "nfc" -> :unicode.characters_to_nfc_binary(word)
        "line_endings" -> word |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")
        "empty_to_null" -> if(word == "", do: nil, else: word)
        _ -> word
      end

    if is_binary(next), do: apply_normalize_steps(next, rest), else: next
  end

  defp apply_normalize_steps(val, _steps), do: val

  # Six ASCII whitespace characters per data-rules-v1.md: space, \t, \n, \v, \f, \r.
  defp ascii_trim(bin) do
    bin
    |> trim_leading_ascii()
    |> trim_trailing_ascii()
  end

  defp trim_leading_ascii(<<b, rest::binary>>) when b == ?\s or (b >= ?\t and b <= ?\r),
    do: trim_leading_ascii(rest)

  defp trim_leading_ascii(bin), do: bin

  defp trim_trailing_ascii(bin) do
    sz = byte_size(bin)

    if sz == 0 do
      ""
    else
      b = :binary.at(bin, sz - 1)

      if b == ?\s or (b >= ?\t and b <= ?\r) do
        trim_trailing_ascii(:binary.part(bin, 0, sz - 1))
      else
        bin
      end
    end
  end

  defp normalize_row_values(cols, entry) do
    Enum.reduce(entry, %{}, fn {name, val}, acc ->
      norm =
        if is_binary(val) do
          steps = Check.str_list(Map.get(to_map(Map.get(cols, name)), "normalize"))
          apply_normalize_steps(val, steps)
        else
          val
        end

      Map.put(acc, name, norm)
    end)
  end

  defp transition_allowed?(steps, from_val, to_val) do
    from_key = if from_val == nil, do: "", else: to_string(from_val)

    case Map.get(steps, from_key) do
      allowed when is_list(allowed) ->
        Enum.any?(allowed, fn candidate -> scalar_same?(candidate, to_val) end)

      _ ->
        false
    end
  end

  @rule_besides MapSet.new(~w(message id on stage enforcement version match))

  defp check_rules(d, v3, row, values, operation) do
    source = to_map(Map.get(v3, "source"))
    cols = to_map(Map.get(source, "columns"))

    asked? = fn name, on ->
      case operation do
        "update" -> Map.has_key?(values, name) and "update" in on
        "upsert" -> Enum.any?(on, &(&1 != "delete"))
        op -> op in on
      end
    end

    short_ok? =
      Enum.all?(cols, fn {name, raw_col} ->
        raw_col
        |> to_map()
        |> Map.get("rules")
        |> to_list()
        |> Enum.all?(fn raw_rule ->
          rule = to_map(raw_rule)

          on =
            case Check.str_list(Map.get(rule, "on")) do
              [] -> ["insert", "update", "upsert"]
              named -> named
            end

          if asked?.(name, on) do
            short_rule_holds?(d, rule, name, row, values, operation)
          else
            true
          end
        end)
      end)

    rules = to_map(Map.get(source, "rules"))
    defs = to_map(Map.get(rules, "definitions"))
    bindings = to_map(Map.get(rules, "bindings"))

    full_ok? =
      Enum.all?(bindings, fn {_bname, raw_binding} ->
        binding = to_map(raw_binding)
        subject = to_map(Map.get(binding, "subject"))

        if Map.get(subject, "scope") == "action_input" do
          true
        else
          path = Check.str_list(Map.get(subject, "path"))
          name = List.first(path) || ""

          on =
            case Check.str_list(Map.get(binding, "operations")) do
              [] -> ["insert", "update", "upsert", "delete"]
              named -> named
            end

          if asked?.(name, on) do
            def_id = text(Map.get(to_map(Map.get(binding, "rule")), "id"))
            test = to_map(Map.get(to_map(Map.get(defs, def_id)), "test"))
            cond_test = to_map_or_nil(Map.get(binding, "condition"))

            cond_holds? =
              if cond_test != nil,
                do: full_test_holds?(d, cond_test, name, row, values, operation),
                else: true

            if cond_holds? do
              full_test_holds?(d, test, name, row, values, operation)
            else
              true
            end
          else
            true
          end
        end
      end)

    if short_ok? and full_ok? do
      :ok
    else
      refuse("rule", :data_rule_failed, "row violates data rule")
    end
  end

  defp short_rule_holds?(d, rule, name, row, values, operation) do
    cond_ok? =
      case to_map_or_nil(Map.get(rule, "when")) do
        nil ->
          true

        when_rule ->
          wfield = text(Map.get(when_rule, "field"))
          target = if wfield == "", do: name, else: wfield
          short_rule_holds?(d, Map.delete(when_rule, "field"), target, row, values, operation)
      end

    if not cond_ok? do
      true
    else
      Enum.all?(rule, fn {word, wanted} ->
        cond do
          MapSet.member?(@rule_besides, word) or word in ["when", "field"] ->
            true

          word == "all" ->
            Enum.all?(
              to_list(wanted),
              &short_rule_holds?(d, to_map(&1), name, row, values, operation)
            )

          word == "any" ->
            Enum.any?(
              to_list(wanted),
              &short_rule_holds?(d, to_map(&1), name, row, values, operation)
            )

          word == "not" ->
            not short_rule_holds?(d, to_map(wanted), name, row, values, operation)

          true ->
            rule_check_holds?(d, word, name, wanted, row, values, operation)
        end
      end)
    end
  end

  defp full_test_holds?(d, test, name, row, values, operation) do
    case text(Map.get(test, "op")) do
      "all" ->
        Enum.all?(
          to_list(Map.get(test, "rules")),
          &full_test_holds?(d, to_map(&1), name, row, values, operation)
        )

      "any" ->
        Enum.any?(
          to_list(Map.get(test, "rules")),
          &full_test_holds?(d, to_map(&1), name, row, values, operation)
        )

      "not" ->
        not full_test_holds?(d, to_map(Map.get(test, "rule")), name, row, values, operation)

      "path.test" ->
        target = test |> Map.get("path") |> Check.str_list() |> List.first() || name
        full_test_holds?(d, to_map(Map.get(test, "test")), target, row, values, operation)

      "value.compare_path" ->
        other = test |> Map.get("path") |> Check.str_list() |> List.first() || ""
        cmp = text(Map.get(test, "comparison"))
        compare_fields_hold?(d, name, other, cmp, row)

      op ->
        word =
          case String.split(op, ".", parts: 2) do
            [_, w] -> w
            [w] -> w
          end

        wanted = Map.get(test, "value") || Map.get(test, "values") || test
        rule_check_holds?(d, word, name, wanted, row, values, operation)
    end
  end

  defp rule_check_holds?(d, word, name, wanted, row, values, operation) do
    val = Map.get(row, name)
    given? = Map.has_key?(values, name)

    case word do
      w when w in ["not_null", "non_null"] ->
        val != nil

      w when w in ["present", "required"] ->
        val != nil and (not is_binary(val) or ascii_trim(val) != "")

      "absent" ->
        operation == "insert" and not given?

      "eq" ->
        scalar_same?(val, wanted)

      "neq" ->
        not scalar_same?(val, wanted)

      w when w in ["one_of", "in"] ->
        Enum.any?(to_list(wanted), &scalar_same?(val, &1))

      w when w in ["not_one_of", "not_in"] ->
        not Enum.any?(to_list(wanted), &scalar_same?(val, &1))

      "equals_field" ->
        other = if is_list(wanted), do: List.first(wanted), else: text(wanted)
        compare_fields_hold?(d, name, other, "eq", row)

      "compare_field" ->
        cfg = to_map(wanted)

        other =
          cfg
          |> Map.get("field")
          |> then(fn f -> if is_list(f), do: List.first(f), else: text(f) end)

        cmp = text(Map.get(cfg, "op"))
        compare_fields_hold?(d, name, other, cmp, row)

      _ ->
        true
    end
  end

  defp compare_fields_hold?(d, left_name, right_name, cmp, row) do
    left = canonicalize_rule_val(d, left_name, Map.get(row, left_name))
    right = canonicalize_rule_val(d, right_name, Map.get(row, right_name))

    cond do
      left == nil or right == nil ->
        case cmp do
          "eq" -> left == right
          "neq" -> left != right
          _ -> false
        end

      Decode.exact_rat(left) != nil and Decode.exact_rat(right) != nil ->
        ord = Decode.rat_compare(Decode.exact_rat(left), Decode.exact_rat(right))

        case cmp do
          "eq" -> ord == :eq
          "neq" -> ord != :eq
          "gt" -> ord == :gt
          "gte" -> ord in [:gt, :eq]
          "lt" -> ord == :lt
          "lte" -> ord in [:lt, :eq]
          _ -> false
        end

      true ->
        case cmp do
          "eq" -> scalar_same?(left, right)
          "neq" -> not scalar_same?(left, right)
          "gt" -> to_string(left) > to_string(right)
          "gte" -> to_string(left) >= to_string(right)
          "lt" -> to_string(left) < to_string(right)
          "lte" -> to_string(left) <= to_string(right)
          _ -> false
        end
    end
  end

  defp canonicalize_rule_val(d, col_name, val) when val != nil do
    if Check.column_type(d, "source", col_name) == "decimal" do
      case Values.written("decimal", val) do
        {:ok, canon} -> canon
        _ -> val
      end
    else
      val
    end
  end

  defp canonicalize_rule_val(_d, _col_name, nil), do: nil

  # ------------------------------------------------------------------ Fill (Write-Once)

  defp check_fill_columns(v3, existing, values, again?) do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

    violation? =
      Enum.any?(values, fn {name, val} ->
        col = to_map(Map.get(cols, name))
        cur = Map.get(existing, name)
        fill? = "fill" in Check.str_list(Map.get(col, "write"))

        cur != nil and val != nil and fill? and
          (not again? or Map.get(col, "write_only") == true or not scalar_same?(cur, val))
      end)

    if violation? do
      refuse("filled", :write_once_violation, "write-once column is already set")
    else
      :ok
    end
  end

  # ------------------------------------------------------------------ Source Insert & Update

  defp apply_source_insert(adapter, conn, d, v3, caller, host_context, values) do
    src = Map.get(d.tables, "source", %{})
    assocs = to_map(Map.get(src, "associations"))
    cols = to_map(Map.get(src, "columns"))

    row =
      cols
      |> Enum.reduce(%{}, fn {cname, cmeta}, acc ->
        cm = to_map(cmeta)

        if Map.has_key?(cm, "default") and not Map.has_key?(values, cname) do
          Map.put(acc, cname, Map.get(cm, "default"))
        else
          acc
        end
      end)

    row =
      Enum.reduce(values, row, fn {k, v}, acc ->
        if Map.has_key?(assocs, k), do: acc, else: Map.put(acc, k, v)
      end)

    row =
      Enum.reduce(Check.scopes(d, "source"), row, fn {sc, scol}, acc ->
        Map.put(acc, to_string(scol), SQL.scope_val(caller, sc))
      end)

    row = apply_host_values(v3, row, host_context, "insert")
    insert_sql_row(adapter, conn, d, "source", row)
  end

  defp apply_source_update(adapter, conn, d, v3, _caller, host_context, existing, values) do
    src = Map.get(d.tables, "source", %{})
    assocs = to_map(Map.get(src, "associations"))

    scalar_updates =
      Enum.reduce(values, %{}, fn {k, v}, acc ->
        if Map.has_key?(assocs, k), do: acc, else: Map.put(acc, k, v)
      end)

    scalar_updates = apply_host_values(v3, scalar_updates, host_context, "update")

    if map_size(scalar_updates) == 0 do
      {:ok, existing}
    else
      tname = SQL.quote_table(adapter, Map.get(src, "source_table"))
      pk_cols = Check.str_list(Map.get(src, "primary_key"))

      {set_parts, params} =
        scalar_updates
        |> sorted_keys()
        |> Enum.reduce({[], []}, fn col, {acc, p} ->
          {ph, p2} = SQL.bind(adapter, Map.get(scalar_updates, col), p)
          {acc ++ ["#{SQL.quote_ident(adapter, col)} = #{ph}"], p2}
        end)

      {where_parts, params} =
        Enum.reduce(pk_cols, {[], params}, fn pk, {acc, p} ->
          {ph, p2} = SQL.bind(adapter, Map.get(existing, pk), p)
          {acc ++ ["#{SQL.quote_ident(adapter, pk)} = #{ph}"], p2}
        end)

      sql =
        "UPDATE #{tname} SET " <>
          Enum.join(set_parts, ", ") <> " WHERE " <> Enum.join(where_parts, " AND ")

      case SQL.query(adapter, conn, sql, params) do
        {:ok, _} ->
          reload_row_by_pk(adapter, conn, d, "source", Map.merge(existing, scalar_updates))

        {:error, _reason} ->
          refuse("write_failed", :execution_failed, "update failed")
      end
    end
  end

  defp apply_host_values(v3, target_map, host_context, op) do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

    Enum.reduce(cols, target_map, fn {name, cmeta}, acc ->
      cm = to_map(cmeta)
      from = text(Map.get(to_map(Map.get(cm, "value_from")), "context"))

      if from != "" and op in Check.host_writes(cm) do
        Map.put(acc, name, Map.get(host_context, from))
      else
        acc
      end
    end)
  end

  # ------------------------------------------------------------------ Reference Checks (including on_scopes & refers_to.where)

  defp check_references(adapter, conn, d, caller, host_context, table_id, row, values) do
    with :ok <- check_table_guards(adapter, conn, d, caller, host_context, table_id, row, values),
         :ok <-
           check_join_table_guards(adapter, conn, d, caller, host_context, table_id, row, values) do
      check_column_refers_to(adapter, conn, d, caller, host_context, table_id, row, values)
    end
  end

  defp check_table_guards(adapter, conn, d, caller, host_context, table_id, row, values) do
    Enum.reduce_while(Check.guards(d, table_id), :ok, fn g, :ok ->
      on = to_map(Map.get(g.association, "on"))
      to = text(Map.get(g.association, "to"))
      through_schema = text(Map.get(to_map(Map.get(g.association, "through")), "schema"))
      between_on = Check.between(d, table_id, g.association)

      with :ok <-
             check_reference_key(adapter, conn, d, caller, host_context, row, values, on, to, []),
           :ok <-
             check_reference_key(
               adapter,
               conn,
               d,
               caller,
               host_context,
               row,
               values,
               between_on,
               through_schema,
               []
             ) do
        {:cont, :ok}
      else
        err -> {:halt, err}
      end
    end)
  end

  defp check_join_table_guards(adapter, conn, d, caller, host_context, table_id, row, values) do
    Enum.reduce_while(Check.ids(d), :ok, fn holder, :ok ->
      Enum.reduce_while(Check.guards(d, holder), :ok, fn g, :ok ->
        through = to_map(Map.get(g.association, "through"))
        through_schema = text(Map.get(through, "schema"))

        if matches_table?(d, through_schema, table_id) do
          to = text(Map.get(g.association, "to"))
          through_to = to_map(Map.get(through, "to"))
          from_map = to_map(Map.get(through, "from"))

          near =
            from_map
            |> sorted_keys()
            |> Enum.reduce(%{}, fn column, acc ->
              Map.put(acc, text(Map.get(from_map, column)), column)
            end)

          with :ok <-
                 check_reference_key(
                   adapter,
                   conn,
                   d,
                   caller,
                   host_context,
                   row,
                   values,
                   through_to,
                   to,
                   []
                 ),
               :ok <-
                 check_reference_key(
                   adapter,
                   conn,
                   d,
                   caller,
                   host_context,
                   row,
                   values,
                   near,
                   holder,
                   []
                 ) do
            {:cont, :ok}
          else
            err -> {:halt, err}
          end
        else
          {:cont, :ok}
        end
      end)
      |> case do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_column_refers_to(adapter, conn, d, caller, host_context, table_id, row, values) do
    cols = to_map(Map.get(Map.get(d.tables, table_id, %{}), "columns"))

    cols
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      {target, limited} = Check.referred(Map.get(to_map(Map.get(cols, name)), "refers_to"))

      case Check.row_key(d, target) do
        [pk] when target != "" ->
          where_filters = if is_map(limited), do: to_list(Map.get(limited, "where")), else: []

          case check_reference_key(
                 adapter,
                 conn,
                 d,
                 caller,
                 host_context,
                 row,
                 values,
                 %{name => pk},
                 target,
                 where_filters
               ) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp check_reference_key(_adapter, _conn, _d, _caller, _ctx, _row, _values, nil, _to, _where),
    do: :ok

  defp check_reference_key(_adapter, _conn, _d, _caller, _ctx, _row, _values, _on, "", _where),
    do: :ok

  defp check_reference_key(
         adapter,
         conn,
         d,
         caller,
         host_context,
         row,
         values,
         on,
         to,
         where_filters
       )
       when is_map(on) do
    if map_size(on) == 0 or Derived.derived?(d, to) do
      :ok
    else
      {key_map, set?} =
        Enum.reduce(on, {%{}, false}, fn {here, there}, {km, s?} ->
          {Map.put(km, text(there), Map.get(row, here)), s? or Map.get(values, here) != nil}
        end)

      if set? and Check.key_part(d, on, to) != nil do
        case find_scoped_row(adapter, conn, d, caller, to, key_map) do
          nil ->
            refuse("no_reference", :foreign_key_violation, "referenced row not found")

          found ->
            if where_filters == [] or
                 row_meets_table_filters?(
                   adapter,
                   conn,
                   d,
                   caller,
                   host_context,
                   to,
                   found,
                   where_filters
                 ) do
              :ok
            else
              refuse("no_reference", :foreign_key_violation, "referenced row not found")
            end
        end
      else
        :ok
      end
    end
  end

  defp row_meets_table_filters?(adapter, conn, d, caller, host_context, table_id, row, filters) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    pk_cols = Check.str_list(Map.get(tbl, "primary_key"))
    alias_name = "__ref"

    {pk_conds, params} =
      Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(row, pk), p)
        {acc ++ [SQL.qualified(adapter, alias_name, pk) <> " = " <> ph], p2}
      end)

    empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

    {filter_conds, params, _seq} =
      Enum.reduce(filters, {[], params, 0}, fn f, {acc, p, s} ->
        {fsql, p2, s2} =
          SQL.compile_filter(adapter, d, caller, f, table_id, alias_name, empty_opts, p, s)

        {acc ++ [SQL.truth_sql(fsql)], p2, s2}
      end)

    sql =
      "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
        Enum.join(pk_conds ++ filter_conds, " AND ") <> " LIMIT 1"

    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: [_ | _]}} -> true
      _ -> false
    end
  end

  defp matches_table?(_d, "", _table_id), do: false
  defp matches_table?(_d, same, same), do: true

  defp matches_table?(d, through_schema, table_id) do
    src_a = text(Map.get(Map.get(d.tables, through_schema, %{}), "source_table"))
    src_b = text(Map.get(Map.get(d.tables, table_id, %{}), "source_table"))
    src_a != "" and src_b != "" and Check.same_table?(src_a, src_b)
  end

  # ------------------------------------------------------------------ Owned Child Writes

  defp apply_owned_children(adapter, conn, d, v3, caller, host_context, parent_row, values) do
    assocs = to_map(Map.get(Map.get(d.tables, "source", %{}), "associations"))

    values
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      case to_map_or_nil(Map.get(assocs, name)) do
        nil ->
          {:cont, :ok}

        a ->
          case apply_owned_assoc(
                 adapter,
                 conn,
                 d,
                 v3,
                 caller,
                 host_context,
                 a,
                 parent_row,
                 to_map(Map.get(values, name))
               ) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp apply_owned_assoc(adapter, conn, d, _v3, caller, host_context, a, parent_row, changes) do
    to = text(Map.get(a, "to"))
    on = to_map(Map.get(a, "on"))
    to_tbl = Map.get(d.tables, to, %{})
    to_cols = to_map(Map.get(to_tbl, "columns"))
    inserts = to_list(Map.get(changes, "insert"))

    # Pre-check cardinality "one" before inserting so PK conflicts (e.g. profiles.id = people.id)
    # report uniform `too_many_below` rather than a raw SQLite PK error.
    existing_shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)

    if Map.get(a, "cardinality") == "one" and length(existing_shown) + length(inserts) > 1 do
      refuse("too_many_below", :cardinality_exceeded, "too many child rows")
    else
      with :ok <-
             insert_owned_children(
               adapter,
               conn,
               d,
               caller,
               host_context,
               to,
               to_cols,
               on,
               parent_row,
               inserts
             ),
           :ok <-
             delete_owned_children(
               adapter,
               conn,
               d,
               caller,
               host_context,
               a,
               to,
               parent_row,
               to_list(Map.get(changes, "delete"))
             ),
           :ok <-
             sync_all_owned_children(
               adapter,
               conn,
               d,
               caller,
               host_context,
               a,
               to,
               parent_row,
               Map.get(changes, "all")
             ) do
        after_shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)
        count = length(after_shown)
        max_items = Map.get(a, "max_items")

        if (Map.get(a, "cardinality") == "one" and count > 1) or
             (is_integer(max_items) and count > max_items) do
          refuse("too_many_below", :cardinality_exceeded, "too many child rows")
        else
          :ok
        end
      end
    end
  end

  defp insert_owned_children(
         adapter,
         conn,
         d,
         caller,
         host_context,
         to,
         to_cols,
         on,
         parent_row,
         inserts
       ) do
    Enum.reduce_while(inserts, :ok, fn raw_item, :ok ->
      item = normalize_row_values(to_cols, to_map(raw_item))

      added =
        Enum.reduce(to_cols, %{}, fn {cname, cmeta}, acc ->
          cm = to_map(cmeta)

          if Map.has_key?(cm, "default") and not Map.has_key?(item, cname),
            do: Map.put(acc, cname, Map.get(cm, "default")),
            else: acc
        end)
        |> Map.merge(item)

      added =
        Enum.reduce(Check.scopes(d, to), added, fn {sc, scol}, acc ->
          Map.put(acc, to_string(scol), SQL.scope_val(caller, sc))
        end)

      added =
        Enum.reduce(on, added, fn {here, there}, acc ->
          Map.put(acc, text(there), Map.get(parent_row, here))
        end)

      with :ok <- check_references(adapter, conn, d, caller, host_context, to, added, item),
           {:ok, _} <- insert_sql_row(adapter, conn, d, to, added) do
        {:cont, :ok}
      else
        err -> {:halt, err}
      end
    end)
  end

  defp delete_owned_children(adapter, conn, d, caller, host_context, a, to, parent_row, deletes) do
    Enum.reduce_while(deletes, :ok, fn raw_key, :ok ->
      key = to_map(raw_key)
      shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)

      case Enum.find(shown, fn one -> row_matches_key?(one, key) end) do
        nil ->
          {:halt, refuse("no_row_below", :child_missing, "child row not found")}

        found ->
          case delete_sql_row_by_pk(adapter, conn, d, to, found) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp sync_all_owned_children(
         _adapter,
         _conn,
         _d,
         _caller,
         _host_context,
         _a,
         _to,
         _parent_row,
         nil
       ),
       do: :ok

  defp sync_all_owned_children(
         adapter,
         conn,
         d,
         caller,
         host_context,
         a,
         to,
         parent_row,
         all_list
       )
       when is_list(all_list) do
    to_tbl = Map.get(d.tables, to, %{})
    to_cols = to_map(Map.get(to_tbl, "columns"))
    on = to_map(Map.get(a, "on"))

    id_cols =
      case Check.str_list(Map.get(a, "identity")) do
        [] -> Check.row_key(d, to)
        ident -> ident
      end

    shown = fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row)
    normalized_all = Enum.map(all_list, &normalize_row_values(to_cols, to_map(&1)))

    step1 =
      Enum.reduce_while(normalized_all, :ok, fn entry, :ok ->
        key = Map.new(id_cols, fn c -> {c, Map.get(entry, c)} end)
        existing = Enum.find(shown, fn one -> row_matches_key?(one, key) end)

        if existing == nil do
          can_insert_key? =
            Enum.all?(id_cols, fn c ->
              "insert" in Check.str_list(Map.get(to_map(Map.get(to_cols, c)), "write"))
            end)

          if not can_insert_key? do
            {:halt, refuse("no_row_below", :child_missing, "child row not found")}
          else
            case insert_owned_children(
                   adapter,
                   conn,
                   d,
                   caller,
                   host_context,
                   to,
                   to_cols,
                   on,
                   parent_row,
                   [entry]
                 ) do
              :ok -> {:cont, :ok}
              err -> {:halt, err}
            end
          end
        else
          non_id_keys = Map.keys(entry) -- id_cols

          not_writable? =
            Enum.any?(non_id_keys, fn name ->
              "update" not in Check.str_list(Map.get(to_map(Map.get(to_cols, name)), "write"))
            end)

          if not_writable? do
            {:halt,
             refuse(
               "not_writable_below",
               :field_not_updatable,
               "child column is not writable on update"
             )}
          else
            if non_id_keys == [] do
              {:cont, :ok}
            else
              updates = Map.take(entry, non_id_keys)

              with {:ok, updated} <- update_sql_row_by_pk(adapter, conn, d, to, existing, updates),
                   :ok <-
                     check_references(
                       adapter,
                       conn,
                       d,
                       caller,
                       host_context,
                       to,
                       updated,
                       updates
                     ) do
                {:cont, :ok}
              else
                err -> {:halt, err}
              end
            end
          end
        end
      end)

    with :ok <- step1 do
      Enum.reduce_while(shown, :ok, fn one, :ok ->
        kept? =
          Enum.any?(normalized_all, fn entry ->
            key = Map.new(id_cols, fn c -> {c, Map.get(entry, c)} end)
            row_matches_key?(one, key)
          end)

        cond do
          kept? ->
            {:cont, :ok}

          Map.get(a, "left_out") == "refuse" ->
            {:halt, refuse("left_out", :omission_refused, "omitted child rows are not allowed")}

          true ->
            case delete_sql_row_by_pk(adapter, conn, d, to, one) do
              :ok -> {:cont, :ok}
              err -> {:halt, err}
            end
        end
      end)
    end
  end

  defp update_sql_row_by_pk(adapter, conn, d, table_id, existing, updates) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    pk_cols = Check.str_list(Map.get(tbl, "primary_key"))

    {set_parts, params} =
      updates
      |> sorted_keys()
      |> Enum.reduce({[], []}, fn col, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(updates, col), p)
        {acc ++ ["#{SQL.quote_ident(adapter, col)} = #{ph}"], p2}
      end)

    {where_parts, params} =
      Enum.reduce(pk_cols, {[], params}, fn pk, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(existing, pk), p)
        {acc ++ ["#{SQL.quote_ident(adapter, pk)} = #{ph}"], p2}
      end)

    sql =
      "UPDATE #{tname} SET " <>
        Enum.join(set_parts, ", ") <> " WHERE " <> Enum.join(where_parts, " AND ")

    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> {:ok, Map.merge(existing, updates)}
      {:error, _reason} -> refuse("write_failed", :execution_failed, "update failed")
    end
  end

  # ------------------------------------------------------------------ 2-Phase Owned Delete Guard

  defp remove_row_recursive(adapter, conn, d, caller, host_context, table_id, row) do
    assocs = to_map(Map.get(Map.get(d.tables, table_id, %{}), "associations"))

    owned_assocs =
      assocs
      |> sorted_keys()
      |> Enum.map(&Map.fetch!(assocs, &1))
      |> Enum.filter(fn a -> is_map(a) and Map.get(a, "owned") == true end)

    # Phase 1: check EVERY owned association BEFORE deleting ANY row!
    phase1 =
      Enum.reduce_while(owned_assocs, :ok, fn a, :ok ->
        held = fetch_held_children(adapter, conn, d, a, row)
        can_delete? = "delete" in Check.str_list(Map.get(a, "write"))

        blocked? =
          Enum.any?(held, fn child ->
            not can_delete? or
              not row_admitted_by_assoc?(adapter, conn, d, caller, host_context, a, child)
          end)

        if blocked? do
          {:halt, refuse("rows_below", :owned_rows_exist, "owned child rows prevent deletion")}
        else
          {:cont, :ok}
        end
      end)

    with :ok <- phase1 do
      # Phase 2: recursively delete held children, then delete this row
      phase2 =
        Enum.reduce_while(owned_assocs, :ok, fn a, :ok ->
          to = text(Map.get(a, "to"))
          held = fetch_held_children(adapter, conn, d, a, row)

          Enum.reduce_while(held, :ok, fn child, :ok ->
            case remove_row_recursive(adapter, conn, d, caller, host_context, to, child) do
              :ok -> {:cont, :ok}
              err -> {:halt, err}
            end
          end)
          |> case do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
        end)

      with :ok <- phase2 do
        delete_sql_row_by_pk(adapter, conn, d, table_id, row)
      end
    end
  end

  # ------------------------------------------------------------------ Post-Write Required Filters + may_leave

  defp check_post_write_filters(
         adapter,
         conn,
         d,
         v3,
         caller,
         host_context,
         row,
         values,
         is_update?,
         again?
       ) do
    assocs = to_map(Map.get(Map.get(d.tables, "source", %{}), "associations"))

    lifts_fn =
      if is_update? and not again? do
        sets =
          Enum.reduce(values, Check.given_by(d, %{}), fn {name, _val}, acc ->
            case to_map_or_nil(Map.get(assocs, name)) do
              nil ->
                Map.update(acc, "source", [name], &(&1 ++ [name]))

              a ->
                Map.put(acc, text(Map.get(a, "to")), ["*"])
            end
          end)

        leaves =
          Check.str_list(
            Map.get(to_map(Map.get(to_map(Map.get(v3, "writes")), "update")), "may_leave")
          )

        fn filter -> Check.lifted?(d, filter, leaves, sets) end
      else
        fn _filter -> false end
      end

    if row_meets_required_filters?(adapter, conn, d, v3, caller, host_context, row, lifts_fn) do
      :ok
    else
      refuse("left_filter", :required_filter_violation, "row would leave required filter")
    end
  end

  defp row_meets_required_filters?(adapter, conn, d, v3, caller, host_context, row, lifts_fn) do
    filters =
      v3
      |> Map.get("required_filters")
      |> Check.apart()
      |> Enum.reject(lifts_fn)

    if filters == [] do
      true
    else
      src = Map.get(d.tables, "source", %{})
      tname = SQL.quote_table(adapter, Map.get(src, "source_table"))
      pk_cols = Check.str_list(Map.get(src, "primary_key"))
      alias_name = "__chk"

      {pk_conds, params} =
        Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
          {ph, p2} = SQL.bind(adapter, Map.get(row, pk), p)
          {acc ++ [SQL.qualified(adapter, alias_name, pk) <> " = " <> ph], p2}
        end)

      empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

      {filter_conds, params, _seq} =
        Enum.reduce(filters, {[], params, 0}, fn f, {acc, p, s} ->
          {fsql, p2, s2} =
            SQL.compile_filter(adapter, d, caller, f, "source", alias_name, empty_opts, p, s)

          {acc ++ [SQL.truth_sql(fsql)], p2, s2}
        end)

      sql =
        "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
          Enum.join(pk_conds ++ filter_conds, " AND ") <> " LIMIT 1"

      case SQL.query(adapter, conn, sql, params) do
        {:ok, %{rows: [_ | _]}} -> true
        _ -> false
      end
    end
  end

  # ------------------------------------------------------------------ SQL Row Helpers

  defp fetch_scoped_meeting_row(adapter, conn, d, v3, caller, host_context, key_map) do
    case find_scoped_row(adapter, conn, d, caller, "source", key_map) do
      nil ->
        refuse("no_row", :row_missing, "target row not found")

      row ->
        if row_meets_required_filters?(adapter, conn, d, v3, caller, host_context, row, fn _ ->
             false
           end) do
          {:ok, row}
        else
          refuse("no_row", :row_missing, "target row not found")
        end
    end
  end

  defp find_scoped_row(adapter, conn, d, caller, table_id, key_map) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, table_id)

    {where_parts, params} =
      key_map
      |> sorted_keys()
      |> Enum.reduce({[], []}, fn k, {acc, p} ->
        case Map.get(key_map, k) do
          nil ->
            {acc ++ ["1=0"], p}

          val ->
            {ph, p2} = SQL.bind(adapter, val, p)
            {acc ++ ["#{SQL.quote_ident(adapter, k)} = #{ph}"], p2}
        end
      end)

    {where_parts, params} =
      Check.scopes(d, table_id)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({where_parts, params}, fn {sc, scol}, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, SQL.scope_val(caller, sc), p)
        {acc ++ ["#{SQL.quote_ident(adapter, to_string(scol))} = #{ph}"], p2}
      end)

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))

    sql =
      "SELECT #{sel_sql} FROM #{tname}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        " LIMIT 1"

    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: [row | _]}} -> row_to_map(d, table_id, cols, row)
      _ -> nil
    end
  end

  defp reload_row_by_pk(adapter, conn, d, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    pk_cols = Check.str_list(Map.get(tbl, "primary_key"))
    cols = stored_column_names(d, table_id)

    {where_parts, params} =
      Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(row, pk), p)
        {acc ++ ["#{SQL.quote_ident(adapter, pk)} = #{ph}"], p2}
      end)

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))

    sql =
      "SELECT #{sel_sql} FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ") <> " LIMIT 1"

    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: [vals | _]}} -> {:ok, row_to_map(d, table_id, cols, vals)}
      _ -> refuse("no_row", :row_missing, "written row not found")
    end
  end

  defp fetch_held_children(adapter, conn, d, a, parent_row) do
    to = text(Map.get(a, "to"))
    on = to_map(Map.get(a, "on"))
    tbl = Map.get(d.tables, to, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, to)

    {where_parts, params} =
      on
      |> sorted_keys()
      |> Enum.reduce({[], []}, fn here, {acc, p} ->
        there = text(Map.get(on, here))

        case Map.get(parent_row, here) do
          nil ->
            {acc ++ ["1=0"], p}

          val ->
            {ph, p2} = SQL.bind(adapter, val, p)
            {acc ++ ["#{SQL.quote_ident(adapter, there)} = #{ph}"], p2}
        end
      end)

    sel_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))
    sql = "SELECT #{sel_sql} FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ")

    case SQL.query(adapter, conn, sql, params) do
      {:ok, %{rows: rows}} -> Enum.map(rows, &row_to_map(d, to, cols, &1))
      _ -> []
    end
  end

  defp fetch_shown_children(adapter, conn, d, caller, host_context, a, parent_row) do
    fetch_held_children(adapter, conn, d, a, parent_row)
    |> Enum.filter(fn child ->
      row_admitted_by_assoc?(adapter, conn, d, caller, host_context, a, child)
    end)
  end

  defp row_admitted_by_assoc?(adapter, conn, d, caller, host_context, a, child_row) do
    to = text(Map.get(a, "to"))

    scopes_ok? =
      Enum.all?(Check.scopes(d, to), fn {sc, scol} ->
        val = Map.get(child_row, to_string(scol))
        expected = SQL.scope_val(caller, sc)
        val != nil and expected != nil and scalar_same?(val, expected)
      end)

    if not scopes_ok? do
      false
    else
      where_list = to_list(Map.get(a, "where"))

      if where_list == [] do
        true
      else
        tbl = Map.get(d.tables, to, %{})
        tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
        pk_cols = Check.str_list(Map.get(tbl, "primary_key"))
        alias_name = "__adm"

        {pk_conds, params} =
          Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
            {ph, p2} = SQL.bind(adapter, Map.get(child_row, pk), p)
            {acc ++ [SQL.qualified(adapter, alias_name, pk) <> " = " <> ph], p2}
          end)

        empty_opts = [way: %{column: "", path: "", where: []}, key_col: "", context: host_context]

        {w_conds, params, _seq} =
          Enum.reduce(where_list, {[], params, 0}, fn wf, {acc, p, s} ->
            {wsql, p2, s2} =
              SQL.compile_filter(adapter, d, caller, wf, to, alias_name, empty_opts, p, s)

            {acc ++ [SQL.truth_sql(wsql)], p2, s2}
          end)

        sql =
          "SELECT 1 FROM #{tname} AS #{SQL.quote_ident(adapter, alias_name)} WHERE " <>
            Enum.join(pk_conds ++ w_conds, " AND ") <> " LIMIT 1"

        case SQL.query(adapter, conn, sql, params) do
          {:ok, %{rows: [_ | _]}} -> true
          _ -> false
        end
      end
    end
  end

  defp insert_sql_row(adapter, conn, d, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    cols = stored_column_names(d, table_id)

    {phs, params} =
      Enum.reduce(cols, {[], []}, fn col, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(row, col), p)
        {acc ++ [ph], p2}
      end)

    col_sql = Enum.map_join(cols, ", ", &SQL.quote_ident(adapter, &1))
    sql = "INSERT INTO #{tname} (#{col_sql}) VALUES (" <> Enum.join(phs, ", ") <> ")"

    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> {:ok, row}
      {:error, _reason} -> refuse("write_failed", :execution_failed, "insert failed")
    end
  end

  defp delete_sql_row_by_pk(adapter, conn, d, table_id, row) do
    tbl = Map.get(d.tables, table_id, %{})
    tname = SQL.quote_table(adapter, Map.get(tbl, "source_table"))
    pk_cols = Check.str_list(Map.get(tbl, "primary_key"))

    {where_parts, params} =
      Enum.reduce(pk_cols, {[], []}, fn pk, {acc, p} ->
        {ph, p2} = SQL.bind(adapter, Map.get(row, pk), p)
        {acc ++ ["#{SQL.quote_ident(adapter, pk)} = #{ph}"], p2}
      end)

    sql = "DELETE FROM #{tname} WHERE " <> Enum.join(where_parts, " AND ")

    case SQL.query(adapter, conn, sql, params) do
      {:ok, _} -> :ok
      {:error, _reason} -> refuse("write_failed", :execution_failed, "delete failed")
    end
  end

  defp format_returning(_d, _v3, _row, nil), do: nil

  defp format_returning(d, v3, row, "all") do
    cols = to_map(Map.get(to_map(Map.get(v3, "source")), "columns"))

    cols
    |> sorted_keys()
    |> Enum.filter(fn name ->
      col = to_map(Map.get(cols, name))

      Check.stored?(d, "source", name) and not Check.unread?(col) and
        Map.get(col, "selectable") != false
    end)
    |> Map.new(fn name -> {name, Map.get(row, name)} end)
  end

  defp format_returning(_d, _v3, row, fields) when is_list(fields) do
    Map.new(fields, fn name -> {name, Map.get(row, name)} end)
  end

  # ------------------------------------------------------------------ Transaction Wrapper

  defp in_transaction(adapter, conn, fun) do
    case SQL.query(adapter, conn, "BEGIN", []) do
      {:ok, _} ->
        try do
          case fun.() do
            {:ok, _} = ok ->
              case SQL.query(adapter, conn, "COMMIT", []) do
                {:ok, _} ->
                  ok

                {:error, _} ->
                  _ = SQL.query(adapter, conn, "ROLLBACK", [])
                  refuse("write_failed", :execution_failed, "commit failed")
              end

            {:error, _} = err ->
              _ = SQL.query(adapter, conn, "ROLLBACK", [])
              err
          end
        rescue
          e ->
            _ = SQL.query(adapter, conn, "ROLLBACK", [])
            reraise e, __STACKTRACE__
        end

      {:error, _} ->
        refuse("write_failed", :execution_failed, "could not start transaction")
    end
  end

  # ------------------------------------------------------------------ Helpers

  defp stored_column_names(d, table_id) do
    d.tables
    |> Map.get(table_id, %{})
    |> Map.get("columns", %{})
    |> sorted_keys()
    |> Enum.filter(&Check.stored?(d, table_id, &1))
  end

  defp row_to_map(d, table_id, cols, values) do
    cols
    |> Enum.zip(values)
    |> Map.new(fn {col, val} ->
      ctype = d |> Check.column_type(table_id, col) |> String.downcase()
      {col, decode_cell(val, ctype)}
    end)
  end

  defp decode_cell(nil, _ctype), do: nil

  defp decode_cell(val, "boolean") do
    case val do
      true -> true
      false -> false
      1 -> true
      0 -> false
      _ -> true
    end
  end

  defp decode_cell(val, ctype) when ctype in ["integer", "bigint"] do
    cond do
      is_integer(val) -> val
      is_binary(val) and Regex.match?(~r/\A-?[0-9]+\z/, val) -> String.to_integer(val)
      true -> val
    end
  end

  defp decode_cell(val, _ctype), do: val

  defp row_matches_key?(row, key) do
    Enum.all?(key, fn {k, v} -> scalar_same?(Map.get(row, k), v) end)
  end

  defp scalar_same?(a, b) when is_boolean(a) or is_boolean(b), do: a === b
  defp scalar_same?(nil, nil), do: true
  defp scalar_same?(nil, _), do: false
  defp scalar_same?(_, nil), do: false
  defp scalar_same?(a, b), do: to_string(a) == to_string(b)

  defp v3_document!(%{v3_document: doc}) when is_map(doc), do: doc
  defp v3_document!(doc) when is_map(doc), do: doc

  defp build_caller(opts) do
    %{
      "tenant" => Keyword.get(opts, :tenant),
      "scopes" => Keyword.get(opts, :scopes, %{})
    }
  end

  defp refuse(code, _error_code, message) do
    %{code: code, message: message}
    |> then(&{:error, &1})
  end

  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_map_or_nil(v) when is_map(v) and not is_struct(v), do: v
  defp to_map_or_nil(_), do: nil
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
  defp sorted_keys(map), do: map |> Map.keys() |> Enum.sort()
end
