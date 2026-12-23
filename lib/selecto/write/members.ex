defmodule Selecto.Write.Members do
  @moduledoc false

  # Limits an update or delete of a graph to the rows that a query returns, within the
  # statement that writes them: the children that an association takes to a parent by
  # more than their keys, such as a table between them or a condition.
  #
  # In a command's predicate it is `{:member, {:field, field}, members}`. An adapter whose
  # statement keeps an older state of other tables while it waits for its row locks that
  # row first, by the predicate without it (`without/1`).

  alias Selecto.SQL.Params
  alias Selecto.Write.{Command, Error, Graph}

  @enforce_keys [:query, :params]
  defstruct [:query, :params]

  @type t :: %__MODULE__{query: String.t(), params: [term()]}

  @doc "The rows that a query of one column returns."
  @spec new(Selecto.t()) :: {:ok, t()} | {:error, term()}
  def new(%Selecto{} = query) do
    Selecto.ReadClock.with_query_read(query, [], fn query ->
      {sql, params} = Selecto.to_sql(query)
      {:ok, %__MODULE__{query: sql, params: params}}
    end)
  end

  @doc "The condition on `column` as `adapter` writes it after `offset` params."
  @spec condition(t(), String.t(), module(), non_neg_integer()) :: %{
          text: String.t(),
          params: [term()]
        }
  def condition(%__MODULE__{} = members, column, adapter, offset) do
    {text, params} =
      members.query
      |> Params.rebind_finalized(members.params, adapter)
      |> Params.finalize(adapter: adapter, offset: offset)

    %{text: "#{column} IN (#{text})", params: params}
  end

  @doc "Limits the changed rows of a graph. Each limit names its rows by path and key."
  @spec limit(Graph.t(), [map()]) :: {:ok, Graph.t()} | {:error, Error.t()}
  def limit(%Graph{} = graph, []), do: {:ok, graph}

  def limit(%Graph{} = graph, limits) do
    {nodes, found} =
      Enum.map_reduce(graph.nodes, 0, fn node, found ->
        {rows, found} = Enum.map_reduce(node.rows, found, &limit_row(&1, node, limits, &2))
        {%{node | rows: rows}, found}
      end)

    if found == limits |> Enum.map(&length(&1.keys)) |> Enum.sum(),
      do: {:ok, %{graph | nodes: nodes}},
      else: {:error, Error.new(:invalid_graph, "a limited row is not among those of the graph")}
  end

  defp limit_row(%{command: %Command{operation: operation} = command} = row, node, limits, found)
       when operation in [:update, :delete] do
    path = relationships(node)
    identity = Map.get(row.metadata, :identity) || %{}

    limits
    |> Enum.filter(fn limit ->
      limit.path == path and
        Enum.any?(identity, fn {field, value} ->
          to_string(field) == limit.field and value in limit.keys
        end)
    end)
    |> Enum.reduce({row, found}, fn limit, {row, found} ->
      member = {:member, {:field, limit.field}, limit.members}
      command = %{command | predicate: {:and, [command.predicate, member]}}
      {%{row | command: command}, found + 1}
    end)
  end

  defp limit_row(row, _node, _limits, found), do: {row, found}

  # The path of a node names each row above it as well.
  defp relationships(%{path: path}), do: path |> Enum.take_every(2) |> Enum.map(&to_string/1)

  @doc "The predicate without its limits, or nil when it has none."
  @spec without(term()) :: term() | nil
  def without({:and, predicates}) do
    kept = Enum.reject(predicates, &match?({:member, _field, _members}, &1))
    inner = Enum.map(kept, &without/1)

    if length(kept) < length(predicates) or Enum.any?(inner),
      do: {:and, Enum.zip_with(kept, inner, &(&2 || &1))}
  end

  def without(_predicate), do: nil
end
