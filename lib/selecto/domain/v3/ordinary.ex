defmodule Selecto.Domain.V3.Ordinary do
  @moduledoc false
  # What a format 3 domain says in words that the ordinary engine does not have. Where the
  # engine has a word of its own for the same thing, the compiler says it that way. Where it
  # has none, the relation is marked `:unsupported` with the reason, and every read or write
  # that comes to its table is refused with `unsupported_feature`
  # (`Selecto.Domain.TableFilters.of/1`). Nothing is passed over.

  alias Selecto.Domain.TableFilters

  @compared ~w(eq ne gt gte lt lte)
  @ordering ~w(gt gte lt lte)
  # A `where` names the other table first, and `conditions` the row before it.
  @turned %{
    "eq" => "eq",
    "ne" => "ne",
    "gt" => "lt",
    "gte" => "lte",
    "lt" => "gt",
    "lte" => "gte"
  }
  @families %{
    "integer" => :number,
    "bigint" => :number,
    "decimal" => :number,
    "string" => :text,
    "boolean" => :boolean,
    "date" => :date,
    "time" => :time,
    "utc_datetime" => :utc_datetime,
    "naive_datetime" => :naive_datetime,
    "uuid" => :uuid
  }
  @ordered [:number, :date, :time, :utc_datetime, :naive_datetime]
  # `JoinConditions` takes no more.
  @conditions 8

  @scalars [nil, true, false]

  @type narrowed ::
          :all
          | {:rows, [term()], [map()]}
          | {:unsupported, String.t()}

  @doc "Why the engine can read or write no row of a table, or nil."
  @spec table(map()) :: String.t() | nil
  def table(table) do
    further = table.scopes |> Map.keys() |> List.delete("tenant") |> Enum.sort()

    cond do
      further != [] ->
        "rows of #{table.id} are limited by a further scope: #{Enum.join(further, ", ")}"

      table.is_derived and table.derived.kind != :values ->
        "#{table.id} is a derived table"

      true ->
        nil
    end
  end

  @doc "Why the engine cannot keep the `required_filters` of a domain, or nil."
  @spec required_filters(term()) :: String.t() | nil
  def required_filters(filters) when is_list(filters) do
    case Enum.find(filters, &(not known?(&1))) do
      nil -> nil
      filter -> "the required filter #{inspect(filter)}"
    end
  end

  def required_filters(_none), do: nil

  @doc "A filter in the words that `ComputedPredicates.to_filter/1` reads."
  @spec portable(term()) :: term()
  def portable([op, filters]) when op in ["and", "or"] and is_list(filters),
    do: [op, Enum.map(filters, &portable/1)]

  def portable(["not", filter]), do: ["not", portable(filter)]
  def portable(["not_in", field, values]), do: ["not", ["in", field, values]]
  def portable(["exists", path, filter]), do: ["exists", path, portable(filter)]
  def portable(filter), do: filter

  defp known?([op, filters]) when op in ["and", "or"] and is_list(filters),
    do: Enum.all?(filters, &known?/1)

  defp known?(["not", filter]), do: known?(filter)
  defp known?(["exists", path]), do: is_binary(path)
  defp known?(["exists", path, filter]), do: is_binary(path) and known?(filter)
  defp known?([op, field]) when op in ["is_null", "not_null"], do: is_binary(field)

  defp known?([op, field, ["field", other]]) when op in @compared,
    do: is_binary(field) and is_binary(other)

  defp known?([op, field, value]) when op in @compared, do: is_binary(field) and scalar?(value)

  # `["context", name]` is a value of the host, and no list of two texts. A list that is
  # these two texts cannot be told from it, as in the document.
  defp known?([op, _field, [kind, _name]])
       when op in ["in", "not_in"] and kind in ["context", "param"],
       do: false

  defp known?([op, field, values]) when op in ["in", "not_in"] and is_list(values),
    do: is_binary(field) and Enum.all?(values, &scalar?/1)

  defp known?(["between", field, low, high]),
    do: is_binary(field) and scalar?(low) and scalar?(high)

  defp known?(_filter), do: false

  @doc "Whether the engine can hold an action to a condition of its `if`."
  @spec action_condition?(term(), map()) :: boolean()
  def action_condition?([op, filters], table) when op in ["and", "or"] and is_list(filters),
    do: filters != [] and Enum.all?(filters, &action_condition?(&1, table))

  def action_condition?(["not", filter], table), do: action_condition?(filter, table)
  def action_condition?(["exists" | _], _table), do: false

  def action_condition?([op, field, ["field", other]], table) when op in @compared,
    do: comparable?(op, family(table, field), family(table, other))

  def action_condition?([op, field, ["context", name]], _table)
      when op in @compared or op in ["in", "not_in"],
      do: is_binary(field) and is_binary(name)

  def action_condition?([op, field, values], _table)
      when op in ["in", "not_in"] and is_list(values),
      do: is_binary(field) and values != [] and Enum.all?(values, &given?/1)

  def action_condition?(["between", field, low, high], _table),
    do: is_binary(field) and given?(low) and given?(high)

  def action_condition?(filter, _table), do: known?(filter)

  defp given?(["context", name]), do: is_binary(name)
  defp given?(value), do: scalar?(value)

  defp comparable?(op, left, right),
    do: left != nil and left == right and (op not in @ordering or left in @ordered)

  defp scalar?(value), do: value in @scalars or is_binary(value) or is_number(value)

  @doc """
  Which rows an association means: `:all` of its table, or those within `filters` that also
  meet `conditions` with the row before them.
  """
  @spec association(map(), map(), map() | nil, map() | nil, map()) :: narrowed()
  def association(association, owner, target, through, relation) do
    where = List.wrap(association["where"])

    cond do
      through != nil and List.wrap(association["through"]["where"]) != [] ->
        {:unsupported, "the join table of #{owner.id} has a where"}

      through != nil and table(through) != nil ->
        {:unsupported, table(through)}

      where == [] or target == nil ->
        :all

      true ->
        narrowed(where, association, owner, target, relation)
    end
  end

  defp narrowed(where, association, owner, target, relation) do
    {compared, fixed} = Enum.split_with(where, &this?/1)
    conditions = Enum.map(compared, &condition(&1, owner, target))
    filters = Enum.map(fixed, &filter(&1, target, relation))

    if :error in conditions or :error in filters or length(conditions) > @conditions or
         (conditions != [] and is_map(association["through"])),
       do: {:unsupported, "the where of an association of #{owner.id}"},
       else: {:rows, filters, conditions}
  end

  defp this?(["this", name]) when is_binary(name), do: true
  defp this?(list) when is_list(list), do: Enum.any?(list, &this?/1)
  defp this?(_value), do: false

  defp condition([op, right, ["this", left]], owner, target)
       when op in @compared and is_binary(right) do
    if comparable?(op, family(owner, left), family(target, right)),
      do: %{left: left, op: @turned[op], right: right},
      else: :error
  end

  defp condition(["or", [["is_null", right], [op, right, ["this", _left]] = compared]], o, t)
       when op in @ordering,
       do: open(condition(compared, o, t))

  defp condition(["or", [[op, right, ["this", _left]] = compared, ["is_null", right]]], o, t)
       when op in @ordering,
       do: open(condition(compared, o, t))

  defp condition(_filter, _owner, _target), do: :error

  defp open(:error), do: :error
  defp open(condition), do: Map.put(condition, :open, true)

  # The type of a stored column that its database compares as this type says.
  defp family(table, name) do
    case table.columns[name] do
      %{"computed" => _} -> nil
      %{"storage" => _} -> nil
      %{"type" => type} -> @families[type]
      _none -> nil
    end
  end

  defp filter(filter, target, relation) do
    with true <- Enum.all?(named(filter), &(family(target, &1) != nil)),
         true <- known?(filter),
         {:ok, filter} <- TableFilters.fit(portable(filter), relation) do
      filter
    else
      _unfit -> :error
    end
  end

  # The fields of a filter. A form that is not known here names one that no table has.
  defp named([op, filters]) when op in ["and", "or"] and is_list(filters),
    do: Enum.flat_map(filters, &named/1)

  defp named(["not", filter]), do: named(filter)
  defp named([op, field | _]) when is_binary(op) and is_binary(field), do: [field]
  defp named(_filter), do: [""]
end
