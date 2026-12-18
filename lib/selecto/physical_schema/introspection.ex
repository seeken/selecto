defmodule Selecto.PhysicalSchema.Introspection do
  @moduledoc """
  Reads a live database, through its adapter, into a `Selecto.PhysicalSchema`.

  The adapter's `introspect_table/3` output is converted here, so PostgreSQL's
  and SQLite's different shapes yield the same portable form. Introspection is a
  verification input; it never grants a permission.

  ## What SQLite does not report

  SQLite's catalog has no names for unique and foreign-key constraints, no check
  constraints and no index predicates. Such facts are left out (`name: nil`,
  `partial: true` with no predicate), and comparison does not assert them.

  An invalid index, left by a failed concurrent build, is not reported as
  existing: drop it before applying a plan that builds it again.
  """

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Error, Type}

  @sqlite_schema "main"

  @type scope ::
          PhysicalSchema.t()
          | [String.t() | %{schema: String.t(), table: String.t()}]
          | keyword()

  @doc """
  Introspects the tables in scope. A table that does not exist is left out.

  The scope is a desired schema (its tables and the names they are renamed
  from), a list of tables, or options:

    * `:desired` - a desired schema
    * `:tables` - more tables, as names or `%{schema: s, table: t}`
    * `:identities` - stable ids recorded by the last apply
      (`Selecto.PhysicalSchema.Apply.identities/2`). The tables they name are in
      scope and known to be managed.

  A table that is neither desired nor recorded is reported as `:external`, so a
  diff never proposes to drop it.
  """
  @spec introspect(module(), term(), scope()) ::
          {:ok, PhysicalSchema.t()} | {:error, Error.t()}
  def introspect(adapter, connection, %PhysicalSchema{} = desired),
    do: introspect(adapter, connection, desired: desired)

  def introspect(adapter, connection, scope) when is_list(scope) do
    opts = if scope != [] and Keyword.keyword?(scope), do: scope, else: [tables: scope]
    identities = Keyword.get(opts, :identities, [])
    dialect = dialect(adapter)

    with {:ok, existing} <- existing(adapter, connection, scope_tables(opts)),
         {:ok, tables} <- read_tables(adapter, connection, dialect, existing) do
      tables =
        tables
        |> Enum.map(&identify(&1, opts[:desired], identities))
        |> resolve_implicit_keys()

      {:ok, PhysicalSchema.new(dialect: dialect, tables: tables)}
    end
  end

  @doc "The plan dialect of an adapter, or `nil` when it has none."
  @spec dialect(module()) :: :postgresql | :sqlite | nil
  def dialect(adapter) do
    with true <- Code.ensure_loaded?(adapter) and function_exported?(adapter, :name, 0),
         name when name in [:postgresql, :postgres, :sqlite] <- adapter.name() do
      if name == :sqlite, do: :sqlite, else: :postgresql
    else
      _ -> nil
    end
  end

  @doc "The names of the tables that exist in a portable schema."
  @spec table_names(module(), term(), String.t()) ::
          {:ok, [String.t()] | :unknown} | {:error, Error.t()}
  def table_names(adapter, connection, schema) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :list_tables, 2) do
      case adapter.list_tables(connection, schema: native_schema(schema, dialect(adapter))) do
        {:ok, names} -> {:ok, Enum.map(names, &to_string/1)}
        {:error, reason} -> failed("could not list tables", %{schema: schema, reason: reason})
      end
    else
      {:ok, :unknown}
    end
  end

  @doc """
  Converts one adapter `introspect_table/3` result to a portable table.

  Options: `:dialect` (default: from the metadata's `source`), `:ownership`
  (default `:external`).
  """
  @spec from_adapter_table(map(), keyword()) :: PhysicalSchema.table()
  def from_adapter_table(metadata, opts \\ []) do
    dialect = Keyword.get_lazy(opts, :dialect, fn -> source_dialect(metadata[:source]) end)
    name = to_string(metadata.table_name)
    schema = portable_schema(metadata[:schema], dialect)
    primary_key = primary_key(metadata)
    indexes = metadata[:indexes] || []

    PhysicalSchema.table(%{
      schema: schema,
      table: name,
      ownership: Keyword.get(opts, :ownership, :external),
      columns: columns(metadata, primary_key, dialect),
      primary_key: primary_key,
      primary_key_name: get_in(metadata, [:primary_key_constraint, :name]),
      constraints: %{
        unique: unique_constraints(metadata, indexes),
        check: Enum.map(metadata[:check_constraints] || [], &Map.take(&1, [:name, :expression])),
        foreign_keys: foreign_keys(metadata[:foreign_keys] || [], schema, dialect)
      },
      indexes: indexes |> Enum.filter(&declared_index?/1) |> Enum.map(&index/1)
    })
  end

  # Scope

  defp scope_tables(opts) do
    desired =
      for table <- desired_tables(opts[:desired]),
          name <- [table.table, table.renamed_from],
          not is_nil(name),
          do: {table.schema, name}

    recorded = for %{schema: schema, table: table} <- opts[:identities] || [], do: {schema, table}

    listed =
      Enum.map(opts[:tables] || [], fn
        %{schema: schema, table: table} -> {schema, table}
        name -> {PhysicalSchema.default_schema(), to_string(name)}
      end)

    Enum.uniq(desired ++ recorded ++ listed)
  end

  defp desired_tables(nil), do: []
  defp desired_tables(%PhysicalSchema{tables: tables}), do: tables

  # Listing first matters: asking a database to describe a missing table can
  # abort the transaction an apply runs in.
  defp existing(adapter, connection, scope) do
    scope
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn {schema, wanted}, {:ok, found} ->
      case table_names(adapter, connection, schema) do
        {:ok, :unknown} -> {:cont, {:ok, found ++ wanted}}
        {:ok, names} -> {:cont, {:ok, found ++ Enum.filter(wanted, &(elem(&1, 1) in names))}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp read_tables(adapter, connection, dialect, tables) do
    Enum.reduce_while(tables, {:ok, []}, fn {schema, table}, {:ok, read} ->
      opts = [schema: native_schema(schema, dialect), include_associations: false]

      case adapter.introspect_table(connection, table, opts) do
        {:ok, metadata} ->
          {:cont, {:ok, [from_adapter_table(metadata, dialect: dialect) | read]}}

        {:error, reason} ->
          {:halt,
           failed("could not introspect table", %{schema: schema, table: table, reason: reason})}
      end
    end)
  end

  defp failed(message, details), do: Error.error(:introspection_failed, message, details)

  defp identify(table, desired, identities) do
    declared = desired && PhysicalSchema.fetch_table(desired, table.schema, table.table)

    recorded =
      Enum.find(identities, &(&1.schema == table.schema and &1.table == table.table))

    ids = if recorded, do: Map.new(recorded.columns, &{&1.column, &1.id}), else: %{}

    ownership =
      cond do
        declared -> declared.ownership
        recorded -> :managed
        true -> :external
      end

    %{
      table
      | id: recorded && recorded.id,
        ownership: ownership,
        columns: Enum.map(table.columns, &%{&1 | id: Map.get(ids, &1.name)})
    }
  end

  # SQLite may omit the referenced columns, meaning the parent's primary key.
  defp resolve_implicit_keys(tables) do
    keys = Map.new(tables, &{{&1.schema, &1.table}, &1.primary_key})

    Enum.map(tables, fn table ->
      update_in(table.constraints.foreign_keys, fn foreign_keys ->
        Enum.map(foreign_keys, &resolve_implicit_key(&1, keys))
      end)
    end)
  end

  defp resolve_implicit_key(%{references: %{columns: []} = target} = foreign_key, keys) do
    columns = Map.get(keys, {target.schema, target.table}, [])
    %{foreign_key | references: %{target | columns: columns}}
  end

  defp resolve_implicit_key(foreign_key, _keys), do: foreign_key

  # Schemas

  defp source_dialect(:sqlite), do: :sqlite
  defp source_dialect(source) when source in [:postgresql, :postgres], do: :postgresql
  defp source_dialect(_source), do: nil

  defp portable_schema(nil, _dialect), do: PhysicalSchema.default_schema()
  defp portable_schema(@sqlite_schema, :sqlite), do: PhysicalSchema.default_schema()
  defp portable_schema(schema, _dialect), do: to_string(schema)

  defp native_schema("public", :sqlite), do: @sqlite_schema
  defp native_schema(schema, _dialect), do: schema

  # Columns

  defp columns(metadata, primary_key, dialect) do
    facts = Map.new(metadata[:columns] || %{}, fn {name, facts} -> {to_string(name), facts} end)
    types = Map.new(metadata[:field_types] || %{}, fn {name, t} -> {to_string(name), t} end)
    names = Enum.map(metadata[:fields] || Map.keys(facts), &to_string/1)

    Enum.map(names, fn name ->
      column(name, Map.get(facts, name, %{}), types[name], name in primary_key, dialect)
    end)
  end

  defp column(name, facts, field_type, key?, dialect) do
    type = Type.canonical_or_unknown(facts[:physical_type] || facts[:type] || field_type)
    generated? = facts[:generated] == true
    default = if generated?, do: nil, else: facts[:default]
    serial? = is_binary(default) and default =~ ~r/\Anextval\(/i

    PhysicalSchema.column(
      Map.merge(size(type, facts, dialect), %{
        name: name,
        type: type,
        nullable: not key? and Map.get(facts, :nullable, true),
        default: if(serial?, do: nil, else: default),
        identity: if(serial?, do: :by_default, else: facts[:identity]),
        serial: serial?,
        generated: generated?,
        generated_expression: facts[:generated_expression]
      })
    )
  end

  # A catalog reports a precision for whole numbers too; only a text's length
  # and a decimal's precision and scale are facts here.
  defp size(type, facts, dialect) do
    facts = Map.merge(declared_size(facts[:declared_type]), facts)

    cond do
      type in ["string", "text"] ->
        %{max_length: facts[:max_length]}

      type == "decimal" and dialect == :sqlite ->
        %{precision: facts[:max_length] || facts[:precision], scale: facts[:scale]}

      type == "decimal" ->
        %{precision: facts[:precision], scale: facts[:scale]}

      true ->
        %{}
    end
  end

  # SQLite keeps the declaration, such as `VARCHAR(40)` or `DECIMAL(10, 2)`.
  defp declared_size(declaration) when is_binary(declaration) do
    case Regex.run(~r/\(\s*(\d+)\s*(?:,\s*(\d+)\s*)?\)/, declaration) do
      [_match, length] -> %{max_length: String.to_integer(length)}
      [_, size, scale] -> %{precision: String.to_integer(size), scale: String.to_integer(scale)}
      nil -> %{}
    end
  end

  defp declared_size(_declaration), do: %{}

  # Keys, constraints and indexes

  defp primary_key(metadata) do
    case metadata[:primary_key_constraint] do
      %{columns: [_ | _] = columns} -> names(columns)
      _ -> metadata[:primary_key] |> List.wrap() |> names()
    end
  end

  defp unique_constraints(metadata, indexes) do
    case metadata[:unique_constraints] do
      nil ->
        for %{origin: "u"} = index <- indexes,
            do: %{name: nil, columns: index_columns(index)}

      constraints ->
        Enum.map(constraints, &%{name: &1.name, columns: names(&1.columns)})
    end
  end

  # An index that only implements a constraint is reported as that constraint.
  defp declared_index?(index) do
    index[:origin] not in ["u", "pk"] and index[:constraint] != true and index[:valid] != false
  end

  defp index(index) do
    PhysicalSchema.index(%{
      name: index.name,
      columns: index_columns(index),
      unique: index[:unique] == true,
      method: index[:method] || "btree",
      predicate: index[:predicate],
      partial: index[:partial] == true
    })
  end

  defp index_columns(index) do
    Enum.map(index.columns, fn
      %{column: nil} -> "<expression>"
      %{column: column} -> to_string(column)
      column -> to_string(column)
    end)
  end

  defp foreign_keys(rows, schema, dialect) do
    rows
    |> Enum.group_by(&(&1[:constraint_name] || &1[:id]))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {_key, rows} ->
      rows = Enum.sort_by(rows, &(&1[:sequence] || 0))
      first = hd(rows)

      referenced =
        case first[:foreign_table_schema] do
          nil -> schema
          name -> portable_schema(name, dialect)
        end

      %{
        name: first[:constraint_name],
        columns: rows |> Enum.map(& &1.column_name) |> names(),
        references: %{
          schema: referenced,
          table: to_string(first.foreign_table_name),
          columns: rows |> Enum.map(& &1.foreign_column_name) |> Enum.reject(&is_nil/1) |> names()
        },
        on_delete: action(first[:on_delete]),
        on_update: action(first[:on_update])
      }
    end)
  end

  defp action(nil), do: "no_action"
  defp action(value), do: value |> to_string() |> String.downcase() |> String.replace(" ", "_")

  defp names(columns), do: Enum.map(columns, &to_string/1)
end
