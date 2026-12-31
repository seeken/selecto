defmodule Selecto.Builder.Association do
  @moduledoc false

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.Instant
  alias Selecto.Builder.OwnerKey
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.Where
  alias Selecto.Builder.TimeText
  alias Selecto.Builder.TypedOperator
  alias Selecto.Domain.JoinConditions
  alias Selecto.Tenant.Nested

  # Association predicates are domain-owned. Keep policy values bound while
  # sharing exactly the same relation boundary for flat joins and collections.
  #
  # `relations` names the source and target relations (`:source`, `:target`)
  # so that scope-key pairs are compared by each column's declared type
  # (Selecto.Builder.ExactCompare.pair?/3); a missing relation counts as
  # undeclared, i.e. text.
  #
  # Through a join table the predicate is an EXISTS: a filter asks whether a
  # target row is linked. A read that shows or counts the target rows joins the
  # table instead, so that a pair stored twice counts twice, as in any SQL join.
  # It puts bridge_source/3 into its FROM and asks here with `join_table: :joined`
  # for the conditions of the joined table, without the target's key.
  def predicate(selecto, association, target_alias, source_alias, relations \\ %{}) do
    relations =
      Map.put_new_lazy(relations, :target, fn ->
        target_relation(selecto, value(association, :queryable))
      end)

    source = {relations[:source], Map.get(relations, :source_alias, source_alias)}
    :ok = Nested.ensure_reach!(selecto, source, {relations[:target], target_alias})

    key =
      case value(association, :through) do
        through when is_map(through) ->
          bridge(selecto, association, through, target_alias, source_alias, relations)

        _ ->
          equality(
            selecto,
            {target_alias, relations[:target], value(association, :related_key)},
            {source_alias, relations[:source], value(association, :owner_key)}
          )
      end

    # The association's `conditions` follow its key equality (a through
    # association refuses them, Selecto.Domain.JoinConditions).
    conditions =
      [key] ++
        JoinConditions.sql(
          selecto,
          value(association, :conditions),
          source_alias,
          target_alias,
          relations
        ) ++
        direct_scope(selecto, association, target_alias, source_alias, relations) ++
        tenant_scope(selecto, association, target_alias, source_alias, relations) ++
        carried(selecto, value(association, :carry_tenant_field), target_alias) ++
        held(selecto, relations[:target], target_alias, {source_alias, relations[:source]}) ++
        policies(selecto, target_alias, value(association, :where, %{}), relations[:target])

    # After the target's own limits, which say more where they refuse.
    :ok = described_bridge!(selecto, value(association, :through), relations[:source])

    Enum.intersperse(conditions, " AND ")
  end

  @doc false
  # The join table of `association` as it stands beside its target in a FROM, and
  # the condition that pairs the two; nil for a direct association.
  def bridge_source(selecto, association, target_alias) do
    case value(association, :through) do
      through when is_map(through) ->
        table = [
          Selecto.SqlName.relation(selecto.adapter, bridge_table!(through)),
          " ",
          bridge_alias(target_alias)
        ]

        {table, target_pair(selecto, association, through, target_alias)}

      _ ->
        nil
    end
  end

  @doc false
  # The same as one text before the target's table, in a query that puts all
  # conditions in its WHERE.
  def bridge_prefix(selecto, association, target_alias) do
    case bridge_source(selecto, association, target_alias) do
      {table, _pair} -> [table, " CROSS JOIN "]
      nil -> []
    end
  end

  defp bridge_alias(target_alias), do: target_alias <> "_bridge"

  defp bridge_table!(through) do
    table = value(through, :table)

    unless is_binary(table) and
             Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*){0,2}\z/, table),
           do: raise(ArgumentError, "association through table must be a declared relation name")

    table
  end

  defp target_pair(selecto, association, through, target_alias) do
    target_key = column(selecto, target_alias, value(association, :related_key))

    target_key =
      case value(through, :target_key_cast) do
        nil -> target_key
        type when type in [:string, "string"] -> key_cast(selecto, target_key, "string")
        type when type in [:integer, "integer"] -> key_cast(selecto, target_key, "integer")
        other -> raise ArgumentError, "unsupported association target key cast: #{inspect(other)}"
      end

    ExactCompare.eq(
      column(selecto, bridge_alias(target_alias), value(through, :related_key)),
      target_key,
      false
    )
  end

  defp described_bridge!(selecto, through, source) when is_map(through) do
    table = value(through, :table)

    if ExactCompare.bridge_relations(selecto.domain, table) == [],
      do: Nested.ensure_described!(selecto, source, through),
      else: :ok
  end

  defp described_bridge!(_selecto, _through, _source), do: :ok

  @doc false
  # MySQL turns an IN or EXISTS subquery in the ON of an outer join into a
  # semijoin, and may then drop the subquery's own conditions (MySQL bug 113718,
  # seen on 8.0, 8.4 and 9.7): rows of other tenants match. The list of tenants
  # that a query marked here compares with (carried_tenant/3) takes a hint against
  # it. A bridge's EXISTS has no use for the hint, as it would run for every pair of
  # rows: see lateral_bridge?/2 in Selecto.Builder.Sql. No other database gets the
  # mark, so its SQL is as before.
  def mark_outer_join(selecto) do
    if unsafe_outer_subquery?(selecto),
      do: %{selecto | set: Map.put(selecto.set, :outer_join, true)},
      else: selecto
  end

  @doc false
  def unsafe_outer_subquery?(selecto),
    do: Selecto.AdapterSupport.adapter_name(Map.get(selecto, :adapter)) == :mysql

  # A parenthesized subquery, kept out of a semijoin where that could go wrong.
  defp kept(selecto, subquery) do
    if selecto.set[:outer_join],
      do: ["(SELECT /*+ NO_SEMIJOIN() */ * FROM ", subquery, " AS `selecto_kept`)"],
      else: subquery
  end

  defp bridge(selecto, association, through, target_alias, source_alias, relations) do
    bridge_alias = bridge_alias(target_alias)
    table = bridge_table!(through)

    bridge_relations = ExactCompare.bridge_relations(selecto.domain, table)
    bridge_relation = List.first(bridge_relations)
    source = {relations[:source], Map.get(relations, :source_alias, source_alias)}

    for relation <- bridge_relations,
        do: :ok = Nested.ensure_reach!(selecto, source, {relation, bridge_alias})

    keys = value(association, :aggregate_owner_keys) || [value(through, :owner_key)]

    correlations =
      Enum.map(keys, fn key ->
        equality(
          selecto,
          {bridge_alias, bridge_relation, key},
          {source_alias, relations[:source], value(association, :owner_key)}
        )
      end)

    exclude =
      case value(association, :aggregate_exclude_owner_field) do
        nil ->
          []

        field ->
          [
            [
              column(selecto, bridge_alias, field),
              " <> ",
              OwnerKey.sql(
                selecto,
                source_alias,
                value(association, :owner_key),
                relations[:source]
              )
            ]
          ]
      end

    correlation =
      case correlations do
        [single] -> single
        _ -> ["(", Enum.intersperse(correlations, " OR "), ")"]
      end

    conditions =
      [correlation | exclude] ++
        if(relations[:join_table] == :joined,
          do: [],
          else: [target_pair(selecto, association, through, target_alias)]
        ) ++
        bridge_scope(
          selecto,
          through,
          bridge_alias,
          target_alias,
          source_alias,
          Map.put(relations, :bridge, bridge_relation)
        ) ++
        bridge_tenant(
          selecto,
          through,
          bridge_relations,
          bridge_alias,
          {source_alias, relations[:source]}
        ) ++
        held(selecto, bridge_relation, bridge_alias, {source_alias, relations[:source]}) ++
        policies(
          selecto,
          bridge_alias,
          value(through, :where, %{}),
          bridge_relation || %{source_table: table}
        )

    if relations[:join_table] == :joined do
      Enum.intersperse(conditions, " AND ")
    else
      [
        "EXISTS (SELECT 1 FROM ",
        Selecto.SqlName.relation(selecto.adapter, table),
        " ",
        bridge_alias,
        " WHERE ",
        Enum.intersperse(conditions, " AND "),
        ")"
      ]
    end
  end

  # A bridge table the domain declares as a tenant relation carries the query's
  # tenant like any other, unless authored scope keys already pair its tenant
  # field with the source's. Without a tenant to carry, its tenant is that of the
  # row it links, as in a direct association.
  defp bridge_tenant(selecto, through, bridge_relations, bridge_alias, {_alias, source} = owner) do
    source_tenant = value(source || %{}, :tenant_field)
    source_paired? = same_name?(value(through, :source_scope_key), source_tenant)

    bridge_relations
    |> Enum.filter(&value(&1, :tenant_field))
    |> Enum.uniq_by(&to_string(value(&1, :tenant_field)))
    |> Enum.reject(
      &(source_paired? and
          same_name?(value(through, :through_scope_key), value(&1, :tenant_field)))
    )
    |> Enum.flat_map(fn bridge ->
      field = value(bridge, :tenant_field)

      case carried(selecto, field, bridge_alias) do
        [] when not is_nil(source_tenant) ->
          pair_bridge(selecto, {bridge_alias, bridge, field}, owner, source_tenant)

        carried ->
          carried
      end
    end)
  end

  # In a two-column domain tenants are paired by name, never by position.
  defp pair_bridge(selecto, {_, _, field} = bridge, {source_alias, source}, source_tenant) do
    columns = Selecto.Tenant.domain_tenant_columns(selecto)

    cond do
      length(columns) < 2 or same_name?(field, source_tenant) ->
        [scope_equality(selecto, bridge, {source_alias, source, source_tenant})]

      to_string(field) in columns and
          Enum.any?(value(source, :fields) || [], &same_name?(&1, field)) ->
        [scope_equality(selecto, bridge, {source_alias, source, to_string(field)})]

      true ->
        ScopeRefusal.missing_tenant!(
          "the join table's tenant field #{inspect(to_string(field))} cannot be paired by name " <>
            "with the tenant columns #{inspect(columns)}",
          %{tenant_field: to_string(field)}
        )
    end
  end

  defp same_name?(left, right),
    do: not is_nil(left) and not is_nil(right) and to_string(left) == to_string(right)

  # MySQL and MariaDB have no TEXT or INTEGER cast target; their dialects
  # render the canonical computed-value cast instead.
  defp key_cast(selecto, key, type) do
    if Selecto.AdapterSupport.adapter_name(selecto.adapter) in [:mysql, :mariadb] do
      fragment = %Selecto.Dialect.ComputedValue{operation: :cast, expression: key, type: type}

      case Selecto.DialectSupport.render_computed_value(selecto.adapter, fragment, selecto) do
        {:ok, sql} -> sql
        {:error, %Selecto.Error{} = error} -> ScopeRefusal.unsupported!(error)
        {:error, reason} -> raise ArgumentError, "unsupported key cast: #{inspect(reason)}"
      end
    else
      ["CAST(", key, if(type == "string", do: " AS TEXT)", else: " AS INTEGER)")]
    end
  end

  defp direct_scope(selecto, association, target_alias, source_alias, relations) do
    case {value(association, :source_scope_key), value(association, :target_scope_key)} do
      {nil, nil} ->
        []

      {source, target} when not is_nil(source) and not is_nil(target) ->
        [
          scope_equality(
            selecto,
            {target_alias, relations[:target], target},
            {source_alias, relations[:source], source}
          )
        ]

      _ ->
        raise ArgumentError,
              "association scope requires both :source_scope_key and :target_scope_key"
    end
  end

  # The tenant pair resolved by Selecto.Schema.Join.association_boundary!/5
  # whenever both relations declare tenant_field. It is ANDed in addition to any
  # authored scope keys, for direct and through associations alike.
  defp tenant_scope(selecto, association, target_alias, source_alias, relations) do
    case value(association, :tenant_scope) do
      nil ->
        []

      {source, target} ->
        [
          scope_equality(
            selecto,
            {target_alias, relations[:target], target},
            {source_alias, relations[:source], source}
          )
        ]
    end
  end

  defp carried(_selecto, nil, _target_alias), do: []

  defp carried(selecto, field, target_alias) do
    case carried_tenant(selecto, target_alias, field) do
      [] -> []
      condition -> [condition]
    end
  end

  @doc false
  # The conditions on the tenant columns that a joined relation stores and does not
  # declare, where the host limits the query on them (Selecto.Tenant.held_columns/2).
  # Each is compared with the row it joins from, if that one is held in the same way,
  # else with the query's root: DuckDB cannot join on a column from outside an EXISTS.
  def held(selecto, relation, target_alias, {source_alias, source}) do
    near = Selecto.Tenant.held_columns(selecto, source)

    selecto
    |> Selecto.Tenant.held_columns(relation)
    |> Enum.flat_map(fn column ->
      if column in near,
        do: [
          scope_equality(
            selecto,
            {target_alias, relation, column},
            {source_alias, source, column}
          )
        ],
        else: carried(selecto, column, target_alias)
    end)
  end

  @doc false
  # The condition binding a tenant relation reached across an untenanted hop
  # to the query's admitted tenants. An unscoped query nested in a tenant-limited
  # one is refused (Selecto.Tenant.Nested).
  #
  # A root that declares tenant_field pairs the target with the root row, whether
  # or not the query has a tenant: with the root's tenant_field in a one-column
  # domain, by name in a two-column domain. An unscoped query on a root without a
  # tenant has nothing to pair with ([]). A retargeted query of a scoped origin binds the target
  # to the origin's admitted values of that column. A scoped query that can do
  # neither is refused, and so is one the host limited although its root
  # declares no tenant_field.
  def carried_tenant(selecto, target_alias, field) do
    field = to_string(field)
    :ok = Nested.ensure_unlimited!(selecto)

    cond do
      scope = selecto.set[:related_row_tenant_scope] ->
        {origin, alias_name} = scope

        origin = if selecto.set[:outer_join], do: mark_outer_join(origin), else: origin

        origin
        |> carried_tenant("selecto_rr_carried_target", field)
        |> OwnerKey.rename("selecto_root", alias_name)
        |> OwnerKey.rename("selecto_rr_carried_target", target_alias)

      bound_by_value?(selecto) ->
        ExactCompare.eq(
          column(selecto, target_alias, field),
          {:param, selecto.tenant.tenant_id},
          ExactCompare.column?(selecto, field)
        )

      Selecto.Tenant.unprovable_scope?(selecto) ->
        ScopeRefusal.missing_tenant!(
          "relation tenant field #{inspect(field)} is reached across an untenanted hop " <>
            "and the query's tenant predicate cannot be carried onto it",
          %{tenant_field: to_string(field)}
        )

      not Selecto.Tenant.scoped?(selecto) ->
        :ok = Nested.ensure_no_relation!(selecto, target_alias, field)
        carried_from_join(selecto, target_alias, field)

      column = Selecto.Tenant.source_tenant_column(selecto, field) ->
        root_pair(selecto, target_alias, field, column)

      match?({:ok, _}, Selecto.Retarget.origin_column_query(selecto, field)) ->
        {:ok, query} = Selecto.Retarget.origin_column_query(selecto, field)

        mode = ExactCompare.column?(selecto, field)

        ExactCompare.in_subquery(
          column(selecto, target_alias, field),
          kept(selecto, ["(", Where.subquery_iodata(query), ")"]),
          if(mode, do: kept(selecto, Where.exact_subquery_iodata(query, mode))),
          mode
        )

      true ->
        ScopeRefusal.missing_tenant!(
          "relation tenant field #{inspect(field)} is reached across an untenanted hop " <>
            "and the query tenant scope cannot be carried onto it",
          %{tenant_field: to_string(field)}
        )
    end
  end

  @doc false
  # DuckDB has no outer join that compares with a column of the query around it. In a
  # subquery whose joins do, the first relation selects the tenant of that row.
  def anchor_tenant(selecto, from) do
    with {origin, alias_name} <- selecto.set[:related_row_tenant_scope],
         :duckdb <- Selecto.AdapterSupport.adapter_name(Map.get(selecto, :adapter)),
         [_ | _] = columns <- outer_tenants(origin, alias_name, from) do
      selected =
        Enum.map_intersperse(columns, ", ", fn {column, name} -> [column, " as ", name] end)

      [first | joins] = OwnerKey.rename(from, alias_name, "selecto_tenant_anchor")
      [["(select ", selected, ") selecto_tenant_anchor cross join ", first] | joins]
    else
      _ -> from
    end
  end

  defp outer_tenants(origin, alias_name, from) do
    text = from |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.join()

    for field <- Selecto.Tenant.domain_tenant_columns(origin),
        [_alias, _dot, name] = column = column(origin, alias_name, field),
        String.contains?(text, IO.iodata_to_binary(column)),
        do: {column, name}
  end

  # The same tenant as the root row, whose alias every subquery restores.
  defp root_pair(selecto, target_alias, field, column) do
    ExactCompare.eq(
      column(selecto, target_alias, field),
      column(selecto, "selecto_root", column),
      ExactCompare.strongest([
        ExactCompare.column?(selecto, field),
        ExactCompare.column?(selecto, column),
        ExactCompare.identity_pair(selecto, field, column)
      ])
    )
  end

  # The domain's filter on the tenant column of one joined relation limits every
  # other relation with a tenant that the query reaches, by value. The join that it
  # names has it already.
  defp carried_from_join(selecto, target_alias, field) do
    ids = Selecto.Tenant.Scope.passed_on(selecto, to_string(target_alias), field)

    cond do
      ids == :none ->
        case Selecto.Tenant.source_tenant_column(selecto, field) do
          nil -> []
          column -> root_pair(selecto, target_alias, field, column)
        end

      ids == :undecidable or Selecto.Tenant.domain_tenant_field(selecto) != nil ->
        ScopeRefusal.missing_tenant!(
          "relation tenant field #{inspect(field)} is reached across an untenanted hop " <>
            "and a required filter on a joined relation's tenant cannot be carried onto it",
          %{tenant_field: to_string(field)}
        )

      ids == :named ->
        []

      true ->
        column = column(selecto, target_alias, field)
        mode = ExactCompare.column?(selecto, field)
        [first | rest] = Enum.map(ids, &ExactCompare.eq(column, {:param, &1}, mode))
        if rest == [], do: first, else: ["(", first, Enum.map(rest, &[" OR ", &1]), ")"]
    end
  end

  # A tenant attached to a shared root has no root column to pair with: it is
  # compared with each tenant relation the query reads by related_exists.
  defp bound_by_value?(selecto) do
    not is_nil(Selecto.Tenant.attached_tenant_id(selecto)) and
      (selecto.set[:related_row_condition] == true or
         (is_nil(Selecto.Tenant.domain_tenant_field(selecto)) and
            is_nil(Selecto.Tenant.retarget_origin(selecto)))) and
      not Selecto.Tenant.scoped?(selecto)
  end

  defp bridge_scope(selecto, through, bridge_alias, target_alias, source_alias, relations) do
    case {value(through, :source_scope_key), value(through, :through_scope_key),
          value(through, :target_scope_key)} do
      {nil, nil, nil} ->
        []

      {source, bridge, target}
      when not is_nil(source) and not is_nil(bridge) and not is_nil(target) ->
        [
          scope_equality(
            selecto,
            {bridge_alias, relations[:bridge], bridge},
            {source_alias, relations[:source], source}
          ),
          scope_equality(
            selecto,
            {target_alias, relations[:target], target},
            {source_alias, relations[:source], source}
          )
        ]

      _ ->
        raise ArgumentError,
              "through association scope requires source, through, and target scope keys"
    end
  end

  @doc false
  # The conditions of an association `where` policy on `alias_name`, the
  # relation the policy confines. A policy is domain-authored scope (a site
  # pin, say), so each equality is a host predicate: on MySQL and MariaDB it
  # compares by its column's own declared type in `relation` under the
  # three-way classification (known text exact, known non-text plain,
  # undeclared or unrecognised guarded by the column's collation), never by
  # the column's collation alone (Selecto.Builder.ExactCompare.field_mode/3).
  # Every other adapter renders as before. Joins, collections, through
  # bridges and retarget targets share it.
  def policy_conditions(selecto, alias_name, policy, relation \\ nil)

  def policy_conditions(selecto, alias_name, policy, relation) when is_map(policy) do
    policy
    |> Enum.sort_by(fn {field, _value} -> to_string(field) end)
    |> Enum.map(fn
      {field, {:ne, {:field, other}}} ->
        Enum.each([field, other], &declared_policy_column!(relation, &1))

        comparison =
          ExactCompare.eq(
            column(selecto, alias_name, field),
            column(selecto, alias_name, other),
            ExactCompare.strongest([
              ExactCompare.field_mode(selecto, relation, field),
              ExactCompare.field_mode(selecto, relation, other)
            ])
          )

        ["NOT (", comparison, ")"]

      {field, nil} ->
        [column(selecto, alias_name, field), " IS NULL"]

      {field, value} when is_binary(value) or is_number(value) or is_boolean(value) ->
        # A pin compiles by its own relation's storage
        # (ExactCompare.storage_kind/4): DuckDB VARCHAR by bytes, MySQL-family
        # character data by utf8mb4 bytes, TIMESTAMP by epoch.
        case ExactCompare.storage_kind(
               selecto,
               ExactCompare.relation_table(relation),
               field,
               ExactCompare.declared_type_of(relation, field)
             ) do
          :duck_text ->
            ExactCompare.bytes_compare(column(selecto, alias_name, field), "=", value)

          :mysql_text ->
            ExactCompare.binary_compare(column(selecto, alias_name, field), "=", value)

          :timestamp ->
            ExactCompare.unix_compare(column(selecto, alias_name, field), "=", value)

          :unresolved ->
            ExactCompare.refuse(
              :column_unresolved,
              "an association pin names a column the catalog lookup did not resolve"
            )

          _plain ->
            ExactCompare.eq(
              column(selecto, alias_name, field),
              {:param, value},
              ExactCompare.field_mode(selecto, relation, field)
            )
        end

      _ ->
        raise ArgumentError,
              "association policy requires scalar equality or declared local-field inequality"
    end)
  end

  def policy_conditions(_selecto, _alias_name, _policy, _relation),
    do: raise(ArgumentError, "association where policy must be a map")

  defp declared_policy_column!(relation, field) when is_map(relation) do
    columns = value(relation, :columns, %{})
    fields = value(relation, :fields, [])
    entry = Enum.find(columns, fn {name, _} -> to_string(name) == to_string(field) end)

    unless (is_atom(field) or is_binary(field)) and
             Enum.any?(fields, &(to_string(&1) == to_string(field))) and
             match?({_, %{}}, entry) and is_nil(value(elem(entry, 1), :computed)) do
      raise ArgumentError, "association inequality requires declared physical local columns"
    end
  end

  defp declared_policy_column!(_, _),
    do: raise(ArgumentError, "association inequality requires a declared target relation")

  defp policies(selecto, alias_name, policy, relation),
    do: policy_conditions(selecto, alias_name, policy, relation)

  # Tenant/site columns pair exactly on MySQL and MariaDB
  # (Selecto.Builder.ExactCompare); other columns and adapters as before.
  defp equality(selecto, {left_alias, left_relation, left}, {right_alias, right_relation, right}) do
    left_side =
      {Instant.joined_kind(selecto, left_alias, left, left_relation),
       column(selecto, left_alias, left)}

    right_side =
      {Instant.joined_kind(selecto, right_alias, right, right_relation),
       OwnerKey.sql(selecto, right_alias, right, right_relation)}

    {left_sql, right_sql} = Instant.align_columns(selecto, left_side, right_side)

    equality =
      TypedOperator.eq_aliases(
        selecto,
        {left_alias, left, left_sql},
        {right_alias, right, right_sql},
        ExactCompare.strongest([
          ExactCompare.column?(selecto, left),
          ExactCompare.column?(selecto, right),
          ExactCompare.identity_pair(selecto, left, right)
        ])
      )

    [equality, TimeText.join_guard(selecto, left_side, right_side)]
  end

  # A scope-key pair decides tenant identity: exact on MySQL and MariaDB when
  # either column may hold text by its own declared type, or names a tenant
  # column (Selecto.Builder.ExactCompare.pair?/3).
  defp scope_equality(
         selecto,
         {left_alias, left_relation, left},
         {right_alias, right_relation, right}
       ),
       do:
         TypedOperator.eq_aliases(
           selecto,
           {left_alias, left, column(selecto, left_alias, left)},
           {right_alias, right, column(selecto, right_alias, right)},
           ExactCompare.strongest([
             ExactCompare.column?(selecto, left),
             ExactCompare.column?(selecto, right),
             ExactCompare.pair?(selecto, {left_relation, left}, {right_relation, right})
           ])
         )

  defp target_relation(selecto, queryable) do
    schemas = selecto |> Map.get(:domain, %{}) |> Kernel.||(%{}) |> value(:schemas, %{})

    case queryable do
      nil -> nil
      key when is_map(schemas) -> Map.get(schemas, key) || value(schemas, key_atom(key))
      _ -> nil
    end
  end

  defp key_atom(key) when is_atom(key), do: key

  defp key_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp key_atom(_key), do: nil

  defp column(selecto, alias_name, field) when is_atom(field) or is_binary(field),
    do: [to_string(alias_name), ".", Selecto.SqlName.name(selecto.adapter, to_string(field))]

  defp column(_selecto, _alias_name, _field),
    do: raise(ArgumentError, "association keys must name declared fields")

  defp value(map, key, default \\ nil),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))
end
