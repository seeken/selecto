defmodule Selecto.Domain.Check.TenantPaths do
  @moduledoc false
  # Advice of the domain check about paths that may show the rows of another tenant.
  # Loading a domain does not ask for it.
  #
  # From the source on, each table is a tenant's (it declares a tenant column), a child
  # (it has none, and the domain says that it belongs to the row above it) or shared by all
  # tenants. A path may go from a tenant's table or a child to a shared table, never from a
  # shared table to a tenant's.

  import Selecto.Domain.JsonAdmission, only: [object: 1, version: 1]

  alias Selecto.Domain.Ownership

  @typep table :: %{
           id: :source | String.t(),
           name: String.t() | nil,
           tenant: String.t() | nil,
           spec: map(),
           path: [String.t()],
           tenant_path: [String.t()]
         }

  # A document, or one nested in it. `child?` says whether its source belongs to the row
  # above it.
  @type domain :: %{
          document: map(),
          path: [String.t()],
          tables: %{optional(:source | String.t()) => table()},
          child?: boolean()
        }

  @type warning :: %{
          code: atom(),
          path: [String.t()],
          advice: String.t(),
          suggestion: String.t()
        }

  @doc false
  # The document and those nested in it for writes, the outer ones first.
  @spec domains(map()) :: [domain()]
  def domains(document), do: domains(document, [], false)

  defp domains(document, path, child?) do
    source = object(document["source"])

    source = Map.put(source, "tenant_field", source_tenant(document))

    tenant_path =
      if version(document) == 2, do: ["tenant", "field"], else: ["source", "tenant_field"]

    schemas =
      for {id, schema} <- entries(document["schemas"]), is_map(schema) do
        path = path ++ ["schemas", id]
        {id, table(id, schema, path, path ++ ["tenant_field"])}
      end

    domain = %{
      document: Map.put(document, "source", source),
      path: path,
      tables:
        Map.new([
          {:source, table(:source, source, path ++ ["source"], path ++ tenant_path)} | schemas
        ]),
      child?: child?
    }

    [
      domain
      | Enum.flat_map(nested(domain), fn {document, place, child?} ->
          domains(document, path ++ place, child?)
        end)
    ]
  end

  defp table(id, spec, path, tenant_path) do
    %{
      id: id,
      name: name(spec["source_table"]),
      tenant: name(spec["tenant_field"]),
      spec: spec,
      path: path,
      tenant_path: tenant_path
    }
  end

  defp nested(%{document: document, tables: %{source: source}} = domain) do
    associations = object(source.spec["associations"])

    declared =
      for {name, spec} <- entries(object(document["writes"])["relationships"]),
          do: {name, spec, ["writes", "relationships", name, "domain"]}

    colocated =
      for {name, association} <- entries(associations),
          do:
            {name, object(association)["write"],
             ["source", "associations", name, "write", "domain"]}

    for {name, spec, place} <- declared ++ colocated,
        nested = object(spec)["domain"],
        is_map(nested) do
      # A relationship may do without an association of its name.
      parent_key = spec["parent_key"]

      association =
        object(associations[name] || %{"owner_key" => parent_key || source.spec["primary_key"]})

      child? =
        not shared?(source, domain.child?) and Ownership.owned?(association, spec) and
          parent_key in [nil, association["owner_key"]] and
          one_parent?(association, source, source_tenant(nested), domain)

      {nested, place, child?}
    end
  end

  # The tenant column of the source.
  defp source_tenant(document) do
    if version(document) == 2,
      do: name(object(document["tenant"])["field"]),
      else: name(object(document["source"])["tenant_field"])
  end

  @doc false
  @spec warnings([domain()]) :: [warning()]
  def warnings(domains) do
    tables =
      Enum.flat_map(domains, &Enum.sort_by(Map.values(&1.tables), fn table -> order(table) end))

    {index, disagreements} = Enum.reduce(tables, {%{}, []}, &define/2)
    {_seen, paths} = Enum.reduce(domains, {%{}, []}, &walk/2)
    foreign_keys = Enum.flat_map(domains, &foreign_keys(&1, index))

    # Without any tenant there is nobody whose rows a wrong owner could show.
    paths =
      if Enum.any?(tables, & &1.tenant) or foreign_keys != [],
        do: paths,
        else: Enum.reject(paths, &(&1.code == :invalid_relationship_ownership))

    disagreements ++ paths ++ foreign_keys ++ tenant_advice(domains) ++ unfiltered(tables)
  end

  defp order(%{id: :source}), do: {0, ""}
  defp order(%{id: id}), do: {1, id}

  # ---------------------------------------------------------------- tenant columns

  @common_tenant_names ~w(tenant_id org_id organization_id account_id company_id workspace_id)

  # A later schema or nested domain can supply a name for an earlier column.
  # Keep these hints out of the table index used for ownership and joins.
  defp tenant_advice(domains) do
    {names, shared, candidates} =
      Enum.reduce(domains, {MapSet.new(@common_tenant_names), %{}, []}, &collect_names/2)

    for table <- candidates,
        facts(shared, table.name) == [],
        column <- Map.keys(object(table.spec["columns"])),
        MapSet.member?(names, column) do
      warning(
        :possible_tenant_field,
        table.path ++ ["columns", column],
        "This column looks like a tenant column.",
        "Declare this column as the table's tenant_field or mark the table as shared."
      )
    end
  end

  defp collect_names(%{document: document, tables: tables}, {names, shared, candidates}) do
    writes = object(document["writes"])
    scope = if is_map(writes["scope"]), do: writes["scope"], else: object(writes["scopes"])
    second = second_tenant(document)

    shared =
      if scope["shared"] == true,
        do: learn(shared, tables.source.name, true, tables.source.path),
        else: shared

    for {id, table} <- tables, reduce: {names, shared, candidates} do
      {names, shared, candidates} ->
        fields = Enum.reject([table.tenant, if(id == :source, do: second)], &is_nil/1)
        candidates = if fields == [], do: [table | candidates], else: candidates
        names = Enum.reduce(fields, names, &MapSet.put(&2, &1))

        names =
          for {_, edge} <- object(table.spec["associations"]),
              is_map(edge),
              through = object(edge["through"]),
              column = name(through["through_scope_key"]),
              through["source_scope_key"] in fields or
                tenant_target?(tables[edge["queryable"]], through["target_scope_key"]),
              into: names,
              do: column

        {names, shared, candidates}
    end
  end

  defp tenant_target?(%{tenant: field}, field) when is_binary(field), do: true
  defp tenant_target?(_, _), do: false

  # Each definition of a table names the same tenant column, or none does.
  defp define(table, {index, warnings}) do
    warnings =
      case Enum.find(facts(index, table.name), fn {tenant, _path} -> tenant != table.tenant end) do
        nil ->
          warnings

        {_tenant, other} ->
          [
            warning(
              :invalid_tenant_field,
              table.tenant_path,
              "The definition of the table #{inspect(table.name)} at #{place(other)} does not declare " <>
                "the same tenant column.",
              "Declare the same tenant column in every definition of the table."
            )
            | warnings
          ]
      end

    {learn(index, table.name, table.tenant, table.path), warnings}
  end

  # A join table takes the `required_filters` of no relation.
  defp unfiltered(tables) do
    filtered =
      for %{spec: %{"required_filters" => [_ | _]}} = table <- tables,
          reduce: %{},
          do: (index -> learn(index, table.name, true, table.path))

    for table <- tables,
        {name, association} <- entries(table.spec["associations"]),
        through = object(object(association)["through"]),
        object(through["where"]) == %{},
        [{true, relation} | _] <- [facts(filtered, name(through["table"]))] do
      warning(
        :join_table_unfiltered,
        table.path ++ ["associations", name, "through"],
        "The join table #{inspect(through["table"])} shows the rows that required_filters of " <>
          "#{place(relation)} hide.",
        "If those rows shall not count here either, state the condition in through.where."
      )
    end
  end

  # Reads go by the `tenant_field` of the table itself, so a foreign key that names another
  # one shows a definition that forgot it.
  defp foreign_keys(%{document: document, path: path} = domain, index) do
    constraints = object(object(document["writes"])["constraints"])
    tenants = tenants_tables(domain)

    for {key, spec} <- entries(constraints["foreign_keys"]),
        reference = object(object(spec)["references"]),
        at = path ++ ["writes", "constraints", "foreign_keys", key, "references", "tenant_field"],
        table = name(reference["relation"]),
        keys = for({column, _path} <- facts(tenants, table), do: column),
        warning = foreign_key(reference["tenant_field"], table, keys, index, at) do
      warning
    end
  end

  defp foreign_key(false, table, [key | _], _index, at) do
    warning(
      :invalid_tenant_field,
      at,
      "The foreign key calls #{inspect(table)} shared, but its rows are the tenants of the " <>
        "table that refers to it. A write is refused.",
      "Write \"tenant_field\": #{inspect(key)} here."
    )
  end

  defp foreign_key(column, table, keys, index, at) do
    facts = facts(index, table)

    if name(column) && column not in keys &&
         (facts == [] or Enum.any?(facts, fn {tenant, _path} -> tenant != column end)) do
      warning(
        :invalid_tenant_field,
        at,
        "The foreign key names the tenant column #{inspect(column)} of " <>
          "#{if table, do: inspect(table), else: "an unnamed table"}, " <>
          "which no definition of that table declares, or not every one.",
        "Add a schema for the table if it has none, and declare this tenant column there."
      )
    end
  end

  # The tables whose key a tenant column of the source names, with that key: each row is a
  # tenant, and the key is the tenant column of the table.
  defp tenants_tables(%{document: document, tables: %{source: source} = tables}) do
    own = [source.tenant, second_tenant(document)]

    for {_name, edge} <- entries(source.spec["associations"]),
        is_map(edge),
        is_nil(edge["through"]) and is_nil(edge["target_scope_key"]),
        owner = name(edge["owner_key"]),
        owner in own,
        related = name(edge["related_key"]),
        target = tables[edge["queryable"]],
        is_nil(target.tenant),
        reduce: %{} do
      index -> learn(index, target.name, related, target.path)
    end
  end

  # The tenant column of the source that only writes go by.
  defp second_tenant(document) do
    writes = object(document["writes"])
    scope = if is_map(writes["scope"]), do: writes["scope"], else: object(writes["scopes"])
    tenant = object(scope["tenant"])

    if version(document) == 2,
      do: name(object(document["tenant"])["write_field"]),
      else: name(tenant["field"]) || name(tenant["tenant_field"])
  end

  # ------------------------------------------------------------------------- paths

  # Follows every association from the source on. A schema is visited once as a child and
  # once as a shared table, so cycles end.
  defp walk(%{tables: %{source: source}} = domain, {seen, warnings}) do
    state = %{
      seen: seen,
      warnings: query_members(domain) ++ warnings,
      visited: MapSet.new([{:source, domain.child?}]),
      next: []
    }

    domain =
      Map.merge(domain, %{
        index:
          Enum.reduce(Map.values(domain.tables), %{}, fn table, index ->
            learn(index, table.name, table.tenant, table.path)
          end),
        owned: written(domain.document, source, domain.tables)
      })

    state =
      if source.tenant, do: state, else: belongs(state, source.path, source.name, domain.child?)

    state = steps([{source, domain.child?, []}], domain, state)
    {state.seen, state.warnings}
  end

  defp steps([], _domain, state), do: state

  defp steps(level, domain, state) do
    state =
      for {from, child?, route} <- level,
          links = if(shared?(from, child?), do: MapSet.new(), else: owned_links(from, domain)),
          {name, association} <- entries(from.spec["associations"]),
          reduce: state do
        state ->
          step = %{
            name: name,
            association: object(association),
            path: from.path ++ ["associations", name],
            route: [name | route],
            from: from,
            links: links,
            shared?: shared?(from, child?)
          }

          state |> join_table(step, domain) |> target(step, domain)
      end

    steps(Enum.reverse(state.next), domain, %{state | next: []})
  end

  # Returns the state with the table that the last join of the step starts from.
  defp join_table(state, %{association: association, from: from} = step, domain) do
    case name(object(association["through"])["table"]) do
      nil ->
        {state, label(from), step.shared?}

      table ->
        path = step.path ++ ["through", "table"]
        facts = facts(domain.index, table)
        tenant? = Enum.any?(facts, fn {tenant, _path} -> tenant != nil end)
        unclear? = length(facts) != 1

        state =
          state
          |> warn_if(unclear?, fn ->
            warning(
              :foreign_key_tenant_scope_undeclared,
              path,
              "Nothing says whether the join table #{inspect(table)} has a tenant column, " <>
                "or its definitions disagree.",
              "Add a schema for the join table, with its tenant_field if it has one."
            )
          end)
          |> warn_if(step.shared? and tenant?, fn ->
            shared_step(path, step, label(from), inspect(table))
          end)

        shared? = not tenant? or unclear?

        # A row's own children may be its join table: a line of the order links it to a tag.
        # The next table is still judged as for any join table.
        own? = not unclear? and MapSet.member?(step.links, bridge_key(table, association))
        state = if shared? and not own?, do: belongs(state, path, table, false), else: state

        {state, inspect(table), shared?}
    end
  end

  # An association without its schema is an error already.
  defp target({state, left, left_shared?}, step, domain) do
    case domain.tables[step.association["queryable"]] do
      nil -> state
      to -> target(state, step, domain, to, left, left_shared?)
    end
  end

  defp target(
         state,
         %{from: from, association: association} = step,
         domain,
         to,
         left,
         left_shared?
       ) do
    owned? = owned?(association, from, step.name, domain)
    owner? = owned? and not step.shared? and one_parent?(association, from, to.tenant, domain)
    child? = owner? and is_nil(to.tenant)

    state =
      state
      |> warn_if(left_shared? and tenant_table?(to), fn ->
        shared_step(step.path, step, left, label(to))
      end)
      |> warn_if(owned? and not owner?, fn ->
        warning(
          :invalid_relationship_ownership,
          step.path,
          "#{label(to)} cannot belong to a row of #{label(from)} on the path " <>
            "#{route(step.route)}.",
          "Associate the child directly with a tenant's table or its child, by the whole " <>
            "primary key of that table, or remove the ownership."
        )
      end)

    state = if to.tenant, do: state, else: belongs(state, step.path, to.name, child?)

    if MapSet.member?(state.visited, {to.id, child?}) do
      state
    else
      %{
        state
        | visited: MapSet.put(state.visited, {to.id, child?}),
          next: [{to, child?, step.route} | state.next]
      }
    end
  end

  # A CTE, lateral or subquery reads a schema beside the associations.
  defp query_members(%{tables: %{source: source} = tables} = domain) do
    members = object(domain.document["query_members"])

    for group <- ["ctes", "laterals", "subqueries"],
        shared?(source, domain.child?),
        {name, member} <- entries(members[group]),
        table = tables[object(member)["source"]],
        tenant_table?(table) do
      path = domain.path ++ ["query_members", group, name, "source"]
      shared_step(path, %{route: [name]}, label(source), label(table))
    end
  end

  defp shared?(table, child?), do: is_nil(table.tenant) and not child?

  # A tenant column that the table does not list is an error already.
  defp tenant_table?(table),
    do: table.tenant != nil and Map.has_key?(object(table.spec["columns"]), table.tenant)

  defp owned?(association, from, name, domain),
    do: Ownership.owned?(association) or MapSet.member?(domain.owned, {from.id, name})

  # `Ownership.whole_key?/3` reads a loaded domain. This gives it the parts that it needs,
  # in that form: the tenant columns of the domain and of both tables.
  defp one_parent?(association, parent, child_tenant, %{document: document, tables: tables}) do
    second =
      if version(document) == 2,
        do: %{"field" => object(document["tenant"])["write_field"]},
        else: object(object(object(document["writes"])["scope"])["tenant"])

    domain = %{
      "source" => %{"tenant_field" => tables.source.tenant},
      "schemas" => %{"child" => %{"tenant_field" => child_tenant}},
      "writes" => %{
        "scope" => %{
          "tenant" => %{"field" => name(second["field"]) || name(second["tenant_field"])}
        }
      }
    }

    # Of the fields of the parent it only asks for this one.
    fields =
      if Map.has_key?(object(parent.spec["columns"]), child_tenant), do: [child_tenant], else: []

    relation = Map.put(parent.spec, "fields", fields)

    is_nil(association["through"]) and
      Ownership.whole_key?(Map.put(association, "queryable", "child"), relation, domain)
  end

  # The owned children of a table, by the table and the columns that join them.
  defp owned_links(from, domain) do
    for {name, association} <- entries(from.spec["associations"]),
        association = object(association),
        owned?(association, from, name, domain),
        %{name: table, tenant: nil} when table != nil <-
          [domain.tables[association["queryable"]]],
        name(association["related_key"]),
        one_parent?(association, from, nil, domain),
        into: MapSet.new(),
        do:
          link_key(table, [
            association["owner_key"],
            association["related_key"],
            association["source_scope_key"],
            association["target_scope_key"]
          ])
  end

  defp bridge_key(table, association) do
    through = association["through"]

    link_key(table, [
      association["owner_key"],
      through["owner_key"],
      through["source_scope_key"],
      through["through_scope_key"]
    ])
  end

  defp link_key(table, columns), do: {String.downcase(table), Enum.map(columns, &name/1)}

  # The associations whose rows a relationship calls owned, also one of a nested domain,
  # which writes the associations of the schema that it belongs to.
  defp written(document, table, tables, root? \\ true) do
    relationships = object(object(document["writes"])["relationships"])
    authored = object(object(document["source"])["associations"])

    for {name, association} <- entries(table.spec["associations"]),
        child = tables[object(association)["queryable"]],
        spec <- [relationships[name], object(authored[name])["write"]],
        is_map(spec),
        root? or same_child?(authored[name], object(association), child, document),
        reduce: MapSet.new() do
      owned ->
        owned =
          if Ownership.owned?(%{}, spec), do: MapSet.put(owned, {table.id, name}), else: owned

        # The nested domain speaks of the child only if it starts on the same table.
        if is_map(spec["domain"]) and child != nil and
             same_table?(object(object(spec["domain"])["source"])["source_table"], child),
           do: MapSet.union(owned, written(spec["domain"], child, tables, false)),
           else: owned
    end
  end

  # The same name in a nested domain can refer to a different child.
  defp same_child?(%{} = own, association, child, document) do
    schema = object(object(document["schemas"])[own["queryable"]])

    child != nil and same_table?(schema["source_table"], child) and
      Map.take(own, ["owner_key", "related_key"]) ==
        Map.take(association, ["owner_key", "related_key"])
  end

  defp same_child?(_none, _association, _child, _document), do: true

  defp same_table?(table, %{name: name}),
    do: is_binary(table) and name != nil and String.downcase(table) == String.downcase(name)

  # A table without a tenant column belongs to the row above it on every path, or on none.
  defp belongs(state, path, table, child?) do
    contradicted? = Enum.any?(facts(state.seen, table), fn {other, _path} -> other != child? end)

    state =
      warn_if(state, contradicted?, fn ->
        warning(
          :invalid_relationship_ownership,
          path,
          "#{inspect(table)} belongs to the row above it on one path and is shared on another.",
          "Declare \"ownership\": \"owned\" on each association that leads to it, or on none."
        )
      end)

    %{state | seen: learn(state.seen, table, child?, path)}
  end

  defp shared_step(path, step, from, to) do
    warning(
      :shared_to_tenant,
      path,
      "The path #{route(step.route)} leads from #{from}, which all tenants share, to " <>
        "the tenant's table #{to}.",
      "Start from #{to}, declare the tenant column of #{from}, or declare " <>
        "\"ownership\": \"owned\" on the association to #{from} if its rows belong to their parent."
    )
  end

  # ------------------------------------------------------------------- table names

  # What is known about the tables, by name: `%{fact => path}`, with at most two facts, as
  # two show that the domain contradicts itself. A name without its database schema may be
  # that of the table in any, so each table is kept under both keys.
  defp learn(index, nil, _fact, _path), do: index

  defp learn(index, table, fact, path) do
    {exact, any} = keys(table)

    for key <- [exact, any], reduce: index do
      index ->
        Map.update(index, key, %{fact => path}, fn known ->
          if map_size(known) < 2, do: Map.put_new(known, fact, path), else: known
        end)
    end
  end

  defp facts(_index, nil), do: []

  defp facts(index, table) do
    keys =
      case keys(table) do
        {{_schema, bare} = exact, _any} -> [exact, bare]
        {_bare, any} -> [any]
      end

    keys
    |> Enum.flat_map(&Map.get(index, &1, %{}))
    |> Enum.uniq_by(fn {fact, _path} -> fact end)
  end

  defp keys(table) do
    case table |> String.downcase() |> String.split(".") |> Enum.take(-2) do
      [bare] -> {bare, {:any, bare}}
      [schema, bare] -> {{schema, bare}, {:any, bare}}
    end
  end

  # ----------------------------------------------------------------------- helpers

  defp warn_if(state, false, _warning), do: state
  defp warn_if(state, true, warning), do: Map.update!(state, :warnings, &[warning.() | &1])

  defp warning(code, path, advice, suggestion),
    do: %{code: code, path: path, advice: advice, suggestion: suggestion}

  # The last steps are enough to find the place, and a path may be thousands long.
  defp route(names) do
    {last, rest} = Enum.split(names, 8)
    names = if rest == [], do: Enum.reverse(last), else: ["…" | Enum.reverse(last)]
    inspect(Enum.join(names, "."))
  end

  # A table in a message, by its schema id if it has no name.
  defp label(table), do: inspect(table.name || to_string(table.id))

  defp place(path), do: inspect(Enum.join(path, "."))

  defp entries(section), do: section |> object() |> Enum.sort_by(&elem(&1, 0))

  # `false` as a tenant field says that there is none.
  defp name(name) when is_binary(name) and name != "", do: name
  defp name(_name), do: nil
end
