defmodule Selecto.Domain.Check.TenantPaths do
  @moduledoc false
  # Finds the paths of a domain that may show the rows of another tenant. A domain with a
  # finding that is `refused?` does not load; the others are advice of the domain check.
  #
  # From the source on, each table is a tenant's (it declares a tenant column), a child
  # (it has none, and the domain says that it belongs to the row above it) or shared by all
  # tenants. A path may go from a tenant's table or a child to a shared table, never from a
  # shared table to a tenant's.

  alias Selecto.Domain.Check.Document
  alias Selecto.Domain.Check.OwnerKey
  alias Selecto.Domain.Check.WriteSettings
  alias Selecto.Domain.Ownership
  alias Selecto.Domain.SharedTables
  alias Selecto.SQL.QualifiedIdentifier
  alias Selecto.SqlName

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
          child?: boolean(),
          nameless: [finding()]
        }

  @type finding :: %{
          required(:code) => atom(),
          required(:path) => [String.t()],
          required(:advice) => String.t(),
          required(:suggestion) => String.t(),
          required(:refused?) => boolean(),
          optional(:message) => String.t()
        }

  # What a relationship says if its rows are those of a join table, and all that it may say.
  @link_words ~w(join_only join_association)
  @words @link_words ++ ~w(owned composition shared_reference shared_association derived deferred)

  # The columns by which a table owns rows, and the same ones seen from these rows.
  @keys ~w(owner_key related_key source_scope_key target_scope_key)
  @keys_back ~w(related_key owner_key target_scope_key source_scope_key)

  @doc false
  # Why a domain does not load, written as a JSON document or in Elixir. A path between
  # tenants comes first, as the others often follow from it.
  @spec errors(term()) :: [finding()]
  def errors(domain), do: domain |> Document.build() |> domains() |> errors_of()

  @doc false
  # The same for JSON that is checked as a whole. There a tenant column that its table does
  # not list is an error of its own; a domain in Elixir may load without that check.
  @spec document_errors(map()) :: [finding()]
  def document_errors(document) do
    domains = document |> Document.with_joins() |> domains()
    errors_of(domains, unlisted(domains))
  end

  defp errors_of(domains, unlisted \\ []) do
    domains
    |> findings()
    |> Enum.concat(unlisted ++ WriteSettings.findings(domains))
    |> Enum.filter(& &1.refused?)
    |> Enum.uniq_by(&{&1.path, &1.code})
    |> Enum.sort_by(&{&1.code != :invalid_domain, &1.code != :shared_to_tenant, &1.path})
    |> Enum.map(fn finding ->
      place = Enum.join(finding.path, ".")
      Map.put(finding, :message, "#{place}: #{finding.advice} #{finding.suggestion}")
    end)
  end

  @doc false
  # These before the other errors of the domain, as they say what to correct first. But a
  # table that is marked as shared and has a tenant contradicts itself, and its own error
  # says so.
  @spec first([map()], [map()], map()) :: [map()]
  def first([], others, _domain), do: others

  def first(errors, others, domain) do
    if SharedTables.conflicts(domain) == [], do: errors ++ others, else: others ++ errors
  end

  @doc false
  # The code of a refused domain: that of its first error, if a caller should know it.
  @spec code([map()]) :: atom()
  def code([%{refused?: true, code: code} | _others]), do: code
  def code([%{code: :invalid_tenant_field = code} | _others]), do: code
  def code([%{reason: :unknown_domain_key = code} | _others]), do: code
  def code(_errors), do: :invalid_domain

  @doc false
  # The document and those nested in it for writes, the outer ones first.
  @spec domains(map()) :: [domain()]
  def domains(document), do: domains(document, [], false)

  defp domains(document, path, child?) do
    source = object(document["source"])
    nameless = nameless(document, path)

    source = Map.put(source, "tenant_field", source_tenant(document))
    schema = source["source_schema"]

    tenant_path =
      if version(document) == 2, do: ["tenant", "field"], else: ["source", "tenant_field"]

    schemas =
      for {id, relation} <- entries(document["schemas"]), is_map(relation) do
        path = path ++ ["schemas", id]
        {id, table(id, relation, path, path ++ ["tenant_field"], schema)}
      end

    domain = %{
      document: Map.put(document, "source", source),
      path: path,
      tables:
        Map.new([
          {:source, table(:source, source, path ++ ["source"], path ++ tenant_path, schema)}
          | schemas
        ]),
      child?: child?,
      nameless: nameless
    }

    [
      domain
      | Enum.flat_map(nested(domain), fn {document, place, child?} ->
          domains(document, path ++ place, child?)
        end)
    ]
  end

  # The tables whose `tenant_field` names no column. JSON null is no declaration.
  defp nameless(document, path) do
    relations =
      [{["source"], object(document["source"])}] ++
        for {id, relation} <- entries(document["schemas"]), do: {["schemas", id], relation}

    # What false means on the table that a domain starts on is not decided.
    for {place, %{"tenant_field" => tenant} = relation} when not is_nil(tenant) <- relations,
        not column?(tenant) and (tenant != false or place == ["source"]) do
      cure =
        if place == ["source"],
          do: "or remove the key if all tenants share the table.",
          else: "or false if all tenants share the table."

      refusal(
        :invalid_tenant_field,
        path ++ place ++ ["tenant_field"],
        "the tenant_field of #{name(relation["source_table"]) || List.last(place)} names no column.",
        "Write the name of the tenant column, " <> cure
      )
    end
  end

  defp column?(name), do: is_binary(name) and QualifiedIdentifier.validate_part(name) == :ok

  defp table(id, spec, path, tenant_path, schema) do
    %{
      id: id,
      name: table_name(spec["source_table"], spec["source_schema"] || schema),
      tenant: name(spec["tenant_field"]),
      spec: spec,
      path: path,
      tenant_path: tenant_path
    }
  end

  # The database schema of the source holds for the tables that declare none.
  defp table_name(table, schema) do
    case {name(table), name(schema)} do
      {nil, _schema} -> nil
      {table, nil} -> table
      {table, schema} -> if String.contains?(table, "."), do: table, else: "#{schema}.#{table}"
    end
  end

  defp nested(%{document: document, tables: %{source: source}} = domain) do
    associations = object(source.spec["associations"])

    for {name, spec, place} <- relationships(document),
        nested = spec["domain"],
        is_map(nested) do
      # A relationship may do without an association of its name.
      parent_key = spec["parent_key"]

      association =
        object(associations[name] || %{"owner_key" => parent_key || source.spec["primary_key"]})

      child? =
        not shared?(source, domain.child?) and Ownership.owned?(association, spec) and
          parent_key in [nil, association["owner_key"]] and
          one_parent?(association, source, source_tenant(nested), domain)

      {nested, place ++ ["domain"], child?}
    end
  end

  # `{name, spec, place}` of each write relationship, also of those beside an association.
  defp relationships(document) do
    declared =
      for {name, spec} <- entries(object(document["writes"])["relationships"]),
          do: {name, object(spec), ["writes", "relationships", name]}

    colocated =
      for {name, association} <- entries(object(document["source"])["associations"]),
          write = object(association)["write"],
          do: {name, object(write), ["source", "associations", name, "write"]}

    declared ++ colocated
  end

  # The tenant column of the source.
  defp source_tenant(document) do
    if version(document) == 2,
      do: name(object(document["tenant"])["field"]),
      else: name(object(document["source"])["tenant_field"])
  end

  @doc false
  @spec findings([domain()]) :: [finding()]
  def findings(domains) do
    tables =
      Enum.flat_map(domains, &Enum.sort_by(Map.values(&1.tables), fn table -> order(table) end))

    {index, disagreements} = Enum.reduce(tables, {%{}, []}, &define/2)
    {seen, paths, reached, _held} = Enum.reduce(domains, {%{}, [], [], MapSet.new()}, &walk/2)
    foreign_keys = Enum.flat_map(domains, &foreign_keys(&1, index))

    # Without any tenant there is nobody whose rows a wrong owner or an unknown join table
    # could show.
    paths =
      if Enum.any?(tables, & &1.tenant) or foreign_keys != [] do
        paths ++ Enum.flat_map(domains, &(whose_rows(&1) ++ keys_alone(&1)))
      else
        advice =
          for finding <- paths,
              finding.code != :invalid_relationship_ownership,
              do: %{finding | refused?: false}

        advice ++ Enum.flat_map(domains, &unknown_words/1)
      end

    Enum.flat_map(domains, & &1.nameless) ++
      Enum.flat_map(domains, &key_compare/1) ++
      disagreements ++
      paths ++
      foreign_keys ++
      Enum.flat_map(domains, &two_scopes/1) ++
      shared_but_owned(tables, seen) ++
      advice(domains, reached, index, seen) ++ unfiltered(tables)
  end

  @doc false
  # Whether no table of the domains declares a tenant column. Then the check judged no path.
  @spec no_tenant?([domain()]) :: boolean()
  def no_tenant?(domains) do
    tables = Enum.flat_map(domains, &Map.values(&1.tables))
    not Enum.any?(tables, & &1.tenant) and Enum.flat_map(domains, &foreign_keys(&1, %{})) == []
  end

  # A joined table says with `"tenant_field": false` that all tenants share it.
  defp all_tenants?(table), do: table.id != :source and table.spec["tenant_field"] == false

  defp shared_but_owned(tables, seen) do
    for table <- tables, all_tenants?(table), {true, _path} <- facts(seen, table.name) do
      refusal(
        :invalid_tenant_field,
        table.tenant_path,
        "\"tenant_field\": false says that all tenants share #{label(table)}, but the domain " <>
          "says that its rows belong to a parent.",
        "Remove the tenant_field here, or the ownership."
      )
    end
  end

  # A tenant column that its table does not list. An association to the table says that it
  # leads to a table whose tenant is not clear.
  defp unlisted(domains) do
    for %{tables: tables} = domain <- domains,
        table <- Enum.sort_by(Map.values(tables), &order/1),
        table.tenant != nil and not listed?(table, domain),
        finding <- unlisted(table, domain),
        do: finding
  end

  defp unlisted(table, %{tables: tables}) do
    about = "#{label(table)} does not list its tenant column #{table.tenant}."
    cure = "List the column in the fields and columns of the table."

    joined =
      for from <- Enum.sort_by(Map.values(tables), &order/1),
          {name, association} <- entries(from.spec["associations"]),
          is_binary(name),
          object(association)["queryable"] == table.id,
          do: from.path ++ ["associations", name]

    case joined do
      [] ->
        [refusal(:invalid_tenant_field, table.tenant_path, about, cure)]

      paths ->
        Enum.map(paths, &refusal(:foreign_key_tenant_scope_undeclared, &1, about, cure))
    end
  end

  # Version 2 has no `fields`.
  defp listed?(%{tenant: column, spec: spec}, %{document: document}) do
    Map.has_key?(object(spec["columns"]), column) and
      (version(document) == 2 or column in List.wrap(spec["fields"]))
  end

  defp order(%{id: :source}), do: {0, ""}
  defp order(%{id: id}), do: {1, id}

  # ---------------------------------------------------------------- tenant columns

  @common_tenant_names ~w(tenant_id org_id organization_id account_id company_id workspace_id)

  # A later schema or nested domain can supply a name for an earlier column.
  # Keep these hints out of the table index used for ownership and joins.
  defp advice(domains, reached, index, seen) do
    {names, shared, candidates} =
      Enum.reduce(domains, {MapSet.new(@common_tenant_names), %{}, []}, &collect_names/2)

    possible =
      for table <- candidates,
          facts(shared, table.name) == [],
          column <- Map.keys(object(table.spec["columns"])),
          MapSet.member?(names, column),
          do: {table, column}

    said =
      for {table, _column} <- possible,
          reduce: shared,
          do: (said -> learn(said, table.name, true, table.path))

    findings =
      for {table, column} <- possible do
        finding(
          false,
          :possible_tenant_field,
          table.path ++ ["columns", column],
          "This column looks like a tenant column.",
          "Declare this column as the table's tenant_field or mark the table as shared."
        )
      end

    findings ++ undeclared(reached, said, index, seen)
  end

  # Each table that a tenant's rows lead to and that does not say whose rows it holds, once.
  # It counts as shared, which may be wrong.
  defp undeclared(reached, said, index, seen) do
    {_said, findings} =
      for table <- Enum.sort_by(reached, & &1.path),
          table.name != nil and is_nil(table.spec["values"]) and
            is_nil(table.spec["tenant_field"]),
          not Enum.any?(facts(index, table.name), fn {tenant, _path} -> tenant end),
          not Enum.any?(facts(seen, table.name), fn {child?, _path} -> child? end),
          reduce: {said, []} do
        {said, findings} ->
          if facts(said, table.name) == [],
            do: {learn(said, table.name, true, table.path), [undeclared(table) | findings]},
            else: {said, findings}
      end

    findings
  end

  defp undeclared(table) do
    finding(
      false,
      :tenant_undeclared,
      table.path,
      "the domain does not say whose rows #{label(table)} holds, so it counts as shared by " <>
        "all tenants.",
      "Write its tenant column in tenant_field, or \"tenant_field\": false if all tenants " <>
        "share it. If each row belongs to its parent, write \"ownership\": \"owned\" on the " <>
        "association."
    )
  end

  defp collect_names(%{document: document, tables: tables}, {names, shared, candidates}) do
    writes = object(document["writes"])
    scope = if is_map(writes["scope"]), do: writes["scope"], else: object(writes["scopes"])
    second = second_tenant(document)

    shared =
      if scope["shared"] == true,
        do: learn(shared, tables.source.name, true, tables.source.path),
        else: shared

    shared =
      for {_id, table} <- tables,
          all_tenants?(table),
          reduce: shared,
          do: (shared -> learn(shared, table.name, true, table.path))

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

        {_tenant, {other, path}} ->
          [
            refusal(
              :invalid_tenant_field,
              table.tenant_path,
              "#{table.name} and #{other} at #{inspect(Enum.join(path, "."))} disagree about the " <>
                "tenant column.",
              "Declare the same tenant column on both tables. Use tenant.field on a version 2 " <>
                "root and tenant_field elsewhere."
            )
            | warnings
          ]
      end

    {learn(index, table.name, table.tenant, {table.name, table.path}), warnings}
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
      finding(
        false,
        :join_table_unfiltered,
        table.path ++ ["associations", name, "through"],
        "The join table #{inspect(through["table"])} shows the rows that required_filters of " <>
          "#{inspect(Enum.join(relation, "."))} hide.",
        "If those rows shall not count here either, state the condition in through.where."
      )
    end
  end

  # Reads go by the `tenant_field` of the table itself, so a foreign key that names another
  # one shows a definition that forgot it. The domain is refused if the column is declared
  # nowhere, or if a definition leaves it out and would read the table for every tenant. A
  # table with two may be named by the other.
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
    finding(
      false,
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
      finding(
        facts == [] or Enum.any?(facts, fn {tenant, _path} -> is_nil(tenant) end),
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

  # -------------------------------------------------------------- write declarations

  # `writes.scopes` is another spelling of `writes.scope`, and the `tenant` of a version 2
  # document is a scope too.
  defp two_scopes(%{document: document, path: path}) do
    writes = object(document["writes"])
    tenant? = version(document) == 2 and document["tenant"] not in [nil, %{}]

    case {writes["scopes"], writes["scope"]} do
      {nil, _scope} ->
        []

      {_scopes, nil} when not tenant? ->
        []

      {_scopes, scope} ->
        first = if is_nil(scope), do: "tenant", else: "writes.scope"

        [
          refusal(
            :conflicting_write_scope,
            path ++ ["writes", "scopes"],
            "#{first} and writes.scopes both limit the writes of the domain.",
            "Keep #{first} and remove writes.scopes."
          )
        ]
    end
  end

  # A relationship says whose rows it writes, or its association does.
  defp whose_rows(%{document: document, path: path} = domain) do
    associations = object(object(document["source"])["associations"])

    for {name, spec, place} <- relationships(document),
        finding <- whose_rows(name, spec, object(associations[name]), path ++ place, domain),
        do: finding
  end

  # Owned rows of a write relationship without an association are held by its own keys.
  defp keys_alone(%{path: path, tables: %{source: source}} = domain) do
    for {rows, keys, place} <- without_association(domain),
        {code, advice, suggestion} <-
          List.wrap(
            OwnerKey.problem({label(source), source.spec}, {rows["source_table"], rows}, keys)
          ),
        do: refusal(code, path ++ Enum.drop(place, -1), advice, suggestion)
  end

  defp without_association(%{document: document, tables: %{source: source}} = domain) do
    for {child, ["writes", "relationships", name | _] = place, true} <- nested(domain),
        is_nil(object(source.spec["associations"])[name]) and is_nil(source_tenant(child)) do
      spec = document["writes"]["relationships"][name]
      owner = spec["parent_key"] || source.spec["primary_key"]

      {object(child["source"]), %{"owner_key" => owner, "related_key" => spec["child_key"]},
       place}
    end
  end

  # A word that Selecto does not know is refused also without a tenant.
  defp unknown_words(%{document: document, path: path} = domain) do
    for {name, %{"ownership" => word} = spec, place} <- relationships(document),
        word not in @words,
        finding <- whose_rows(name, spec, %{}, path ++ place, domain),
        do: finding
  end

  defp whose_rows(name, %{"ownership" => word} = spec, association, path, domain)
       when word in @link_words do
    child = object(spec["domain"])
    scope = object(child["writes"])

    source =
      if is_map(child["source"]),
        do: child["source"],
        else: object(domain.tables[association["queryable"]])[:spec]

    key = name(spec["child_key"]) || name(spec["foreign_key"])
    about = "The relationship #{name} is a #{word}, and"

    cond do
      not shared?(domain.tables.source, domain.child?) and
          object(scope["scope"] || scope["scopes"])["shared"] == true ->
        [no_join_table(path, "#{about} its table is marked as shared by all tenants.")]

      key != nil and List.wrap(object(source)["primary_key"]) == [key] ->
        [
          no_join_table(
            path,
            "#{about} its child_key #{key} is the primary key of the child, so each row could " <>
              "have one link only."
          )
        ]

      true ->
        []
    end
  end

  defp whose_rows(name, spec, association, path, _domain) do
    word = spec["ownership"]

    if word in @words or (is_nil(word) and Ownership.owned?(association, %{})) do
      []
    else
      [
        refusal(
          :invalid_relationship_ownership,
          path,
          "The write relationship #{name} does not say whose rows it writes.",
          "Add \"ownership\": \"owned\" if each row belongs to its parent, \"join_only\" for the " <>
            "rows of a join table, or \"shared_reference\" for rows that it only names."
        )
      ]
    end
  end

  # Linking and unlinking would insert and delete the rows that all tenants share.
  defp no_join_table(path, advice) do
    refusal(
      :invalid_relationship_ownership,
      path,
      advice,
      "Describe the join table itself as the child, or say \"shared_reference\"."
    )
  end

  # ------------------------------------------------------------------------- paths

  # Follows every association from the source on. A schema is visited once as a child and
  # once as a shared table, so cycles end.
  defp walk(%{tables: %{source: source}} = domain, {seen, warnings, reached, held}) do
    schema = source.spec["source_schema"]

    held =
      for {rows, keys, _place} <- without_association(domain), into: held do
        child = table_name(rows["source_table"], rows["source_schema"] || schema)
        held_key(source.name, child, keys, @keys)
      end

    state = %{
      seen: seen,
      warnings: query_members(domain) ++ warnings,
      visited: MapSet.new([{:source, domain.child?}]),
      # The tables without an owner that the rows of a tenant lead to.
      limited?: not shared?(source, domain.child?),
      reached: reached,
      # The columns by which a table owns rows of another.
      held: held,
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
      if source.tenant,
        do: state,
        else: belongs(state, source.path, label(source), source.name, domain.child?)

    state = steps([{source, domain.child?, []}], domain, state)
    {state.seen, state.warnings, state.reached, state.held}
  end

  defp steps([], _domain, state), do: state

  defp steps(level, domain, state) do
    state =
      for {from, child?, route} <- level,
          links = if(shared?(from, child?), do: MapSet.new(), else: owned_links(from, domain)),
          {name, association} <- entries(from.spec["associations"]),
          association = object(association),
          reduce: state do
        state ->
          step = %{
            name: name,
            association: association,
            path:
              if(association[:at],
                do: domain.path ++ association.at,
                else: from.path ++ ["associations", name]
              ),
            route: [List.last(List.wrap(name)) | route],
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
    source = domain.tables.source.spec

    case table_name(object(association["through"])["table"], source["source_schema"]) do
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
            refusal(
              :foreign_key_tenant_scope_undeclared,
              path,
              "The join from #{label(from)} uses #{table} without a consistent table definition.",
              "Add a schema for the join table and declare its tenant_field if it has one."
            )
          end)
          |> warn_if(step.shared? and tenant?, fn ->
            shared_step(path, step, label(from), table)
          end)

        # A row's own children may be its join table, by the same columns: a line of the
        # order leads to its item. Any others are shared.
        own? = MapSet.member?(step.links, bridge_key(table, association))
        shared? = unclear? or (not tenant? and not own?)
        state = if shared?, do: belongs(state, path, label(from), table, false), else: state

        # `belongs` takes a table by its name, as a join table may have no definition.
        state =
          case facts do
            [{nil, place}] when shared? ->
              reach(state, Enum.find(Map.values(domain.tables), &(&1.path == place)))

            _facts ->
              state
          end

        {state, table, shared?}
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
        refusal(
          :invalid_relationship_ownership,
          step.path,
          "#{label(from)} cannot own #{label(to)} on this path.",
          "Use a direct association from a tenant or owned parent. Match its full primary key " <>
            "with owner_key, scope keys and tenant columns, or remove ownership."
        )
      end)

    # A step back over the columns of the ownership leads to the owner of the row.
    back? =
      not child? and is_nil(from.tenant) and not step.shared? and is_nil(to.tenant) and
        is_nil(association["through"]) and
        MapSet.member?(state.held, held_key(to.name, from.name, association, @keys_back))

    problem =
      child? && OwnerKey.problem({label(from), from.spec}, {label(to), to.spec}, association)

    state =
      warn_if(state, is_tuple(problem), fn ->
        {code, advice, suggestion} = problem
        refusal(code, step.path, advice, suggestion)
      end)

    held = held_key(from.name, to.name, association, @keys)
    state = if child?, do: Map.update!(state, :held, &MapSet.put(&1, held)), else: state
    child? = child? or back?
    state = if to.tenant, do: state, else: belongs(state, step.path, label(from), to.name, child?)
    state = if to.tenant || child?, do: state, else: reach(state, to)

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

  defp held_key(owner, rows, association, keys),
    do: link_key("#{owner} #{rows}", Enum.map(keys, &association[&1]))

  defp reach(%{limited?: true} = state, table),
    do: Map.update!(state, :reached, &[table | &1])

  defp reach(state, _table), do: state

  # A `key_compare` that says nothing: another word than `same`, or on an association that
  # owns no rows. Such a domain is unclear without tenants too.
  defp key_compare(%{document: document, tables: tables}) do
    owned = written(document, tables.source, tables)

    for table <- Map.values(tables),
        {name, association} <- entries(table.spec["associations"]),
        association = object(association),
        Map.has_key?(association, "key_compare"),
        association["key_compare"] != "same" or association["through"] != nil or
          not owned?(association, table, name, %{owned: owned}) do
      refusal(
        :invalid_domain,
        table.path ++ ["associations", name, "key_compare"],
        "The key_compare of #{name} is not \"same\", or the association owns no rows.",
        "Write \"key_compare\": \"same\" on an association with \"ownership\": \"owned\", or remove the key."
      )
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
             same_table?(source_name(spec["domain"]), child),
           do: MapSet.union(owned, written(spec["domain"], child, tables, false)),
           else: owned
    end
  end

  # The same name in a nested domain can refer to a different child.
  defp same_child?(%{} = own, association, child, document) do
    schema = object(object(document["schemas"])[own["queryable"]])

    child != nil and
      same_table?(table_name(schema["source_table"], schema["source_schema"]), child) and
      Map.take(own, ["owner_key", "related_key"]) ==
        Map.take(association, ["owner_key", "related_key"])
  end

  defp same_child?(_none, _association, _child, _document), do: true

  defp same_table?(table, %{name: name}),
    do:
      is_binary(table) and name != nil and
        SqlName.same_table?(String.downcase(table), String.downcase(name))

  defp source_name(document) do
    source = object(document["source"])
    table_name(source["source_table"], source["source_schema"])
  end

  # A table without a tenant column belongs to the row above it on every path, or on none.
  defp belongs(state, path, from, table, child?) do
    contradicted? = Enum.any?(facts(state.seen, table), fn {other, _path} -> other != child? end)

    state =
      warn_if(state, contradicted?, fn ->
        refusal(
          :invalid_relationship_ownership,
          path,
          "The path from #{from} to #{table} treats the same table as both owned and shared.",
          "Declare ownership consistently or remove the shared path."
        )
      end)

    %{state | seen: learn(state.seen, table, child?, path)}
  end

  defp shared_step(path, step, from, to) do
    refusal(
      :shared_to_tenant,
      path,
      "Path #{route(step.route)} leads from shared table #{from} to tenant table #{to}. " <>
        "Start from #{to}, declare the tenant column of #{from}, or declare it owned if it " <>
        "belongs to its parent.",
      "Use tenant.field on a version 2 root, tenant_field on a schema, or " <>
        "\"ownership\": \"owned\" on a direct parent association."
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

  defp refusal(code, path, advice, suggestion),
    do: finding(true, code, path, advice, suggestion)

  defp finding(refused?, code, path, advice, suggestion),
    do: %{code: code, path: path, advice: advice, suggestion: suggestion, refused?: refused?}

  # The last steps are enough to find the place, and a path may be thousands long.
  defp route(names) do
    {last, rest} = Enum.split(names, 8)
    names = if rest == [], do: Enum.reverse(last), else: ["…" | Enum.reverse(last)]
    inspect(Enum.join(names, "."))
  end

  # A table in a message, by its schema id if it has no name.
  defp label(table), do: table.name || to_string(table.id)

  defp entries(section), do: section |> object() |> Enum.sort_by(&elem(&1, 0))

  # `false` as a tenant field says that there is none.
  defp name(name) when is_binary(name) and name != "", do: name
  defp name(_name), do: nil

  defp object(value) when is_map(value) and not is_struct(value), do: value
  defp object(_value), do: %{}

  defp version(%{"schema_version" => v}) when is_integer(v), do: v
  defp version(_document), do: 1
end
