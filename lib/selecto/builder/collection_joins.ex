defmodule Selecto.Builder.CollectionJoins do
  @moduledoc false

  # Fields that to-one associations reach from the rows of a collection, one value
  # for each row. A collection names them in `joined`:
  #
  #     %{path: [:product], field: :name, key: "product.name"}
  #
  # `path` starts at the collection's target. The tables stand beside the target
  # inside the collection, as the domain declares their joins below the
  # collection's own, each with the limits of its association.

  alias Selecto.Builder.Association
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Builder.TableFilters
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.JoinRules
  alias Selecto.Schema.Join

  defp value(map, key) do
    case Core.fetch_key(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  @doc false
  def joined(config), do: Map.get(config, :joined) || []

  @doc false
  # `:ok`, or why the domain cannot give these fields.
  def validate(selecto, config, path) do
    case joined(config) do
      [] ->
        :ok

      items when is_list(items) ->
        cond do
          config.format != :json_agg or not is_nil(Map.get(config, :guard)) ->
            {:error, "joined fields need a json_agg collection without a guard"}

          not Enum.all?(items, &item?/1) or items != Enum.uniq_by(items, & &1.key) ->
            {:error, "joined fields need a path, a field and a key of their own"}

          true ->
            Enum.find_value(items, :ok, &refusal(selecto, config, path, &1))
        end

      _ ->
        {:error, "joined must be a list"}
    end
  end

  defp item?(%{path: [_ | _], field: field, key: key})
       when (is_atom(field) or is_binary(field)) and is_binary(key),
       do: String.contains?(key, ".")

  defp item?(_item), do: false

  defp refusal(selecto, config, path, item) do
    with {:ok, hops} <- hops(selecto, config, path, item.path),
         relation = List.last(hops).target,
         true <- exposed?(selecto.domain, path ++ item.path, relation, item.field) do
      nil
    else
      {:error, _reason} = error -> error
      false -> {:error, "Field #{inspect(item.key)} is not available in the collection"}
    end
  end

  defp exposed?(domain, path, relation, field) do
    name = to_string(field)

    withheld =
      Enum.map(Selecto.Domain.redacted_fields(relation), &to_string/1) ++
        Selecto.Domain.Redaction.names_at(domain, Enum.map(path, &to_string/1))

    Enum.any?(Map.get(relation, :fields, []), &(to_string(&1) == name)) and name not in withheld
  end

  # The associations of `steps`, each with its relations and its declared join.
  defp hops(selecto, config, path, steps) do
    root = value(selecto.domain.schemas, config.target_schema)
    joins = Enum.reduce(path, value(selecto.domain, :joins), &nested_joins/2)

    steps
    |> Enum.reduce_while({:ok, [], root, joins}, fn step, {:ok, hops, source, joins} ->
      association = value(value(source, :associations) || %{}, step)
      join = value(joins || %{}, step)

      target =
        is_map(association) &&
          value(selecto.domain.schemas, value(association, :queryable))

      with true <- is_map(association) and is_map(target) and is_map(join),
           {:ok, keyword} <- keyword(join),
           true <- to_one?(association, target) do
        hop = %{
          id: step,
          association: association,
          source: source,
          target: target,
          keyword: keyword
        }

        {:cont, {:ok, hops ++ [hop], target, value(join, :joins)}}
      else
        _ ->
          {:halt,
           {:error,
            "Association #{inspect(to_string(step))} is not a left or inner join to one row " <>
              "of the collection"}}
      end
    end)
    |> case do
      {:ok, hops, _target, _joins} -> {:ok, hops}
      error -> error
    end
  end

  defp nested_joins(step, joins) do
    case value(joins || %{}, step) do
      join when is_map(join) -> value(join, :joins)
      _ -> %{}
    end
  end

  defp keyword(join) do
    with {:ok, join} <- JoinRules.normalize(join),
         true <- value(join, :param_filters) in [nil, [], %{}] do
      case value(join, :type) do
        type when type in [nil, :left, "left", :star_dimension] -> {:ok, " LEFT JOIN "}
        type when type in [:inner, "inner"] -> {:ok, " INNER JOIN "}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp to_one?(association, target) do
    direct? =
      is_nil(value(association, :through)) and
        is_nil(value(association, :join_through)) and
        is_nil(value(association, :join_strategy))

    direct? and
      case value(association, :cardinality) do
        nil ->
          to_string(value(association, :related_key)) ==
            to_string(value(target, :primary_key))

        cardinality ->
          to_string(cardinality) == "one"
      end
  end

  @doc false
  # `table alias`, and the joined tables after it.
  def from(selecto, config, path, table, target_alias) do
    joins =
      for {steps, index} <- Enum.with_index(steps(config)) do
        {:ok, hops} = hops(selecto, config, path, steps)
        hop = List.last(hops)
        joined_alias = "#{target_alias}_joined#{index}"

        source_alias =
          case Enum.drop(steps, -1) do
            [] -> target_alias
            parent -> joined_alias(config, target_alias, parent)
          end

        # A left join on MySQL needs its conditions written in another way.
        selecto =
          if hop.keyword == " LEFT JOIN ",
            do: Association.mark_outer_join(selecto),
            else: selecto

        association =
          Map.merge(
            hop.association,
            Join.association_boundary!(
              hop.id,
              hop.association,
              hop.source,
              hop.target,
              selecto.domain
            )
          )

        [
          hop.keyword,
          TableFilters.table(
            selecto,
            hop.target,
            Helpers.relation_identifier(selecto, value(hop.target, :source_table))
          ),
          " ",
          joined_alias,
          " ON ",
          Association.predicate(selecto, association, joined_alias, source_alias, %{
            source: hop.source,
            target: hop.target
          })
        ]
      end

    [table, " ", target_alias, joins]
  end

  # Every path that the fields need, each after the one it continues.
  defp steps(config) do
    config
    |> joined()
    |> Enum.flat_map(fn %{path: path} -> Enum.map(1..length(path), &Enum.take(path, &1)) end)
    |> Enum.uniq()
  end

  @doc false
  def joined_alias(config, target_alias, path),
    do: "#{target_alias}_joined#{Enum.find_index(steps(config), &(&1 == path))}"

  @doc false
  # The declared column of a joined field.
  def column(selecto, config, path, item) do
    {:ok, hops} = hops(selecto, config, path, item.path)
    value(value(List.last(hops).target, :columns) || %{}, item.field)
  end
end
