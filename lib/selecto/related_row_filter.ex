defmodule Selecto.RelatedRowFilter do
  @moduledoc """
  Correlated related-row predicates. `Selecto.Expr.related_exists(path, filter)`
  returns `{:related_exists, path, filter}` (or `{:related_exists, path}` without
  a condition). Unlike `{:exists, query}`, this resolves declared associations
  relative to the current row. Portable spelling: `["exists", path, filter?]`.

  Every path hop requires a match. Dotted condition fields use LEFT joins,
  regardless of their authored join type. Related rows never join the outer
  query, so matching children preserve its grain. Nested predicates and
  association-aggregate conditions correlate to their own current row.
  """
  alias Selecto.Builder.{Association, ExactCompare, OwnerKey, Provenance, Sql}
  alias Selecto.Domain.Contract.Shared.Core, as: M
  alias Selecto.Domain.Redaction
  alias Selecto.Domain.SharedTables

  @path ~r/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/

  @doc false
  def path!(path) when is_atom(path) and not is_nil(path), do: path!(to_string(path))

  def path!(path) when is_binary(path) do
    if path =~ @path, do: String.split(path, "."), else: invalid!("invalid association path")
  end

  def path!(_), do: invalid!("invalid association path")

  @doc false
  def target!(domain, path) do
    Enum.reduce(path!(path), M.map_value(domain, :source), fn name, relation ->
      {_key, _association, target} = hop!(domain, relation, name)
      target
    end)
  end

  @doc false
  def hop!(domain, relation, name) do
    with {key, association} <- find(M.map_value(relation, :associations), name),
         {_, target} <- find(M.map_value(domain, :schemas), M.map_value(association, :queryable)),
         true <- is_map(target) do
      {key, Selecto.Schema.Join.through_association!(key, association), target}
    else
      _ -> invalid!("unknown association #{name}")
    end
  end

  @doc false
  def validate!(domain, {:related_exists, path}), do: target!(domain, path)

  def validate!(domain, {:related_exists, path, condition}) do
    target = target!(domain, path)
    validate_condition!(%{domain | source: target}, condition)
    target
  end

  @doc false
  def validate_condition!(domain, {:related_exists, _} = node), do: validate!(domain, node)
  def validate_condition!(domain, {:related_exists, _, _} = node), do: validate!(domain, node)

  def validate_condition!(domain, {op, filters}) when op in [:and, :or] and is_list(filters) do
    if filters == [], do: invalid!("empty boolean condition")
    Enum.each(filters, &validate_condition!(domain, &1))
  end

  def validate_condition!(domain, {:not, filter}), do: validate_condition!(domain, filter)

  def validate_condition!(domain, {field, operand}) when is_binary(field) or is_atom(field) do
    field!(domain, field)
    validate_operand!(domain, operand)
  end

  def validate_condition!(_, _), do: invalid!("unsupported related-row condition")

  defp validate_operand!(domain, {:ref, field}), do: field!(domain, field)
  defp validate_operand!(_domain, {:param, _}), do: :ok

  defp validate_operand!(domain, {op, value})
       when op in [
              :gt,
              :gte,
              :lt,
              :lte,
              :>,
              :>=,
              :<,
              :<=,
              :!=,
              :ne,
              :neq,
              :eq,
              :like,
              :in,
              :not_in
            ],
       do: validate_operand!(domain, value)

  defp validate_operand!(domain, {:between, a, b}) do
    validate_operand!(domain, a)
    validate_operand!(domain, b)
  end

  defp validate_operand!(domain, values) when is_list(values),
    do: Enum.each(values, &validate_operand!(domain, &1))

  defp validate_operand!(_, value)
       when is_nil(value) or is_binary(value) or is_number(value) or is_atom(value), do: :ok

  defp validate_operand!(_, %Decimal{}), do: :ok
  defp validate_operand!(_, _), do: invalid!("inline value expressions are unavailable in EXISTS")

  @doc false
  def field!(domain, field) do
    parts = path!(field)
    {name, hops} = List.pop_at(parts, -1)

    relation =
      if hops == [], do: M.map_value(domain, :source), else: target!(domain, Enum.join(hops, "."))

    unless Enum.any?(M.relation_fields(relation), &(to_string(&1) == name)),
      do: invalid!("unknown related-row field #{field}")

    :ok
  end

  @doc false
  def compile_at(query, prefix, path, condition) do
    namespace = String.trim_trailing(prefix, ".")

    {alias_name, config} =
      Enum.find(query.config.joins, fn {id, config} ->
        to_string(id) == namespace or
          Enum.map_join(config.join_path, ".", &to_string/1) == namespace
      end) || invalid!("unknown computed predicate owner")

    {source, nested} =
      Enum.reduce(config.join_path, {query.domain.source, query.domain[:joins] || %{}}, fn name,
                                                                                           {source,
                                                                                            joins} ->
        {_, _, target} = hop!(query.domain, source, to_string(name))
        authored = find(joins, name)
        {target, if(authored, do: M.map_value(elem(authored, 1), :joins) || %{}, else: %{})}
      end)

    domain = %{
      source: source,
      schemas: query.domain.schemas,
      joins: nested,
      redact_fields: Redaction.below(query.domain, config.join_path)
    }

    domain = Map.merge(domain, Map.take(query.domain, [:tenant_columns]))

    local =
      Selecto.configure_part!(domain, query.runtime, adapter: query.adapter, validate: false)

    local = %{local | tenant: query.tenant}
    local = put_in(local.set[:related_row_owner], true)
    local = put_in(local.set[:trusted_domain_filter], query.set[:trusted_domain_filter])
    {local, scope_alias} = inherit_tenant_scope(query, local)

    node =
      if is_nil(condition),
        do: {:related_exists, path},
        else:
          {:related_exists, path, Selecto.Domain.Contract.ComputedPredicates.to_filter(condition)}

    {[], sql, params} = compile(local, node)

    sql =
      sql
      |> OwnerKey.rename("selecto_root", to_string(alias_name))
      |> restore_tenant_scope(scope_alias)

    {[alias_name], sql, params}
  end

  # The place of the comparison in the SQL of an EXISTS, see origin_pair/3. No
  # database runs a statement in which it is left.
  @pair " AND selecto_rr_unpaired"

  @doc false
  def compile(query, node) do
    depth = Process.get({__MODULE__, :depth}, 0)
    if depth >= 64, do: invalid!("related-row filter depth exceeds 64")
    Process.put({__MODULE__, :depth}, depth + 1)

    try do
      do_compile(query, node)
    after
      if depth == 0,
        do: Process.delete({__MODULE__, :depth}),
        else: Process.put({__MODULE__, :depth}, depth)
    end
  end

  defp do_compile(query, node) do
    validate!(query.domain, node)

    {path, condition} =
      case node do
        {:related_exists, path} -> {path, nil}
        {:related_exists, path, condition} -> {path, condition}
      end

    [name | rest] = path!(path)
    source = query.domain.source
    {key, association, target} = hop!(query.domain, source, name)

    # The author of the domain may ask for the rows of an association that is closed to callers.
    if M.map_value(association, :hidden) == true and query.set[:trusted_domain_filter] != true,
      do: invalid!("association #{name} is hidden")

    association =
      Map.merge(
        association,
        Selecto.Schema.Join.association_boundary!(key, association, source, target, query.domain)
      )

    authored = find(query.domain[:joins], name)
    nested = if authored, do: M.map_value(elem(authored, 1), :joins) || %{}, else: %{}

    condition =
      if rest == [], do: condition, else: {:related_exists, Enum.join(rest, "."), condition}

    condition =
      case condition do
        {:related_exists, path, nil} -> {:related_exists, path}
        other -> other
      end

    domain = %{
      source: target,
      schemas: query.domain.schemas,
      joins: left_joins(nested),
      redact_fields: Redaction.below(query.domain, [name])
    }

    domain = Map.merge(domain, Map.take(query.domain, [:tenant_columns]))
    domain = if query.set[:trusted_domain_filter], do: unredacted_domain(domain), else: domain
    domain = ensure_condition_joins(domain, condition)

    inner =
      Selecto.configure_part!(domain, query.runtime, adapter: query.adapter, validate: false)

    inner = put_in(inner.set[:related_row_condition], true)
    inner = put_in(inner.set[:trusted_domain_filter], query.set[:trusted_domain_filter])
    {inner, scope_alias} = inherit_tenant_scope(query, inner)
    tenant = query.tenant
    target_tenant = M.map_value(target, :tenant_field)
    # A bound engine tenant applies to every tenant-scoped target, even when
    # the current relation is shared. Keep the association's pair as well.
    bound = if is_map(tenant), do: tenant[:tenant_id]

    inner =
      if is_nil(bound) or is_nil(target_tenant),
        do: inner,
        else: Selecto.Tenant.require_tenant_filter(inner, to_string(target_tenant), bound)

    inner = %{
      inner
      | tenant:
          if(is_map(tenant),
            do: Map.put(tenant, :tenant_field, if(target_tenant, do: to_string(target_tenant))),
            else: nil
          )
    }

    association =
      if not is_nil(bound), do: Map.delete(association, :carry_tenant_field), else: association

    inner = if condition, do: Selecto.filter(inner, condition), else: inner

    inner =
      if condition && ExactCompare.in_scope?(),
        do: put_in(inner.set[:host_filtered], inner.set.filtered),
        else: inner

    pair = origin_pair(query, association, condition)

    {inner, association} =
      if pair,
        do:
          {put_in(inner.set[:related_row_paired], true),
           Map.delete(association, :carry_tenant_field)},
        else:
          {put_in(inner.set[:related_row_paired], query.set[:related_row_paired]), association}

    # The SELECT is compiler-owned and does not require a unique key on either relation.
    inner = put_in(inner.set.selected, [{:literal, 1}])

    correlation =
      Association.predicate(query, association, "selecto_rr_target", "selecto_rr_owner", %{
        source: source,
        target: target
      })
      |> then(&if(pair, do: [&1, @pair], else: &1))
      |> OwnerKey.rename("selecto_root", "selecto_rr_owner")
      |> OwnerKey.rename("selecto_rr_target", "selecto_root")

    inner =
      put_in(
        inner.set.filtered,
        inner.set.filtered ++ [Provenance.generated_filter({:raw_sql_filter, correlation})]
      )

    {sql, _aliases} = Sql.build_iodata(inner, declared: true)
    alias_name = "selecto_rr_u" <> Integer.to_string(System.unique_integer([:positive]))

    sql =
      sql
      |> OwnerKey.rename("selecto_root", alias_name)
      |> OwnerKey.rename("selecto_rr_owner", "selecto_root")
      |> restore_tenant_scope(scope_alias)

    if pair do
      pair =
        pair
        |> OwnerKey.rename("selecto_rr_target", alias_name)
        |> restore_tenant_scope(scope_alias)

      {[],
       [
         [" (EXISTS (", put_pair(sql, []), ")"],
         [" AND EXISTS (", put_pair(sql, [" AND ", pair]), ")) "]
       ], []}
    else
      {[], [" EXISTS (", sql, ") "], []}
    end
  end

  # A query that no tenant limits compares a related row with the tenant of the row
  # that it started with, which is not the row around this EXISTS. PostgreSQL cannot
  # make a join of such an EXISTS, and would read every row around it. A first EXISTS
  # without the comparison leaves it the join; the second one, with it, decides.
  # An EXISTS within one of these is written once, so the statement stays small.
  defp origin_pair(query, association, condition) do
    field = association[:carry_tenant_field]

    with true <- not is_nil(condition) and not is_nil(field),
         true <- query.set[:related_row_condition] == true,
         nil <- query.set[:related_row_paired],
         {origin, _alias} <- query.set[:related_row_tenant_scope],
         false <- Selecto.Tenant.scoped?(origin),
         [_ | _] = pair <- Association.carried_tenant(query, "selecto_rr_target", field) do
      pair
    else
      _ -> nil
    end
  end

  defp put_pair(list, pair) when is_list(list), do: Enum.map(list, &put_pair(&1, pair))
  defp put_pair(@pair, pair), do: pair
  defp put_pair(other, _pair), do: other

  @doc false
  # Counts the relations of a complete statement from 1. Until then each has a
  # number of its own after a "u", so that a nested statement, which is counted
  # already, never has the name of a relation around it. Equal queries get equal
  # SQL, so a cache of prepared statements finds it again.
  def number_aliases(sql) do
    if String.contains?(sql, "selecto_rr_") do
      pattern = ~r/(?<![A-Za-z0-9_])selecto_rr_u?[0-9]+(?![A-Za-z0-9_])/

      names =
        pattern
        |> Regex.scan(sql)
        |> Enum.uniq()
        |> Enum.with_index(1)
        |> Map.new(fn {[name], index} -> {name, "selecto_rr_#{index}"} end)

      Regex.replace(pattern, sql, &Map.fetch!(names, &1))
    else
      sql
    end
  end

  @doc false
  # Keep the enclosing admitted tenant scope independently of the local
  # relation. Its alias is restored only by the subquery that introduced it.
  def inherit_tenant_scope(query, inner) do
    existing = query.set[:related_row_tenant_scope]

    if existing || Selecto.Tenant.domain_tenant_field(query) || Selecto.Tenant.scoped?(query) ||
         Selecto.Tenant.unprovable_scope?(query) ||
         Selecto.Tenant.tenant_limits(query) != [] || joined_limit?(query) do
      alias_name = "selecto_rr_scope_" <> Integer.to_string(System.unique_integer([:positive]))
      scope = existing || {query, alias_name}

      {put_in(inner.set[:related_row_tenant_scope], scope),
       if(existing, do: nil, else: alias_name)}
    else
      {inner, nil}
    end
  end

  defp joined_limit?(query) do
    conditions = Selecto.Tenant.conditions(query, :host)
    Selecto.Tenant.joined_conditions(query, conditions) != []
  end

  @doc false
  def restore_tenant_scope(sql, nil), do: sql
  def restore_tenant_scope(sql, alias_name), do: OwnerKey.rename(sql, alias_name, "selecto_root")

  @doc false
  def unredacted_domain(domain) do
    domain
    |> unmarked_paths()
    |> Map.merge(%{
      source: unredacted_relation(domain.source),
      schemas:
        Map.new(domain.schemas, fn {key, relation} -> {key, unredacted_relation(relation)} end),
      redact_fields: []
    })
  end

  # A mark in the domain's own `columns` withholds a path, as `redact_fields` does.
  defp unmarked_paths(domain) do
    Enum.reduce([:columns, "columns"], domain, fn key, domain ->
      case domain do
        %{^key => %{} = columns} -> Map.put(domain, key, Map.new(columns, &unmarked/1))
        _domain -> domain
      end
    end)
  end

  @marks [
    :hidden,
    :internal,
    :redacted,
    :capability,
    "hidden",
    "internal",
    "redacted",
    "capability"
  ]
  defp unmarked({name, %{} = column}), do: {name, Map.drop(column, @marks)}
  defp unmarked(entry), do: entry

  defp unredacted_relation(relation) do
    Map.merge(relation, %{redact_fields: [], columns: Map.new(relation.columns, &unmarked/1)})
  end

  defp ensure_condition_joins(domain, condition) do
    Enum.reduce(local_fields(condition), domain, fn field, domain ->
      hops = field |> to_string() |> String.split(".") |> Enum.drop(-1)
      %{domain | joins: add_joins(domain, domain.source, domain.joins, hops)}
    end)
  end

  defp add_joins(_domain, _relation, joins, []), do: joins

  defp add_joins(domain, relation, joins, [name | rest]) do
    {key, _, target} = hop!(domain, relation, name)

    config =
      case find(joins, name) do
        nil -> %{}
        {_, config} -> config
      end

    nested = add_joins(domain, target, M.map_value(config, :joins) || %{}, rest)
    Map.put(joins, key, config |> Map.put(:type, :left) |> Map.put(:joins, nested))
  end

  defp local_fields({:related_exists, _}), do: []
  defp local_fields({:related_exists, _, _}), do: []
  defp local_fields({op, children}) when op in [:and, :or, :not], do: local_fields(children)
  defp local_fields(list) when is_list(list), do: Enum.flat_map(list, &local_fields/1)
  defp local_fields(filter), do: field_references(filter)

  defp left_joins(joins) do
    Map.new(joins, fn {key, config} ->
      {key,
       config
       |> Map.put(:type, :left)
       |> Map.put(:joins, left_joins(M.map_value(config, :joins) || %{}))}
    end)
  end

  @doc "Every field read, with the full association prefix."
  @spec field_references(term()) :: [String.t()]
  def field_references(filter), do: references(filter, "", :fields) |> Enum.uniq()
  @doc "Every relationship probe, including conditionless EXISTS."
  @spec association_references(term()) :: [String.t()]
  def association_references(filter), do: references(filter, "", :associations) |> Enum.uniq()

  defp references({:related_exists, path}, prefix, kind),
    do: references({:related_exists, path, nil}, prefix, kind)

  defp references({:related_exists, path, filter}, prefix, kind) do
    path = prefix <> Enum.join(path!(path), ".")
    own = if kind == :associations, do: [path], else: []
    own ++ references(filter, path <> ".", kind)
  end

  defp references({op, filters}, prefix, kind) when op in [:and, :or, :not],
    do: references(filters, prefix, kind)

  defp references(filters, prefix, kind) when is_list(filters),
    do: Enum.flat_map(filters, &references(&1, prefix, kind))

  defp references({field, value}, prefix, :fields) when is_binary(field) or is_atom(field),
    do: [prefix <> to_string(field) | operand_references(value, prefix)]

  defp references(_, _, _), do: []
  defp operand_references({:ref, field}, prefix), do: [prefix <> to_string(field)]

  defp operand_references(tuple, prefix) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.flat_map(&operand_references(&1, prefix))

  defp operand_references(list, prefix) when is_list(list),
    do: Enum.flat_map(list, &operand_references(&1, prefix))

  defp operand_references(_, _), do: []

  @doc false
  def domain_errors(domain) do
    source = M.map_value(domain, :source)
    schemas = as_map(M.map_value(domain, :schemas))
    local = %{source: source, schemas: schemas}
    required = as_list(M.map_value(domain, :required_filters))

    errors =
      Enum.flat_map(
        required,
        &declaration_errors(local, &1, [:required_filters], :invalid_domain)
      )

    segments = domain |> M.map_value(:query_library) |> M.map_value(:segments) |> as_map()

    errors =
      Enum.reduce(segments, errors, fn {name, spec}, errors ->
        errors ++
          Enum.flat_map(
            as_list(M.map_value(spec, :filters)),
            &declaration_errors(
              local,
              &1,
              [:query_library, :segments, name, :filters],
              :invalid_query_library
            )
          )
      end)

    Enum.reduce([source | Map.values(schemas)], errors, fn relation, errors ->
      Enum.reduce(as_map(M.map_value(relation, :columns)), errors, fn {field, column}, errors ->
        computed = M.map_value(column, :computed)

        if M.map_value(computed, :kind) in [:expression, "expression"] do
          errors ++
            value_condition_errors(
              %{local | source: relation},
              M.map_value(computed, :expression),
              [:columns, field, :computed]
            )
        else
          errors
        end
      end)
    end)
  end

  defp value_condition_errors(domain, [op | branches], path) when op in [:case, "case"] do
    Enum.flat_map(branches, fn
      [tag, value] when tag in [:else, "else"] ->
        value_condition_errors(domain, value, path)

      [condition, value] ->
        declaration_errors(domain, condition, path, :invalid_computed_value) ++
          value_condition_errors(domain, value, path)

      _ ->
        []
    end)
  end

  defp value_condition_errors(domain, [_op | args], path),
    do: Enum.flat_map(args, &value_condition_errors(domain, &1, path))

  defp value_condition_errors(_, _, _), do: []

  defp declaration_errors(domain, filter, path, code) do
    if contains_exists?(filter) do
      node = Selecto.Expr.normalize_filter(filter)
      validate_condition!(domain, node)
    end

    []
  rescue
    error -> [%{code: code, path: path, message: Exception.message(error)}]
  end

  defp contains_exists?([op | _]) when op in [:exists, "exists"], do: true
  defp contains_exists?({:related_exists, _}), do: true
  defp contains_exists?({:related_exists, _, _}), do: true

  defp contains_exists?(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> contains_exists?()

  defp contains_exists?(list) when is_list(list), do: Enum.any?(list, &contains_exists?/1)
  defp contains_exists?(_), do: false

  @doc false
  # A shared root can carry an engine tenant entirely into correlated reads.
  # Retain the established refusal for ordinary joined/opaque reads: they have
  # no root tenant column to pair or carry. This exception admits no new outer
  # relation and no request can replace the trusted tenant value.
  def shared_root_bound?(query) do
    set = query.set
    filters = List.wrap(set[:filtered]) ++ List.wrap(set[:required_filters])

    is_nil(Selecto.Tenant.domain_tenant_field(query)) and
      Enum.any?(filters, &(association_references(&1) != [])) and
      Enum.all?(filters, &closed_root_filter?/1) and
      Enum.all?(
        List.wrap(set[:selected]) ++ List.wrap(set[:order_by]) ++ List.wrap(set[:group_by]),
        &physical_root_field?(query.domain, &1)
      ) and
      Enum.all?(
        [:dynamic_joins, :ctes, :lateral_joins, :unnest, :subselected],
        &(set[&1] in [nil, [], %{}])
      ) and
      Enum.all?(
        filters,
        &known_owners?(query.domain, &1, Selecto.Tenant.guarded_fields(query))
      )
  end

  # The tenant is carried to the relations that declare one. A table of the path that the
  # domain does not describe, or that has a field called like the tenant's, may hold rows
  # of any.
  defp known_owners?(domain, {:related_exists, path}, tenant_fields),
    do: known_path(domain, path!(path), tenant_fields) != :unknown

  defp known_owners?(domain, {:related_exists, path, condition}, tenant_fields) do
    case known_path(domain, path!(path), tenant_fields) do
      :unknown -> false
      target -> known_owners?(%{domain | source: target}, condition, tenant_fields)
    end
  end

  defp known_owners?(domain, {op, filters}, tenant_fields)
       when op in [:and, :or] and is_list(filters),
       do: Enum.all?(filters, &known_owners?(domain, &1, tenant_fields))

  defp known_owners?(domain, {:not, filter}, tenant_fields),
    do: known_owners?(domain, filter, tenant_fields)

  defp known_owners?(domain, {field, operand}, tenant_fields) do
    [field | operand_references(operand, "")]
    |> Enum.map(&(&1 |> path!() |> Enum.drop(-1)))
    |> Enum.all?(&(known_path(domain, &1, tenant_fields) != :unknown))
  end

  defp known_owners?(_domain, _filter, _tenant_fields), do: false

  # An unknown association is refused by name when the query is compiled.
  defp known_path(domain, names, tenant_fields) do
    Enum.reduce_while(names, M.map_value(domain, :source), fn name, relation ->
      {_key, association, target} = hop!(domain, relation, name)

      if SharedTables.known_owner?(domain, association, target, tenant_fields),
        do: {:cont, target},
        else: {:halt, :unknown}
    end)
  rescue
    _unknown in Selecto.Error -> M.map_value(domain, :source)
  end

  defp closed_root_filter?({:related_exists, _}), do: true
  defp closed_root_filter?({:related_exists, _, _}), do: true

  defp closed_root_filter?({op, filters}) when op in [:and, :or],
    do: Enum.all?(filters, &closed_root_filter?/1)

  defp closed_root_filter?({:not, filter}), do: closed_root_filter?(filter)

  defp closed_root_filter?({field, value}) when is_binary(field),
    do: not String.contains?(field, ".") and operand_references(value, "") == []

  defp closed_root_filter?(_), do: false

  defp physical_root_field?(domain, field) when is_binary(field) or is_atom(field) do
    column = Selecto.ComputedOwnerKeys.column(domain.source, field)

    not String.contains?(to_string(field), ".") and is_map(column) and
      is_nil(M.map_value(column, :computed))
  end

  defp physical_root_field?(domain, {:field, field, _alias}),
    do: physical_root_field?(domain, field)

  defp physical_root_field?(_, _), do: false

  defp as_map(value) when is_map(value), do: value
  defp as_map(_), do: %{}
  defp as_list(value) when is_list(value), do: value
  defp as_list(_), do: []

  defp find(map, key) when is_map(map),
    do: Enum.find(map, fn {k, _} -> to_string(k) == to_string(key) end)

  defp find(_, _), do: nil

  @doc false
  def invalid!(message),
    do: raise(Selecto.Error.new(:validation_error, message, code: :invalid_query))
end
