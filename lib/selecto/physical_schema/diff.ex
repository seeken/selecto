defmodule Selecto.PhysicalSchema.Diff do
  @moduledoc """
  Turns the differences between a desired and an actual schema into classified
  operations.

  Only `:managed` tables yield operations. Differences of `:external` and `:host`
  tables are returned as findings, in `Selecto.PhysicalSchema.Verify`'s form.

  ## Operations

  Each operation is a map with `:op`, `:key` (its stable name, used to accept a
  breaking operation), `:schema`, `:table`, `:classification`, `:reason` and what
  it needs to be rendered. They are ordered so that each can run after the last.

  | Class | Operations |
  |---|---|
  | `:compatible` | create table, add nullable column, widen type, drop NOT NULL, set default, add index |
  | `:review_required` | rename, add NOT NULL column with a default, narrow or convert type, set NOT NULL, remove a default, add unique index or constraint, drop plain index |
  | `:breaking` | drop column, table, constraint or unique index, add NOT NULL column without a value, incompatible type change, add an identity to an existing column |

  ## Renames

  A rename comes only from an equal stable `id` on both sides or an explicit
  `renamed_from`. Anything else is an add and a drop; a diff never guesses. Once
  the new name exists, `renamed_from` has no effect and may stay in the manifest.

  ## Dropped columns

  Dropping or renaming a column that a domain still reads is an error
  (`:bound_column_drop`, `:bound_column_rename`), not an operation. A table is
  dropped only when the actual schema marks it `:managed`, which introspection
  does only for tables recorded by an earlier apply.
  """

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Comparison, Error, Type}

  @type operation :: %{
          required(:op) => atom(),
          required(:key) => String.t(),
          required(:classification) => :compatible | :review_required | :breaking,
          optional(atom()) => term()
        }
  @type result :: %{operations: [operation()], external_findings: [map()], warnings: [map()]}

  @column_facts [
    :name,
    :type,
    :nullable,
    :default,
    :max_length,
    :precision,
    :scale,
    :identity,
    :serial,
    :generated,
    :generated_expression
  ]

  # The order operations run in. Foreign keys are dropped before the keys they
  # reference and added after them; indexes come last, where a concurrent build
  # can run outside the transaction.
  @phases [
    :rename_table,
    :drop_foreign_key,
    :drop_constraint,
    :drop_index,
    :rename_column,
    :create_table,
    :add_column,
    :alter_column_type,
    :alter_column_nullability,
    :alter_column_default,
    :add_constraint,
    :add_foreign_key,
    :drop_column,
    :drop_table,
    :add_index
  ]

  @doc "Diffs a desired schema against an actual one."
  @spec diff(PhysicalSchema.t(), PhysicalSchema.t()) :: {:ok, result()} | {:error, Error.t()}
  def diff(%PhysicalSchema{} = desired, %PhysicalSchema{} = actual) do
    {managed, unmanaged} = Enum.split_with(desired.tables, &(&1.ownership == :managed))

    with {:ok, table_renames} <- table_renames(managed, desired, actual),
         renamed = rename_tables(actual, table_renames),
         {:ok, column_renames} <- column_renames(managed, renamed),
         renamed = rename_columns(renamed, column_renames),
         {warnings, differences} =
           managed |> Comparison.differences(renamed) |> Enum.split_with(&unverified?/1),
         :ok <- validate_bound(differences, column_renames, desired.bindings) do
      dropped = dropped_tables(renamed, desired)

      operations =
        table_rename_operations(table_renames) ++
          column_rename_operations(column_renames) ++
          create_operations(differences, renamed, actual.dialect) ++
          Enum.flat_map(differences, &operations/1) ++
          Enum.map(dropped, &drop_table/1)

      {:ok,
       %{
         operations: Enum.sort_by(operations, &phase/1),
         external_findings:
           unmanaged |> Comparison.differences(actual) |> Enum.map(&Comparison.public/1),
         warnings: Enum.map(warnings, &Comparison.public/1)
       }}
    end
  end

  defp unverified?(%{kind: kind}), do: kind == :expression_unverified

  # Enum.sort_by/2 is stable, so operations of one phase keep their order.
  defp phase(%{op: op, constraint_type: "foreign_key"}) do
    phase = if op == :drop_constraint, do: :drop_foreign_key, else: :add_foreign_key
    phase_index(phase)
  end

  defp phase(%{op: op}), do: phase_index(op)

  defp phase_index(phase), do: Enum.find_index(@phases, &(&1 == phase))

  # Renames

  defp table_renames(managed, desired, actual) do
    declared = MapSet.new(desired.tables, &{&1.schema, &1.table})

    candidates =
      Enum.reject(actual.tables, &MapSet.member?(declared, {&1.schema, &1.table}))

    renames =
      for table <- managed,
          is_nil(PhysicalSchema.fetch_table(actual, table.schema, table.table)),
          same_schema = Enum.filter(candidates, &(&1.schema == table.schema)),
          source = rename_source(table, same_schema, & &1.table),
          do: %{schema: table.schema, from: source.table, to: table.table}

    unambiguous(renames, &{&1.schema, &1.from})
  end

  defp column_renames(managed, actual) do
    renames =
      for table <- managed,
          current = PhysicalSchema.fetch_table(actual, table.schema, table.table),
          declared = MapSet.new(table.columns, & &1.name),
          existing = MapSet.new(current.columns, & &1.name),
          candidates = Enum.reject(current.columns, &MapSet.member?(declared, &1.name)),
          column <- table.columns,
          not MapSet.member?(existing, column.name),
          source = rename_source(column, candidates, & &1.name),
          do: %{schema: table.schema, table: table.table, from: source.name, to: column.name}

    unambiguous(renames, &{&1.schema, &1.table, &1.from})
  end

  defp rename_source(item, candidates, name) do
    Enum.find(candidates, &(not is_nil(item.id) and &1.id == item.id)) ||
      Enum.find(candidates, &(name.(&1) == item.renamed_from))
  end

  defp unambiguous(renames, key) do
    case renames -- Enum.uniq_by(renames, key) do
      [] ->
        {:ok, renames}

      [duplicate | _] ->
        Error.error(:ambiguous_rename, "two names are renamed from the same source", duplicate)
    end
  end

  defp rename_tables(actual, renames) do
    names = Map.new(renames, &{{&1.schema, &1.from}, &1.to})

    tables =
      Enum.map(actual.tables, fn table ->
        table = %{table | table: Map.get(names, {table.schema, table.table}, table.table)}

        update_in(table.constraints.foreign_keys, fn foreign_keys ->
          Enum.map(foreign_keys, fn %{references: target} = key ->
            name = Map.get(names, {target.schema, target.table}, target.table)
            %{key | references: %{target | table: name}}
          end)
        end)
      end)

    %{actual | tables: PhysicalSchema.sort_tables(tables)}
  end

  defp rename_columns(actual, renames) do
    names = Map.new(renames, &{{&1.schema, &1.table, &1.from}, &1.to})

    rename = fn columns, owner ->
      Enum.map(columns, &Map.get(names, {owner.schema, owner.table, &1}, &1))
    end

    tables =
      Enum.map(actual.tables, fn table ->
        unique = Enum.map(table.constraints.unique, &%{&1 | columns: rename.(&1.columns, table)})

        foreign_keys =
          Enum.map(table.constraints.foreign_keys, fn %{references: target} = key ->
            target = %{target | columns: rename.(target.columns, target)}
            %{key | columns: rename.(key.columns, table), references: target}
          end)

        %{
          table
          | columns: Enum.map(table.columns, &%{&1 | name: hd(rename.([&1.name], table))}),
            primary_key: rename.(table.primary_key, table),
            indexes: Enum.map(table.indexes, &%{&1 | columns: rename.(&1.columns, table)}),
            constraints: %{table.constraints | unique: unique, foreign_keys: foreign_keys}
        }
      end)

    %{actual | tables: tables}
  end

  defp table_rename_operations(renames) do
    Enum.map(renames, fn rename ->
      operation(
        :rename_table,
        %{schema: rename.schema, table: rename.to},
        "#{rename.from}->#{rename.to}",
        {:review_required, "readers of the old table name fail"},
        %{from: rename.from, to: rename.to}
      )
    end)
  end

  defp column_rename_operations(renames) do
    Enum.map(renames, fn rename ->
      operation(
        :rename_column,
        rename,
        "#{rename.from}->#{rename.to}",
        {:review_required, "readers of the old column name fail"},
        %{from: rename.from, to: rename.to}
      )
    end)
  end

  # Domain bindings

  defp validate_bound(differences, renames, bindings) do
    dropped = for %{kind: :extra_column} = difference <- differences, do: difference

    with :ok <- unbound(dropped, & &1.name, bindings, :bound_column_drop, "dropped") do
      unbound(renames, & &1.from, bindings, :bound_column_rename, "renamed")
    end
  end

  defp unbound(changes, name, bindings, code, verb) do
    bound =
      for change <- changes,
          binding <- bindings,
          {binding.schema, binding.table, binding.column} ==
            {change.schema, change.table, name.(change)},
          do: binding

    if bound == [] do
      :ok
    else
      columns = bound |> Enum.map(&"#{&1.schema}.#{&1.table}.#{&1.column}") |> Enum.uniq()

      Error.error(code, "a column that a domain still reads cannot be #{verb}", %{
        columns: columns,
        members: Enum.map(bound, & &1.member)
      })
    end
  end

  # Tables

  defp dropped_tables(actual, desired) do
    retired =
      for %{ownership: :managed} = table <- actual.tables,
          is_nil(PhysicalSchema.fetch_table(desired, table.schema, table.table)),
          do: table

    retired |> referenced_first() |> Enum.reverse()
  end

  defp drop_table(table) do
    operation(:drop_table, table, nil, {:breaking, "the table and its rows are lost"}, %{})
  end

  # Tables are created after the tables they reference. A foreign key inside a
  # cycle is added once every table exists, except on SQLite, which cannot add
  # one later and accepts a reference to a table that does not exist yet.
  defp create_operations(differences, actual, dialect) do
    missing = for %{kind: :missing_table, desired: table} <- differences, do: table
    existing = MapSet.new(actual.tables, &{&1.schema, &1.table})

    {operations, _existing} =
      missing
      |> referenced_first()
      |> Enum.flat_map_reduce(existing, fn table, existing ->
        existing = MapSet.put(existing, {table.schema, table.table})

        {inline, deferred} =
          Enum.split_with(table.constraints.foreign_keys, fn key ->
            dialect == :sqlite or
              MapSet.member?(existing, {key.references.schema, key.references.table})
          end)

        added = Enum.map(deferred, &add_to_new_table(table, &1))
        indexes = Enum.map(table.indexes, &add_index_to_new_table(table, &1))

        {[create_table(table, inline) | added ++ indexes], existing}
      end)

    operations
  end

  # Depth-first, so a table follows everything it references outside a cycle.
  defp referenced_first(tables) do
    by_name = Map.new(tables, &{{&1.schema, &1.table}, &1})

    {ordered, _seen} = Enum.reduce(tables, {[], MapSet.new()}, &visit(&1, by_name, &2))
    Enum.reverse(ordered)
  end

  defp visit(table, by_name, {ordered, seen}) do
    name = {table.schema, table.table}

    if MapSet.member?(seen, name) do
      {ordered, seen}
    else
      {ordered, seen} =
        table.constraints.foreign_keys
        |> Enum.map(&Map.get(by_name, {&1.references.schema, &1.references.table}))
        |> Enum.reject(&is_nil/1)
        |> Enum.reduce({ordered, MapSet.put(seen, name)}, &visit(&1, by_name, &2))

      {[table | ordered], seen}
    end
  end

  defp create_table(table, foreign_keys) do
    operation(:create_table, table, nil, {:compatible, "the table is new"}, %{
      columns: Enum.map(table.columns, &facts/1),
      primary_key: table.primary_key,
      constraints: %{table.constraints | foreign_keys: foreign_keys}
    })
  end

  defp add_to_new_table(table, foreign_key) do
    constraint_operation(
      :add_constraint,
      table,
      "foreign_key",
      foreign_key,
      {:compatible, "the table is new"}
    )
  end

  defp add_index_to_new_table(table, index) do
    index_operation(
      :add_index,
      table,
      %{index | concurrently: false},
      {:compatible, "the table is new"}
    )
  end

  # Columns

  # Created tables are handled together, in create_operations/3.
  defp operations(%{kind: :missing_table}), do: []

  defp operations(%{kind: :missing_column, desired: column} = difference) do
    [
      operation(:add_column, difference, column.name, add_column_class(column), %{
        column: column.name,
        definition: facts(column)
      })
    ]
  end

  defp operations(%{kind: :extra_column, current: column} = difference) do
    [
      operation(
        :drop_column,
        difference,
        column.name,
        {:breaking, "the column and its values are lost"},
        %{column: column.name, definition: facts(column)}
      )
    ]
  end

  defp operations(%{kind: kind} = difference) when kind in [:type_mismatch, :length_mismatch] do
    class = Type.change(difference.current, difference.desired)
    [alter(:alter_column_type, difference, class)]
  end

  defp operations(%{kind: :nullability_mismatch} = difference) do
    class =
      if difference.desired.nullable,
        do: {:compatible, "the column accepts null"},
        else: {:review_required, "fails when a row holds null"}

    [alter(:alter_column_nullability, difference, class)]
  end

  defp operations(%{kind: :default_mismatch} = difference),
    do: [alter(:alter_column_default, difference, default_class(difference))]

  # Constraints and indexes

  defp operations(%{kind: :missing_constraint} = difference), do: [add_constraint(difference)]

  defp operations(%{kind: :constraint_mismatch} = difference),
    do: [drop_constraint(difference), add_constraint(difference)]

  defp operations(%{kind: :extra_constraint} = difference), do: [drop_constraint(difference)]
  defp operations(%{kind: :missing_index} = difference), do: [add_index(difference)]

  defp operations(%{kind: :index_mismatch} = difference),
    do: [drop_index(difference), add_index(difference)]

  defp operations(%{kind: :extra_index} = difference), do: [drop_index(difference)]

  defp add_column_class(column) do
    cond do
      column.nullable and not column.generated ->
        {:compatible, "the column is nullable"}

      column.default || column.identity || column.generated ->
        {:review_required, "existing rows are given a value, which may rewrite the table"}

      true ->
        {:breaking, "fails when the table has rows: the column is NOT NULL with no default"}
    end
  end

  defp default_class(%{desired: desired, current: current}) do
    cond do
      desired.generated != current.generated ->
        {:breaking, "a stored generated column cannot be changed in place"}

      desired.identity && (is_nil(current.identity) or current.serial) ->
        {:breaking, "a new identity starts at 1 and may repeat existing values"}

      desired.identity != current.identity ->
        {:review_required, "writers that rely on the old identity may fail"}

      is_nil(desired.default) ->
        {:review_required, "writers that omit the column no longer get a value"}

      true ->
        {:compatible, "only later rows use the default"}
    end
  end

  defp alter(op, difference, class) do
    operation(op, difference, difference.desired.name, class, %{
      column: difference.desired.name,
      from: facts(difference.current),
      to: facts(difference.desired)
    })
  end

  defp add_constraint(%{object: object} = difference) do
    class = {:review_required, "fails when existing rows violate it"}
    constraint_operation(:add_constraint, difference, object, difference.desired, class)
  end

  defp drop_constraint(%{object: object} = difference) do
    # The comparison names a primary key the catalog left unnamed.
    constraint =
      if object == "primary_key",
        do: %{difference.current | name: difference.name},
        else: difference.current

    class = {:breaking, "writes may rely on the constraint"}
    constraint_operation(:drop_constraint, difference, object, constraint, class)
  end

  defp constraint_operation(op, table, type, constraint, class) do
    suffix = constraint.name || Enum.join([type | Map.get(constraint, :columns, [])], "_")
    operation(op, table, suffix, class, %{constraint_type: type, constraint: constraint})
  end

  defp add_index(%{desired: index} = difference) do
    class =
      if index.unique,
        do: {:review_required, "fails when existing rows are not unique"},
        else: {:compatible, "a plain index"}

    index_operation(:add_index, difference, index, class)
  end

  defp drop_index(%{current: index} = difference) do
    class =
      if index.unique,
        do: {:breaking, "writes may rely on the uniqueness"},
        else: {:review_required, "queries may rely on the index"}

    index_operation(:drop_index, difference, index, class)
  end

  defp index_operation(op, table, index, class),
    do: operation(op, table, index.name, class, %{index: index})

  defp operation(op, table, suffix, {classification, reason}, payload) do
    path = [table.schema, table.table, suffix] |> Enum.reject(&is_nil/1) |> Enum.join(".")

    Map.merge(payload, %{
      op: op,
      key: "#{op}:#{path}",
      schema: table.schema,
      table: table.table,
      classification: classification,
      reason: reason
    })
  end

  defp facts(column), do: Map.take(column, @column_facts)
end
