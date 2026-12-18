defmodule Selecto.PhysicalSchema.Comparison do
  @moduledoc false

  # The one comparison behind Verify and Diff. Each difference carries the
  # compared items in `:desired` and `:current`, from which a diff builds its
  # operations and `public/1` builds a report entry.

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Expression, Type}

  # Findings that do not make a schema wrong: undeclared extras, and expressions
  # a database rewrote beyond what text comparison can confirm.
  @warnings [:extra_index, :extra_constraint, :expression_unverified]

  @doc "Differences of the desired tables from the actual schema, in order."
  def differences(tables, %PhysicalSchema{} = actual) do
    Enum.flat_map(tables, fn table ->
      case PhysicalSchema.fetch_table(actual, table.schema, table.table) do
        nil -> [difference(:missing_table, table, "table", table.table, table, nil)]
        current -> table_differences(table, current, actual.dialect)
      end
    end)
  end

  def warning?(%{kind: kind}), do: kind in @warnings

  @doc "A difference as plain report data."
  def public(difference) do
    %{
      kind: difference.kind,
      schema: difference.schema,
      table: difference.table,
      object: difference.object,
      name: difference.name,
      expected: describe(difference.kind, difference.object, difference.desired),
      actual: describe(difference.kind, difference.object, difference.current)
    }
  end

  defp difference(kind, table, object, name, desired, current) do
    %{
      kind: kind,
      schema: table.schema,
      table: table.table,
      object: object,
      name: name,
      desired: desired,
      current: current
    }
  end

  defp table_differences(table, current, dialect) do
    columns(table, current, dialect) ++
      primary_key(table, current) ++
      constraints(table, current, "unique", :unique, &same_unique?/2) ++
      checks(table, current, dialect) ++
      constraints(table, current, "foreign_key", :foreign_keys, &same_foreign_key?/2) ++
      indexes(table, current, dialect)
  end

  # Columns

  defp columns(table, current, dialect) do
    existing = Map.new(current.columns, &{&1.name, &1})
    declared = MapSet.new(table.columns, & &1.name)

    changed =
      Enum.flat_map(table.columns, fn column ->
        case Map.fetch(existing, column.name) do
          {:ok, actual} ->
            column
            |> column_kinds(actual, dialect)
            |> Enum.map(&difference(&1, table, "column", column.name, column, actual))

          :error ->
            [difference(:missing_column, table, "column", column.name, column, nil)]
        end
      end)

    extra =
      for column <- current.columns,
          not MapSet.member?(declared, column.name),
          do: difference(:extra_column, table, "column", column.name, nil, column)

    changed ++ extra
  end

  defp column_kinds(column, actual, dialect) do
    size =
      cond do
        not Type.satisfies?(column.type, actual.type, dialect) -> [:type_mismatch]
        not same_size?(column, actual, dialect) -> [:length_mismatch]
        true -> []
      end

    nullability = if column.nullable == actual.nullable, do: [], else: [:nullability_mismatch]
    default = if same_default?(column, actual, dialect), do: [], else: [:default_mismatch]
    unverified = if same_expression?(column, actual), do: [], else: [:expression_unverified]

    size ++ nullability ++ default ++ unverified
  end

  # SQLite does not enforce a declared size. Elsewhere a manifest that declares
  # no size asserts none, but `text` asserts that there is no limit.
  defp same_size?(_column, _actual, :sqlite), do: true

  defp same_size?(%{type: "text"}, actual, _dialect), do: is_nil(actual.max_length)

  defp same_size?(%{type: "string", max_length: length}, actual, _dialect),
    do: is_nil(length) or length == actual.max_length

  defp same_size?(%{type: "decimal", precision: precision} = column, actual, _dialect) do
    is_nil(precision) or
      (precision == actual.precision and (column.scale || 0) == (actual.scale || 0))
  end

  defp same_size?(_column, _actual, _dialect), do: true

  # SQLite generates a whole-number key without recording an identity.
  defp same_default?(column, actual, dialect) do
    same_identity? = dialect == :sqlite or column.identity == actual.identity

    same_identity? and column.generated == actual.generated and
      Expression.normalize_default(column.default, column.type) ==
        Expression.normalize_default(actual.default, column.type)
  end

  defp same_expression?(%{generated: true} = column, %{generated: true} = actual) do
    Expression.normalize(column.generated_expression) ==
      Expression.normalize(actual.generated_expression)
  end

  defp same_expression?(_column, _actual), do: true

  # Constraints

  defp primary_key(%{primary_key: same}, %{primary_key: same}), do: []

  defp primary_key(table, current) do
    kind = if current.primary_key == [], do: :missing_constraint, else: :constraint_mismatch

    [
      difference(
        kind,
        table,
        "primary_key",
        current.primary_key_name || table.primary_key_name || table.table <> "_pkey",
        %{name: table.primary_key_name, columns: table.primary_key},
        %{name: current.primary_key_name, columns: current.primary_key}
      )
    ]
  end

  defp constraints(table, current, object, key, same?) do
    table.constraints
    |> Map.fetch!(key)
    |> match(Map.fetch!(current.constraints, key), same?)
    |> Enum.map(fn {kind, desired, actual} ->
      kind = Map.fetch!(constraint_kinds(), kind)
      difference(kind, table, object, (desired || actual).name, desired, actual)
    end)
  end

  defp constraint_kinds do
    %{
      missing: :missing_constraint,
      mismatch: :constraint_mismatch,
      extra: :extra_constraint
    }
  end

  defp same_unique?(desired, actual), do: Enum.sort(desired.columns) == Enum.sort(actual.columns)

  defp same_foreign_key?(desired, actual) do
    pairs(desired) == pairs(actual) and
      {desired.references.schema, desired.references.table} ==
        {actual.references.schema, actual.references.table} and
      {desired.on_delete, desired.on_update} == {actual.on_delete, actual.on_update}
  end

  defp pairs(key), do: key.columns |> Enum.zip(key.references.columns) |> Enum.sort()

  # SQLite's catalog has no check constraints to compare. Elsewhere a check is
  # identified by its name; text that cannot be confirmed equal is a warning.
  defp checks(_table, _current, :sqlite), do: []

  defp checks(table, current, _dialect) do
    existing = Map.new(current.constraints.check, &{&1.name, &1})

    declared =
      Enum.flat_map(table.constraints.check, fn check ->
        case Map.fetch(existing, check.name) do
          :error -> [difference(:missing_constraint, table, "check", check.name, check, nil)]
          {:ok, actual} -> unverified_check(table, check, actual)
        end
      end)

    names = Enum.map(table.constraints.check, & &1.name)

    extra =
      for check <- current.constraints.check,
          check.name not in names,
          do: difference(:extra_constraint, table, "check", check.name, nil, check)

    declared ++ extra
  end

  defp unverified_check(table, check, actual) do
    if Expression.normalize(check.expression) == Expression.normalize(actual.expression) do
      []
    else
      [difference(:expression_unverified, table, "check", check.name, check, actual)]
    end
  end

  # Indexes

  defp indexes(table, current, dialect) do
    matched = match(table.indexes, current.indexes, &same_index?(&1, &2, dialect))

    changed =
      Enum.map(matched, fn {kind, desired, actual} ->
        kind =
          case kind do
            :missing -> :missing_index
            :mismatch -> :index_mismatch
            :extra -> :extra_index
          end

        difference(kind, table, "index", (desired || actual).name, desired, actual)
      end)

    changed ++ unverified_predicates(table, current, dialect)
  end

  defp same_index?(desired, actual, dialect) do
    desired.columns == actual.columns and desired.unique == actual.unique and
      desired.partial == actual.partial and
      (dialect == :sqlite or desired.method == actual.method)
  end

  defp unverified_predicates(table, current, dialect) do
    for desired <- table.indexes,
        desired.partial,
        actual = Enum.find(current.indexes, &(&1.name == desired.name)),
        same_index?(desired, actual, dialect),
        Expression.normalize(desired.predicate) != Expression.normalize(actual.predicate),
        do: difference(:expression_unverified, table, "index", desired.name, desired, actual)
  end

  # Pairs items by name first, then the rest by structure: a constraint that does
  # the declared job under another name satisfies it.
  defp match(desired, actual, same?) do
    {named, unnamed} =
      Enum.split_with(desired, fn item ->
        not is_nil(item.name) and Enum.any?(actual, &(&1.name == item.name))
      end)

    by_name = Enum.map(named, fn item -> {item, Enum.find(actual, &(&1.name == item.name))} end)
    rest = actual -- Enum.map(by_name, &elem(&1, 1))

    mismatched =
      for {item, found} <- by_name, not same?.(item, found), do: {:mismatch, item, found}

    {missing, extra} =
      Enum.reduce(unnamed, {[], rest}, fn item, {missing, rest} ->
        case Enum.find(rest, &same?.(item, &1)) do
          nil -> {[{:missing, item, nil} | missing], rest}
          found -> {missing, rest -- [found]}
        end
      end)

    mismatched ++ Enum.reverse(missing) ++ Enum.map(extra, &{:extra, nil, &1})
  end

  # Report data

  defp describe(_kind, _object, nil), do: nil
  defp describe(:missing_table, _object, _table), do: "present"
  defp describe(:type_mismatch, _object, column), do: column.type

  defp describe(:length_mismatch, _object, column),
    do: Map.take(column, [:type, :max_length, :precision, :scale])

  defp describe(:nullability_mismatch, _object, column), do: %{nullable: column.nullable}

  defp describe(:default_mismatch, _object, column),
    do: Map.take(column, [:default, :identity, :generated])

  defp describe(_kind, "column", column),
    do: Map.take(column, [:type, :nullable, :default, :generated_expression])

  defp describe(_kind, "index", index),
    do: Map.take(index, [:columns, :unique, :method, :partial, :predicate])

  defp describe(_kind, _constraint, constraint), do: Map.delete(constraint, :name)
end
