defmodule Selecto.Domain.CallerCapabilities do
  @moduledoc false

  # A column or a function with a `capability` is there for callers who have it. For the others it is
  # withheld as a field in `redact_fields` is, so that every clause, joined table and write
  # refuses it. What the author wrote may still use it: `required_filters`,
  # `required_order_by`, segments and computed columns.

  alias Selecto.Builder.Provenance
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.LookupVisibility
  alias Selecto.Domain.Redaction

  @directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  @type required :: %{selected: [term()], orders: list()}

  @doc """
  The domain for a caller who has `capabilities`, and what it requires of a query beside
  that, or nil: `selected`, the fields of `required_selected` that they may not see, and
  `orders`, all of `required_order_by`. The lists of the domain leave out what they may
  not see, because this caller did not ask for it.
  """
  @spec withhold(map(), [String.t()]) :: {map(), required() | nil}
  def withhold(domain, capabilities) do
    domain = withhold_functions(domain, capabilities)
    source = relation(Core.map_value(domain, :source), capabilities)

    schemas =
      case Core.map_value(domain, :schemas) do
        schemas when is_map(schemas) ->
          Map.new(schemas, fn {name, schema} -> {name, relation(schema, capabilities)} end)

        other ->
          other
      end

    if source == Core.map_value(domain, :source) and schemas == Core.map_value(domain, :schemas) do
      {domain, nil}
    else
      marked = domain |> put(:source, source) |> put(:schemas, schemas) |> LookupVisibility.drop()
      {marked, _defaults} = leave_out(marked, :default_selected)
      {marked, selected} = leave_out(marked, :required_selected)
      {marked, orders} = split_orders(marked)
      {marked, %{selected: selected, orders: orders}}
    end
  end

  # A function with a capability is not declared for a caller who lacks it, and no caller
  # calls a function that the domain does not declare.
  defp withhold_functions(domain, capabilities) do
    case Core.map_value(domain, :functions) do
      functions when is_map(functions) and not is_struct(functions) ->
        shown = Map.reject(functions, fn {_name, function} -> lacks?(function, capabilities) end)

        if map_size(shown) == map_size(functions),
          do: domain,
          else: put(domain, :functions, shown)

      _none ->
        domain
    end
  end

  defp lacks?(declaration, capabilities) do
    capability = is_map(declaration) && Core.map_value(declaration, :capability)
    capability not in ["", nil, false] and to_string(capability) not in capabilities
  end

  @doc "The orders that a query starts with: those the domain requires."
  @spec required_orders(Selecto.Types.t()) :: list()
  def required_orders(%{config: %{caller_requires: %{orders: orders}}}), do: orders

  def required_orders(selecto),
    do: List.wrap(Core.map_value(Selecto.domain(selecto), :required_order_by))

  @doc """
  Refuses groups to a caller who may not see a field that every query of the domain shows.
  A group has several values of it, so the query would need a group for it.
  """
  @spec check_groups!(Selecto.Types.t()) :: :ok
  def check_groups!(%{
        config: %{caller_requires: %{selected: [field | _]}},
        set: %{group_by: [_ | _]}
      }) do
    raise ArgumentError,
          "Field '#{field}' not found, and the domain requires it beside groups"
  end

  def check_groups!(_selecto), do: :ok

  # The author's order by a field that this caller may not name still holds.
  defp split_orders(domain) do
    case Core.map_value(domain, :required_order_by) do
      [_ | _] = orders ->
        marked = Enum.map(orders, &mark_order(domain, &1))

        if marked == orders,
          do: {domain, orders},
          else: {put(domain, :required_order_by, Enum.filter(orders, &(&1 in marked))), marked}

      _none ->
        {domain, []}
    end
  end

  defp mark_order(domain, order) do
    {field, wrap} =
      case order do
        {direction, field} when direction in @directions -> {field, &{direction, &1}}
        {field, direction} when direction in @directions -> {field, &{&1, direction}}
        field -> {field, & &1}
      end

    if field?(field) and withheld?(domain, to_string(field)),
      do: wrap.(Provenance.internal_selector({:required_order, field})),
      else: order
  end

  defp field?(name), do: (is_atom(name) and name != nil) or is_binary(name)

  defp relation(relation, capabilities) when is_map(relation) do
    lacking =
      for {name, column} <- columns(relation),
          lacks?(column, capabilities),
          do: name

    if lacking == [],
      do: relation,
      else:
        put(
          relation,
          :redact_fields,
          Redaction.union(Core.map_value(relation, :redact_fields), lacking)
        )
  end

  defp relation(relation, _capabilities), do: relation

  defp columns(relation) do
    case Core.map_value(relation, :columns) do
      columns when is_map(columns) -> columns
      _other -> %{}
    end
  end

  defp leave_out(domain, key) do
    case Core.map_value(domain, key) do
      [_ | _] = fields ->
        {withheld, shown} =
          Enum.split_with(
            fields,
            &(field?(&1) and withheld?(domain, to_string(&1)))
          )

        {if(withheld == [], do: domain, else: put(domain, key, shown)), withheld}

      _none ->
        {domain, []}
    end
  end

  defp withheld?(domain, path), do: LookupVisibility.withheld_path?(domain, path)

  defp put(map, key, value) do
    if not Map.has_key?(map, key) and Map.has_key?(map, Atom.to_string(key)),
      do: Map.put(map, Atom.to_string(key), value),
      else: Map.put(map, key, value)
  end
end
