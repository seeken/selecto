defmodule Selecto.Domain.Check.UnknownKeys do
  @moduledoc false
  # The keys of columns and of `writes`, and the advice of the domain check about those that
  # do nothing here. `WriteSettings` refuses a key of `writes` that no runtime knows.

  alias Selecto.Domain.Check.TenantPaths
  alias SelectoUpdato.WriteContract

  # Switches of a column that the query contract also reads with a question mark.
  @switches ~w(selectable detail_selectable filterable query_filterable sortable groupable
               aggregatable)

  # What Selecto and its API read beside the keys that `SelectoUpdato.WriteContract` knows.
  @known %{
    column:
      @switches ++
        Enum.map(@switches, &(&1 <> "?")) ++
        ~w(aggregate_functions aggregates behavior capability capability_target choice_source
           choices classification colid comparators computed datetime_storage default default_aggregate
           default_grouping description epoch_storage field filter_choices filter_operators
           filter_type format hidden html_format icon icon_family id internal items label length link
           max_length multiple name nullable operators option_provider options picker_hidden
           precision presentation presentation_type read_only redacted reference scale schema
           searchable select storage synonyms text_case type unit validations value_order write),
    writes: ~w(constraints fields hooks host_bound_fields operations relationships row_revision
               scope scopes transitions unique_keys validations version),
    scope: [],
    tenant: [],
    field: ~w(document_actions label normalize required rules),
    operation: ~w(fields),
    relationship: ~w(max_rows relationships rules table tenant_field),
    constraints: ~w(foreign_keys optimistic_lock),
    foreign_key: ~w(error_code references required source where),
    reference: ~w(field relation tenant_field)
  }

  # Keys that another runtime reads. A domain with one loads, so that it loads everywhere.
  @elsewhere %{
    writes: ~w(audit),
    field: ~w(foreign_key returning),
    relationship: ~w(allowed_strategies delete_policy host_persisted strategies)
  }

  # Whether a runtime reads the key, or it belongs to the host.
  @doc false
  @spec known_anywhere?(atom(), String.t()) :: boolean()
  def known_anywhere?(kind, key),
    do: host?(key) or key in known(kind) or key in Map.get(@elsewhere, kind, [])

  defp host?(key), do: String.starts_with?(key, "x-")

  defp known(kind),
    do: @known[kind] ++ Enum.map(WriteContract.known_keys(kind), &Atom.to_string/1)

  @doc false
  @spec warnings([TenantPaths.domain()]) :: [map()]
  def warnings(domains) do
    known = Map.new(Map.keys(@known), &{&1, MapSet.new(known(&1))})

    for %{document: document, path: path} <- domains,
        {kind, spec, place} <- specs(document),
        key <- Map.keys(object(spec)),
        not MapSet.member?(known[kind], key),
        not host?(key),
        kind == :column or known_anywhere?(kind, key) do
      %{
        code: :unknown_domain_key,
        path: path ++ place ++ [key],
        advice: "Selecto does not know the key #{inspect(key)} and ignores it.",
        suggestion:
          if(kind == :column,
            do: "Correct the spelling or remove the key.",
            else: "Do not rely on it here, or remove the key."
          )
      }
    end
  end

  # `{kind, spec, place}` of each object with keys of its own.
  @doc false
  @spec specs(map()) :: [{atom(), term(), [String.t()]}]
  def specs(document) do
    relations = for {path, relation} <- relations(document), do: {object(relation), path}

    columns =
      for {relation, path} <- [{document, []} | relations],
          {name, column} <- object(relation["columns"]),
          do: {:column, column, path ++ ["columns", name]}

    column_writes =
      for {:column, column, path} <- columns,
          do: {:field, object(column)["write"], path ++ ["write"]}

    association_writes =
      for {relation, path} <- relations,
          {name, association} <- object(relation["associations"]),
          do:
            {:relationship, object(association)["write"], path ++ ["associations", name, "write"]}

    columns ++ column_writes ++ association_writes ++ writes(document["writes"])
  end

  defp writes(writes) do
    writes = object(writes)
    constraints = object(writes["constraints"])

    scopes =
      for key <- ["scope", "scopes"],
          scope = object(writes[key]),
          spec <- [
            {:scope, scope, ["writes", key]},
            {:tenant, scope["tenant"], ["writes", key, "tenant"]}
          ],
          do: spec

    registries =
      for {kind, key} <- [field: "fields", operation: "operations", relationship: "relationships"],
          {name, spec} <- object(writes[key]),
          do: {kind, spec, ["writes", key, name]}

    foreign_keys =
      for {name, spec} <- object(constraints["foreign_keys"]),
          path = ["writes", "constraints", "foreign_keys", name],
          entry <- [
            {:foreign_key, spec, path},
            {:reference, object(spec)["references"], path ++ ["references"]}
          ],
          do: entry

    [{:writes, writes, ["writes"]}, {:constraints, constraints, ["writes", "constraints"]}] ++
      scopes ++ registries ++ foreign_keys
  end

  defp object(value) when is_map(value) and not is_struct(value), do: value
  defp object(_value), do: %{}

  defp relations(document) do
    source = if is_map(document["source"]), do: [{["source"], document["source"]}], else: []

    schemas =
      for {name, schema} <- object(document["schemas"]),
          is_map(schema),
          do: {["schemas", name], schema}

    source ++ schemas
  end
end
