defmodule Selecto.Domain.TableFilters do
  @moduledoc false
  # `required_filters` on `source` or on `schemas.<id>`: conditions of the table itself.
  # A relation that states them reads its own copy of the table, from which the other rows
  # were deleted. They name columns of that table only, so that they mean the same wherever
  # the relation is read (`Selecto.Builder.TableFilters`) or written.

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.ComputedOwnerKeys
  alias Selecto.Domain.Contract.ComputedPredicates
  alias Selecto.Domain.Contract.ComputedValues
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Shorthand.Computed
  alias Selecto.RelatedRowFilter

  @comparisons [:=, :eq, :!=, :ne, :neq, :<>, :>, :gt, :>=, :gte, :<, :lt, :<=, :lte]
  @code :invalid_required_filter

  @type error :: %{
          required(:code) => atom(),
          required(:path) => [term()],
          required(:message) => String.t(),
          optional(atom()) => term()
        }

  @doc "The filters that a relation states, as a query writes them. Raises for one that does not fit."
  @spec of(term()) :: [term()]
  def of(relation) do
    :ok = refuse_unsupported!(relation)

    case read(relation) do
      {:ok, filters} ->
        filters

      {:error, _index, problem} ->
        raise Selecto.Error.new(:configuration_error, "required_filters of a table: #{problem}",
                code: @code
              )
    end
  end

  # Every read and every write of a table asks for its filters, so what the engine cannot
  # keep of a format 3 domain (`Selecto.Domain.V3.Ordinary`) is refused here.
  defp refuse_unsupported!(relation) do
    case Core.map_value(relation, :unsupported) do
      nil ->
        :ok

      reason ->
        ScopeRefusal.unsupported!(
          Selecto.Error.validation_error("unsupported: #{reason}", %{
            code: :unsupported_feature,
            unsupported_feature: :domain_limit
          }),
          :unsupported_feature
        )
    end
  end

  @doc "One filter as a query writes it, if the engine can keep it as a filter of the table."
  @spec fit(term(), term()) :: {:ok, term()} | {:error, String.t()}
  def fit(filter, relation), do: filter(filter, relation)

  @doc "What the rows of a domain's own table have to meet: the filters of its source, then its own."
  @spec root(term()) :: [term()]
  def root(domain) do
    Enum.uniq(of(Core.map_value(domain, :source)) ++ own(domain))
  end

  @doc "The stored columns that the filters of a relation read."
  @spec columns(term()) :: [String.t()]
  def columns(relation) do
    relation
    |> of()
    |> Enum.flat_map(&RelatedRowFilter.field_references/1)
    |> Enum.flat_map(&stored(relation, to_string(&1)))
    |> Enum.uniq()
  end

  defp stored(relation, name) do
    case relation |> ComputedOwnerKeys.column(name) |> Core.map_value(:computed) do
      nil ->
        [name]

      computed ->
        relation |> used(name, computed) |> Enum.flat_map(&stored(relation, to_string(&1)))
    end
  end

  @doc "Whether a relation of the domain states filters for the table `name`."
  @spec table?(term(), term()) :: boolean()
  def table?(domain, name) do
    Enum.any?(relations(domain), fn {relation, _path} ->
      table = Core.map_value(relation, :source_table)

      not is_nil(table) and not is_nil(name) and
        Selecto.SqlName.same_table?(to_string(table), to_string(name)) and of(relation) != []
    end)
  end

  @doc "Writes the filters of every relation of a domain as a query does."
  @spec normalize(term()) :: term()
  def normalize(domain) do
    domain
    |> update(:source, &normalize_relation/1)
    |> update(:schemas, fn schemas ->
      if is_map(schemas) and not is_struct(schemas),
        do: Map.new(schemas, fn {id, schema} -> {id, normalize_relation(schema)} end),
        else: schemas
    end)
  end

  defp normalize_relation(relation) do
    if is_nil(Core.map_value(relation, :unsupported)),
      do: update(relation, :required_filters, fn _ -> of(relation) end),
      else: relation
  end

  defp update(map, key, fun) when is_map(map) and not is_struct(map) do
    case Enum.find([key, to_string(key)], &is_map_key(map, &1)) do
      nil -> map
      key -> Map.update!(map, key, fun)
    end
  end

  defp update(value, _key, _fun), do: value

  @doc "Everything that is wrong with such filters in a domain and in the domains nested in it."
  @spec errors(term()) :: [error()]
  def errors(domain) do
    own =
      for {relation, path} <- relations(domain),
          {:error, index, problem} <- [read(relation)],
          do:
            Core.error(
              @code,
              path ++ [:required_filters | List.wrap(index)],
              "#{place(path)} #{problem}"
            )

    own ++ nested(domain)
  end

  defp place(path), do: Enum.map_join(path ++ [:required_filters], ".", &to_string/1)

  defp nested(domain) do
    source = Core.map_value(domain, :source)

    declared =
      for {name, spec} <- entries(Core.map_value(domain, :writes), :relationships),
          do: {spec, [:writes, :relationships, name, :domain]}

    colocated =
      for {name, association} <- entries(source, :associations),
          do:
            {Core.map_value(association, :write), [:source, :associations, name, :write, :domain]}

    for {spec, path} <- declared ++ colocated,
        child = Core.map_value(spec, :domain),
        is_map(child),
        error <- errors(child),
        do: %{error | path: path ++ error.path}
  end

  defp relations(domain) do
    [{Core.map_value(domain, :source), [:source]}] ++
      for {id, schema} <- entries(domain, :schemas), do: {schema, [:schemas, id]}
  end

  defp entries(section, key) do
    case Core.map_value(section, key) do
      %{} = map when not is_struct(map) -> Map.to_list(map)
      _none -> []
    end
  end

  defp own(domain) do
    case Core.map_value(domain, :required_filters) do
      filters when is_list(filters) -> filters
      _none -> []
    end
  end

  # {:ok, filters}, or {:error, index, problem}.
  defp read(relation) do
    case Core.fetch_key(relation, :required_filters) do
      {:ok, []} ->
        {:ok, []}

      {:ok, filters} when is_list(filters) ->
        if is_nil(Core.map_value(relation, :values)),
          do: read(filters, relation),
          else: {:error, nil, "cannot limit a list of fixed values"}

      {:ok, _other} ->
        {:error, nil, "must be a list of filters"}

      _none ->
        {:ok, []}
    end
  end

  defp read(filters, relation) do
    filters
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {filter, index}, {:ok, read} ->
      case filter(filter, relation) do
        {:ok, filter} -> {:cont, {:ok, [filter | read]}}
        {:error, problem} -> {:halt, {:error, index, problem}}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, Enum.reverse(read)}
      error -> error
    end
  end

  defp filter(filter, relation) do
    filter = native(filter)
    check(filter, relation)
    {:ok, filter}
  catch
    {:unfit, problem} -> {:error, problem}
  end

  @operators ~w(exists and or not eq ne neq gt gte lt lte is_null not_null in between)

  # The portable forms: an operator first, or a column and its value. A list beside a single
  # value is an expression, such as ["context", "state"].
  defp native([op, _field, value]) when op in ~w(eq ne neq gt gte lt lte) and is_list(value),
    do: unfit("may compare with fixed values only, not #{inspect(value)}")

  defp native([op | _] = filter) when op in @operators or op in [:and, :or, :not] do
    ComputedPredicates.to_filter(pairs(filter))
  rescue
    _ in [Selecto.Error, FunctionClauseError, ArgumentError] ->
      unfit("is not a filter: #{inspect(filter)}")
  end

  defp native([field, value]) when is_binary(field) and not is_list(value), do: {field, value}

  defp native({op, filters}) when op in [:and, :or] and is_list(filters),
    do: {op, Enum.map(filters, &native/1)}

  defp native({:not, filter}), do: {:not, native(filter)}
  defp native(filter), do: filter

  defp pairs([op, filters]) when op in ["and", "or", :and, :or] and is_list(filters),
    do: [op, Enum.map(filters, &native/1)]

  defp pairs([op | filters]) when op in ["and", "or", :and, :or],
    do: [op, Enum.map(filters, &native/1)]

  defp pairs([op, filter]) when op in ["not", :not], do: [op, native(filter)]
  defp pairs(filter), do: filter

  defp check({op, [_ | _] = filters}, relation) when op in [:and, :or],
    do: Enum.each(filters, &check(&1, relation))

  defp check({op, _filters}, _relation) when op in [:and, :or], do: unfit("has an empty #{op}")
  defp check({:not, filter}, relation), do: check(filter, relation)

  defp check({related, _path}, _relation) when related == :related_exists, do: unfit(exists())

  defp check({related, _path, _filter}, _relation) when related == :related_exists,
    do: unfit(exists())

  defp check({field, value}, relation)
       when is_binary(field) or (is_atom(field) and not is_nil(field)) do
    column!(relation, field)
    value(value, relation)
  end

  defp check(filter, _relation), do: unfit("is not a filter: #{inspect(filter)}")

  defp exists, do: "may read no other table (exists)"

  defp value(:not_null, _relation), do: :ok
  defp value({:in, values}, relation), do: values(values, relation)
  defp value({:not_in, values}, relation), do: values(values, relation)

  defp value({:between, low, high}, relation) do
    operand(low, relation)
    operand(high, relation)
  end

  defp value({op, value}, relation) when op in @comparisons, do: operand(value, relation)
  defp value(values, relation) when is_list(values), do: values(values, relation)
  defp value(value, relation), do: operand(value, relation)

  defp values(values, relation) when is_list(values),
    do: Enum.each(values, &operand(&1, relation))

  defp values(_values, _relation), do: unfit("needs a list of values")

  defp operand(value, _relation)
       when is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value),
       do: :ok

  defp operand(%struct{}, _relation)
       when struct in [Decimal, Date, Time, DateTime, NaiveDateTime], do: :ok

  defp operand(value, _relation),
    do: unfit("may compare with fixed values only, not #{inspect(value)}")

  # A stored column of the table, or one that is computed from such columns.
  defp column!(relation, field, above \\ []) do
    name = to_string(field)

    cond do
      String.contains?(name, ".") ->
        unfit("may name columns of its own table only, not #{name}")

      name in above ->
        unfit("names a column that is computed from itself: #{name}")

      true ->
        case ComputedOwnerKeys.column(relation, name) do
          column when is_map(column) -> computed!(relation, name, column, above)
          _none -> unfit("names an unknown column: #{name}")
        end
    end
  end

  defp computed!(relation, name, column, above) do
    if not is_nil(Core.map_value(column, :select)),
      do: unfit("cannot use the column #{name}, whose SQL says nothing of its tables")

    case Core.map_value(column, :computed) do
      nil ->
        :ok

      computed ->
        for used <- used(relation, name, computed), do: column!(relation, used, [name | above])
        :ok
    end
  end

  defp used(relation, name, computed) do
    computed = if Computed.shorthand?(computed), do: expanded(relation, name), else: computed
    expression = Core.map_value(computed, :expression)

    case computed |> Core.map_value(:kind) |> to_string() do
      kind when kind in ["expression", "predicate"] ->
        if exists?(expression), do: other_table(name)
        fields(kind, expression) || other_table(name)

      _other ->
        other_table(name)
    end
  end

  defp fields("expression", expression) do
    case ComputedValues.validate(expression) do
      {:ok, _expression, fields} -> fields
      _invalid -> nil
    end
  end

  defp fields("predicate", expression) do
    expression |> ComputedPredicates.to_filter() |> RelatedRowFilter.field_references()
  rescue
    _ in [Selecto.Error, FunctionClauseError, ArgumentError] -> nil
  end

  defp expanded(relation, name) do
    {domain, _errors} = Computed.expand(%{source: relation, schemas: %{}})
    domain.source |> ComputedOwnerKeys.column(name) |> Core.map_value(:computed)
  end

  defp exists?([op | _]) when op in ["exists", :exists], do: true
  defp exists?(list) when is_list(list), do: Enum.any?(list, &exists?/1)
  defp exists?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> exists?()
  defp exists?(value), do: value == :related_exists

  @spec other_table(String.t()) :: no_return()
  defp other_table(name),
    do: unfit("may name stored columns and columns computed from them only, not #{name}")

  @spec unfit(String.t()) :: no_return()
  defp unfit(problem), do: throw({:unfit, problem})
end
