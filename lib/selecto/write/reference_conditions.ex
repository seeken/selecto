defmodule Selecto.Write.ReferenceConditions do
  @moduledoc false

  # What the adapters share about `metadata.reference_conditions`: the checks of a
  # key that names a row of one table or of another one, by the `conditions` of the
  # associations that take it there (a note on a customer or on a vendor).
  #
  # Each check has the key (`field`), its associations and a `mode`. `:parent`: a graph
  # takes the key from the row above, and the associations are those that name its
  # table. `:stored`: the write changes a field that the conditions read and leaves the
  # key as it is stored, or it gives the key and that is a declared foreign key
  # (`foreign_key?`), whose own guard asks for a row of one table only. One association
  # must find a row that meets its conditions.
  #
  # The database compares, as in a read, with the row as the statement leaves it: in
  # the statement's own RETURNING, so that a row that fails refuses the whole write. An
  # upsert checks its update part in DO UPDATE ... WHERE, where alone it is known that
  # a stored row was found. A database that takes no subquery there reads the row again in
  # the same transaction (`row/4`). So does every database for an update that changes
  # what the check reads of its own table: while it runs, a check sees either the old
  # rows or some of the new ones.
  #
  # A third mode, `:child`, checks that the association through which a graph writes the
  # row takes it to its parent (`Selecto.Write.AssociationRows`).
  #
  # A fourth, `:hidden`, refuses a new key that names a row which the filters of its table
  # (`required_filters` of the association's target) leave out: to the relation it is not
  # there. A key that is left as it is stored may name one.
  # A fifth, `:tenant`, checks that the row which a key names has the tenant of the
  # row that holds the key, where the host admits several. That is its own tenant column
  # (`pairs`), or that of the nearest row above it (`above`), which the same write holds.
  #
  # A write that is held to a tenant and does not give such a value is refused before it
  # comes here. Without a tenant, a value that is not known before the write (an
  # expression, or a field that an insert leaves to the database) is not compared. Nor is
  # a row whose key and condition fields the write does not touch.

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.TableFilters, as: FilteredTable
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Domain.JoinConditions
  alias Selecto.Domain.TableFilters
  alias Selecto.SQL.Params
  alias Selecto.SqlName
  alias Selecto.Write.{AssociationRows, Command, ReferenceGuards}

  @truth "selecto_reference_truth"
  @read "selecto_reference_"
  @parent "selecto_fk_parent"
  @above "selecto_row_above_"

  @typedoc "Compares a tenant column with the bound tenant: `(guard, column, offset) -> {text, params}`."
  @type tenant :: (map(), String.t(), non_neg_integer() -> {String.t(), [term()]})

  @doc """
  Runs the statement, with the check of the rows that it writes in its RETURNING, and
  takes that column out of the result.
  """
  @spec run(map(), Command.t(), module(), tenant(), (map() -> {:ok, map()} | {:error, term()})) ::
          {:ok, map()} | {:error, term()}
  def run(
        statement,
        %Command{metadata: %{reference_conditions: _}} = command,
        adapter,
        tenant,
        fun
      ) do
    case text(command, :written, adapter, tenant, length(statement.params)) do
      nil ->
        with {:ok, result} <- fun.(statement),
             do: updated(result, checks(command, :conflict) != [])

      {text, params} ->
        if reads_written?(command) do
          columns = columns(command)
          read = columns |> Enum.with_index(1) |> Enum.map_join(", ", &read_column(&1, adapter))

          with {:ok, result} <- fun.(%{statement | text: returning(statement, command, read)}),
               do: reread(result, command, columns, adapter, tenant, fun)
        else
          truth = "CASE WHEN #{text} THEN 1 ELSE 0 END AS #{@truth}"

          checked = %{
            statement
            | text: returning(statement, command, truth),
              params: statement.params ++ params
          }

          with {:ok, result} <- fun.(checked),
               {:ok, result} <- verify(result),
               do: updated(result, checks(command, :conflict) != [])
        end
    end
  end

  def run(statement, _command, _adapter, _tenant, fun), do: fun.(statement)

  defp returning(statement, command, columns) do
    returning? = command.returning != :none or Map.has_key?(command.metadata, :post_image)
    statement.text <> if(returning?, do: ", ", else: " RETURNING ") <> columns
  end

  # An update that assigns a field that its check reads of a row of the same table.
  defp reads_written?(%Command{operation: :update} = command) do
    assigned = Enum.map(command.assignments, &to_string(&1.field))

    {children, references} = command |> checks(:written) |> Enum.split_with(&child?/1)

    references
    |> Enum.flat_map(& &1.associations)
    |> Enum.any?(fn association ->
      tenant = if association.tenant, do: [association.tenant.tenant_field], else: []

      read =
        [association.target_field | tenant] ++
          TableFilters.columns(association[:filtered]) ++
          Enum.map(association.pairs, &elem(&1, 1)) ++
          if(association.above, do: [association.above.target], else: []) ++
          Enum.map(association.conditions, & &1.right)

      own_table?(association, command) and Enum.any?(read, &(to_string(&1) in assigned))
    end) or
      Enum.any?(children, fn %{association: association} ->
        AssociationRows.own_table?(association) and
          Enum.any?(AssociationRows.parent_columns(association), &(&1 in assigned))
      end)
  end

  defp reads_written?(_command), do: false

  defp own_table?(association, command),
    do: table(association.relation) == table(command.relation)

  defp table(relation), do: relation |> to_string() |> String.split(".") |> List.last()

  defp read_column({column, index}, adapter),
    do: "CAST(#{SqlName.name(adapter, column)} AS TEXT) AS #{@read}#{index}"

  # Looks for a stored row with the values of each written one that meets the checks.
  # Rows with the same values give the same answer, so the table needs no key.
  defp reread(%{columns: names, rows: rows} = result, command, columns, adapter, tenant, fun) do
    kept = length(names) - length(columns)
    {rows, written} = rows |> Enum.map(&Enum.split(&1, kept)) |> Enum.unzip()

    result =
      Map.merge(result, %{
        columns: Enum.take(names, kept),
        rows: if(kept == 0, do: [], else: rows),
        num_rows: length(written)
      })

    written
    |> Enum.uniq()
    |> Enum.chunk_every(500)
    |> Enum.reduce_while({:ok, result}, fn rows, ok ->
      case fun.(failed(rows, command, columns, adapter, tenant)) do
        {:ok, %{rows: [[0]]}} -> {:cont, ok}
        {:ok, _failed} -> {:halt, ReferenceGuards.refused()}
        error -> {:halt, error}
      end
    end)
  end

  defp failed(rows, command, columns, adapter, tenant) do
    params = Enum.concat(rows)
    {check, added} = row(command, adapter, tenant, offset: length(params))
    width = length(columns)

    values =
      Enum.map_join(0..(length(rows) - 1), " UNION ALL ", fn row ->
        "SELECT " <>
          Enum.map_join(1..width, ", ", fn index ->
            marker = adapter.placeholder(row * width + index)
            "CAST(#{marker} AS TEXT) AS #{@read}#{index}"
          end)
      end)

    same =
      columns
      |> Enum.with_index(1)
      |> Enum.map_join(" AND ", fn {column, index} ->
        stored =
          "CAST(#{SqlName.name(adapter, table(command.relation))}.#{SqlName.name(adapter, column)} AS TEXT)"

        written = "#{@read}written.#{@read}#{index}"
        "(#{stored} = #{written} OR (#{stored} IS NULL AND #{written} IS NULL))"
      end)

    relation = command.relation |> to_string() |> String.split(".")

    %{
      text:
        "SELECT count(*) FROM (#{values}) AS #{@read}written WHERE NOT EXISTS (SELECT 1 FROM " <>
          Enum.map_join(relation, ".", &SqlName.name(adapter, &1)) <>
          " WHERE #{same} AND #{check})",
      params: params ++ added
    }
  end

  @doc """
  Whether the check reads a row that the write does not hold: another session may
  change that one while the write waits for its own row.
  """
  @spec waits?(Command.t()) :: boolean()
  def waits?(%Command{metadata: %{reference_conditions: _}} = command) do
    Enum.any?([:written, :conflict], fn place ->
      Enum.any?(checks(command, place), &(&1.mode in [:stored, :tenant, :hidden]))
    end)
  end

  def waits?(_command), do: false

  @doc """
  Whether one statement can check the rows of all these commands (`row/4` of any of
  them), each written by its own values.
  """
  @spec together?([Command.t()]) :: boolean()
  def together?(commands) do
    checks = Enum.map(commands, &checks(&1, :written))

    length(Enum.uniq(checks)) <= 1 and
      not Enum.any?(Enum.zip(commands, checks), fn {command, checks} ->
        Enum.any?(checks, fn
          %{mode: :child, association: association} -> AssociationRows.own_table?(association)
          check -> Enum.any?(check.associations, &own_table?(&1, command))
        end)
      end)
  end

  @kinds for(
           op <- ~w(insert update upsert)a,
           mode <- ~w(stored parent child tenant hidden)a,
           do: {op, mode}
         ) ++
           [upsert: :conflict]

  @doc """
  The kinds of checks: the operation with the mode, or with `:conflict` for the row that
  an upsert finds. An adapter that makes its checks with `run/5` reports this list as its
  `reference_conditions`. One that makes them itself writes out those that it makes, so
  that a kind that is added here is refused until the adapter makes it too.
  """
  @spec kinds() :: [{atom(), atom()}]
  def kinds, do: @kinds

  @doc "The kinds of the checks that the write needs."
  @spec kinds(Command.t()) :: [{atom(), atom()}]
  def kinds(%Command{metadata: %{reference_conditions: _}} = command) do
    written = for check <- checks(command, :written), do: {command.operation, check.mode}
    conflict = for _check <- checks(command, :conflict), do: {command.operation, :conflict}
    Enum.uniq(written ++ conflict)
  end

  def kinds(_command), do: []

  @doc "Whether the write needs a check of a row that it writes."
  @spec checks?(Command.t()) :: boolean()
  def checks?(command), do: kinds(command) != []

  @doc """
  The check of a written row, for a database that cannot make it in RETURNING: its text
  and params, or nil. The adapter reads the row again under the table's name. `lock:`
  is a locking clause for the rows that the check finds, `as:` another name of the row.
  """
  @spec row(Command.t(), module(), tenant(), keyword()) :: {String.t(), [term()]} | nil
  def row(command, adapter, tenant, opts \\ []) do
    text(command, :written, adapter, tenant, Keyword.get(opts, :offset, 0), opts)
  end

  @doc "The columns of a written row that `row/4` reads. Rows that share them share its answer."
  @spec columns(Command.t()) :: [String.t()]
  def columns(command) do
    command
    |> checks(:written)
    |> Enum.flat_map(fn
      %{mode: :child, association: association} ->
        AssociationRows.columns(association)

      check ->
        [check.field | Enum.flat_map(check.associations, &association_columns/1)]
    end)
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  defp association_columns(association),
    do:
      Enum.map(association.pairs, &elem(&1, 0)) ++
        if(association.above, do: [hd(association.above.steps).child_key], else: []) ++
        Enum.map(association.conditions, & &1.left)

  @doc "Whether an upsert gives `field`, one of `metadata.stored_tenants`, no value."
  @spec no_tenant?(Command.t(), term()) :: boolean()
  def no_tenant?(%Command{assignments: assignments}, field) do
    Enum.any?(
      assignments,
      &(to_string(&1.field) == to_string(field) and &1.value == {:literal, nil})
    )
  end

  @doc "The update that an upsert makes of the row that it found, with the checks of that part."
  @spec update_part(Command.t()) :: Command.t()
  def update_part(%Command{operation: :upsert, metadata: metadata} = command) do
    fields = metadata |> Map.get(:upsert_update_fields, []) |> Enum.map(&to_string/1)

    stored =
      metadata
      |> Map.get(:reference_conditions, [])
      |> Enum.filter(&(&1.mode in [:stored, :tenant]))

    %{
      command
      | operation: :update,
        assignments: Enum.filter(command.assignments, &(to_string(&1.field) in fields)),
        metadata: Map.put(metadata, :reference_conditions, stored)
    }
  end

  @doc "The condition under which an upsert may update the row that it found, or nil."
  @spec conflict(Command.t(), module(), tenant(), non_neg_integer()) ::
          {String.t(), [term()]} | nil
  def conflict(%Command{operation: :upsert} = command, adapter, tenant, offset),
    do: text(command, :conflict, adapter, tenant, offset)

  def conflict(_command, _adapter, _tenant, _offset), do: nil

  # An upsert writes one row, unless the condition of its update part does not hold.
  defp updated(%{num_rows: 0}, true), do: ReferenceGuards.refused()
  defp updated(result, _checked?), do: {:ok, result}

  defp verify(%{columns: columns, rows: rows} = result) do
    index = length(columns) - 1

    if List.last(columns) == @truth and Enum.all?(rows, &(Enum.at(&1, index) == 1)) do
      kept = List.delete_at(columns, index)
      rows = if kept == [], do: [], else: Enum.map(rows, &List.delete_at(&1, index))
      {:ok, %{result | columns: kept, rows: rows}}
    else
      ReferenceGuards.refused()
    end
  end

  defp text(command, place, adapter, tenant, offset, opts \\ []) do
    case checks(command, place) do
      [] ->
        nil

      checks ->
        query = %{
          selecto: %Selecto{adapter: adapter, domain: %{}, config: %{columns: %{}}, set: %{}},
          row: row_alias(command, place, Keyword.get(opts, :as)),
          tenant: tenant,
          lock: Keyword.get(opts, :lock, "")
        }

        {texts, {params, _offset}} =
          Enum.map_reduce(checks, {[], offset}, &check(&1, query, &2))

        {Enum.join(texts, " AND "), params}
    end
  end

  defp checks(command, place) do
    written = written(command, place)

    command.metadata
    |> Map.get(:reference_conditions, [])
    |> Enum.filter(&(place in places(&1, command)))
    |> Enum.flat_map(&List.wrap(compared(&1, command, place, written)))
  end

  defp child?(check), do: check.mode == :child

  defp places(%{mode: mode}, %Command{operation: operation})
       when mode in [:parent, :child, :hidden] and operation != :delete,
       do: [:written]

  defp places(%{mode: :stored}, %Command{operation: :update}), do: [:written]
  defp places(%{mode: :stored} = check, %Command{operation: :insert}), do: inserted(check)

  defp places(%{mode: :stored} = check, %Command{operation: :upsert}),
    do: [:conflict | inserted(check)]

  defp places(%{mode: :tenant}, %Command{operation: :upsert}), do: [:conflict, :written]
  defp places(%{mode: :tenant}, %Command{operation: type}) when type != :delete, do: [:written]
  defp places(_check, _command), do: []

  # A new row has no stored key: only one that the write gives is checked.
  defp inserted(check), do: if(check.foreign_key?, do: [:written], else: [])

  # The fields that the write assigns, of an upsert's update part those that it
  # updates, and whether their values are known.
  defp written(%Command{assignments: assignments} = command, place) do
    updated =
      if place == :conflict,
        do: command.metadata |> Map.get(:upsert_update_fields, []) |> Enum.map(&to_string/1)

    for %{field: field, value: value} <- assignments,
        field = to_string(field),
        updated == nil or field in updated,
        into: %{},
        do: {field, match?({kind, _value} when kind in [:literal, :bound, :context], value)}
  end

  # The check with the conditions that can be compared, or nil when it says nothing.
  defp compared(%{mode: mode} = check, _command, _place, _written) when mode in [:child, :hidden],
    do: check

  defp compared(check, command, place, written) do
    stored? = place == :conflict or command.operation == :update
    key? = Map.has_key?(written, to_string(check.field))

    associations =
      for association <- check.associations do
        conditions =
          Enum.filter(association.conditions, &Map.get(written, to_string(&1.left), stored?))

        %{association | conditions: conditions}
      end

    touched? =
      Enum.any?(associations, fn association ->
        Enum.any?(association.conditions, &Map.has_key?(written, to_string(&1.left)))
      end)

    # One without any conditions takes every row that has the key.
    known? =
      Enum.zip_with(
        check.associations,
        associations,
        &(&1.conditions == [] or &2.conditions != [])
      )

    needed? =
      cond do
        check.mode == :parent -> touched?
        check.mode == :tenant and key? -> not null_key?(check, command)
        check.mode == :tenant -> check.generated? and command.operation != :update
        key? -> check.foreign_key? and not null_key?(check, command)
        true -> touched? and stored?
      end

    if needed? and Enum.all?(known?), do: %{check | associations: associations}
  end

  # A key of NULL names no row.
  defp null_key?(check, command) do
    Enum.any?(
      command.assignments,
      &(to_string(&1.field) == to_string(check.field) and &1.value == {:literal, nil})
    )
  end

  # In DO UPDATE the new value of a column is EXCLUDED's. Elsewhere the table's name
  # stands for the row as it is written.
  defp row_alias(command, place, name) do
    written = written(command, place)
    table = name || table(command.relation)

    fn field ->
      if place == :conflict and Map.has_key?(written, to_string(field)),
        do: "excluded",
        else: table
    end
  end

  defp check(%{mode: :child, association: association}, query, {params, offset}) do
    {text, added} = AssociationRows.text(association, query.selecto.adapter, query.row, offset)
    {"(" <> text <> ")", {params ++ added, offset + length(added)}}
  end

  defp check(%{mode: :hidden, associations: [association]} = check, query, acc) do
    {params, offset} = acc

    {filter, added} =
      query.selecto
      |> FilteredTable.condition(association.filtered, @parent)
      |> List.wrap()
      |> Params.finalize(adapter: query.selecto.adapter, offset: offset)

    where =
      [key(association, check, query)] ++
        pairs(association.pairs, association, query) ++
        conditions(association, query) ++ ["CASE WHEN #{filter} THEN 1 ELSE 0 END = 0"]

    {"NOT #{exists(association, where, query)}", {params ++ added, offset + length(added)}}
  end

  defp check(check, query, acc) do
    {found, acc} = Enum.map_reduce(check.associations, acc, &association(&1, check, query, &2))

    # A row may be written before the one that shares its own key.
    absent =
      if check.own_key?,
        do: [
          "NOT (" <> Enum.map_join(check.associations, " OR ", &present(&1, check, query)) <> ")"
        ],
        else: []

    texts = [column(query, query.row.(check.field), check.field) <> " IS NULL" | found] ++ absent
    {"(" <> Enum.join(texts, " OR ") <> ")", acc}
  end

  defp association(association, check, query, {params, offset}) do
    {tenants, tenant_params} =
      case association.tenant do
        nil ->
          {[], []}

        guard ->
          {text, params} =
            query.tenant.(guard, column(query, @parent, guard.tenant_field), offset)

          {[text], params}
      end

    where =
      [key(association, check, query)] ++
        pairs(association.pairs, association, query) ++
        above(association, query) ++ tenants ++ conditions(association, query)

    {exists(association, where, query), {params ++ tenant_params, offset + length(tenant_params)}}
  end

  defp conditions(association, query) do
    Enum.flat_map(association.conditions, fn condition ->
      query.selecto
      |> JoinConditions.sql(
        [condition],
        query.row.(condition.left),
        @parent,
        association.relations
      )
      |> Enum.map(&"(#{IO.iodata_to_binary(&1)})")
    end)
  end

  # Another tenant's row counts as well, unless each tenant has its own of the key.
  defp present(association, check, query) do
    pairs = if association.key_per_tenant?, do: association.pairs, else: []
    where = [key(association, check, query) | pairs(pairs, association, query)]
    exists(association, where, query)
  end

  defp exists(association, where, %{lock: lock} = query) do
    relation = table_name(association.relation, query)

    "EXISTS (SELECT 1 FROM #{relation} AS #{@parent} WHERE #{Enum.join(where, " AND ")}#{lock})"
  end

  defp key(association, check, query),
    do:
      column(query, @parent, association.target_field) <>
        " = " <> column(query, query.row.(check.field), check.field)

  defp pairs(pairs, %{relations: relations}, query) do
    for {source, target} <- pairs do
      exact =
        ExactCompare.pair?(
          query.selecto,
          {relations.target, target},
          {relations.source, source}
        )

      column(query, @parent, target)
      |> ExactCompare.eq(column(query, query.row.(source), source), exact)
      |> IO.iodata_to_binary()
    end
  end

  # The tenant of the row above: read by the key that this row has of it, and on from
  # there where that row has no tenant column either.
  defp above(%{above: nil}, _query), do: []

  defp above(%{above: above, relations: relations}, query) do
    [first | _rest] = above.steps
    row = column(query, query.row.(first.child_key), first.child_key)

    tenant =
      above.steps
      |> Enum.zip(Enum.map(tl(above.steps), & &1.child_key) ++ [above.column])
      |> Enum.with_index(1)
      |> Enum.reduce(row, fn {{step, field}, index}, key ->
        name = "#{@above}#{index}"

        "(SELECT #{column(query, name, field)} FROM #{table_name(step.relation, query)} AS " <>
          "#{name} WHERE #{column(query, name, step.key)} = #{key})"
      end)

    exact =
      ExactCompare.pair?(
        query.selecto,
        {relations.target, above.target},
        {%{columns: %{}}, above.column}
      )

    [
      column(query, @parent, above.target)
      |> ExactCompare.eq(tenant, exact)
      |> IO.iodata_to_binary()
    ]
  end

  defp table_name(relation, %{selecto: selecto}),
    do: relation |> String.split(".") |> Enum.map_join(".", &SqlName.name(selecto.adapter, &1))

  defp column(%{selecto: selecto}, alias_name, field),
    do:
      IO.iodata_to_binary([
        Helpers.quote_identifier(selecto, alias_name),
        ".",
        SqlName.name(selecto.adapter, to_string(field))
      ])
end
