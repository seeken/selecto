defmodule Selecto.Builder.Sql.Where do
  @moduledoc """
  WHERE-clause compiler for Selecto predicate expressions.

  Predicates are translated into iodata fragments plus bind parameters and join
  dependencies. The builder supports nested boolean logic, comparison operators,
  NULL checks, ranges, text search, subqueries, EXISTS clauses, JSON predicates,
  and raw prebuilt filter fragments.
  """

  import Selecto.Builder.Sql.Helpers

  @or_to_membership 64

  alias Selecto.AdapterSQL
  alias Selecto.AdapterSupport
  alias Selecto.Advanced.JsonOperations, as: JsonIntent
  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.FilterExpression
  alias Selecto.Builder.Instant
  alias Selecto.Builder.JsonOperations
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql
  alias Selecto.Builder.Sql.Select
  alias Selecto.Builder.TimeText
  alias Selecto.Builder.TypedOperator
  alias Selecto.DecimalText
  alias Selecto.Dialect.DateTime.Operation, as: DateTimeOperation
  alias Selecto.Dialect.Predicate.Comparison
  alias Selecto.Dialect.Text.Normalization, as: TextNormalization
  alias Selecto.Error
  alias Selecto.Json
  alias Selecto.SQL.Params

  # Predicate formats supported:
  #   {SELECTOR} # for boolean fields
  #   {SELECTOR, nil} #is null
  #   {SELECTOR, :not_nil} #is not null
  #   {SELECTOR, SELECTOR} #=
  #   {SELECTOR, [SELECTOR2, ...]}# in ()
  #   {SELECTOR, {comp, SELECTOR2}} #<= etc
  #   {SELECTOR, {:between, SELECTOR2, SELECTOR2}
  #   {:not, PREDICATE}
  #   {:and, [PREDICATES]}
  #   {:or, [PREDICATES]}
  #   {SELECTOR, :in, SUBQUERY}
  #   {SELECTOR, comp, {:subquery, :any, SUBQUERY}}  ## Or :all
  #   {:exists, SUBQUERY}

  # Extract the actual database field name from the field reference or configuration
  defp extract_database_field(field, conf) do
    case field do
      # For joined fields like "category.updated_at"
      field_str when is_binary(field_str) ->
        if String.contains?(field_str, ".") do
          # Extract just the field name from "table.field" format
          String.split(field_str, ".") |> List.last()
        else
          # Use field from conf or fallback to the field string itself
          Map.get(conf, :field, field_str)
        end

      # For atom fields
      field_atom when is_atom(field_atom) ->
        Map.get(conf, :field, Atom.to_string(field_atom))

      # Default case
      _ ->
        Map.get(conf, :field, to_string(field))
    end
  end

  # Every filter of a compile, nested ones too, passes here: the node count
  # a read is bounded by.
  def build(selecto, filter) do
    Provenance.count_filter()
    do_build(selecto, filter)
  end

  defp do_build(selecto, {:related_exists_at, owner, path, condition}),
    do: Selecto.RelatedRowFilter.compile_at(selecto, owner, path, condition)

  defp do_build(selecto, {:related_exists, _} = filter),
    do: Selecto.RelatedRowFilter.compile(selecto, filter)

  defp do_build(selecto, {:related_exists, _, _} = filter),
    do: Selecto.RelatedRowFilter.compile(selecto, filter)

  defp do_build(selecto, {field, {:on, period}}),
    do: Selecto.TemporalPeriod.compile(selecto, field, period)

  defp do_build(selecto, {field, {:date_shortcut, shortcut}}),
    do: Selecto.DateShortcut.compile(selecto, field, shortcut)

  # Handle CASE expressions in WHERE clause
  defp do_build(selecto, {field, {:instant_compare, operation, decimal}}) do
    # Revalidate manually constructed tuples as well as Expr helpers. The
    # governed field remains visible to normal policy and join resolution.
    Selecto.Expr.instant_compare(field, operation, decimal)
    conf = field_conf(selecto, field)
    type = Map.get(conf, :type) |> to_string()

    unless type in ~w(utc_datetime timestamptz epoch_datetime) and
             is_nil(Selecto.Temporal.epoch_storage(conf)),
           do:
             raise(
               ArgumentError,
               "Exact comparison requires an instant field with supported storage"
             )

    storage = Map.get(conf, :storage)

    unless storage in [nil, :naive_utc, "naive_utc"],
      do: raise(ArgumentError, "Unsupported instant storage")

    {selector, joins, params} = prep_selector(selecto, field)

    fragment = %Selecto.Dialect.Instant.Comparison{
      operation: operation,
      expression: selector,
      value: {:param, decimal},
      source_type: String.to_existing_atom(type),
      storage: if(is_nil(storage), do: nil, else: :naive_utc)
    }

    case Selecto.DialectSupport.render_instant_comparison(selecto.adapter, fragment, selecto) do
      {:ok, rendered} ->
        {List.wrap(conf.requires_join) ++ List.wrap(joins), [" ", rendered, " "], params}

      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, _} ->
        raise ArgumentError, "Unsupported exact instant comparison"
    end
  end

  defp do_build(selecto, {:case, when_clauses, else_clause}) when is_list(when_clauses) do
    {case_iodata, joins, params} =
      ExactCompare.in_value(fn ->
        build_case_expression(selecto, when_clauses, else_clause)
      end)

    {joins, [" ", case_iodata, " "], params}
  end

  defp do_build(selecto, {:case, when_clauses}) when is_list(when_clauses) do
    build(selecto, {:case, when_clauses, nil})
  end

  defp do_build(selecto, {:udf, function_id, args}) when is_list(args) do
    {selector_iodata, joins, params} = Select.build_udf(selecto, function_id, args, :filter)
    {List.wrap(joins), [" ", selector_iodata, " "], params}
  end

  defp do_build(selecto, {fields, {:text_search, value}})
       when is_list(fields) and not is_list(value) do
    build_text_search(selecto, fields, value)
  end

  defp do_build(selecto, {fields, {:text_search, opts}}) when is_list(fields) and is_list(opts) do
    {resolved_fields, value, text_search_opts} = normalize_text_search_spec(fields, opts)
    build_text_search(selecto, resolved_fields, value, text_search_opts)
  end

  defp do_build(selecto, {fields, {:text_search, value, opts}})
       when is_list(fields) and is_list(opts) do
    build_text_search(selecto, fields, value, opts)
  end

  defp do_build(selecto, {field, {:text_search, opts}}) when is_list(opts) do
    {resolved_fields, value, text_search_opts} = normalize_text_search_spec([field], opts)
    build_text_search(selecto, resolved_fields, value, text_search_opts)
  end

  defp do_build(selecto, {field, {:text_search, value}}) when not is_list(value) do
    build_text_search(selecto, [field], value)
  end

  defp do_build(selecto, {field, {:text_search, value, opts}}) when is_list(opts) do
    build_text_search(selecto, [field], value, opts)
  end

  defp do_build(selecto, {field, {:subquery, :in, %Selecto{} = query_selecto}}) do
    conf = field_conf(selecto, field)
    :ok = ensure_no_limit!(selecto, conf, field, query_selecto, :in)
    {sel, join, param} = prep_selector(selecto, field)

    clause =
      case TimeText.align_query(
             selecto,
             field,
             sel,
             query_selecto,
             fn -> named_subquery_iodata(query_selecto) end,
             Sql.projection_alias(1)
           ) do
        nil ->
          sel = Instant.align_query(selecto, field, sel, query_selecto)
          query_iodata = selecto_subquery_to_iodata(query_selecto)

          in_subquery_clause(selecto, conf, field, sel, ["(", query_iodata, ")"], fn mode ->
            exact_subquery_iodata(query_selecto, mode)
          end)

        {times, query} ->
          [" ", times, " in ", query, " "]
      end

    {List.wrap(conf.requires_join) ++ List.wrap(join), clause, param}
  end

  defp do_build(selecto, {field, {:subquery, :in, query, params}}) do
    Provenance.mark()
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    query_iodata = Params.rebind_finalized(query, params, selecto.adapter)

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     in_subquery_clause(selecto, conf, field, sel, in_subquery_fragment(query_iodata), nil),
     param ++ params}
  end

  defp do_build(selecto, {field, {:subquery, :in, query}}) do
    Provenance.mark()
    query = verbatim_fragment(selecto, query)
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     in_subquery_clause(selecto, conf, field, sel, in_subquery_fragment(query), nil), param}
  end

  defp do_build(selecto, {field, comp, {:subquery, agg, %Selecto{} = query_selecto}})
       when agg in [:any, :all] do
    :ok = ensure_quantified_comparison!(selecto, agg)
    conf = field_conf(selecto, field)
    :ok = ensure_no_limit!(selecto, conf, field, query_selecto, {comp, agg})
    {sel, join, param} = prep_selector(selecto, field)
    sel = Instant.align_query(selecto, field, sel, query_selecto)
    query_iodata = quantified_subquery_to_iodata(query_selecto, agg)

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     quantified_clause(
       selecto,
       conf,
       field,
       sel,
       {comp, agg},
       ["(", query_iodata, ")"],
       fn mode ->
         exact_subquery_iodata(query_selecto, mode)
       end
     ), param}
  end

  defp do_build(selecto, {field, comp, {:subquery, agg, query, params}})
       when agg in [:any, :all] do
    :ok = ensure_quantified_comparison!(selecto, agg)
    Provenance.mark()
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    query_iodata = Params.rebind_finalized(query, params, selecto.adapter)

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     quantified_clause(selecto, conf, field, sel, {comp, agg}, ["(", query_iodata, ")"], nil),
     param ++ params}
  end

  defp do_build(selecto, {field, comp, {:subquery, agg, query}}) when agg in [:any, :all] do
    :ok = ensure_quantified_comparison!(selecto, agg)
    Provenance.mark()
    query = verbatim_fragment(selecto, query)
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     quantified_clause(selecto, conf, field, sel, {comp, agg}, ["(", query, ")"], nil), param}
  end

  defp do_build(_selecto, {:exists, %Selecto{} = query_selecto}) do
    query_iodata = selecto_subquery_to_iodata(query_selecto)
    {[], [" exists (", query_iodata, ") "], []}
  end

  defp do_build(selecto, {:exists, query, params}) do
    Provenance.mark()
    query_iodata = Params.rebind_finalized(query, params, selecto.adapter)
    {[], [" exists (", query_iodata, ") "], params}
  end

  defp do_build(selecto, {:exists, query}) do
    Provenance.mark()
    {[], [" exists (", verbatim_fragment(selecto, query), ") "], []}
  end

  # A scope filter (marked by provenance in Selecto.Builder.Sql): its
  # comparisons, and those of the computed columns it names, compile as
  # scope. It may be on a field that the domain withholds from a query.
  defp do_build(selecto, {:selecto_scope, filter}),
    do: ExactCompare.in_scope(fn -> build(Provenance.scope(selecto), filter) end)

  defp do_build(selecto, {:selecto_host_filter, filter}),
    do: ExactCompare.in_host_filter(fn -> build(selecto, filter) end)

  defp do_build(selecto, {:not, filter}) do
    {j, c, p} =
      ExactCompare.turned(fn -> TimeText.unguarded(fn -> build(selecto, filter) end) end)

    {j, ["not ( ", c, " ) "], p}
  end

  # Many equalities of one field are one membership: one parameter array, not
  # a term each, for the compiler and every adapter after it.
  defp do_build(selecto, {:or, filters})
       when is_list(filters) and length(filters) >= @or_to_membership do
    case same_field_scalars(filters) do
      {field, values} -> do_build(selecto, {field, values})
      nil -> build_conjunction(selecto, :or, filters)
    end
  end

  defp do_build(selecto, {conj, filters}) when conj in [:and, :or],
    do: build_conjunction(selecto, conj, filters)

  # A filter Selecto built from what it was given (retarget, JSON).
  defp do_build(selecto, {:selecto_generated, tag, filter}) do
    if Provenance.generated_tag?(tag) do
      Provenance.generated(fn -> do_build(selecto, filter) end)
    else
      raise ArgumentError, "selecto_generated is internal to Selecto"
    end
  end

  # A segment's fixed filter, which may name a redacted source field.
  defp do_build(selecto, {:selecto_domain_filter, tag, filter}) do
    if Provenance.generated_tag?(tag) do
      selecto = Provenance.unredacted(selecto)
      do_build(put_in(selecto.set[:trusted_domain_filter], true), filter)
    else
      raise ArgumentError, "selecto_domain_filter is internal to Selecto"
    end
  end

  # Prebuilt SQL filters (used by JSON and other advanced operations).
  defp do_build(_selecto, {:raw_sql_filter, filter_iodata}) do
    Provenance.mark()
    {[], [" ", filter_iodata, " "], []}
  end

  # The step of a depth-bounded recursive CTE stops at max_depth.
  defp do_build(selecto, {:recursion_depth_below, join_id, max_depth})
       when (is_atom(join_id) or is_binary(join_id)) and is_integer(max_depth) and max_depth > 0 do
    {[join_id],
     [
       " ",
       build_join_string(selecto, join_id),
       ".selecto_depth < ",
       Integer.to_string(max_depth),
       " "
     ], []}
  end

  defp do_build(selecto, {field, {:datetime_part, part, predicate}}) do
    build_datetime_predicate(selecto, field, :extract_part, part, predicate)
  end

  defp do_build(selecto, {field, {:datetime_format, format, predicate}}) do
    build_datetime_predicate(selecto, field, :format, nil, predicate, %{format: format})
  end

  defp do_build(selecto, {field, {:text_normalized, options, predicate}}) when is_map(options) do
    conf = field_conf(selecto, field)
    {expression, joins, params} = prep_selector(selecto, field)

    fragment = %TextNormalization{
      expression: expression,
      exclude_articles: Map.get(options, :exclude_articles, []),
      ignore_case: Map.get(options, :ignore_case, true)
    }

    {rendered, dialect_params} = render_text_normalization!(selecto, fragment)

    {List.wrap(conf.requires_join) ++ List.wrap(joins),
     [" ", expression_predicate_sql(selecto, rendered, predicate), " "], params ++ dialect_params}
  end

  defp do_build(selecto, {expression, {:between, [min, max]}}) when is_tuple(expression),
    do: build_regular_between(selecto, expression, min, max)

  # Handle :between with list format [{min, max}]
  defp do_build(selecto, {field, {:between, [min, max]}}),
    do: build_regular_between(selecto, field, min, max)

  # Handle :between with separate bounds and structured-value dot notation.
  defp do_build(selecto, {field, {:between, min, max}}) when is_binary(field) do
    domain = selecto.config

    case Json.parse_field_reference(field, domain) do
      {:json_path, column, path} ->
        build_json_between(selecto, column, path, min, max)

      {:regular, _} ->
        build_regular_between(selecto, field, min, max)
    end
  end

  # Handle :between with separate min, max parameters
  # For datetime types, use >= start AND < end for better boundary handling
  defp do_build(selecto, {field, {:between, min, max}}) do
    build_regular_between(selecto, field, min, max)
  end

  # A format predicate with operation options (an instant's display zone).
  defp do_build(selecto, {field, {:datetime_format, format, predicate, options}})
       when is_map(options) do
    build_datetime_predicate(
      selecto,
      field,
      :format,
      nil,
      predicate,
      Map.put(options, :format, format)
    )
  end

  # Case-insensitive text predicates: the lower-cased value is matched
  # literally (`%`, `_` and the escape character are escaped) against the
  # lower-cased column, on every dialect.
  defp do_build(selecto, {field, {operation, value}})
       when operation in [:starts_with_ci, :text_contains_ci, :ends_with_ci] and
              is_binary(value) do
    escaped = escape_like_literal(String.downcase(value))

    pattern =
      case operation do
        :starts_with_ci -> escaped <> "%"
        :text_contains_ci -> "%" <> escaped <> "%"
        :ends_with_ci -> "%" <> escaped
      end

    {sel, join, param} = prep_selector(selecto, field)
    {List.wrap(join), [" LOWER(", sel, ") LIKE ", {:param, pattern}, " ESCAPE '!' "], param}
  end

  # Case-sensitive literal text predicates. SQLite's LIKE folds ASCII case,
  # so SQLite matches a GLOB pattern with its metacharacters bracketed; every
  # other dialect uses the LIKE forms below, which compare exactly there.
  defp do_build(selecto, {field, {operation, value}})
       when operation in [:starts_with_exact, :text_contains_exact, :ends_with_exact] and
              is_binary(value) do
    plain =
      %{
        starts_with_exact: :starts_with,
        text_contains_exact: :text_contains,
        ends_with_exact: :ends_with
      }[operation]

    if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite do
      glob = String.replace(value, ~r/[\[\*\?]/u, fn character -> "[" <> character <> "]" end)

      pattern =
        case plain do
          :starts_with -> glob <> "*"
          :text_contains -> "*" <> glob <> "*"
          :ends_with -> "*" <> glob
        end

      {sel, join, param} = prep_selector(selecto, field)
      {List.wrap(join), [" ", sel, " GLOB ", {:param, pattern}, " "], param}
    else
      do_build(selecto, {field, {plain, value}})
    end
  end

  defp do_build(selecto, {field, {:starts_with, value}}) when is_binary(value) do
    pattern = escape_like_literal(value) <> "%"
    {sel, join, param} = prep_selector(selecto, field)

    {List.wrap(join), like_clause(selecto, field, sel, "LIKE", pattern, " ESCAPE '!'"), param}
  end

  defp do_build(selecto, {field, {:text_contains, value}}) when is_binary(value) do
    pattern = "%" <> escape_like_literal(value) <> "%"
    {sel, join, param} = prep_selector(selecto, field)

    {List.wrap(join), like_clause(selecto, field, sel, "LIKE", pattern, " ESCAPE '!'"), param}
  end

  defp do_build(selecto, {field, {:ends_with, value}}) when is_binary(value) do
    pattern = "%" <> escape_like_literal(value)
    {sel, join, param} = prep_selector(selecto, field)

    {List.wrap(join), like_clause(selecto, field, sel, "LIKE", pattern, " ESCAPE '!'"), param}
  end

  defp do_build(_selecto, {_field, {operation, _value}})
       when operation in [
              :starts_with,
              :text_contains,
              :ends_with,
              :starts_with_ci,
              :text_contains_ci,
              :ends_with_ci,
              :starts_with_exact,
              :text_contains_exact,
              :ends_with_exact
            ] do
    raise Error.validation_error("Literal text predicates require a resolved string", %{
            operation: operation
          })
  end

  defp do_build(selecto, {field, {:like, value}}) do
    # ### Value must have a % in it to work!
    {sel, join, param} = prep_selector(selecto, field)
    {List.wrap(join), like_clause(selecto, field, sel, "LIKE", value, ""), param}
  end

  defp do_build(selecto, {field, {comp, value}})
       when comp in [:case_insensitive_like, :case_insensitive_not_like] do
    refuse_timestamp_operator(selecto, field, "a case-insensitive pattern")
    {sel, join, params} = prep_selector(selecto, field)

    operation =
      if comp == :case_insensitive_not_like,
        do: :case_insensitive_not_like,
        else: :case_insensitive_like

    fragment = %Comparison{operation: operation, left: sel, right: {:param, value}}
    rendered = render_comparison!(selecto, fragment)
    {List.wrap(join), [" ", rendered, " "], params}
  end

  defp do_build(selecto, {field, {:neq, value}}) when is_binary(field) or is_atom(field),
    do: do_build(selecto, {field, {:ne, value}})

  defp do_build(selecto, {field, {comp, {:ref, ref_field}}})
       when comp in [:=, :!=, :<, :>, :<=, :>=, :gt, :lt, :gte, :lte, :eq, :ne] do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    {ref_sel, ref_join, ref_params} = prep_selector(selecto, {:ref, ref_field})

    sql_op =
      case comp do
        :gt -> ">"
        :lt -> "<"
        :gte -> ">="
        :lte -> "<="
        :eq -> "="
        :ne -> "!="
        other -> to_string(other)
      end

    {List.wrap(conf.requires_join) ++ List.wrap(join) ++ List.wrap(ref_join),
     ref_comparison_clause(selecto, {conf, field, sel}, sql_op, {ref_field, ref_sel}),
     param ++ ref_params}
  end

  defp do_build(selecto, {field, {comp, {:ref, ref_field}}}) when comp in ~w[= != < > <= >=] do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    {ref_sel, ref_join, ref_params} = prep_selector(selecto, {:ref, ref_field})

    {List.wrap(conf.requires_join) ++ List.wrap(join) ++ List.wrap(ref_join),
     ref_comparison_clause(selecto, {conf, field, sel}, comp, {ref_field, ref_sel}),
     param ++ ref_params}
  end

  defp do_build(selecto, {field, {:not_like, value}}) do
    # NOT LIKE filter - value should already have % wildcards
    {sel, join, param} = prep_selector(selecto, field)
    {List.wrap(join), like_clause(selecto, field, sel, "NOT LIKE", value, ""), param}
  end

  # Structured-value path with comparison operators.
  defp do_build(selecto, {field, {comp, value}})
       when is_binary(field) and
              comp in [:gt, :lt, :gte, :lte, :eq, :ne, :=, :!=, :<, :>, :<=, :>=] do
    if :binary.match(field, ".") == :nomatch do
      build_regular_comparison(selecto, field, comp, value)
    else
      case Json.parse_field_reference(field, selecto.config) do
        {:json_path, column, path} ->
          build_json_comparison(selecto, column, path, comp, value)

        {:regular, _} ->
          build_regular_comparison(selecto, field, comp, value)
      end
    end
  end

  defp do_build(selecto, {field, {comp, value}})
       when comp in [:=, :!=, :<, :>, :<=, :>=, :gt, :lt, :gte, :lte, :eq, :ne] do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    # Convert alternative operator names to SQL operators
    sql_op =
      case comp do
        :gt -> ">"
        :lt -> "<"
        :gte -> ">="
        :lte -> "<="
        :eq -> "="
        :ne -> "!="
        other -> to_string(other)
      end

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     comparison_clause(
       selecto,
       conf,
       field,
       sel,
       sql_op,
       operand(selecto, conf, value)
     ), param}
  end

  defp do_build(selecto, {field, {comp, value}}) when comp in ~w[= != < > <= >=] do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     comparison_clause(
       selecto,
       conf,
       field,
       sel,
       comp,
       operand(selecto, conf, value)
     ), param}
  end

  # Structured-value path with :in operator.
  defp do_build(selecto, {field, {:in, list}}) when is_binary(field) and is_list(list) do
    if :binary.match(field, ".") == :nomatch do
      build_regular_in(selecto, field, list)
    else
      case Json.parse_field_reference(field, selecto.config) do
        {:json_path, column, path} ->
          build_json_in(selecto, column, path, list)

        {:regular, _} ->
          build_regular_in(selecto, field, list)
      end
    end
  end

  defp do_build(selecto, {expression, {:in, list}}) when is_tuple(expression) and is_list(list),
    do: build_expression_list(selecto, expression, list, false)

  defp do_build(selecto, {field, {:in, list}}) when is_list(list) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    typed_values = Enum.map(list, fn i -> to_field_value(selecto, conf, i) end)

    in_clause =
      times(selecto, conf, sel, "IN", typed_values) ||
        identity_list(selecto, conf, field, sel, typed_values, false) ||
        build_list_clause(
          selecto,
          sel,
          typed_values,
          false,
          exact?(selecto, conf, field)
        )

    {List.wrap(conf.requires_join) ++ List.wrap(join), in_clause, param}
  end

  defp do_build(selecto, {expression, {:not_in, list}})
       when is_tuple(expression) and is_list(list),
       do: build_expression_list(selecto, expression, list, true)

  defp do_build(selecto, {field, {:not_in, list}}) when is_list(list) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    typed_values = Enum.map(list, fn i -> to_field_value(selecto, conf, i) end)

    not_in_clause =
      times(selecto, conf, sel, "NOT IN", typed_values) ||
        identity_list(selecto, conf, field, sel, typed_values, true) ||
        build_list_clause(
          selecto,
          sel,
          typed_values,
          true,
          exact?(selecto, conf, field, true)
        )

    {List.wrap(conf.requires_join) ++ List.wrap(join), not_in_clause, param}
  end

  defp do_build(selecto, {expression, list}) when is_tuple(expression) and is_list(list),
    do: build_expression_list(selecto, expression, list, false)

  defp do_build(selecto, {field, list}) when is_list(list) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    typed_values = Enum.map(list, fn i -> to_field_value(selecto, conf, i) end)

    in_clause =
      times(selecto, conf, sel, "IN", typed_values) ||
        identity_list(selecto, conf, field, sel, typed_values, false) ||
        build_list_clause(
          selecto,
          sel,
          typed_values,
          false,
          exact?(selecto, conf, field)
        )

    {List.wrap(conf.requires_join) ++ List.wrap(join), in_clause, param}
  end

  defp do_build(selecto, {field, {:not, nil}}) do
    # Handle {:not, nil} as "IS NOT NULL"
    build(selecto, {field, :not_null})
  end

  defp do_build(selecto, {field, :not_null}) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    {List.wrap(conf.requires_join) ++ List.wrap(join), [" ", sel, " is not null "], param}
  end

  defp do_build(selecto, {field, value}) when is_nil(value) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    {List.wrap(conf.requires_join) ++ List.wrap(join), [" ", sel, " is null "], param}
  end

  defp do_build(selecto, {field, {:ref, ref_field}}) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    {ref_sel, ref_join, ref_params} = prep_selector(selecto, {:ref, ref_field})

    {List.wrap(conf.requires_join) ++ List.wrap(join) ++ List.wrap(ref_join),
     ref_comparison_clause(selecto, {conf, field, sel}, "=", {ref_field, ref_sel}),
     param ++ ref_params}
  end

  # Handle array filter specifications (must come before generic {field, value})
  defp do_build(selecto, {:array_filter, spec}) do
    {sql, params} = Selecto.Advanced.ArrayOperations.to_sql(spec, [], selecto)
    {[], sql, params}
  end

  # Array contains - checks if array contains all specified elements
  defp do_build(selecto, {:array_contains, field, values}) when is_list(values) do
    {sel, join, param} = prep_selector(selecto, field)

    {sql, array_params} =
      Selecto.Builder.ArrayOperations.build_filter_sql(:array_contains, sel, values, selecto)

    {List.wrap(join), [" ", sql, " "], param ++ array_params}
  end

  # Array contained - checks if array is contained by specified elements
  defp do_build(selecto, {:array_contained, field, values}) when is_list(values) do
    {sel, join, param} = prep_selector(selecto, field)

    {sql, array_params} =
      Selecto.Builder.ArrayOperations.build_filter_sql(:array_contained, sel, values, selecto)

    {List.wrap(join), [" ", sql, " "], param ++ array_params}
  end

  # Array overlap - checks if arrays have any common elements
  defp do_build(selecto, {:array_overlap, field, values}) when is_list(values) do
    {sel, join, param} = prep_selector(selecto, field)

    {sql, array_params} =
      Selecto.Builder.ArrayOperations.build_filter_sql(:array_overlap, sel, values, selecto)

    {List.wrap(join), [" ", sql, " "], param ++ array_params}
  end

  # Array equality - checks if arrays are equal
  defp do_build(selecto, {:array_eq, field, values}) when is_list(values) do
    {sel, join, param} = prep_selector(selecto, field)

    {sql, array_params} =
      Selecto.Builder.ArrayOperations.build_filter_sql(:array_eq, sel, values, selecto)

    {List.wrap(join), [" ", sql, " "], param ++ array_params}
  end

  # ---------------------------------------------------------------------------
  # Structured JSON operations with dot notation.
  # ---------------------------------------------------------------------------

  # JSON containment.
  defp do_build(selecto, {field, {:json_contains, value}})
       when is_map(value) or is_list(value) or is_binary(value) or is_number(value) or
              is_boolean(value) or is_nil(value) do
    domain = selecto.config

    if Json.json_column?(domain, field) do
      contains =
        Json.build_contains(field, value,
          table_alias: get_root_alias(selecto),
          adapter: Map.fetch!(selecto, :adapter)
        )

      {[], [" ", contains, " "], []}
    else
      raise Error.normalize(
              Error.validation_error("JSON containment requires a JSON column", %{
                field: field,
                unsupported_feature: :json_contains
              })
            )
    end
  end

  # `{:json_path_exists, column, path}`, as `Selecto.json_filter/2` takes it.
  defp do_build(selecto, {:json_path_exists, column, path}) when is_binary(path) do
    conf = field_conf(selecto, column)
    spec = JsonIntent.create_json_operation(:json_path_exists, to_string(column), path: path)

    exists =
      JsonOperations.build_json_filter(spec,
        adapter: Map.fetch!(selecto, :adapter),
        table_alias: get_root_alias(selecto),
        selecto: selecto
      )

    {List.wrap(conf.requires_join), [" ", exists, " "], []}
  end

  # JSON key/path existence.
  defp do_build(selecto, {field, :exists}) do
    domain = selecto.config

    case Json.parse_field_reference(field, domain) do
      {:json_path, column, path} when path != [] ->
        exists_expr =
          Json.build_key_exists(column, path,
            table_alias: get_root_alias(selecto),
            adapter: Map.fetch!(selecto, :adapter)
          )

        {[], [" ", exists_expr, " "], []}

      _ ->
        # A regular field uses ordinary null semantics.
        build(selecto, {field, :not_null})
    end
  end

  # JSON array membership.
  defp do_build(selecto, {field, {:contains, value}}) do
    domain = selecto.config

    case Json.parse_field_reference(field, domain) do
      {:json_path, column, path} ->
        contains_expr =
          Json.build_array_contains(column, path, value,
            table_alias: get_root_alias(selecto),
            adapter: Map.fetch!(selecto, :adapter)
          )

        {[], [" ", contains_expr, " "], []}

      {:regular, _} ->
        # Fallback to array contains for regular array columns
        build(selecto, {:array_contains, field, List.wrap(value)})
    end
  end

  # All-values JSON array membership.
  defp do_build(selecto, {field, {:contains_all, values}}) when is_list(values) do
    domain = selecto.config

    case Json.parse_field_reference(field, domain) do
      {:json_path, column, path} ->
        contains_expr =
          Json.build_array_contains_all(column, path, values,
            table_alias: get_root_alias(selecto),
            adapter: Map.fetch!(selecto, :adapter)
          )

        {[], [" ", contains_expr, " "], []}

      {:regular, _} ->
        # Fallback to array contains for regular array columns
        build(selecto, {:array_contains, field, values})
    end
  end

  # Generic field equality with structured-value dot notation.
  defp do_build(selecto, {field, value}) when is_binary(field) do
    if :binary.match(field, ".") == :nomatch do
      build_regular_equality(selecto, field, value)
    else
      case Json.parse_field_reference(field, selecto.config) do
        {:json_path, column, path} ->
          build_json_comparison(selecto, column, path, :=, value)

        {:regular, _} ->
          build_regular_equality(selecto, field, value)
      end
    end
  end

  defp do_build(selecto, {field, value}) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)

    {List.wrap(conf.requires_join) ++ List.wrap(join),
     comparison_clause(
       selecto,
       conf,
       field,
       sel,
       "=",
       operand(selecto, conf, value)
     ), param}
  end

  defp do_build(_sel, other) do
    require Logger

    # Determine the type safely without logging the actual value (which may contain sensitive data)
    type_name =
      cond do
        is_binary(other) -> "binary"
        is_tuple(other) -> "tuple"
        is_list(other) -> "list"
        is_map(other) -> "map"
        true -> "other"
      end

    # Check if this is a bucket_ranges string that shouldn't be here
    if is_binary(other) && String.match?(other, ~r/^\d+-\d+,\d+\+$|^\d+,\d+-\d+|\d+\+/) do
      Logger.error(
        "WHERE builder received bucket_ranges string as filter (value redacted for security)"
      )

      Logger.error(
        "This likely means aggregate or group_by bucket_ranges are being incorrectly passed as filters"
      )

      raise "WHERE clause builder error: Bucket ranges string was passed as a filter. This should not happen - bucket ranges should be handled by aggregate processing, not WHERE clauses."
    end

    # Log type info only, not the actual value which may contain sensitive data
    Logger.error("WHERE builder received unrecognized filter structure of type: #{type_name}")
    Logger.error("Debug: Enable debug logging with safe inspection for more details")

    raise "WHERE clause builder error: Unrecognized filter structure (type: #{type_name}). This usually means an aggregate or filter configuration is generating an invalid filter format."
  end

  # A tenant/site column on an exact-compare adapter (MySQL, MariaDB, SQLite,
  # SQL Server) matches its stored bytes, not its collation
  # (Selecto.Builder.ExactCompare).
  defp build_expression_list(selecto, expression, list, negate?) do
    conf = field_conf(selecto, expression)
    {sel, join, params} = prep_selector(selecto, expression)
    {List.wrap(join), expression_list_clause(selecto, conf, sel, list, negate?), params}
  end

  defp expression_list_clause(selecto, conf, sel, list, negate?) do
    typed_values = Enum.map(list, &to_field_value(selecto, conf, &1))

    cond do
      times = times(selecto, conf, sel, if(negate?, do: "NOT IN", else: "IN"), typed_values) ->
        times

      AdapterSQL.array_any_comparison?(selecto) ->
        TypedOperator.any_array(sel, {:param, typed_values}, negate?)

      true ->
        operands = Enum.map(list, &operand(selecto, conf, &1))
        TypedOperator.in_list(selecto, sel, operands, negate?)
    end
  end

  defp build_list_clause(_selecto, selector, typed_values, negate?, mode)
       when mode not in [false, nil] do
    placeholders = Enum.map(typed_values, fn value -> {:param, plain_value(value)} end)
    clause = ExactCompare.in_list(selector, placeholders, mode)

    if negate?, do: [" NOT ", clause, " "], else: [" ", clause, " "]
  end

  defp build_list_clause(selecto, selector, typed_values, negate?, _exact?) do
    if AdapterSQL.array_any_comparison?(selecto) and
         not Enum.any?(typed_values, &is_struct(&1, Selecto.SQL.TypedParam)) do
      TypedOperator.any_array(selector, {:param, typed_values}, negate?)
    else
      TypedOperator.in_list(
        selecto,
        selector,
        Enum.map(typed_values, fn value -> {:param, value} end),
        negate?
      )
    end
  end

  # ---------------------------------------------------------------------------
  # Structured JSON helper functions.
  # ---------------------------------------------------------------------------

  defp build_json_comparison(selecto, column, path, comp, value) do
    {extraction, conf} = json_path(selecto, column, path)

    sql_op =
      case comp do
        :gt -> ">"
        :lt -> "<"
        :gte -> ">="
        :lte -> "<="
        :eq -> "="
        :ne -> "!="
        other -> to_string(other)
      end

    clause =
      if conf do
        typed = to_field_value(selecto, conf, value)

        times(selecto, conf, extraction, sql_op, [typed]) ||
          TypedOperator.compare(selecto, extraction, sql_op, operand(selecto, conf, value))
      else
        [" ", extraction, " ", sql_op, " ", {:param, to_string(value)}, " "]
      end

    {[], clause, []}
  end

  defp build_json_in(selecto, column, path, list) do
    {extraction, conf} = json_path(selecto, column, path)

    if conf do
      {[], expression_list_clause(selecto, conf, extraction, list, false), []}
    else
      placeholders = list |> Enum.map(&{:param, to_string(&1)}) |> Enum.intersperse(", ")
      {[], [" ", extraction, " IN (", placeholders, ") "], []}
    end
  end

  defp build_json_between(selecto, column, path, min, max) do
    case json_path(selecto, column, path) do
      {extraction, nil} ->
        {[], [" ", extraction, " BETWEEN ", {:param, min}, " AND ", {:param, max}, " "], []}

      {extraction, conf} ->
        between_clause(selecto, conf, extraction, min, max)
    end
  end

  # What a path finds, and the column configuration of a value whose type the
  # column's `schema:` declares. Any other is compared as text.
  defp json_path(selecto, column, path) do
    type = Json.path_type(selecto.config, column, path)

    extraction =
      Json.build_extraction(column, path,
        as_text: true,
        table_alias: get_root_alias(selecto),
        cast: Json.cast_for_type(type),
        adapter: Map.fetch!(selecto, :adapter)
      )

    {extraction, type && json_conf(type)}
  end

  defp build_regular_equality(selecto, field, value) do
    {conf, sel, joins, param} = prep_regular_field(selecto, field)

    {joins,
     comparison_clause(
       selecto,
       conf,
       field,
       sel,
       "=",
       operand(selecto, conf, value)
     ), param}
  end

  defp build_regular_in(selecto, field, list) do
    {conf, sel, joins, param} = prep_regular_field(selecto, field)

    case {conf, ExactCompare.in_scope?()} do
      {%{type: type, presentation_type: nil}, false}
      when type in [:id, :integer] ->
        if all_integers?(list) and AdapterSQL.array_any_comparison?(selecto) do
          {joins, TypedOperator.any_array(sel, {:param, list}, false), param}
        else
          build_regular_in_general(selecto, conf, field, sel, joins, param, list, false)
        end

      {_, in_scope?} ->
        build_regular_in_general(selecto, conf, field, sel, joins, param, list, in_scope?)
    end
  end

  defp build_regular_in_general(selecto, conf, field, sel, joins, param, list, in_scope?) do
    typed_values = Enum.map(list, fn i -> to_field_value(selecto, conf, i) end)

    in_clause =
      cond do
        times = times(selecto, conf, sel, "IN", typed_values) ->
          times

        in_scope? ->
          identity_list(selecto, conf, field, sel, typed_values, false) ||
            build_list_clause(selecto, sel, typed_values, false, exact?(selecto, conf, field))

        true ->
          build_list_clause(selecto, sel, typed_values, false, false)
      end

    {joins, in_clause, param}
  end

  defp all_integers?([]), do: true
  defp all_integers?([h | t]) when is_integer(h), do: all_integers?(t)
  defp all_integers?(_), do: false

  defp build_regular_comparison(selecto, field, comp, value) do
    {conf, sel, joins, param} = prep_regular_field(selecto, field)

    sql_op =
      case comp do
        :gt -> ">"
        :lt -> "<"
        :gte -> ">="
        :lte -> "<="
        :eq -> "="
        :ne -> "!="
        other -> to_string(other)
      end

    {joins,
     comparison_clause(
       selecto,
       conf,
       field,
       sel,
       sql_op,
       operand(selecto, conf, value)
     ), param}
  end

  defp prep_regular_field(selecto, field) do
    set = Map.get(selecto, :set)
    dynamic_columns = if is_map(set), do: Map.get(set, :dynamic_columns, %{}), else: %{}

    with true <- map_size(dynamic_columns) == 0,
         %{} = conf <- fast_config_column(selecto, field),
         nil <- Map.get(conf, :select) do
      req_join = conf.requires_join

      case conf do
        %{quoted_selector: quoted_selector}
        when is_binary(quoted_selector) ->
          if selecto.adapter == Map.get(selecto.config, :precomputed_adapter) do
            {conf, [quoted_selector], List.wrap(req_join), []}
          else
            prep_regular_field_fallback(selecto, conf, req_join, field)
          end

        _ when req_join == :selecto_root ->
          sel = [build_selector_string(selecto, :selecto_root, conf.field)]
          {conf, sel, [:selecto_root], []}

        _ ->
          prep_regular_field_fallback(selecto, conf, req_join, field)
      end
    else
      _ ->
        conf = field_conf(selecto, field)
        {sel, join, param} = prep_selector(selecto, field)
        {conf, sel, List.wrap(conf.requires_join) ++ List.wrap(join), param}
    end
  end

  defp prep_regular_field_fallback(selecto, conf, :selecto_root, _field) do
    sel = [build_selector_string(selecto, :selecto_root, conf.field)]
    {conf, sel, [:selecto_root], []}
  end

  defp prep_regular_field_fallback(selecto, _conf, _req_join, field) do
    conf = field_conf(selecto, field)
    {sel, join, param} = prep_selector(selecto, field)
    {conf, sel, List.wrap(conf.requires_join) ++ List.wrap(join), param}
  end

  defp get_root_alias(selecto) do
    # Get the table alias for the root table
    Map.get(selecto, :root_alias, "selecto_root")
  end

  # Build CASE expression for WHERE clause
  defp build_case_expression(selecto, when_clauses, else_clause) do
    # Collect joins and params from all parts
    {when_parts, all_joins, all_params} =
      when_clauses
      |> Enum.reduce({[], [], []}, fn {condition, result}, {parts_acc, joins_acc, params_acc} ->
        # Build the condition (could be complex filter)
        {cond_joins, cond_iodata, cond_params} = build(selecto, condition)

        # Build the result (could be a filter expression or boolean)
        {result_joins, result_iodata, result_params} =
          case result do
            true ->
              {[], ["TRUE"], []}

            false ->
              {[], ["FALSE"], []}

            nil ->
              {[], ["NULL"], []}

            result when is_tuple(result) ->
              build(selecto, result)

            result when is_binary(result) or is_number(result) ->
              {[], [{:param, result}], [result]}
          end

        when_part = ["WHEN ", cond_iodata, " THEN ", result_iodata]

        {parts_acc ++ [when_part], joins_acc ++ List.wrap(cond_joins) ++ List.wrap(result_joins),
         params_acc ++ cond_params ++ result_params}
      end)

    # Build ELSE clause
    {else_joins, else_iodata, else_params} =
      case else_clause do
        nil ->
          {[], [], []}

        true ->
          {[], [" ELSE TRUE"], []}

        false ->
          {[], [" ELSE FALSE"], []}

        else_clause when is_tuple(else_clause) ->
          {ej, ei, ep} = build(selecto, else_clause)
          {ej, [" ELSE ", ei], ep}

        else_clause when is_binary(else_clause) or is_number(else_clause) ->
          {[], [" ELSE ", {:param, else_clause}], [else_clause]}
      end

    case_iodata = ["CASE ", Enum.intersperse(when_parts, " ")] ++ else_iodata ++ [" END"]

    {case_iodata, all_joins ++ List.wrap(else_joins), all_params ++ else_params}
  end

  defp build_regular_between(selecto, expression, min, max) when is_tuple(expression) do
    conf = field_conf(selecto, expression)
    {sel, join, params} = prep_selector(selecto, expression)
    {_join, clause, []} = between_clause(selecto, conf, sel, min, max)
    {List.wrap(join), clause, params}
  end

  defp build_regular_between(selecto, field, min, max) do
    conf = field_conf(selecto, field)

    if computed?(conf) or
         match?({:selecto_internal, _tag, {:association_aggregate, _, _}}, conf[:select]),
       do: build_computed_between(selecto, conf, field, min, max),
       else: build_column_between(selecto, conf, field, min, max)
  end

  defp build_computed_between(selecto, conf, field, min, max) do
    {sel, join, params} = prep_selector(selecto, field)
    {requires_join, clause, []} = between_clause(selecto, conf, sel, min, max)
    {List.wrap(requires_join) ++ List.wrap(join), clause, params}
  end

  defp build_column_between(selecto, conf, field, min, max) do
    # Extract actual field name, not display name
    field_name = extract_database_field(field, conf)
    selector = build_selector_string(selecto, conf.requires_join, field_name)

    # Use half-open interval for datetime types to avoid precision issues
    if identity = identity_between(selecto, conf, field, selector, min, max) do
      {conf.requires_join, identity, []}
    else
      plain_regular_between(selecto, conf, field_name, min, max)
    end
  end

  defp plain_regular_between(selecto, conf, field_name, min, max) do
    sel = build_selector_string(selecto, conf.requires_join, field_name)
    between_clause(selecto, conf, sel, min, max)
  end

  defp between_clause(selecto, conf, sel, min, max) do
    case time_between(selecto, conf, sel, min, max) do
      nil -> plain_between_clause(selecto, conf, sel, min, max)
      clause -> {conf.requires_join, clause, []}
    end
  end

  defp time_between(selecto, conf, sel, min, max) do
    upper = if date_like_type(conf), do: "<", else: "<="

    with from when from != nil <-
           times(selecto, conf, sel, ">=", [to_field_value(selecto, conf, min)]) do
      to = times(selecto, conf, sel, upper, [to_field_value(selecto, conf, max)])
      [" (", from, " and ", to, ") "]
    end
  end

  defp plain_between_clause(selecto, conf, sel, min, max) do
    if date_like_type(conf) do
      {conf.requires_join,
       [
         " (",
         TypedOperator.compare(selecto, sel, ">=", operand(selecto, conf, min)),
         " and ",
         TypedOperator.compare(selecto, sel, "<", operand(selecto, conf, max)),
         ") "
       ], []}
    else
      # Use standard BETWEEN for non-datetime types
      {conf.requires_join,
       TypedOperator.between(
         selecto,
         sel,
         operand(selecto, conf, min),
         operand(selecto, conf, max)
       ), []}
    end
  end

  @doc false
  # A scalar bound to a column of declared `type`, as a filter binds it.
  def typed_value(type, value), do: to_type(type, value)

  defp to_type(:id, value) when is_integer(value) do
    value
  end

  defp to_type(:id, value) when is_bitstring(value), do: parse_integer!(:id, value)

  defp to_type(type, value) when type in [:uuid, :binary_id] and is_binary(value) do
    UUID.string_to_binary!(value)
  rescue
    ArgumentError -> value
  end

  defp to_type(:integer, value) when is_integer(value) do
    value
  end

  defp to_type(:integer, value) when is_bitstring(value), do: parse_integer!(:integer, value)

  # A decimal or float field's text value must read as a finite number; it
  # binds as that number. NaN, infinity, other text and structured values
  # refuse typed (MySQL and SQLite would otherwise compare them as 0).
  defp to_type(type, value) when type in [:decimal, :float] and is_binary(value),
    do: parse_number!(type, value)

  defp to_type(:float, %Decimal{} = value), do: double_decimal!(value)

  # A date field's text value must read as a date (as datetime fields' text
  # does, Selecto.Temporal); it binds as given.
  defp to_type(:date, value) when is_binary(value) do
    with true <- String.valid?(value),
         {:ok, _date} <- value |> String.trim() |> String.slice(0, 10) |> Date.from_iso8601() do
      value
    else
      _other -> invalid_filter_value!(:date, "Filter value is not a valid date or datetime")
    end
  end

  # A text field's value must be text: invalid UTF-8 or a NUL character
  # (which MySQL and MariaDB compare as if absent, and PostgreSQL rejects)
  # refuses typed.
  defp to_type(type, value) when type in [:string, :text] and is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>),
      do: value,
      else: invalid_filter_value!(type, "Filter value is not valid text")
  end

  defp to_type(type, value)
       when type in [:id, :integer, :decimal, :float] and
              ((is_map(value) and not is_struct(value, Decimal)) or is_tuple(value)),
       do: invalid_filter_value!(type, "Filter value is not a number")

  defp to_type(_t, val) do
    val
  end

  defp parse_number!(type, value) do
    parsed =
      if String.valid?(value),
        do: DecimalText.parse(String.trim(value)),
        else: :error

    case parsed do
      # It binds as given, as before: a TEXT column declared :decimal still
      # compares it as text.
      {:ok, %Decimal{coef: coef} = decimal} when is_integer(coef) ->
        if type == :float, do: double_decimal!(decimal)
        value

      _other ->
        invalid_filter_value!(type, "Filter value is not a number")
    end
  end

  # A finite Decimal compared with a float field must be a double: one beyond
  # the double range, or a nonzero one that underflows to zero, would compare
  # as infinity or 0.0.
  defp double_decimal!(%Decimal{coef: coef} = decimal) when is_integer(coef) do
    float =
      try do
        Decimal.to_float(decimal)
      rescue
        _error -> :out_of_range
      end

    cond do
      float == :out_of_range ->
        invalid_filter_value!(:float, "Filter value is outside the double range")

      float == 0.0 and coef != 0 ->
        invalid_filter_value!(:float, "Filter value is outside the double range")

      true ->
        decimal
    end
  end

  defp double_decimal!(decimal), do: decimal

  @spec invalid_filter_value!(term(), String.t()) :: no_return()
  defp invalid_filter_value!(type, message) do
    ScopeRefusal.unsupported!(
      Error.validation_error(message, %{type: type, unsupported_feature: :filter_value}),
      :invalid_filter_value
    )
  end

  # A filter value given as text for an integer field must read as one; one
  # that does not refuses typed rather than raise from the compile.
  defp parse_integer!(type, value) do
    parsed = if String.valid?(value), do: value |> String.trim() |> Integer.parse(), else: :error

    case parsed do
      {integer, ""} ->
        integer

      _other ->
        invalid_filter_value!(type, "Filter value is not an integer")
    end
  end

  # The value bound to a comparison with a field or an expression.
  defp operand(selecto, %{expression: true} = conf, value),
    do: FilterExpression.operand(selecto, conf.type, to_field_value(selecto, conf, value))

  defp operand(selecto, conf, value), do: {:param, to_field_value(selecto, conf, value)}

  defp to_field_value(selecto, %{select: {:computed_value, _}, type: type} = conf, value),
    do: FilterExpression.typed_operand(selecto, type, column_value(selecto, conf, value))

  defp to_field_value(selecto, conf, value), do: column_value(selecto, conf, value)

  defp column_value(_selecto, %{type: type} = conf, value)
       when type in [:id, :integer] and is_integer(value) and
              (not is_map_key(conf, :presentation_type) or
                 :erlang.map_get(:presentation_type, conf) == nil) and
              (not is_map_key(conf, "presentation_type") or
                 :erlang.map_get("presentation_type", conf) == nil) do
    value
  end

  defp column_value(_selecto, %{type: type} = conf, value)
       when type in [:decimal, :float] and (is_integer(value) or is_float(value)) and
              (not is_map_key(conf, :presentation_type) or
                 :erlang.map_get(:presentation_type, conf) == nil) and
              (not is_map_key(conf, "presentation_type") or
                 :erlang.map_get("presentation_type", conf) == nil) do
    value
  end

  defp column_value(selecto, %{type: type} = conf, value)
       when type in [:string, :text] and is_binary(value) and
              (not is_map_key(conf, :presentation_type) or
                 :erlang.map_get(:presentation_type, conf) == nil) and
              (not is_map_key(conf, "presentation_type") or
                 :erlang.map_get("presentation_type", conf) == nil) do
    raw_literal!(selecto, conf, value)

    if String.valid?(value) and :binary.match(value, <<0>>) == :nomatch,
      do: value,
      else: invalid_filter_value!(type, "Filter value is not valid text")
  end

  defp column_value(_selecto, %{type: :boolean} = conf, value)
       when is_boolean(value) and
              (not is_map_key(conf, :presentation_type) or
                 :erlang.map_get(:presentation_type, conf) == nil) and
              (not is_map_key(conf, "presentation_type") or
                 :erlang.map_get("presentation_type", conf) == nil) do
    value
  end

  defp column_value(selecto, conf, value) do
    # 2 FINAL: a scope literal is checked as written, before the declared
    # type parses it (" 1", "+1" and "-0" would otherwise become 1 and 0).
    raw_literal!(selecto, conf, value)

    if Selecto.Temporal.misplaced_offset?(conf, value) do
      invalid_filter_value!(
        conf.type,
        "A text with an offset cannot be compared with a date or a time without a time zone"
      )
    end

    value = instant_reading(selecto, conf, value)

    if Instant.epoch?(conf) do
      Selecto.Temporal.epoch_operand(conf, value)
    else
      value = Selecto.Temporal.coerce_sql_param_value(conf, value)
      type = Map.get(conf, :type)
      value = if type == :date, do: date_value(selecto, value), else: value

      # Adapters that store UUIDs as text (MySQL and MariaDB map :uuid and
      # :binary_id to CHAR(36); SQLite and DuckDB compare text) bind the string
      # form; the others bind the 16-byte binary.
      if type in [:uuid, :binary_id] and is_binary(value) and
           Selecto.AdapterSupport.supports_feature?(
             Map.get(selecto, :adapter),
             :uuid_text_storage
           ),
         do: text_uuid(selecto, type, value),
         else: to_type(type, value)
    end
  end

  # PostgreSQL's driver takes a date for a date column, and no text.
  defp date_value(selecto, value) when is_binary(value) do
    if AdapterSupport.adapter_name(selecto.adapter) == :postgresql do
      case Date.from_iso8601(value) do
        {:ok, date} -> date
        _error -> invalid_filter_value!(:date, "Filter value is not a date")
      end
    else
      value
    end
  end

  defp date_value(_selecto, value), do: value

  # A value compared with an instant names one too: without a zone it is a
  # reading in the effective zone. Beside a column alone that holds UTC without a
  # zone it is a reading of that column.
  defp instant_reading(selecto, conf, value) do
    stored? =
      conf[:storage] in [:naive_utc, "naive_utc"] and conf[:expression] != true and
        not computed?(conf)

    with true <- Instant.column?(conf) and not stored?,
         {:ok, instant} <- Instant.reading(selecto, value) do
      instant
    else
      _other -> value
    end
  end

  defp date_like_type(conf), do: Selecto.Temporal.date_like_type(conf)

  # A :uuid compared as stored text must read as a UUID; it binds as given,
  # as the stored text may be in any case or form (a case-sensitive column of
  # upper-case UUIDs, 32-hex storage). 16 bytes are a raw UUID (BINARY(16)
  # storage, as Ecto's MyXQL adapter keeps it) and bind as given too. Text
  # that is no UUID refuses typed, as PostgreSQL's uuid type refuses it,
  # rather than compare as text (MariaDB's padded compare would match it
  # with trailing spaces).
  #
  # An adapter declaring :uuid_cast_compare (DuckDB) compares the UUID itself:
  # the value binds as its canonical text, cast to UUID in the comparison
  # (Selecto.SQL.TypedParam), which matches UUID, text and BLOB storage.
  defp text_uuid(selecto, :uuid, value) do
    raw = uuid_binary!(value)

    if AdapterSupport.supports_feature?(Map.get(selecto, :adapter), :uuid_cast_compare),
      do: %Selecto.SQL.TypedParam{value: UUID.binary_to_string!(raw), cast: :uuid},
      else: value
  end

  defp text_uuid(_selecto, _type, value), do: value

  defp uuid_binary!(value) when byte_size(value) == 16, do: value

  defp uuid_binary!(value) do
    if String.valid?(value),
      do: UUID.string_to_binary!(value),
      else: invalid_filter_value!(:uuid, "Filter value is not a UUID")
  rescue
    ArgumentError -> invalid_filter_value!(:uuid, "Filter value is not a UUID")
  end

  # The bound value of a param a comparison casts (its plain value for the
  # exact host-scope comparisons, which compare bytes themselves).
  defp plain_value(%Selecto.SQL.TypedParam{value: value}), do: value
  defp plain_value(value), do: value

  # A time beside an epoch column binds a number, which is checked then.
  defp raw_literal!(selecto, conf, value) when is_binary(value) and is_map(conf) do
    if ExactCompare.in_scope?() and not computed?(conf) and Map.get(conf, :field) do
      time? = Instant.epoch?(conf) and Selecto.Temporal.time(value) != :error

      if not time? do
        ExactCompare.exact_literals!(
          selecto,
          ExactCompare.field_relation(selecto, conf),
          to_string(Map.get(conf, :field)),
          [value]
        )
      end
    end

    :ok
  end

  defp raw_literal!(_selecto, _conf, _value), do: :ok

  defp build_datetime_predicate(selecto, field, operation, part, predicate, options \\ %{}) do
    Selecto.ReadClock.require_clock!()
    refuse_timestamp_operator(selecto, field, "a date part or format")
    conf = field_conf(selecto, field)
    {expression, joins, params} = prep_selector(selecto, field)

    fragment = %DateTimeOperation{
      operation: operation,
      clause: :filter,
      expression: expression,
      part: normalize_datetime_part!(part),
      options: Map.put(options, :epoch_storage, Selecto.Temporal.epoch_storage(conf))
    }

    {rendered, dialect_params} = render_datetime_fragment!(selecto, fragment)

    {List.wrap(conf.requires_join) ++ List.wrap(joins),
     [" ", expression_predicate_sql(selecto, rendered, predicate), " "], params ++ dialect_params}
  end

  defp normalize_datetime_part!(nil), do: nil

  defp normalize_datetime_part!(part) do
    case DateTimeOperation.normalize_part(part) do
      {:ok, normalized} ->
        normalized

      {:error, reason} ->
        ExactCompare.refuse(:datetime_part, "invalid datetime part: #{inspect(reason)}")
    end
  end

  defp render_datetime_fragment!(selecto, fragment) do
    case Selecto.DialectSupport.render_datetime_operation(selecto.adapter, fragment, selecto) do
      {:ok, {iodata, params}} ->
        {iodata, List.wrap(params)}

      {:ok, iodata} ->
        {iodata, []}

      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        ExactCompare.refuse(:datetime_part, "unsupported datetime predicate: #{inspect(reason)}")
    end
  end

  defp render_text_normalization!(selecto, fragment) do
    case Selecto.DialectSupport.render_text_normalization(selecto.adapter, fragment, selecto) do
      {:ok, {iodata, params}} ->
        {iodata, List.wrap(params)}

      {:ok, iodata} ->
        {iodata, []}

      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        raise ArgumentError, "unsupported text normalization: #{inspect(reason)}"
    end
  end

  defp render_comparison!(selecto, fragment) do
    case Selecto.DialectSupport.render_comparison(selecto.adapter, fragment, selecto) do
      {:ok, iodata} ->
        iodata

      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        raise ArgumentError, "unsupported case-insensitive comparison: #{inspect(reason)}"
    end
  end

  defp expression_predicate_sql(selecto, expression, {:in, values})
       when is_list(values) and values != [] do
    TypedOperator.in_list(selecto, expression, Enum.map(values, &{:param, &1}), false)
  end

  defp expression_predicate_sql(selecto, expression, {operator, value})
       when operator in [:=, :!=, :<, :>, :<=, :>=] do
    TypedOperator.compare(selecto, expression, Atom.to_string(operator), {:param, value})
  end

  defp expression_predicate_sql(selecto, expression, {operator, value})
       when operator in [:like, :not_like] do
    sql_operator = if operator == :like, do: "LIKE", else: "NOT LIKE"
    TypedOperator.compare(selecto, expression, sql_operator, {:param, value})
  end

  defp expression_predicate_sql(selecto, expression, value),
    do: TypedOperator.compare(selecto, expression, "=", {:param, value})

  # Equality and inequality on a tenant/site column of an exact-compare adapter
  # (MySQL, MariaDB) decide on the stored bytes; every other comparison, and
  # every other adapter, renders exactly as before.
  # A host, trusted, required or tenant comparison on a column stored as
  # TIMESTAMP compiles zone-independently (ExactCompare.storage_kind/4); every other comparison renders as before.
  defp comparison_clause(selecto, conf, field, sel, operator, {:param, typed} = right) do
    times(selecto, conf, sel, operator, [typed]) ||
      value_comparison_clause(selecto, conf, field, sel, operator, right)
  end

  defp comparison_clause(selecto, _conf, _field, sel, operator, right),
    do: TypedOperator.compare(selecto, sel, operator, right)

  # Timestamps that the database keeps as text compare by time, in a scope too.
  defp times(selecto, conf, sel, operator, values) do
    if is_map(conf), do: TimeText.compare(selecto, conf, sel, operator, values)
  end

  defp value_comparison_clause(selecto, conf, field, sel, operator, {:param, typed} = right) do
    if ExactCompare.in_scope?() do
      value = plain_value(typed)

      case identity_kind(selecto, conf, field) do
        :duck_text ->
          ExactCompare.bytes_compare(sel, operator, value)

        :timestamp ->
          ExactCompare.unix_compare(sel, operator, value)

        # Character storage compares utf8mb4 bytes under every operator,
        # whatever the declared type (an integer-declared VARCHAR
        # never matches '01' or ' 1').
        :mysql_text ->
          ExactCompare.binary_compare(sel, operator, value)

        :unresolved ->
          unresolved!()

        _plain ->
          exact_literals!(selecto, conf, field, [value])
          plain_comparison_clause(selecto, conf, field, sel, operator, right)
      end
    else
      TypedOperator.compare(selecto, sel, operator, right)
    end
  end

  # a scope comparison that keeps the native compare on
  # a non-text storage type binds only literals the type represents
  # exactly; '1.4' or '1e0' against an INTEGER, or '1.005' against
  # DECIMAL(10,2), would be rounded by the cast and is refused.
  defp exact_literals!(selecto, conf, field, values) do
    conf = if is_map(conf), do: conf, else: %{}

    if host_comparison?(selecto, conf, field) and not computed?(conf) do
      ExactCompare.exact_literals!(
        selecto,
        ExactCompare.field_relation(selecto, conf),
        column_name(conf, field),
        values
      )
    end

    :ok
  end

  # How a host, trusted, required or tenant comparison on `field` must be
  # compiled on the adapter's storage (types loaded by prepare_read/2):
  # - :duck_text, a DuckDB VARCHAR identity column (bytes, every operator);
  # - :timestamp, a MySQL-family TIMESTAMP column (epoch);
  # - :mysql_text, a MySQL-family character column (ranges and patterns by
  #   utf8mb4 bytes; equality already compares exactly);
  # - :unresolved, a declared temporal column the lookup did not resolve;
  # - nil, anything else (and every caller-only comparison).
  defp identity_kind(selecto, conf, field) do
    conf = if is_map(conf), do: conf, else: %{}

    cond do
      not host_comparison?(selecto, conf, field) ->
        nil

      computed?(conf) ->
        computed_kind(selecto, conf)

      true ->
        case ExactCompare.storage_kind(
               selecto,
               ExactCompare.field_relation(selecto, conf),
               column_name(conf, field),
               Map.get(conf, :type)
             ) do
          :plain -> nil
          kind -> kind
        end
    end
  end

  defp computed?(conf),
    do:
      match?({tag, _} when tag in [:computed_value, :computed_predicate], Map.get(conf, :select))

  # A computed scope field: a computed predicate compiles through this
  # builder, so its comparisons are handled where they occur; a computed
  # value that reads a TIMESTAMP-stored column as a value (cast, concat, a
  # date part, a coalesce of it, rather than only inside a CASE condition)
  # depends on the session's time_zone and is refused.
  defp computed_kind(selecto, conf) do
    case Map.get(conf, :select) do
      {:computed_value, expression} ->
        if ExactCompare.computed_reads_timestamp?(Provenance.declared_body(selecto), expression),
          do:
            ExactCompare.refuse(
              :timestamp_operator,
              "a scope value computed from a TIMESTAMP column depends on the session time zone"
            ),
          else: nil

      _predicate ->
        nil
    end
  end

  # A text, date-part or format operator on a TIMESTAMP scope column is
  # zone-dependent: refused.
  defp refuse_timestamp_operator(selecto, field, what) do
    if identity_kind(selecto, safe_field_conf(selecto, field), field) in [:timestamp, :unresolved],
      do:
        ExactCompare.refuse(
          :timestamp_operator,
          "#{what} on a TIMESTAMP scope column depends on the session time zone"
        )

    :ok
  end

  @spec unresolved!() :: no_return()
  defp unresolved!,
    do:
      ExactCompare.refuse(
        :column_unresolved,
        "a scope comparison names a temporal column the catalog lookup did not resolve"
      )

  # BETWEEN on an identity column, compiled exactly (or nil).
  defp identity_between(selecto, conf, field, selector, min, max) do
    min = plain_value(to_field_value(selecto, conf, min))
    max = plain_value(to_field_value(selecto, conf, max))

    case identity_kind(selecto, conf, field) do
      :duck_text ->
        [
          " (",
          ExactCompare.bytes_compare(selector, ">=", min),
          " and ",
          ExactCompare.bytes_compare(selector, "<=", max),
          ") "
        ]

      :mysql_text ->
        [
          " (",
          ExactCompare.binary_compare(selector, ">=", min),
          " and ",
          ExactCompare.binary_compare(selector, "<=", max),
          ") "
        ]

      :timestamp ->
        upper = if date_like_type(conf), do: "<", else: "<="

        [
          " (",
          ExactCompare.unix_compare(selector, ">=", min),
          " and ",
          ExactCompare.unix_compare(selector, upper, max),
          ") "
        ]

      :unresolved ->
        unresolved!()

      _plain ->
        exact_literals!(selecto, conf, field, [min, max])
        nil
    end
  end

  # LIKE-family operators: on a MySQL-family character scope
  # column they compare utf8mb4 bytes; on a DuckDB VARCHAR scope column they
  # run under COLLATE posix; on a TIMESTAMP scope column they are
  # zone-dependent and refused.
  defp like_clause(selecto, field, sel, operator, pattern, escape) do
    case identity_kind(selecto, safe_field_conf(selecto, field), field) do
      :mysql_text ->
        ExactCompare.binary_like(sel, operator, pattern, escape)

      # An explicit COLLATE posix overrides the column's and the session's
      # collation, so every pattern compares exactly (DuckDB's LIKE,
      # contains() and strpos() otherwise follow COLLATE NOCASE).
      :duck_text ->
        [" (", sel, " COLLATE posix) ", operator, " ", {:param, pattern}, escape, " "]

      :timestamp ->
        ExactCompare.refuse(
          :timestamp_operator,
          "a scope pattern on a TIMESTAMP column depends on the session time zone"
        )

      :unresolved ->
        unresolved!()

      _plain ->
        TypedOperator.compare(
          selecto,
          sel,
          operator,
          {:param, pattern},
          if(escape == "", do: [], else: [escape: "!"])
        )
    end
  end

  # IN lists on identity columns: DuckDB VARCHAR by bytes; a TIMESTAMP
  # Scope list as exact epoch equalities; nil otherwise.
  defp identity_list(selecto, conf, field, sel, values, negate?) do
    values = Enum.map(values, &plain_value/1)

    case identity_kind(selecto, conf, field) do
      :duck_text ->
        placeholders =
          values
          |> Enum.map(&["encode(CAST(", {:param, &1}, " AS VARCHAR))"])
          |> Enum.intersperse(", ")

        [" ", if(negate?, do: "NOT ", else: ""), "encode(", sel, ") IN (", placeholders, ") "]

      :mysql_text ->
        placeholders =
          values
          |> Enum.map(&["CAST(", {:param, &1}, " AS BINARY)"])
          |> Enum.intersperse(", ")

        [
          " ",
          if(negate?, do: "NOT ", else: ""),
          "CAST(CONVERT(",
          sel,
          " USING utf8mb4) AS BINARY) IN (",
          placeholders,
          ") "
        ]

      :timestamp ->
        # One exact epoch equality per value (they stay exact under NOT).
        equalities =
          values
          |> Enum.map(&ExactCompare.unix_compare(sel, "=", &1))
          |> Enum.intersperse(" OR ")

        [" ", if(negate?, do: "NOT ", else: ""), "(", equalities, ") "]

      :unresolved ->
        unresolved!()

      _plain ->
        exact_literals!(selecto, conf, field, values)
        nil
    end
  end

  defp host_comparison?(_selecto, _conf, _field), do: ExactCompare.in_scope?()

  defp plain_comparison_clause(selecto, conf, field, sel, operator, right)
       when operator in ["=", "!="] do
    if mode = exact?(selecto, conf, field, operator == "!=") do
      exact = ExactCompare.eq(sel, right, mode)
      if operator == "=", do: [" ", exact, " "], else: [" NOT ", exact, " "]
    else
      TypedOperator.compare(selecto, sel, operator, right)
    end
  end

  defp plain_comparison_clause(selecto, _conf, _field, sel, operator, right),
    do: TypedOperator.compare(selecto, sel, operator, right)

  # A column-vs-column equality or inequality compares exactly when either
  # side is a tenant/site column or the predicate is host-installed, and its
  # mode is the strongest of BOTH sides' modes (ADDENDUM 6): an INT column
  # declared :integer against a VARCHAR column compares by bytes, never
  # numerically ('07', '7 ', '7e0' never equal 7). Other operators and
  # adapters render as before.
  defp ref_comparison_clause(selecto, {conf, field, sel}, operator, {ref_field, ref_sel}) do
    case TimeText.align(selecto, {field, sel}, {ref_field, ref_sel}) do
      nil ->
        plain_ref_comparison(selecto, {conf, field, sel}, operator, {ref_field, ref_sel})

      {left, right} ->
        TypedOperator.compare_columns(left, operator, right)
    end
  end

  defp plain_ref_comparison(selecto, {conf, field, sel}, operator, {ref_field, ref_sel})
       when operator in ["=", "!="] do
    {sel, ref_sel} = Instant.align(selecto, {field, sel}, {{:ref, ref_field}, ref_sel})
    ref_conf = safe_field_conf(selecto, ref_field)
    domain = Map.get(selecto, :domain)

    mode =
      ExactCompare.enabled?(selecto) and
        (ExactCompare.tenant_name?(domain, column_name(conf, field)) or
           ExactCompare.tenant_name?(domain, column_name(ref_conf, ref_field)) or
           ExactCompare.host_mode(selecto, to_string(field)) or
           ExactCompare.in_scope_query?()) and
        ExactCompare.dialect_mode(
          selecto,
          ExactCompare.strongest([
            side_mode(domain, conf, field),
            side_mode(domain, ref_conf, ref_field)
          ])
        )

    if mode = ExactCompare.narrowing(mode, operator == "!=") do
      exact = ExactCompare.eq(sel, ref_sel, mode)
      if operator == "=", do: [" ", exact, " "], else: [" NOT ", exact, " "]
    else
      TypedOperator.compare_columns(sel, operator, ref_sel)
    end
  end

  defp plain_ref_comparison(selecto, {_conf, field, sel}, operator, {ref_field, ref_sel}) do
    {sel, ref_sel} = Instant.align(selecto, {field, sel}, {{:ref, ref_field}, ref_sel})
    TypedOperator.compare_columns(sel, operator, ref_sel)
  end

  # One side's mode: its own declared type, else the name's declarations
  # across the domain, else guarded (:server).
  defp side_mode(_domain, %{type: type}, _field), do: ExactCompare.type_mode(type)

  defp side_mode(domain, conf, field),
    do: ExactCompare.exact_name?(domain, column_name(conf, field)) || :server

  defp safe_field_conf(selecto, field) when is_binary(field) or is_atom(field) do
    field_conf(selecto, to_string(field))
  rescue
    _ -> nil
  end

  defp safe_field_conf(_selecto, _field), do: nil

  # `bytes_fun` builds the subquery selecting its column's utf8mb4 bytes; a
  # prebuilt subquery (nil) compares its own values as bytes, which matches
  # utf8mb4 columns and refuses rows of other character sets (fails closed).
  defp in_subquery_clause(selecto, conf, field, sel, fragment, bytes_fun) do
    if mode = exact?(selecto, conf, field) do
      bytes = if bytes_fun, do: bytes_fun.(mode), else: fragment
      [" ", ExactCompare.in_subquery(sel, fragment, bytes, mode), " "]
    else
      [" ", sel, " in ", fragment, " "]
    end
  end

  defp prep_selector(selecto, field),
    do: ExactCompare.in_value(fn -> Select.prep_selector(selecto, field) end)

  defp quantified_clause(selecto, conf, field, sel, {comparison, agg}, fragment, bytes_fun) do
    operator = subquery_operator!(comparison)
    mode = exact_quantified?(selecto, conf, field, comparison)

    {sel, fragment} =
      if mode,
        do: {ExactCompare.bytes(sel, mode), if(bytes_fun, do: bytes_fun.(mode), else: fragment)},
        else: {sel, fragment}

    [" ", sel, " ", operator, " ", to_string(agg), " ", fragment, " "]
  end

  defp exact_quantified?(selecto, conf, field, comparison) do
    operator = subquery_operator!(comparison)
    operator in ["=", "!="] and exact?(selecto, conf, field, operator == "!=")
  end

  # The exact mode of a tenant/site column: by the field's own declared type
  # when it has one, else by the name's declarations across the domain.
  # A tenant/site column, or a field a host-installed predicate compares
  # (Selecto.Builder.ExactCompare.host_names/1, matched on the field as
  # written, so "person.name" never makes the root "name" exact), compares
  # exactly; the mode comes from the field's own declared type.
  # Exact equality is for scope comparisons only (provenance); the caller's
  # own =, != and IN keep native semantics like its ranges.
  defp exact?(selecto, conf, field, negated? \\ false) do
    with true <- ExactCompare.enabled?(selecto),
         true <- ExactCompare.in_scope?(),
         true <-
           ExactCompare.exact_name?(Map.get(selecto, :domain), column_name(conf, field)) != false or
             ExactCompare.host_mode(selecto, to_string(field)) or
             ExactCompare.in_scope_query?() do
      mode =
        case conf do
          %{type: type} ->
            ExactCompare.type_mode(type)

          _ ->
            ExactCompare.exact_name?(Map.get(selecto, :domain), column_name(conf, field)) ||
              :server
        end

      selecto |> ExactCompare.dialect_mode(mode) |> ExactCompare.narrowing(negated?)
    end
  end

  defp column_name(conf, field) when is_map(conf),
    do: conf |> Map.get(:field) |> Kernel.||(extract_database_field(field, conf)) |> to_string()

  defp column_name(_conf, field), do: to_string(field)

  defp field_conf(selecto, expression) when is_tuple(expression),
    do: FilterExpression.conf!(selecto, expression)

  defp field_conf(selecto, field) do
    case fast_config_column(selecto, field) do
      nil -> Selecto.field(selecto, field) || json_path_conf(selecto, field)
      conf -> Instant.declare_storage(selecto, conf)
    end
  end

  defp json_path_conf(selecto, field) do
    case Json.parse_field_reference(field, selecto.config) do
      {:json_path, column, path} ->
        json_conf(Json.path_type(selecto.config, column, path) || :string)

      {:regular, _field} ->
        nil
    end
  end

  defp json_conf(type), do: %{type: type, expression: true, requires_join: []}

  defp fast_config_column(selecto, field) do
    columns = Map.get(selecto.config, :columns, %{})

    conf =
      Map.get(columns, field) ||
        case safe_existing_atom(field) do
          nil -> nil
          atom_key -> Map.get(columns, atom_key)
        end

    case conf do
      nil ->
        nil

      %{requires_join: _, field: _} = value ->
        value

      value ->
        value
        |> Map.put_new(:requires_join, :selecto_root)
        |> Map.put_new(:field, field_name(value, field))
    end
  end

  defp field_name(conf, field) do
    case Map.get(conf, :field) do
      nil -> Map.get(conf, :name, field)
      value -> value
    end
  end

  defp safe_existing_atom(field) when is_binary(field) do
    String.to_existing_atom(field)
  rescue
    ArgumentError -> nil
  end

  defp safe_existing_atom(_field), do: nil

  defp build_text_search(selecto, fields, value, opts \\ []) when is_list(fields) do
    adapter = Map.get(selecto, :adapter)
    mode = canonical_text_search_mode(Keyword.get(opts, :mode))

    compiled_fields =
      Enum.map(fields, fn field ->
        conf = field_conf(selecto, field)
        field_name = extract_database_field(field, conf)
        {conf, field_name}
      end)

    joins =
      compiled_fields
      |> Enum.flat_map(fn {conf, _field_name} -> List.wrap(conf.requires_join) end)
      |> Enum.uniq()

    selectors =
      Enum.map(compiled_fields, fn {conf, field_name} ->
        build_selector_string(selecto, conf.requires_join, field_name)
      end)

    fragment = %Selecto.Dialect.TextSearch.Predicate{
      fields:
        Enum.map(compiled_fields, fn {conf, field_name} ->
          %{name: to_string(field_name), config: conf}
        end),
      selectors: selectors,
      query: value,
      mode: mode,
      configuration: Keyword.get(opts, :configuration)
    }

    case Selecto.DialectSupport.render_text_search_predicate(adapter, fragment, selecto) do
      {:ok, predicate} ->
        {joins, predicate, []}

      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        raise_text_search_error(
          "Adapter could not render text search",
          AdapterSupport.adapter_name(adapter),
          :text_search,
          [{:reason, reason} | fields]
        )
    end
  end

  @spec raise_text_search_error(String.t(), term(), term(), term()) :: no_return()
  defp raise_text_search_error(message, adapter_name, unsupported_feature, fields) do
    error =
      Error.validation_error(message, %{
        adapter: adapter_name,
        fields: fields,
        unsupported_feature: unsupported_feature
      })

    ScopeRefusal.unsupported!(error)
  end

  defp normalize_text_search_spec(default_fields, opts) when is_list(opts) do
    {query, remaining_opts} = Keyword.pop(opts, :query)
    fields = Keyword.get(remaining_opts, :fields, default_fields)

    text_search_opts =
      remaining_opts
      |> Keyword.drop([:fields])
      |> Keyword.update(:mode, nil, &canonical_text_search_mode/1)

    if is_nil(query) do
      raise ArgumentError, "text_search config requires a :query option"
    end

    {List.wrap(fields), query, text_search_opts}
  end

  defp canonical_text_search_mode(:web), do: :websearch
  defp canonical_text_search_mode(mode), do: mode

  @doc false
  # A finalized Selecto query rendered as parameter-marked iodata for embedding
  # as a subquery, its root alias renamed so it cannot capture the outer root.
  def subquery_iodata(%Selecto{} = query_selecto), do: selecto_subquery_to_iodata(query_selecto)

  defp selecto_subquery_to_iodata(%Selecto{} = query_selecto) do
    {sql, params} = ExactCompare.in_nested_query(fn -> Selecto.to_sql(query_selecto) end)
    rebind_subquery(query_selecto, sql, params)
  end

  defp quantified_subquery_to_iodata(%Selecto{} = query_selecto, quantifier) do
    {sql, aliases, params} =
      ExactCompare.in_nested_query(fn -> Selecto.gen_sql(query_selecto, []) end)

    unless length(aliases) == 1 do
      raise Error.validation_error(
              "#{String.upcase(to_string(quantifier))} compares with a subquery of exactly one column",
              %{columns: length(aliases)}
            )
    end

    rebind_subquery(query_selecto, sql, params)
  end

  defp rebind_subquery(query_selecto, sql, params) do
    sql = rewrite_subquery_root_alias(sql, build_subquery_root_alias(query_selecto))
    Params.rebind_finalized(sql, params, query_selecto.adapter)
  end

  defp ensure_quantified_comparison!(selecto, quantifier) do
    if AdapterSupport.adapter_name(Map.get(selecto, :adapter)) == :sqlite do
      ScopeRefusal.unsupported!(
        Error.validation_error(
          "#{String.upcase(to_string(quantifier))} subquery comparisons are not supported by the sqlite adapter",
          %{unsupported_feature: :quantified_comparison, adapter: :sqlite}
        )
      )
    end

    :ok
  end

  # MySQL and MariaDB refuse a LIMIT directly inside IN, ANY and ALL (error 1235).
  # An exact comparison reads the subquery as a derived table, where it is allowed.
  defp ensure_no_limit!(selecto, conf, field, query_selecto, comparison) do
    adapter = AdapterSupport.adapter_name(Map.get(selecto, :adapter))
    set = query_selecto.set
    limited? = Map.get(set, :limit) != nil or Map.get(set, :offset) not in [nil, 0]

    if adapter in [:mysql, :mariadb] and limited? and
         not derived_subquery?(selecto, conf, field, comparison) do
      ScopeRefusal.unsupported!(
        Error.validation_error(
          "A subquery with a limit or offset in IN, ANY or ALL is not supported by the #{adapter} adapter",
          %{unsupported_feature: :limited_subquery_comparison, adapter: adapter}
        )
      )
    end

    :ok
  end

  defp derived_subquery?(selecto, conf, field, :in), do: !!exact?(selecto, conf, field)

  defp derived_subquery?(selecto, conf, field, {comparison, _quantifier}),
    do: !!exact_quantified?(selecto, conf, field, comparison)

  @doc false
  # The subquery selecting the utf8mb4 bytes of a single-column Selecto
  # subquery (Selecto.Builder.ExactCompare.bytes_subquery/2).
  def exact_subquery_iodata(%Selecto{} = query_selecto, mode \\ true) do
    ExactCompare.bytes_subquery(
      ["(", named_subquery_iodata(query_selecto), ")"],
      Sql.projection_alias(1),
      mode
    )
  end

  # The subquery with its columns named `Sql.projection_alias/1`.
  defp named_subquery_iodata(query_selecto) do
    {sql, _aliases, params} =
      ExactCompare.in_nested_query(fn ->
        Selecto.gen_sql(query_selecto, unique_projection_aliases: true)
      end)

    rebind_subquery(query_selecto, sql, params)
  end

  defp build_subquery_root_alias(query_selecto) do
    table_segment =
      query_selecto
      |> Selecto.source_table()
      |> normalize_alias_segment("source")

    "subq_root_#{table_segment}"
  end

  defp normalize_alias_segment(value, fallback) do
    normalized =
      value
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "_")
      |> String.trim("_")

    if normalized == "", do: fallback, else: normalized
  end

  defp rewrite_subquery_root_alias(subquery_sql, alias_name) when is_binary(subquery_sql) do
    Regex.replace(~r/\bselecto_root\b/u, subquery_sql, alias_name)
  end

  defp subquery_operator!(operator) do
    normalized =
      case operator do
        value when value in [:eq, :==] -> "="
        value when value in [:neq, :ne, :!=] -> "!="
        :gt -> ">"
        :gte -> ">="
        :lt -> "<"
        :lte -> "<="
        value -> to_string(value)
      end

    if normalized in ~w(= != <> < <= > >=) do
      normalized
    else
      error =
        Error.validation_error("Invalid ANY/ALL comparison operator", %{
          operator: operator,
          allowed: ~w(= != <> < <= > >=)
        })

      raise Error.normalize(error)
    end
  end

  # Ensure `IN` subqueries are wrapped in parentheses.
  # If caller already provides parentheses, keep them as-is.
  # A host fragment given without params is kept as written, once no session
  # mode reads a placeholder in its code (Selecto.SQL.Params.rebind_finalized/3):
  # one would bind a value of the statement around it.
  defp verbatim_fragment(selecto, query) when is_binary(query),
    do: Params.rebind_finalized(query, [], selecto.adapter)

  # Iodata with {:param, value} markers: the markers are its params, so its
  # text may hold no placeholder of its own (one would bind a marker's or the
  # statement's value); the text is checked with each marker as a neutral
  # literal, then kept with its markers.
  defp verbatim_fragment(%{adapter: adapter}, query)
       when is_list(query) and not is_nil(adapter) do
    _text = Params.rebind_finalized(neutral_text(query), [], adapter)
    query
  end

  defp verbatim_fragment(_selecto, query), do: query

  defp element_text(element) do
    to_string(element)
  rescue
    Protocol.UndefinedError ->
      reraise Selecto.Builder.ScopeRefusal,
              [
                reason: :placeholder_unsupported,
                message: "A nested SQL fragment holds an element with no SQL text form"
              ],
              __STACKTRACE__
  end

  defp neutral_text(query) do
    query
    |> List.wrap()
    |> Enum.map(fn
      {:param, _value} -> " NULL "
      list when is_list(list) -> neutral_text(list)
      text when is_binary(text) -> text
      # Anything else is SQL text the way Selecto.SQL.Params.finalize/2
      # renders it (integers, atoms, nil, Decimals); an element with no text
      # form (a map, a tuple, a pid) refuses typed.
      other -> element_text(other)
    end)
    |> IO.iodata_to_binary()
  end

  defp in_subquery_fragment(query) when is_binary(query) do
    trimmed = String.trim(query)

    if String.starts_with?(trimmed, "(") and String.ends_with?(trimmed, ")") do
      trimmed
    else
      ["(", query, ")"]
    end
  end

  defp in_subquery_fragment(query), do: ["(", query, ")"]

  # Literal text for LIKE ... ESCAPE '!': `%` and `_` everywhere, plus `[`,
  # which opens a character class on SQL Server.
  defp escape_like_literal(value),
    do: String.replace(value, ~r/[!%_\[]/u, fn character -> "!" <> character end)

  defp build_conjunction(_selecto, _conj, []), do: {[], [], []}

  defp build_conjunction(selecto, _conj, [f]) do
    {j, c, p} = build(selecto, f)
    {[j], ["(", ["(", c, ")"], ")"], p}
  end

  defp build_conjunction(selecto, conj, filters) do
    conj_str = " #{conj} "
    {joins, clause_parts, params} = build_conjunction_loop(selecto, conj_str, filters, [], [], [])
    {joins, ["(", clause_parts, ")"], params}
  end

  defp build_conjunction_loop(_selecto, _conj_str, [], joins, clauses, params) do
    {Enum.reverse(joins), Enum.reverse(clauses), Enum.reverse(params)}
  end

  defp build_conjunction_loop(selecto, conj_str, [f | rest], joins, clauses, params) do
    {j, c, p} = build(selecto, f)
    part = ["(", c, ")"]
    clauses = if clauses == [], do: [part], else: [part, conj_str | clauses]
    params = if p == [], do: params, else: Enum.reverse(p, params)
    build_conjunction_loop(selecto, conj_str, rest, [j | joins], clauses, params)
  end

  defp same_field_scalars([{field, value} | _] = filters)
       when is_binary(field) and is_binary(value),
       do: same_field_scalars(filters, field, is_binary(value))

  defp same_field_scalars([{field, value} | _] = filters)
       when is_binary(field) and is_number(value),
       do: same_field_scalars(filters, field, false)

  defp same_field_scalars(_filters), do: nil

  defp same_field_scalars(filters, field, binary?) do
    scalar? = fn value -> if binary?, do: is_binary(value), else: is_number(value) end

    if Enum.all?(filters, &(match?({^field, _}, &1) and scalar?.(elem(&1, 1)))),
      do: {field, Enum.map(filters, &elem(&1, 1))},
      else: nil
  end
end
