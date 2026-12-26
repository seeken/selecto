defmodule Selecto.Builder.SetOperations do
  @moduledoc """
  SQL generation for set operations (UNION, INTERSECT, EXCEPT).

  This module handles the generation of SQL for combining multiple queries
  using standard SQL set operations.
  """

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.Instant
  alias Selecto.Builder.Sql
  alias Selecto.Builder.TimeText
  alias Selecto.SQL.Params
  alias Selecto.Tenant.NestedRows

  @doc """
  Build SQL for set operations in the query.

  Returns {iodata, [params]} where iodata contains the set operation SQL
  and params contains the bound parameters from all participating queries.
  """
  def build_set_operations(selecto, opts \\ []) do
    case latest(selecto) do
      nil -> {[], []}
      operation -> build_single_set_operation(operation, opts, storage(selecto))
    end
  end

  @doc false
  # The latest set operation of a query. Its left operand holds the complete
  # preceding chain, with any ordering or paging applied before it was appended,
  # so a walk of a chain must follow this one only: each earlier entry of
  # `set_operations` is in that operand again.
  @spec latest(Selecto.t() | map()) :: Selecto.SetOperations.Spec.t() | nil
  def latest(%{set: %{set_operations: [_ | _] = operations}}), do: List.last(operations)
  def latest(_query), do: nil

  # Storage types an adapter loaded for the read (Selecto.Executor.prepare_read/1)
  # reach every operand, so its scope comparisons compile the same way.
  @storage_keys [
    :storage_column_types,
    :zone_independent_timestamps,
    :identity_text_bytes,
    :qualified_relations,
    :raw_sql_compiled
  ]

  @doc false
  def storage_keys, do: @storage_keys

  defp storage(selecto), do: Map.take(selecto.set || %{}, @storage_keys)

  defp with_storage(query, storage) when map_size(storage) == 0, do: query

  defp with_storage(query, storage),
    do: %{query | set: Map.merge(query.set || %{}, storage)}

  # Build SQL for a single set operation
  defp build_single_set_operation(spec, opts, storage) do
    {left_sql, left_params} =
      query_to_iodata_with_params(with_storage(spec.left_query, storage), opts)

    {right_sql, right_params} =
      query_to_iodata_with_params(with_storage(spec.right_query, storage), opts)

    tenants = tenants(spec)
    left_sql = by_bytes(left_sql, spec.left_query, tenants)
    right_sql = by_bytes(right_sql, spec.right_query, tenants)

    operation_sql = build_operation_sql(spec.operation, spec.options.all, spec.left_query.adapter)

    combined_sql =
      case times(spec) do
        nil ->
          [
            operand_sql(left_sql, spec.left_query.adapter),
            "\n",
            operation_sql,
            "\n",
            right_sql
            |> align_instants(spec.left_query, spec.right_query)
            |> operand_sql(spec.left_query.adapter)
          ]

        times ->
          by_time(spec, times, left_sql, right_sql)
      end

    combined_params = left_params ++ right_params

    {combined_sql, combined_params}
  end

  # The positions of the tenants that a set operation compares, where the collation of the
  # column could take two of them as one. Only UNION ALL keeps rows that are equal.
  defp tenants(%{operation: :union, options: %{all: true}}), do: []

  defp tenants(%{left_query: left, right_query: right}) do
    first = first_operand(left)

    for index <- NestedRows.compared_tenants(left, right),
        column = first.set.selected |> Enum.at(index) |> field_name(),
        mode = ExactCompare.column?(first, column),
        mode != :bytes,
        do: {index, mode}
  end

  defp first_operand(query) do
    case latest(query) do
      nil -> query
      %{left_query: left} -> first_operand(left)
    end
  end

  defp field_name({tag, selector, _name}) when tag in [:as, :field], do: field_name(selector)
  defp field_name({:field, selector}), do: field_name(selector)

  defp field_name(selector),
    do: selector |> to_string() |> String.replace_prefix("selecto_root.", "")

  defp by_bytes(sql, _query, []), do: sql

  defp by_bytes(sql, query, tenants) do
    selectors = Sql.output_selectors(query)
    names = Enum.map(1..length(selectors), &time_column/1)

    columns =
      [names, selectors]
      |> Enum.zip()
      |> Enum.with_index(fn {name, selector}, index ->
        value =
          case List.keyfind(tenants, index, 0) do
            {_index, mode} -> ExactCompare.exact_text(name, mode, query)
            nil -> name
          end

        label =
          Selecto.SqlName.name(query.adapter, to_string(output_name(query, selector) || name))

        [value, " AS ", label]
      end)

    [
      ["WITH selecto_set_tenants(", Enum.intersperse(names, ", "), ") AS (", sql, ") SELECT "],
      [Enum.intersperse(columns, ", "), " FROM selecto_set_tenants"]
    ]
  end

  # Times that the database keeps as text (Selecto.Builder.TimeText) are the same
  # row in every form, so the rows of both operands are grouped by the key of the
  # time, and the operation asks which operands a group has rows of. A row shows
  # the text of the left operand, where it has one.
  defp by_time(%{operation: operation, options: %{all: all?}} = spec, times, left_sql, right_sql) do
    names = Enum.map(1..length(times), &time_column/1)

    columns =
      Enum.zip_with([names, Sql.output_selectors(spec.left_query)], fn [name, selector] ->
        [name, " AS ", quoted(spec, output_name(spec.left_query, selector) || name)]
      end)

    groups =
      Enum.zip_with(names, times, fn name, kinds ->
        case row_key(spec, kinds, name) do
          nil -> name
          # Text that is no time is a value of its own.
          key -> ["ifnull(", key, ", ", name, ")"]
        end
      end)

    having =
      case operation do
        :union -> "min(selecto_side) > 0"
        :intersect -> "min(selecto_side) = 1 AND count(DISTINCT selecto_side) = 2"
        :except -> "min(selecto_side) = 1 AND count(DISTINCT selecto_side) = 1"
      end

    [
      ["SELECT ", Enum.intersperse(columns, ", "), " FROM (WITH selecto_set_rows(selecto_side, "],
      [Enum.intersperse(names, ", "), ") AS ("],
      ["SELECT 1, * FROM (", left_sql, ") AS selecto_set_operand\nUNION ALL\n"],
      ["SELECT 2, * FROM (", right_sql, ") AS selecto_set_operand"],
      ") SELECT * FROM selecto_set_rows) AS selecto_set_rows",
      if(all?, do: [], else: ["\nGROUP BY ", Enum.intersperse(groups, ", "), "\nHAVING ", having])
    ]
  end

  defp time_column(position), do: "selecto_c#{position}"

  defp row_key(_spec, {nil, nil}, _name), do: nil

  defp row_key(spec, {left, right}, name) when left == right or is_nil(right),
    do: TimeText.key_sql(spec.left_query, left, name)

  defp row_key(spec, {nil, right}, name), do: TimeText.key_sql(spec.left_query, right, name)

  defp row_key(spec, {left, right}, name) do
    [
      ["CASE selecto_side WHEN 1 THEN ", TimeText.key_sql(spec.left_query, left, name)],
      [" ELSE ", TimeText.key_sql(spec.left_query, right, name), " END"]
    ]
  end

  # The kinds of time in each column of both operands, when one has any.
  defp times(%{operation: operation, options: %{all: all?}} = spec) do
    with true <- TimeText.text_times?(spec.left_query),
         true <- operation == :union or not all?,
         false <- unlisted_columns?(spec.left_query) or unlisted_columns?(spec.right_query),
         times = Enum.zip(text_kinds(spec.left_query), text_kinds(spec.right_query)),
         true <- Enum.any?(times, &(&1 != {nil, nil})) do
      times
    else
      _none -> nil
    end
  end

  defp text_kinds(query),
    do: query |> Sql.output_selectors() |> Enum.map(&(&1 && TimeText.kind(query, unnamed(&1))))

  defp unnamed({:as, selector, _name}), do: selector
  defp unnamed(selector), do: selector

  # Columns that `Sql.output_selectors/1` does not list.
  defp unlisted_columns?(%{set: set}),
    do: Enum.any?([:json_selects, :array_operations], &(Map.get(set, &1) not in [nil, []]))

  @doc false
  # What a set result sorts by for the time at this position; nil for another column.
  @spec time_key(Selecto.t(), pos_integer()) :: iodata() | nil
  def time_key(selecto, position) do
    with %{} = spec <- latest(selecto),
         [_ | _] = times <- times(spec),
         {_left, _right} = kinds <- Enum.at(times, position - 1) do
      row_key(spec, kinds, time_column(position))
    else
      _none -> nil
    end
  end

  defp quoted(spec, name), do: Selecto.SqlName.name(spec.left_query.adapter, to_string(name))

  # The name that the left operand gives a column.
  defp output_name(_query, {tag, _selector, name}) when tag in [:as, :field], do: name
  defp output_name(_query, %{alias: name}) when is_binary(name) or is_atom(name), do: name
  defp output_name(query, {:field, selector}), do: output_name(query, selector)

  defp output_name(query, selector) when is_binary(selector) or is_atom(selector) do
    case selector && Selecto.field(query, selector) do
      %{field: field} -> field
      _other -> selector
    end
  end

  defp output_name(_query, selector) when is_tuple(selector) and is_atom(elem(selector, 0)),
    do: elem(selector, 0)

  defp output_name(_query, _selector), do: nil

  # A column of instants with a zone beside one without would be combined in the
  # session's zone. The right operand's becomes what the left one's is.
  @doc false
  def align_instants(sql, left, right) do
    pairs = Enum.zip(column_kinds(left), column_kinds(right))

    if Instant.zones?(left) and Enum.any?(pairs, &(&1 in [zoned: :zoneless, zoneless: :zoned])) do
      names = Enum.map(1..length(pairs), &"selecto_c#{&1}")

      columns =
        Enum.zip_with(names, pairs, fn name, {to, from} ->
          Instant.convert(right, name, from, to)
        end)

      [
        ["SELECT ", Enum.intersperse(columns, ", "), " FROM (", sql, ")"],
        [" AS selecto_set_operand(", Enum.intersperse(names, ", "), ")"]
      ]
    else
      sql
    end
  end

  # A chain keeps the columns of its first operand.
  defp column_kinds(query),
    do: query |> Sql.output_selectors() |> Enum.map(&(&1 && Instant.kind(query, &1)))

  # Convert a Selecto query to SQL with parameters
  defp query_to_iodata_with_params(selecto, opts) do
    # Compile the complete operand, including its nested sets, CTEs and paging.
    # Keep bind markers intact so literal placeholder text cannot be mistaken
    # for a parameter when the complete expression is finalized.
    {iodata, _aliases} =
      Sql.build_iodata(
        selecto,
        Keyword.take(opts, [:unique_projection_aliases, :projection_names])
      )

    # A member's own placeholders (a raw filter naming its first bound parameter)
    # are rebound as its params, and one it does not bind refuses, as for any
    # nested query (Selecto.SQL.Params.rebind_finalized/3): left as text, it
    # would bind the statement's earlier values.
    {sql, params} = Params.finalize(iodata, adapter: selecto.adapter)
    {Params.rebind_finalized(sql, params, selecto.adapter), params}
  end

  # SQLite compound terms must be SELECT statements. Derived tables preserve
  # the operand's CTE scope, ORDER BY/LIMIT and authored nesting while turning
  # any complete query into a valid compound term.
  defp operand_sql(sql, adapter) do
    case Selecto.AdapterSupport.adapter_name(adapter) do
      :sqlite ->
        derived_operand(sql)

      # MariaDB takes no operand in brackets that begins with WITH.
      :mariadb ->
        if starts_with_cte?(sql), do: ["(", derived_operand(sql), ")"], else: ["(", sql, ")"]

      _ ->
        ["(", sql, ")"]
    end
  end

  defp derived_operand(sql), do: ["SELECT * FROM (", sql, ") AS selecto_set_operand"]

  defp starts_with_cte?([head | tail]) when head in ["", []], do: starts_with_cte?(tail)
  defp starts_with_cte?([head | _tail]), do: starts_with_cte?(head)
  defp starts_with_cte?(sql), do: is_binary(sql) and sql =~ ~r/\A\s*WITH\s/i

  # Build the operation SQL keyword
  defp build_operation_sql(operation, true, adapter) when operation in [:intersect, :except] do
    if Selecto.AdapterSupport.adapter_name(adapter) == :sqlite do
      raise ArgumentError,
            "SQLite does not support #{String.upcase(to_string(operation))} ALL; " <>
              "use the distinct set operation or UNION ALL"
    end

    build_operation_sql(operation, true)
  end

  defp build_operation_sql(operation, all?, _adapter), do: build_operation_sql(operation, all?)

  defp build_operation_sql(:union, true), do: "UNION ALL"
  defp build_operation_sql(:union, false), do: "UNION"
  defp build_operation_sql(:intersect, true), do: "INTERSECT ALL"
  defp build_operation_sql(:intersect, false), do: "INTERSECT"
  defp build_operation_sql(:except, true), do: "EXCEPT ALL"
  defp build_operation_sql(:except, false), do: "EXCEPT"

  @doc """
  Check if the query has set operations that need special SQL handling.
  """
  def has_set_operations?(selecto) do
    set_operations = Map.get(selecto.set, :set_operations, [])
    not Enum.empty?(set_operations)
  end

  @doc """
  Wrap a query with set operations in proper parentheses for complex queries.

  This is used when set operations need to be combined with ORDER BY, LIMIT, etc.
  """
  def wrap_set_operation_query(sql_iodata, has_outer_clauses) do
    if has_outer_clauses do
      ["(", sql_iodata, ")"]
    else
      sql_iodata
    end
  end

  @doc """
  Extract all parameters from set operation queries.

  This ensures all bound parameters from participating queries are included
  in the final parameter list.
  """
  def extract_set_operation_params(selecto) do
    {_iodata, params} = build_set_operations(selecto)
    params
  end

  @doc """
  Determine if ORDER BY should be applied to the entire set operation result.

  In SQL, ORDER BY on set operations applies to the final combined result.
  """
  def should_apply_outer_order_by?(selecto) do
    has_set_operations?(selecto) and has_order_by?(selecto)
  end

  @doc """
  Resolve set-operation ordering to projected column positions.

  A set result no longer has either operand's table aliases in scope. Ordering
  by the projected position is valid across supported adapters and remains
  unambiguous when multiple selected paths share the same final column name.
  """
  def outer_order_by(selecto) do
    selected = Map.get(selecto.set, :selected, [])

    selecto.set
    |> Map.get(:order_by, [])
    |> Enum.map(&order_spec_to_position(&1, selected))
  end

  @directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  defp order_spec_to_position({selector, direction}, selected) when direction in @directions do
    {selector_to_position(selector, selected), direction}
  end

  defp order_spec_to_position({direction, selector}, selected) when direction in @directions do
    {direction, selector_to_position(selector, selected)}
  end

  defp order_spec_to_position(selector, selected) do
    selector_to_position(selector, selected)
  end

  defp selector_to_position({:literal_position, position} = selector, _selected)
       when is_integer(position),
       do: selector

  defp selector_to_position({:raw_sql, _sql} = selector, _selected), do: selector

  defp selector_to_position(selector, selected) do
    case Enum.find_index(selected, &selected_output?(&1, selector)) do
      nil ->
        raise ArgumentError,
              "Set-operation ORDER BY selector #{inspect(selector)} must reference a selected output column"

      index ->
        {:literal_position, index + 1}
    end
  end

  defp selected_output?(selection, selector) when selection == selector, do: true

  defp selected_output?({:as, _expression, alias_name}, selector),
    do: same_name?(alias_name, selector)

  defp selected_output?({:field, field}, selector), do: same_name?(field, selector)

  defp selected_output?({:field, _field, alias_name}, selector),
    do: same_name?(alias_name, selector)

  defp selected_output?(selection, selector), do: same_name?(selection, selector)

  defp same_name?(left, right) when is_atom(left) or is_binary(left) do
    if is_atom(right) or is_binary(right), do: to_string(left) == to_string(right), else: false
  end

  defp same_name?(_left, _right), do: false

  # Check if query has ORDER BY clauses
  defp has_order_by?(selecto) do
    order_by = Map.get(selecto.set, :order_by, [])
    not Enum.empty?(order_by)
  end

  @doc """
  Validate that set operations are properly structured for SQL generation.

  Returns :ok or {:error, reason}.
  """
  def validate_set_operations_for_sql(selecto) do
    set_operations = Map.get(selecto.set, :set_operations, [])

    cond do
      Enum.empty?(set_operations) ->
        :ok

      not all_operations_validated?(set_operations) ->
        {:error, "Set operations contain unvalidated schemas"}

      true ->
        case unsupported_post_set_changes(selecto) do
          [] ->
            :ok

          changes ->
            {:error,
             "Set result contains unsupported post-set mutations in #{Enum.join(changes, ", ")}; " <>
               "only UNION/INTERSECT/EXCEPT chaining and outer ORDER BY, LIMIT, or OFFSET are supported"}
        end
    end
  end

  # Check if all set operations have been schema-validated
  defp all_operations_validated?(set_operations) do
    Enum.all?(set_operations, & &1.validated)
  end

  @set_result_metadata_fields [
    :runtime,
    :adapter,
    :connection,
    :domain,
    :config,
    :extensions,
    :tenant,
    :policy
  ]

  # A set result is represented by the latest left operand plus its appended
  # `set_operations` entry and optional outer ordering/pagination. Compare that
  # retained state at build time so a missed or future covered mutator cannot be
  # silently ignored.
  defp unsupported_post_set_changes(selecto) do
    set_operations = Map.fetch!(selecto.set, :set_operations)
    latest_operation = latest(selecto)
    expected_set = comparable_set(latest_operation.left_query.set)
    actual_set = comparable_set(selecto.set)

    set_changes = changed_map_keys(expected_set, actual_set, "set.")

    metadata_changes =
      @set_result_metadata_fields
      |> Enum.filter(&(Map.get(selecto, &1) != Map.get(latest_operation.left_query, &1)))
      |> Enum.map(&to_string/1)

    # The left operand compares the operations before its own when it is built.
    index = length(set_operations) - 1

    chain_changes =
      if Map.get(latest_operation.left_query.set, :set_operations, []) ==
           Enum.take(set_operations, index),
         do: [],
         else: ["set_operations[#{index}].left_query"]

    Enum.sort(set_changes ++ metadata_changes ++ chain_changes)
  end

  defp comparable_set(set) do
    set
    |> Map.drop(
      @storage_keys ++
        [
          :timezone,
          :as_of,
          :as_of_input,
          :read_today,
          :host_timezone,
          :host_clock,
          :read_clock_resolved,
          :read_checkout_timeout,
          :shared_root_member
        ]
    )
    |> Map.delete(:set_operations)
    |> Map.put(:order_by, [])
    |> Map.delete(:limit)
    |> Map.delete(:offset)
  end

  defp changed_map_keys(expected, actual, prefix) do
    expected
    |> Map.keys()
    |> Kernel.++(Map.keys(actual))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(expected, &1, :__missing__) != Map.get(actual, &1, :__missing__)))
    |> Enum.map(&(prefix <> to_string(&1)))
  end
end
