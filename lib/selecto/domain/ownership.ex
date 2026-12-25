defmodule Selecto.Domain.Ownership do
  @moduledoc false
  # `ownership` on an association: `owned`, or `composition`, says that each row of the
  # child belongs to the row above it. It grants no write; that is up to
  # `writes.relationships`, which may say it too and must not say otherwise.

  alias Selecto.Domain.Contract.Shared.Core

  @owned [:owned, :composition, "owned", "composition"]
  @shared [:shared_association, :shared_reference, :join_association, :join_only] ++
            ~w(shared_association shared_reference join_association join_only)

  @type error :: %{
          required(:code) => :invalid_domain,
          required(:path) => [term()],
          required(:message) => String.t(),
          optional(atom()) => term()
        }

  @doc false
  # Whether the rows of a child belong to the row above it: its association says so, or
  # the relationship of the same name that writes it.
  @spec owned?(term(), term()) :: boolean()
  def owned?(association, relationship \\ nil) do
    relationship = relationship || Core.map_value(association, :write)

    Core.map_value(association, :ownership) in @owned or
      Core.map_value(relationship, :ownership) in @owned
  end

  @doc false
  # Everything that is wrong with the word in a domain and in the domains nested in it.
  @spec errors(term()) :: [error()]
  def errors(domain) do
    domain = domain |> SelectoUpdato.DomainInput.canonical_domain() |> map()
    source = map(Core.map_value(domain, :source))

    relations =
      [{source, [:source]}] ++
        for {id, schema} <- entries(domain, :schemas), do: {map(schema), [:schemas, id]}

    declared =
      for {relation, place} <- relations,
          {name, association} <- entries(relation, :associations),
          {:ok, value} <- [Core.fetch_key(association, :ownership)],
          error <- association_errors(association, value, {relation, domain}, place, name),
          do: error

    declared ++ contradictions(domain, source, domain, [:source], []) ++ nested(domain, source)
  end

  defp association_errors(association, value, {relation, domain}, place, name) do
    path = place ++ [:associations, name]

    cond do
      value not in @owned ->
        [error(path ++ [:ownership], "must be owned or composition")]

      through?(association) ->
        [error(path ++ [:ownership], "cannot be #{value}: rows of a join table belong to no one")]

      not whole_key?(association, relation, domain) ->
        [
          error(
            path ++ [:owner_key],
            "of an owned child must be the primary key of its parent; other columns of that " <>
              "key need scope keys, or a tenant_field on both relations"
          )
        ]

      true ->
        []
    end
  end

  defp through?(association) do
    Enum.any?([:through, :join_through], &(not is_nil(Core.map_value(association, &1))))
  end

  @doc false
  # Whether the association names one row of the parent: its owner key is a column of the
  # primary key, and the join compares every other column of that key too.
  @spec whole_key?(term(), term(), map()) :: boolean()
  def whole_key?(association, relation, domain) do
    key = names(Core.map_value(relation, :primary_key))
    owner = names(Core.map_value(association, :owner_key))

    matched = owner ++ scope_key(association) ++ tenant_column(association, relation, domain)
    owner != [] and owner -- key == [] and key -- matched == []
  end

  defp scope_key(association) do
    case {Core.map_value(association, :source_scope_key),
          Core.map_value(association, :target_scope_key)} do
      {source, target} when not is_nil(source) and not is_nil(target) -> names(source)
      _one_or_none -> []
    end
  end

  # The parent's column of the tenant pair that `Selecto.Schema.Join` adds where both
  # relations declare a tenant field: in a domain with two tenant columns, by name.
  defp tenant_column(association, relation, domain) do
    child =
      case schema(domain, Core.map_value(association, :queryable)) do
        {_id, schema} -> schema
        nil -> nil
      end

    own = name(Core.map_value(relation, :tenant_field))
    theirs = name(Core.map_value(child, :tenant_field))
    columns = Selecto.Tenant.domain_tenant_columns(domain)

    cond do
      is_nil(own) or is_nil(theirs) -> []
      length(columns) < 2 or own == theirs -> [own]
      theirs in columns and theirs in names(Core.map_value(relation, :fields)) -> [theirs]
      true -> []
    end
  end

  defp names(key), do: key |> List.wrap() |> Enum.map(&name/1) |> Enum.reject(&is_nil/1)

  # An association that says `owned` where the relationship that writes it says that the
  # rows are shared. `writer` is the domain that writes `relation`, a nested one below a
  # schema of `domain`.
  defp contradictions(writer, relation, domain, place, prefix) do
    for {name, association} <- entries(relation, :associations),
        {spec, spec_path} <- relationships(writer, name, association, place, prefix),
        error <-
          contradiction(association, spec, spec_path) ++
            below(spec, spec_path, association, domain),
        do: error
  end

  defp contradiction(association, spec, path) do
    if Core.map_value(association, :ownership) in @owned and
         Core.map_value(spec, :ownership) in @shared,
       do: [error(path ++ [:ownership], "contradicts the association, which says owned")],
       else: []
  end

  defp below(spec, path, association, domain) do
    case {Core.map_value(spec, :domain), schema(domain, Core.map_value(association, :queryable))} do
      {%{} = child, {id, schema}} ->
        contradictions(child, schema, domain, [:schemas, id], path ++ [:domain])

      _none ->
        []
    end
  end

  defp relationships(writer, name, association, place, prefix) do
    declared =
      for {declared, spec} <- entries(Core.map_value(writer, :writes), :relationships),
          name(declared) == name(name),
          is_map(spec),
          do: {spec, prefix ++ [:writes, :relationships, declared]}

    case Core.map_value(association, :write) do
      %{} = spec -> [{spec, place ++ [:associations, name, :write]} | declared]
      _none -> declared
    end
  end

  defp schema(domain, queryable) do
    Enum.find(entries(domain, :schemas), fn {id, schema} ->
      is_map(schema) and not is_nil(name(id)) and name(id) == name(queryable)
    end)
  end

  defp nested(domain, source) do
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

  defp error(path, problem),
    do: Core.error(:invalid_domain, path, "#{Enum.map_join(path, ".", &to_string/1)} #{problem}")

  defp entries(section, key), do: section |> Core.map_value(key) |> map() |> Map.to_list()

  defp map(%{} = value) when not is_struct(value), do: value
  defp map(_value), do: %{}

  defp name(name) when is_binary(name), do: name
  defp name(name) when is_atom(name) and not is_nil(name), do: Atom.to_string(name)
  defp name(_name), do: nil
end
