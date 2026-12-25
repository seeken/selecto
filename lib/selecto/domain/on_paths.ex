defmodule Selecto.Domain.OnPaths do
  @moduledoc false
  # `on: [%{left: "customer.region.id", right: "id"}]` of a custom join or a subquery
  # join names a column of another join by the path of its associations from the root.
  # That join has to be declared under `joins`: a path adds nothing to the domain. The
  # custom join then depends on it, so that it comes first in the SQL.
  #
  # A custom join brings no tenant condition. So the path may not lead from a shared table
  # to a tenant's, and what is joined on it has to be known: a table that the domain
  # describes as shared, or a query, which is held to the tenant by itself.
  #
  # The join of an association has its key there. Its `on` may only repeat that key.

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.Provenance
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.SharedTables
  alias Selecto.QueryMembers

  @doc """
  The dotted names in the `on` conditions of a join. Any other text is SQL that its author
  wrote, and stays as it is.
  """
  @spec references(term()) :: [String.t()]
  def references(on) do
    for %{} = condition <- List.wrap(on),
        side <- [:left, :right],
        ref = Core.map_value(condition, side),
        is_binary(ref) and String.contains?(ref, ".") and Provenance.name?(ref),
        uniq: true,
        do: ref
  end

  @doc """
  Adds `:on_paths` to a custom or subquery join: for each path in its `on`, the join
  and the column that it names. `joins` are the joins of the query by id. The `on` of
  an association's join goes when it repeats the key, and is refused when it does not.
  """
  @spec resolve!(map(), map(), map()) :: map()
  def resolve!(%{relation: _} = join, _joins, _domain) do
    on = Map.get(join, :on)

    unless on in [nil, []] or repeats?(on, join.owner_key, join.my_key),
      do: invalid!(join.id, association_message())

    Map.drop(join, [:on, :on_paths])
  end

  def resolve!(join, joins, domain) do
    paths =
      for ref <- references(Map.get(join, :on)),
          {path, field} = split(ref),
          path not in ["selecto_root", to_string(join.id)],
          not beside?(joins, path),
          into: %{},
          do: {ref, {path, field}}

    if paths == %{} do
      Map.delete(join, :on_paths)
    else
      Map.put(
        join,
        :on_paths,
        Map.new(paths, fn {ref, {path, field}} ->
          chain = chain!(join, joins, path, ref)
          field!(join, List.last(chain), field, ref)
          direction!(join, chain, domain, ref)
          {ref, {List.last(chain).id, field}}
        end)
      )
    end
  end

  @doc """
  `resolve!/3` for every join that the domain declares, and a check of the `on` of its
  named queries, CTEs and VALUES. Those may name each other. What a query selects, and
  its tenant, is known only where it is joined, which checks it again.
  """
  @spec declared!(map(), map()) :: map()
  def declared!(joins, domain) do
    joins =
      Map.new(joins, fn {id, join} ->
        authored = join |> Map.get(:config) |> Core.map_value(:on)
        join = if association?(join) and authored, do: Map.put(join, :on, authored), else: join
        {id, resolve!(join, joins, domain)}
      end)

    members = for group <- [:subqueries, :ctes, :values], do: {group, members(domain, group)}

    beside =
      for {_group, specs} <- members, {names, _join} <- specs, name <- names, into: %{} do
        {to_string(name), %{}}
      end

    for {group, specs} <- members, {[id | _], join} <- specs do
      resolve!(Map.merge(join, %{id: id, member: group}), Map.merge(beside, joins), domain)
    end

    joins
  end

  defp members(domain, group) do
    for {name, spec} <- domain |> Core.map_value(:query_members) |> entries(group),
        is_map(spec) do
      {id, join} = member(QueryMembers.normalize_spec(spec), group)
      source = Core.map_value(join, :source) || name
      {Enum.filter([id, name], & &1), %{on: Core.map_value(join, :on), source: source}}
    end
  end

  defp member(spec, :subqueries) do
    options = to_map(Map.get(spec, :options))
    {Map.get(spec, :join_id), Map.merge(%{on: Map.get(spec, :on)}, options)}
  end

  defp member(spec, _group) do
    join = to_map(Map.get(spec, :join))
    {Core.map_value(join, :id), join}
  end

  defp to_map(options) when is_map(options), do: options
  defp to_map(options), do: if(Keyword.keyword?(options), do: Map.new(options), else: %{})

  defp entries(section, key) do
    case Core.map_value(section, key) do
      %{} = entries -> entries
      _other -> %{}
    end
  end

  @doc "Whether `on` says no more than the key of an association does."
  @spec repeats?(term(), term(), term()) :: boolean()
  def repeats?([%{} = condition], owner_key, related_key) do
    map_size(condition) == 2 and
      same?(Core.map_value(condition, :left), owner_key) and
      same?(Core.map_value(condition, :right), related_key)
  end

  def repeats?(_on, _owner_key, _related_key), do: false

  defp same?(name, key),
    do: not is_nil(name) and not is_nil(key) and to_string(name) == to_string(key)

  @doc "Why the join of an association takes no other `on`."
  def association_message do
    "the join of an association takes its conditions from the association, " <>
      "so its `on` may only repeat the key"
  end

  @doc "The joins that `join` needs before it: its parent and the ones its `on` names."
  @spec needed(map()) :: [term()]
  def needed(join) do
    named = for {_ref, {id, _field}} <- Map.get(join, :on_paths, %{}), uniq: true, do: id
    List.wrap(Map.get(join, :requires_join)) ++ named
  end

  defp association?(join), do: Map.has_key?(join, :relation)

  # Another custom join, a CTE or a query that this one is joined beside. The name is that
  # of its alias, as it is written.
  defp beside?(joins, path) do
    Enum.any?(joins, fn {id, join} -> to_string(id) == path and not association?(join) end)
  end

  defp split(ref) do
    {field, path} = ref |> String.split(".") |> List.pop_at(-1)
    {Enum.join(path, "."), field}
  end

  # The joins from the root to the one at `path`.
  defp chain!(join, joins, path, ref) do
    named =
      Enum.find_value(joins, fn {_id, other} ->
        if association?(other) and Enum.map_join(other.join_path, ".", &to_string/1) == path,
          do: other
      end)

    if is_nil(named) do
      invalid!(
        join.id,
        "#{inspect(ref)} in `on` names no declared join: declare #{inspect(path)} under `joins`"
      )
    end

    parents(named, joins, []) ||
      invalid!(join.id, "#{inspect(ref)} in `on` leads through a join without an association")
  end

  defp parents(%{relation: _} = join, joins, chain) do
    if join.requires_join in [nil, :selecto_root],
      do: [join | chain],
      else: parents(Map.get(joins, join.requires_join), joins, [join | chain])
  end

  defp parents(_join, _joins, _chain), do: nil

  defp field!(join, named, field, ref) do
    column = named.relation |> Core.map_value(:columns) |> Core.fetch_key(field)

    known? =
      case column do
        {:ok, column} -> is_nil(Core.map_value(column, :computed))
        :error -> field in Enum.map(named.relation.fields, &to_string/1)
      end

    unless known?, do: invalid!(join.id, "#{inspect(ref)} in `on` names no column of its table")
  end

  # Whose rows each table on the way has, and what is joined at its end.
  defp direction!(join, chain, domain, ref) do
    owners =
      [owner(domain, hd(chain).from_source)] ++
        Enum.flat_map(chain, &(bridge(domain, &1) ++ [owner(domain, &1.relation)]))

    cond do
      :unknown in owners ->
        invalid!(join.id, "#{inspect(ref)} in `on` leads through a table of unknown tenant")

      leaves_shared?(owners) ->
        invalid!(join.id, "#{inspect(ref)} in `on` leads from a shared table to a tenant's")

      true ->
        target!(join, List.last(owners), domain, ref)
    end
  end

  # Whose rows a declared query reads is known once it is joined.
  defp target!(%{member: :subqueries}, _last, _domain, _ref), do: :ok

  defp target!(%{subquery_query: %{domain: domain}} = join, last, _domain, ref) do
    if last == :shared and owner(domain, Core.map_value(domain, :source)) != :shared,
      do: invalid!(join.id, "#{inspect(ref)} in `on` leads from a shared table to a tenant's")
  end

  defp target!(join, _last, domain, ref) do
    unless SharedTables.shared?(domain, join[:source]) do
      invalid!(
        join.id,
        "a table joined on the path #{inspect(ref)} has to be one that the domain describes " <>
          "and that all tenants share"
      )
    end
  end

  defp leaves_shared?(owners),
    do: owners |> Enum.chunk_every(2, 1, :discard) |> Enum.member?([:shared, :tenant])

  defp owner(domain, relation) do
    cond do
      Core.map_value(relation, :tenant_field) not in [nil, false] -> :tenant
      SharedTables.shared?(domain, Core.map_value(relation, :source_table)) -> :shared
      true -> :unknown
    end
  end

  # The join table of an association, which is not a relation of its own in the chain.
  defp bridge(domain, join) do
    through = join |> Map.get(:portable_association) |> Core.map_value(:through)

    case Core.map_value(through, :table) do
      nil ->
        []

      table ->
        owners =
          domain
          |> ExactCompare.bridge_relations(to_string(table))
          |> Enum.map(&owner(domain, &1))
          |> Enum.uniq()

        case owners do
          [owner] -> [owner]
          [] -> [if(Core.map_value(through, :through_scope_key), do: :tenant, else: :unknown)]
          _several -> [:unknown]
        end
    end
  end

  @doc false
  def invalid!(id, message) do
    raise Selecto.Error.new(:configuration_error, "join #{inspect(id)}: #{message}",
            code: :invalid_domain,
            details: %{join: to_string(id)}
          )
  end
end
