defmodule Selecto.Write.AssociationRows do
  @moduledoc false

  # The rows that an association with a `where`, with `conditions` or to a table that states
  # filters of its own takes to one parent.
  # A write through that parent changes, deletes and leaves only such rows. The database
  # compares, as in a read of the association.
  #
  # In a predicate it is `{:associated, association}`: the stored row that is changed or
  # deleted. As a check of `metadata.reference_conditions` with the mode `:child` it is
  # the row as it is written (`Selecto.Write.ReferenceConditions`).
  #
  # `given`: the state of a collection is read before the parent is written. Until then
  # these are the values that the write gives to the parent's fields; nil after it.

  alias Selecto.Builder.{Association, ExactCompare}
  alias Selecto.Builder.TableFilters, as: FilteredTable
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.JoinConditions
  alias Selecto.Domain.TableFilters
  alias Selecto.SQL.Params
  alias Selecto.SqlName
  alias Selecto.Write.{Command, Error}

  @parent "selecto_association_parent"
  @flipped %{"eq" => :eq, "ne" => :neq, "lt" => :gt, "lte" => :gte, "gt" => :lt, "gte" => :lte}

  @type t :: map()

  @doc """
  The association `name` of the parent's `source`, or nil when it takes every child by
  its key. `edge`: `:parent` (its relation), `:parent_key`, `:child` and `:child_key`.
  """
  @spec new(map(), map(), term(), map(), map()) :: {:ok, t() | nil} | {:error, Error.t()}
  def new(source, schemas, name, child, edge) do
    association = declared(source, name) || %{}
    target = declared_schema(schemas, Core.map_value(association, :queryable))
    where = Core.map_value(association, :where) || %{}
    conditions = association |> Core.map_value(:conditions) |> JoinConditions.normalize()

    # The filters of the relation that the association names, which the child's own domain
    # need not state.
    filtered = if TableFilters.of(target) != [], do: target

    cond do
      where == %{} and conditions == [] and is_nil(filtered) ->
        {:ok, nil}

      between?(association, target, child) ->
        {:ok, nil}

      not where?(where) ->
        {:error,
         Error.new(
           :invalid_domain,
           "the where of association #{name} takes one value for each field",
           details: %{code: :invalid_association_where, association: to_string(name)}
         )}

      true ->
        association =
          edge
          |> Map.new(fn {key, value} -> {key, to_string(value)} end)
          |> Map.merge(%{
            where: where,
            conditions: conditions,
            pairs: pairs(association, source, child),
            filtered: filtered,
            given: nil
          })

        relations = %{
          source: compared_columns(source, parent_columns(association)),
          target: compared_columns(target || child, columns(association))
        }

        {:ok, Map.put(association, :relations, relations)}
    end
  end

  defp declared(source, name), do: named(Core.map_value(source, :associations), name)
  defp declared_schema(schemas, name), do: if(name, do: named(schemas, name))

  defp named(entries, name) when is_map(entries) do
    Enum.find_value(entries, fn {key, entry} ->
      if to_string(key) == to_string(name) and is_map(entry), do: entry
    end)
  end

  defp named(_entries, _name), do: nil

  # A `where` confines the target. The relationship of such an association may write the
  # table in between instead.
  defp between?(association, target, child) do
    through =
      Core.map_value(association, :through) || Core.map_value(association, :join_through)

    through != nil and target != nil and
      to_string(Core.map_value(target, :source_table)) !=
        to_string(Core.map_value(child, :source_table))
  end

  defp where?(where) when is_map(where) do
    Enum.all?(where, fn {_field, value} ->
      is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value) or
        match?({:ne, {:field, _other}}, value)
    end)
  end

  defp where?(_where), do: false

  defp compared_columns(relation, fields) do
    columns = Core.map_value(relation, :columns) || %{}

    %{
      source_table: Core.map_value(relation, :source_table),
      fields: relation |> Core.map_value(:fields) |> List.wrap() |> Enum.map(&to_string/1),
      columns:
        for({name, column} <- columns, to_string(name) in fields, into: %{}, do: {name, column})
    }
  end

  # A key alone does not say whose row it is where each tenant has its own.
  defp pairs(association, source, child) do
    [
      {Core.map_value(association, :source_scope_key),
       Core.map_value(association, :target_scope_key)},
      {Core.map_value(source, :tenant_field), Core.map_value(child, :tenant_field)}
    ]
    |> Enum.reject(fn {parent, child} -> is_nil(parent) or is_nil(child) end)
    |> Enum.map(fn {parent, child} -> {to_string(parent), to_string(child)} end)
    |> Enum.uniq()
  end

  @doc "The association as it is before `parent` is written."
  @spec before(t() | nil, Command.t()) :: t() | nil
  def before(nil, _parent), do: nil

  def before(association, %Command{operation: operation, assignments: assignments}) do
    read = Enum.map(association.conditions, & &1.left)

    given =
      for %{field: field, value: value} <- assignments,
          operation != :insert,
          field = to_string(field),
          field in read,
          into: %{},
          do: {field, literal(value)}

    %{association | given: if(given != %{}, do: given)}
  end

  defp literal({:literal, value}), do: {:ok, value}
  defp literal({:mutation, {:literal, value, _type}}), do: {:ok, value}
  defp literal(_expression), do: :unknown

  @doc "The predicate for the time after the parents are written."
  @spec written(term()) :: term()
  def written({:associated, association}), do: {:associated, %{association | given: nil}}
  def written({:and, predicates}), do: {:and, Enum.map(predicates, &written/1)}
  def written(predicate), do: predicate

  @doc "`predicate`, and that the association takes the row."
  @spec narrow(term(), t() | nil) :: term()
  def narrow(predicate, nil), do: predicate
  def narrow(nil, association), do: {:associated, association}
  def narrow(predicate, association), do: {:and, [predicate, {:associated, association}]}

  @doc """
  The condition for a stored row under the name `alias`, or under that of its table.
  `compile` writes a portable predicate, as for the other conditions of the write.
  """
  @spec condition(t(), module(), String.t() | nil, non_neg_integer(), fun()) ::
          {:ok, %{text: String.t(), params: [term()]}} | {:error, Error.t()}
  def condition(association, adapter, alias, offset, compile) do
    given = association.given || %{}
    {known, stored} = Enum.split_with(association.conditions, &is_map_key(given, &1.left))
    unknown = Enum.find(known, &(given[&1.left] == :unknown))

    if unknown do
      {:error,
       Error.new(:validation, "an association reads a field that the same write computes",
         details: %{code: :required_data_rule_pending, field: unknown.left}
       )}
    else
      {text, params} =
        text(%{association | conditions: stored}, adapter, fn _field -> alias end, offset)

      Enum.reduce_while(known, {:ok, %{text: text, params: params}}, fn condition, {:ok, acc} ->
        {:ok, value} = given[condition.left]

        case compile.(compared(condition, value), offset + length(acc.params)) do
          {:ok, %{text: text, params: params}} ->
            text = Enum.join(Enum.reject([acc.text, "(#{text})"], &(&1 == "")), " AND ")
            {:cont, {:ok, %{text: text, params: acc.params ++ params}}}

          error ->
            {:halt, error}
        end
      end)
    end
  end

  # A NULL compares with nothing. An open end is a NULL of the child.
  defp compared(%{right: right} = condition, value) do
    field = {:field, right}
    open = if condition[:open], do: [{:is_null, field}], else: []

    case {value, open} do
      {nil, []} -> {:and, [{:is_null, field}, {:not_null, field}]}
      {nil, [null]} -> null
      {value, open} -> {:or, [{@flipped[condition.op], field, {:literal, value}} | open]}
    end
  end

  @doc "The condition for a row, whose alias `row` gives for each field, with its params."
  @spec text(t(), module(), (String.t() -> String.t() | nil), non_neg_integer()) ::
          {String.t(), [term()]}
  def text(association, adapter, row, offset) do
    %{relations: relations} = association
    selecto = %Selecto{adapter: adapter, domain: %{}, config: %{columns: %{}}, set: %{}}
    name = fn field -> row.(field) || table(association.child) end

    where =
      Enum.flat_map(association.where, fn {field, _value} = entry ->
        Association.policy_conditions(
          selecto,
          name.(to_string(field)),
          Map.new([entry]),
          relations.target
        )
      end)

    filters =
      if association.filtered,
        do: [FilteredTable.condition(selecto, association.filtered, name.(association.child_key))],
        else: []

    {where, params} =
      (where ++ filters)
      |> Enum.map(&["(", &1, ")"])
      |> Enum.intersperse(" AND ")
      |> Params.finalize(adapter: adapter, offset: offset)

    {Enum.join(Enum.reject([where, parent(association, selecto, name)], &(&1 == "")), " AND "),
     params}
  end

  defp parent(%{conditions: []}, _selecto, _name), do: ""

  defp parent(%{relations: relations} = association, selecto, name) do
    conditions =
      Enum.flat_map(association.conditions, fn condition ->
        JoinConditions.sql(selecto, [condition], @parent, name.(condition.right), relations)
      end)

    keys =
      for {parent, child} <- [{association.parent_key, association.child_key} | association.pairs] do
        exact =
          ExactCompare.pair?(selecto, {relations.source, parent}, {relations.target, child})

        ExactCompare.eq(
          column(selecto, @parent, parent),
          column(selecto, name.(child), child),
          exact
        )
      end

    "EXISTS (SELECT 1 FROM #{relation(selecto, association.parent)} AS #{@parent} WHERE " <>
      Enum.map_join(keys ++ conditions, " AND ", &"(#{IO.iodata_to_binary(&1)})") <> ")"
  end

  @doc "The columns of a child that the association reads."
  @spec columns(t()) :: [String.t()]
  def columns(association) do
    where =
      Enum.flat_map(association.where, fn
        {field, {:ne, {:field, other}}} -> [field, other]
        {field, _value} -> [field]
      end)

    parent =
      if association.conditions == [],
        do: [],
        else:
          [association.child_key | Enum.map(association.pairs, &elem(&1, 1))] ++
            Enum.map(association.conditions, & &1.right)

    (where ++ parent ++ TableFilters.columns(association.filtered))
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  @doc "Whether the check of a written row reads another one of the same table."
  @spec own_table?(t()) :: boolean()
  def own_table?(association),
    do: association.conditions != [] and table(association.parent) == table(association.child)

  @doc "The columns of the parent that the association reads."
  @spec parent_columns(t()) :: [String.t()]
  def parent_columns(association),
    do:
      [association.parent_key | Enum.map(association.pairs, &elem(&1, 0))] ++
        Enum.map(association.conditions, & &1.left)

  defp column(selecto, alias_name, field),
    do: [
      Helpers.quote_identifier(selecto, alias_name),
      ".",
      SqlName.name(selecto.adapter, field)
    ]

  defp relation(selecto, name),
    do: name |> String.split(".") |> Enum.map_join(".", &SqlName.name(selecto.adapter, &1))

  defp table(relation), do: relation |> String.split(".") |> List.last()
end
