defmodule Selecto.TestDialect.PostgreSQL do
  alias Selecto.SQL.QualifiedIdentifier
  alias Selecto.TestDialect.Json

  alias Selecto.Dialect.Collection.Operation, as: CollectionOperation
  alias Selecto.Dialect.DateTime.Operation, as: DateTimeOperation
  alias Selecto.Dialect.Hierarchy.Adjacency
  alias Selecto.Dialect.Predicate.Comparison
  alias Selecto.Dialect.TableFunction.Join, as: TableFunctionJoin
  alias Selecto.Dialect.TextSearch.{Predicate, Rank}
  alias Selecto.Dialect.View.{Definition, Index, Refresh}
  alias Selecto.Dialect.Window.FrameBoundary

  @text_search ~w(
    to_tsvector to_tsquery plainto_tsquery phraseto_tsquery websearch_to_tsquery ts_rank
  )

  @doc false
  def text_search_function?(name), do: name in @text_search

  def render_computed_value(%Selecto.Dialect.ComputedValue{operation: :cast} = fragment, _selecto) do
    target =
      Map.fetch!(
        %{
          "string" => "TEXT",
          "integer" => "BIGINT",
          "decimal" => "NUMERIC",
          "boolean" => "BOOLEAN",
          "date" => "DATE",
          "utc_datetime" => "TIMESTAMPTZ"
        },
        fragment.type
      )

    {:ok, ["CAST(", fragment.expression, " AS ", target, ")"]}
  end

  def render_computed_value(
        %Selecto.Dialect.ComputedValue{operation: :days_between, expression: [start, finish]},
        _selecto
      ),
      do: {:ok, ["(CAST(", finish, " AS DATE) - CAST(", start, " AS DATE))"]}

  def render_computed_value(
        %Selecto.Dialect.ComputedValue{operation: :json_text} = fragment,
        _selecto
      ) do
    {:ok,
     [
       "JSONB_EXTRACT_PATH_TEXT(CAST(",
       fragment.expression,
       " AS JSONB), ",
       Enum.intersperse(fragment.path, ", "),
       ")"
     ]}
  end

  def render_json_extraction(fragment, _selecto),
    do: Json.extraction(:postgresql, fragment)

  def render_json_contains(fragment, _selecto),
    do: Json.contains(:postgresql, fragment)

  def render_json_key_exists(fragment, _selecto),
    do: Json.key_exists(:postgresql, fragment)

  def render_json_array_contains(fragment, _selecto),
    do: Json.array_contains(:postgresql, fragment)

  def render_json_array_contains_all(fragment, _selecto),
    do: Json.array_contains_all(:postgresql, fragment)

  def render_json_operation(fragment, _selecto),
    do: Json.operation(:postgresql, fragment)

  def render_comparison(%Comparison{} = comparison, _selecto) do
    operator =
      if comparison.operation == :case_insensitive_not_like, do: "NOT ILIKE", else: "ILIKE"

    {:ok, [comparison.left, " ", operator, " ", comparison.right]}
  end

  def render_datetime_operation(%DateTimeOperation{} = operation, _selecto) do
    expression = test_datetime_expression(operation)

    case operation.operation do
      :current_timestamp ->
        {:ok, "NOW()"}

      :truncate ->
        {:ok, ["DATE_TRUNC('", Atom.to_string(operation.part), "', ", expression, ")"]}

      :age when is_nil(operation.second_expression) ->
        {:ok, ["AGE(", expression, ")"]}

      :age ->
        {:ok, ["AGE(", expression, ", ", operation.second_expression, ")"]}

      :extract_part when operation.part == :weekday_sunday_one ->
        {:ok, ["CAST(TO_CHAR(", expression, ", 'D') AS INTEGER)"]}

      :extract_part ->
        {:ok, ["DATE_PART('", Atom.to_string(operation.part), "', ", expression, ")"]}

      :format ->
        {:ok, ["TO_CHAR(", expression, ", '", Map.fetch!(operation.options, :format), "')"]}

      :elapsed_days ->
        {:ok, ["CURRENT_DATE - DATE(", expression, ")"]}

      :temporal_cutoff ->
        amount = Map.fetch!(operation.options, :amount)

        clock =
          case Map.fetch!(operation.options, :clock) do
            :current_date -> "CURRENT_DATE"
            :current_timestamp -> "NOW()"
          end

        {:ok,
         {[
            operation.expression,
            " > (",
            clock,
            " - (",
            {:param, amount},
            " * INTERVAL '1 ",
            Atom.to_string(operation.part),
            "'))"
          ], [amount]}}
    end
  end

  defp test_datetime_expression(operation) do
    case Map.get(operation.options, :epoch_storage) do
      :unix_seconds -> ["TO_TIMESTAMP(", operation.expression, ")"]
      :unix_milliseconds -> ["TO_TIMESTAMP((", operation.expression, ") / 1000.0)"]
      _ -> operation.expression
    end
  end

  def render_collection_operation(%CollectionOperation{} = operation, _selecto) do
    case operation.operation do
      kind when kind in [:array_agg, :array_agg_distinct] ->
        distinct = if operation.distinct, do: "DISTINCT ", else: ""
        {:ok, ["ARRAY_AGG(", distinct, operation.column, order_by(operation.order_by), ")"]}

      :string_agg ->
        delimiter = Map.get(operation.options, :delimiter, ",")
        distinct = if operation.distinct, do: "DISTINCT ", else: ""

        {:ok,
         {[
            "STRING_AGG(",
            distinct,
            operation.column,
            ", ",
            {:param, delimiter},
            order_by(operation.order_by),
            ")"
          ], [delimiter]}}

      kind when kind in [:array_contains, :array_contained, :array_overlap, :array_eq] ->
        {:ok,
         {[operation.column, " ", collection_operator(kind), " ", {:param, operation.value}],
          [operation.value]}}

      :array_length ->
        {:ok,
         ["ARRAY_LENGTH(", operation.column, ", ", Integer.to_string(operation.dimension), ")"]}

      :cardinality ->
        {:ok, ["CARDINALITY(", operation.column, ")"]}

      kind when kind in [:array_ndims, :array_dims] ->
        {:ok, [kind |> Atom.to_string() |> String.upcase(), "(", operation.column, ")"]}

      :array ->
        values = operation.value || []
        {:ok, {["ARRAY[", Enum.intersperse(Enum.map(values, &{:param, &1}), ", "), "]"], values}}

      :array_constructor ->
        {:ok, ["ARRAY[", operation.value || [], "]"]}

      :array_fill ->
        dimensions = Map.get(operation.options, :dimensions)

        {:ok,
         {["ARRAY_FILL(", {:param, operation.value}, ", ", {:param, dimensions}, ")"],
          [operation.value, dimensions]}}

      :array_append ->
        one_param("ARRAY_APPEND", operation.column, operation.value)

      :array_prepend ->
        {:ok,
         {["ARRAY_PREPEND(", {:param, operation.value}, ", ", operation.column, ")"],
          [operation.value]}}

      :array_cat ->
        case Map.fetch(operation.options, :value_expression) do
          {:ok, value_expression} ->
            {:ok, ["ARRAY_CAT(", operation.column, ", ", value_expression, ")"]}

          :error ->
            one_param("ARRAY_CAT", operation.column, operation.value)
        end

      :array_position ->
        case Map.fetch(operation.options, :start) do
          {:ok, start} ->
            {:ok,
             {[
                "ARRAY_POSITION(",
                operation.column,
                ", ",
                {:param, operation.value},
                ", ",
                {:param, start},
                ")"
              ], [operation.value, start]}}

          :error ->
            one_param("ARRAY_POSITION", operation.column, operation.value)
        end

      :array_positions ->
        one_param("ARRAY_POSITIONS", operation.column, operation.value)

      :array_remove ->
        one_param("ARRAY_REMOVE", operation.column, operation.value)

      :array_replace ->
        new_value = Map.get(operation.options, :new_value)

        {:ok,
         {[
            "ARRAY_REPLACE(",
            operation.column,
            ", ",
            {:param, operation.value},
            ", ",
            {:param, new_value},
            ")"
          ], [operation.value, new_value]}}

      :unnest ->
        suffix = if Map.get(operation.options, :with_ordinality), do: " WITH ORDINALITY", else: ""
        {:ok, ["UNNEST(", operation.column, ")", suffix]}

      :array_to_string ->
        transform("ARRAY_TO_STRING", operation)

      :string_to_array ->
        transform("STRING_TO_ARRAY", operation)

      kind when kind in [:array_union, :array_intersect, :array_except] ->
        one_param(kind |> Atom.to_string() |> String.upcase(), operation.column, operation.value)
    end
  end

  def render_hierarchy_adjacency(%Adjacency{} = hierarchy, _selecto) do
    id = hierarchy.id_field
    parent = hierarchy.parent_field
    filter = Enum.flat_map(hierarchy.filter, &[" AND ", &1])
    pairs = Enum.flat_map(hierarchy.pair_fields, &[" AND c.", &1, " = h.", &1])

    {:ok,
     [
       hierarchy.cte_name,
       " AS (",
       "SELECT c.*, 0 AS level, CAST(c.#{id} AS TEXT) AS path, ARRAY[c.#{id}] AS path_array ",
       "FROM ",
       hierarchy.source_table,
       " c WHERE c.#{parent} IS NULL",
       filter,
       " UNION ALL ",
       "SELECT c.*, h.level + 1, h.path || '/' || CAST(c.#{id} AS TEXT), h.path_array || c.#{id} ",
       "FROM ",
       hierarchy.source_table,
       " c JOIN #{hierarchy.cte_name} h ON c.#{parent} = h.#{id}",
       pairs,
       " WHERE h.level < ",
       {:param, hierarchy.depth_limit},
       filter,
       ")"
     ]}
  end

  def render_table_function_join(%TableFunctionJoin{} = join, _selecto) do
    alias_sql = portable_alias(join.alias)

    source =
      case join.ordinality_alias do
        nil ->
          [join.source_sql, " AS ", alias_sql]

        ordinality_alias ->
          [
            join.source_sql,
            " WITH ORDINALITY AS ",
            alias_sql,
            "(",
            portable_alias("value"),
            ", ",
            portable_alias(ordinality_alias),
            ")"
          ]
      end

    join_sql = join.join_type |> Atom.to_string() |> String.upcase()

    if join.join_type == :cross,
      do: {:ok, [join_sql, " JOIN LATERAL ", source]},
      else: {:ok, [join_sql, " JOIN LATERAL ", source, " ON true"]}
  end

  def render_window_frame_boundary(%FrameBoundary{} = boundary, _selecto) do
    {:ok,
     [
       "INTERVAL '",
       boundary.amount,
       " ",
       Atom.to_string(boundary.unit),
       "' ",
       boundary.direction |> Atom.to_string() |> String.upcase()
     ]}
  end

  defp portable_alias(identifier) do
    identifier = to_string(identifier)

    if Regex.match?(~r/\A[a-z_][a-z0-9_]*\z/, identifier),
      do: identifier,
      else: SelectoDBPostgreSQL.Adapter.quote_identifier(identifier)
  end

  def render_view_definition(%Definition{} = definition, _context) do
    create = if definition.kind == :view, do: "CREATE VIEW", else: "CREATE MATERIALIZED VIEW"

    {:ok,
     [
       create,
       " ",
       QualifiedIdentifier.quote!(
         definition.database_name,
         SelectoDBPostgreSQL.Adapter
       ),
       " AS\n",
       definition.query_sql,
       ";"
     ]}
  end

  def render_view_refresh(%Refresh{} = refresh, _context) do
    concurrently = if refresh.concurrently, do: " CONCURRENTLY", else: ""

    {:ok,
     [
       "REFRESH MATERIALIZED VIEW",
       concurrently,
       " ",
       QualifiedIdentifier.quote!(refresh.database_name, SelectoDBPostgreSQL.Adapter),
       ";"
     ]}
  end

  def render_view_index(%Index{} = index, _context) do
    create = if index.unique, do: "CREATE UNIQUE INDEX", else: "CREATE INDEX"
    concurrently = if index.concurrently, do: " CONCURRENTLY", else: ""

    columns =
      index.columns
      |> Enum.map(&SelectoDBPostgreSQL.Adapter.quote_identifier/1)
      |> Enum.intersperse(", ")

    {:ok,
     [
       create,
       concurrently,
       " ",
       SelectoDBPostgreSQL.Adapter.quote_identifier(index.index_name),
       " ON ",
       QualifiedIdentifier.quote!(index.database_name, SelectoDBPostgreSQL.Adapter),
       " (",
       columns,
       ");"
     ]}
  end

  defp collection_operator(:array_contains), do: "@>"
  defp collection_operator(:array_contained), do: "<@"
  defp collection_operator(:array_overlap), do: "&&"
  defp collection_operator(:array_eq), do: "="

  defp order_by([]), do: []

  defp order_by(order_by) do
    [
      " ORDER BY ",
      order_by
      |> Enum.map(fn {column, direction} ->
        [column, " ", direction |> Atom.to_string() |> String.upcase()]
      end)
      |> Enum.intersperse(", ")
    ]
  end

  defp one_param(function, column, value),
    do: {:ok, {[function, "(", column, ", ", {:param, value}, ")"], [value]}}

  defp transform(function, operation) do
    delimiter = operation.value || ","

    case Map.get(operation.options, :null_string) do
      nil ->
        {:ok, {[function, "(", operation.column, ", ", {:param, delimiter}, ")"], [delimiter]}}

      null_string ->
        {:ok,
         {[
            function,
            "(",
            operation.column,
            ", ",
            {:param, delimiter},
            ", ",
            {:param, null_string},
            ")"
          ], [delimiter, null_string]}}
    end
  end

  def render_interval(%Selecto.Dialect.Interval{amount: amount, unit: unit}, _selecto) do
    {:ok, ["interval '", Integer.to_string(amount), " ", Atom.to_string(unit), "'"]}
  end

  def render_text_search_predicate(%Predicate{selectors: [selector]} = predicate, _selecto) do
    case predicate.mode do
      mode when mode in [nil, :websearch] ->
        predicate(selector, "websearch_to_tsquery", predicate.query)

      mode when mode in [:plain, :natural] ->
        predicate(selector, "plainto_tsquery", predicate.query)

      :phrase ->
        predicate(selector, "phraseto_tsquery", predicate.query)

      :boolean ->
        predicate(selector, "to_tsquery", predicate.query)

      _mode ->
        {:error,
         Selecto.Error.validation_error(
           "Adapter does not support this text search mode",
           %{}
         )}
    end
  end

  def render_text_search_rank(%Rank{fields: [field], query: query, weights: []} = rank, selecto)
      when not is_nil(query) do
    conf = column_conf(selecto, field)
    field_ref = Map.get(conf, :field, field)

    function =
      case rank.mode do
        mode when mode in [nil, :websearch] -> :websearch_to_tsquery
        mode when mode in [:plain, :natural] -> :plainto_tsquery
        :phrase -> :phraseto_tsquery
        :boolean -> :to_tsquery
      end

    {:ok,
     {:field, {:func, :ts_rank, [to_string(field_ref), {:func, function, [{:param, query}]}]},
      rank.alias}}
  end

  def render_text_search_rank(%Rank{query: nil}, _selecto),
    do: error("PostgreSQL text_search_rank/3 requires a :query option")

  defp column_conf(selecto, field) do
    columns = selecto |> Map.get(:config, %{}) |> Map.get(:columns, %{})
    Map.get(columns, field) || Map.get(columns, String.to_existing_atom(field))
  end

  defp predicate(selector, function, query) do
    {:ok, [" ", selector, " @@ ", function, "(", {:param, query}, ") "]}
  end

  defp error(message), do: {:error, Selecto.Error.validation_error(message, %{})}
end

defmodule Selecto.TestDialect.MySQL do
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.TestDialect.Collection
  alias Selecto.TestDialect.Json

  alias Selecto.Dialect.TextSearch.{Predicate, Rank}
  alias Selecto.Dialect.Window.FrameBoundary

  def render_json_extraction(fragment, _selecto),
    do: Json.extraction(:mysql, fragment)

  def render_json_contains(fragment, _selecto),
    do: Json.contains(:mysql, fragment)

  def render_json_key_exists(fragment, _selecto),
    do: Json.key_exists(:mysql, fragment)

  def render_json_array_contains(fragment, _selecto),
    do: Json.array_contains(:mysql, fragment)

  def render_json_array_contains_all(fragment, _selecto),
    do: Json.array_contains_all(:mysql, fragment)

  def render_json_operation(fragment, _selecto),
    do: Json.operation(:mysql, fragment)

  def render_collection_operation(fragment, _selecto),
    do: Collection.render(:mysql, fragment)

  def render_window_frame_boundary(%FrameBoundary{} = boundary, _selecto) do
    {:ok,
     [
       "INTERVAL ",
       boundary.amount,
       " ",
       boundary.unit |> Atom.to_string() |> String.upcase(),
       " ",
       boundary.direction |> Atom.to_string() |> String.upcase()
     ]}
  end

  def render_text_search_predicate(%Predicate{} = predicate, _selecto) do
    {:ok,
     [
       " MATCH(",
       Enum.intersperse(predicate.selectors, ", "),
       ") AGAINST (",
       {:param, predicate.query},
       mode_sql(predicate.mode),
       ") "
     ]}
  end

  def render_text_search_rank(%Rank{query: nil}, _selecto),
    do:
      {:error,
       Selecto.Error.validation_error("MySQL text_search_rank/3 requires a :query option", %{})}

  def render_text_search_rank(%Rank{} = rank, selecto) do
    columns = selecto |> Map.get(:config, %{}) |> Map.get(:columns, %{})

    missing =
      Enum.reject(rank.fields, fn field ->
        atom = safe_existing_atom(field)
        Map.has_key?(columns, field) or (not is_nil(atom) and Map.has_key?(columns, atom))
      end)

    if missing != [] do
      {:error,
       Selecto.Error.validation_error("MySQL text_search_rank/3 field not found", %{
         fields: missing
       })}
    else
      refs =
        rank.fields
        |> Enum.map(fn field ->
          [
            Helpers.quote_identifier(selecto, "selecto_root"),
            ".",
            Helpers.quote_identifier(selecto, field)
          ]
        end)
        |> Enum.intersperse(", ")

      {:ok,
       {:custom_sql,
        [
          "MATCH(",
          refs,
          ") AGAINST (",
          {:param, rank.query},
          mode_sql(rank.mode),
          ") AS ",
          Helpers.force_quote_identifier(selecto, rank.alias)
        ], %{}}}
    end
  end

  defp mode_sql(mode) when mode in [nil, :natural, :websearch, :plain],
    do: " IN NATURAL LANGUAGE MODE"

  defp mode_sql(:boolean), do: " IN BOOLEAN MODE"
  defp mode_sql(:query_expansion), do: " IN NATURAL LANGUAGE MODE WITH QUERY EXPANSION"

  defp safe_existing_atom(field) do
    String.to_existing_atom(field)
  rescue
    ArgumentError -> nil
  end
end

defmodule Selecto.TestDialect.SQLite do
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Runtime.Context
  alias Selecto.TestDialect.Collection
  alias Selecto.TestDialect.Json

  alias Selecto.Dialect.TextSearch.{Predicate, Rank}

  def render_json_extraction(fragment, _selecto),
    do: Json.extraction(:sqlite, fragment)

  def render_json_contains(fragment, _selecto),
    do: Json.contains(:sqlite, fragment)

  def render_json_key_exists(fragment, _selecto),
    do: Json.key_exists(:sqlite, fragment)

  def render_json_array_contains(fragment, _selecto),
    do: Json.array_contains(:sqlite, fragment)

  def render_json_array_contains_all(fragment, _selecto),
    do: Json.array_contains_all(:sqlite, fragment)

  def render_json_operation(fragment, _selecto),
    do: Json.operation(:sqlite, fragment)

  def render_collection_operation(fragment, _selecto),
    do: Collection.render(:sqlite, fragment)

  def render_text_search_predicate(%Predicate{} = predicate, selecto) do
    invalid =
      Enum.reject(predicate.fields, fn %{config: conf} ->
        Map.get(conf, :type) == :fts5 or Map.get(conf, :sqlite_fts5) == true or
          Map.get(conf, :text_search_backend) == :fts5
      end)

    cond do
      invalid != [] ->
        {:error,
         Selecto.Error.validation_error(
           "SQLite text search requires an FTS5-configured field",
           %{}
         )}

      not runtime_available?(selecto) ->
        {:error,
         Selecto.Error.validation_error(
           "SQLite FTS5 is not available on the current connection",
           %{}
         )}

      predicate.mode not in [nil, :websearch, :boolean, :phrase] ->
        {:error,
         Selecto.Error.validation_error(
           "SQLite FTS5 search does not support this text search mode",
           %{}
         )}

      true ->
        query = phrase_query(predicate.query, predicate.mode)
        clauses = Enum.map(predicate.selectors, &[&1, " MATCH ", {:param, query}])

        sql =
          if length(clauses) == 1,
            do: [" ", hd(clauses), " "],
            else: [" (", Enum.intersperse(clauses, " OR "), ") "]

        {:ok, sql}
    end
  end

  def render_text_search_rank(%Rank{} = rank, selecto) do
    if Enum.all?(rank.weights, &is_number/1) do
      source = selecto.domain.source.source_table

      weights =
        if rank.weights == [],
          do: [],
          else: [", ", Enum.intersperse(Enum.map(rank.weights, &to_string/1), ", ")]

      {:ok,
       {:custom_sql,
        [
          "bm25(",
          Helpers.quote_identifier(selecto, source),
          weights,
          ") AS ",
          Helpers.force_quote_identifier(selecto, rank.alias)
        ], %{}}}
    else
      {:error, Selecto.Error.validation_error("weights must contain only numbers", %{})}
    end
  end

  defp runtime_available?(selecto) do
    adapter = Map.get(selecto, :adapter)
    connection = Context.connection(selecto)

    connection in [nil, [], %{}] or
      not Selecto.AdapterSupport.callback_available?(adapter, :fts5_available?, 1) or
      adapter.fts5_available?(connection)
  end

  defp phrase_query(value, :phrase) when is_binary(value),
    do: ~s("#{String.replace(value, "\"", "\"\"")}")

  defp phrase_query(value, _mode), do: value
end

defmodule Selecto.TestDialect.Collection do
  alias Selecto.Dialect.Collection.Operation

  def render(style, %Operation{} = operation) do
    case {style, operation.operation} do
      {:mysql, :array_agg} when not operation.distinct and operation.order_by in [nil, []] ->
        {:ok, ["JSON_ARRAYAGG(", operation.column, ")"]}

      {:sqlite, :array_agg} when operation.order_by in [nil, []] ->
        distinct = if operation.distinct, do: "DISTINCT ", else: ""
        {:ok, ["json_group_array(", distinct, operation.column, ")"]}

      {:mysql, :string_agg} ->
        delimiter = Map.get(operation.options, :delimiter, ",")
        distinct = if operation.distinct, do: "DISTINCT ", else: ""

        {:ok,
         {[
            "GROUP_CONCAT(",
            distinct,
            operation.column,
            mysql_order_by(operation.order_by),
            " SEPARATOR ",
            {:param, delimiter},
            ")"
          ], [delimiter]}}

      {:sqlite, :string_agg}
      when not operation.distinct and operation.order_by in [nil, []] ->
        delimiter = Map.get(operation.options, :delimiter, ",")
        {:ok, {["group_concat(", operation.column, ", ", {:param, delimiter}, ")"], [delimiter]}}

      {:mssql, :string_agg} when not operation.distinct ->
        delimiter = Map.get(operation.options, :delimiter, ",")

        within_group =
          case operation.order_by do
            order_by when order_by in [nil, []] -> []
            order_by -> [" WITHIN GROUP (ORDER BY ", order_parts(order_by), ")"]
          end

        {:ok,
         {[
            "STRING_AGG(",
            operation.column,
            ", ",
            {:param, delimiter},
            ")",
            within_group
          ], [delimiter]}}

      {_style, unsupported} ->
        {:error,
         Selecto.Error.validation_error("Adapter does not support this collection operation", %{
           operation: unsupported,
           unsupported_feature: :collection_operation
         })}
    end
  end

  defp mysql_order_by(order_by) when order_by in [nil, []], do: []
  defp mysql_order_by(order_by), do: [" ORDER BY ", order_parts(order_by)]

  defp order_parts(order_by) do
    order_by
    |> Enum.map(fn {expression, direction} ->
      [expression, " ", direction |> Atom.to_string() |> String.upcase()]
    end)
    |> Enum.intersperse(", ")
  end
end

# Stand-in for the separately installed dialect, like the stubs above.
unless Code.ensure_loaded?(Selecto.Dialect.PostgreSQL.ExactCompare) do
  defmodule Selecto.Dialect.PostgreSQL.ExactCompare do
    @moduledoc false
    # Only called for PostgreSQL exact comparison modes. Keep the built-in
    # operators independent of search_path, column collation and citext.
    def exact_text(sql),
      do: bytes(sql)

    def bytes(expression),
      do: ["(", expression, ")::pg_catalog.text COLLATE pg_catalog.\"C\""]

    def same_bytes(left, right) do
      [
        "CASE WHEN pg_catalog.textne(",
        bytes(left),
        ", ",
        bytes(right),
        ") THEN NULL ELSE 1 END IS NOT NULL"
      ]
    end

    # Equal numeric values can have different text representations.
    def same_number(expression) do
      [
        "pg_catalog.pg_typeof(",
        expression,
        ") OPERATOR(pg_catalog.=) ANY ('{smallint,integer,bigint,numeric,real,double precision,interval}'::pg_catalog.regtype[])"
      ]
    end
  end
end
