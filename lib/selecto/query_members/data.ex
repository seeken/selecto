defmodule Selecto.QueryMembers.Data do
  @moduledoc """
  Named query members declared as portable data.

  A data member's query is rooted at a relation in the domain's own `schemas`
  section and written as data, so the same contract runs in every Selecto
  runtime:

      query_members: %{
        ctes: %{
          usage_totals: %{
            source: :usage_session,
            query: %{select: ["equipment_id", %{as: "sessions", aggregate: "count"}],
                     group_by: ["equipment_id"]},
            join: %{owner_key: :id, related_key: :equipment_id, type: :left}
          },
          category_tree: %{
            kind: :recursive,
            source: :category,
            base: %{select: ["id", "code", %{as: "depth", value: ["literal", 0, "integer"]}],
                    filter: ["is_null", "parent_id"]},
            step: %{select: ["id", "code",
                    %{as: "depth", value: ["add", ["previous", "depth"], ["literal", 1]]}]},
            step_join: %{owner_key: :parent_id, related_key: :id},
            join: %{owner_key: :category_id, related_key: :id, type: :inner}
          }
        },
        laterals: %{
          latest_ticket: %{
            source: :ticket,
            query: %{select: ["summary"], order_by: [["opened_at", "desc"]], limit: 1},
            correlations: %{equipment_id: :id},
            join_type: :left
          }
        }
      }

  `select` entries are field names, `%{as: name, value: VALUE_AST}`, or
  `%{as: name, aggregate: count|sum|avg|min|max, field: field}`; `filter` is the
  portable filter AST. `["previous", column]` is accepted only in a recursive
  `step` and reads the previous level's row. A recursive member is bounded at
  `max_depth` levels (default 100, at most 10000).

  A member reads its own relation, so the root's tenant scope does not reach it
  through a join. When the member's schema declares `tenant_field`, the root's
  tenant conditions are required of the member too, and a scoped root whose
  scope has no tenant condition fails with `:missing_tenant_scope`.

  `to_runtime/4` rewrites a data member into the function form the named
  member APIs (`Selecto.with_cte/2`, `Selecto.with_lateral/2`) already execute;
  other members pass through unchanged.
  """

  alias Selecto.Advanced.CTE
  alias Selecto.Builder.ExactCompare
  alias Selecto.Domain.Contract.ComputedPredicates
  alias Selecto.Expr, as: X
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.RelatedRowFilter

  @aggregates ~w(count sum avg min max)
  @query_keys ~w(select filter group_by order_by limit)

  @doc "Whether a member spec is written as data."
  def data?(:ctes, spec) when is_map(spec) do
    recursive?(spec) or (is_map(get(spec, :query)) and not is_struct(get(spec, :query)))
  end

  def data?(:laterals, spec) when is_map(spec),
    do: is_map(get(spec, :query)) and not is_struct(get(spec, :query))

  def data?(_kind, _spec), do: false

  @doc """
  The fields of its relation that a data member shows: those it selects or computes with.
  Its filters, groups, orders and correlations are the domain's own.
  """
  @spec shown_fields(map()) :: [String.t()]
  def shown_fields(spec) do
    for key <- [:query, :base, :step],
        query = get(spec, key),
        is_map(query) and not is_struct(query),
        entry <- List.wrap(get(query, :select)),
        field <- shown(entry),
        uniq: true,
        do: field
  end

  defp shown(entry) when is_map(entry),
    do: names(List.wrap(get(entry, :field))) ++ referenced(get(entry, :value))

  defp shown(entry), do: names([entry])

  defp referenced([tag | _value]) when tag in ["literal", :literal], do: []
  defp referenced([tag, field]) when tag in ["field", :field], do: names([field])
  defp referenced(list) when is_list(list), do: Enum.flat_map(list, &referenced/1)
  defp referenced(_value), do: []

  defp names(names) do
    for name <- names, is_binary(name) or (is_atom(name) and not is_nil(name)) do
      name |> to_string() |> String.replace_prefix("selecto_root.", "")
    end
  end

  @doc "Rewrites a data member into the runtime function form."
  def to_runtime(selecto, kind, member_name, spec) do
    if data?(kind, spec), do: rewrite(selecto, kind, member_name, spec), else: spec
  end

  @doc "Validation errors for a data member (empty when valid)."
  def validation_errors(kind, spec) do
    case kind do
      :ctes ->
        if recursive?(spec) do
          check_query!(get(spec, :base), false)
          check_query!(get(spec, :step), true)
          check_keys!(get(spec, :step_join), [:owner_key, :related_key])

          unless CTE.valid_max_depth?(get(spec, :max_depth)),
            do: raise(ArgumentError, "max_depth must be an integer from 1 to 10000")
        else
          check_query!(get(spec, :query), false)
        end

        check_source!(spec)
        check_keys!(get(spec, :join), [:owner_key, :related_key])

      :laterals ->
        check_source!(spec)
        check_query!(get(spec, :query), false)

        unless is_map(get(spec, :correlations)) and map_size(get(spec, :correlations)) > 0,
          do: raise(ArgumentError, "correlations must be a non-empty map")

        unless Core.scalar_string(get(spec, :join_type) || "left") in ~w(left inner cross),
          do: raise(ArgumentError, "join_type must be left, inner, or cross")
    end

    []
  rescue
    error in ArgumentError -> [Exception.message(error)]
  end

  defp rewrite(selecto, :ctes, member_name, spec) do
    join = spec |> get(:join) |> keyword()

    if recursive?(spec) do
      cte_name = to_string(member_name)
      source = get(spec, :source)
      base = get(spec, :base)
      step = get(spec, :step)
      step_join = get(spec, :step_join)
      columns = get(spec, :columns) || output_columns(base)
      previous_fields = previous_fields(selecto, source, base, columns)

      %{
        type: :recursive,
        columns: columns,
        join: join,
        max_depth: get(spec, :max_depth),
        base_query: fn -> build(selecto, source, member_name, base, nil) end,
        recursive_query: fn _cte_ref ->
          selecto
          |> member_selecto(source, member_name)
          |> Selecto.join(
            Selecto.Identifier.to_atom!(cte_name),
            Selecto.Policy.put_domain_keys(
              [
                source: cte_name,
                type: :inner,
                owner_key: atom(get(step_join, :owner_key)),
                related_key: atom(get(step_join, :related_key)),
                fields: previous_fields
              ],
              true
            )
          )
          |> apply_query(step, cte_name)
        end
      }
    else
      query = get(spec, :query)

      # The member's join key pairs it with the root host-exactly, so a GROUP
      # BY on it must not merge rows the pairing keeps apart.
      join_keys = [get(get(spec, :join) || %{}, :related_key)]

      %{
        columns: get(spec, :columns) || output_columns(query),
        join: join,
        query: fn ->
          selecto
          |> build(get(spec, :source), member_name, query, nil)
          |> exact_group_keys(join_keys)
        end
      }
    end
  end

  defp rewrite(selecto, :laterals, member_name, spec) do
    correlations = get(spec, :correlations)

    # The correlations pair the member's rows with the root row: they are
    # identity pairs, host-installed (Selecto.Builder.ExactCompare host_names
    # via set.host_filtered), so on MySQL and MariaDB they compare exactly
    # (by bytes when either side may hold text), never under the collation.
    correlation_filters =
      Enum.map(correlations, fn {child, parent} ->
        {to_string(child), {:ref, "selecto_root.#{parent}"}}
      end)

    source = fn base_query ->
      member =
        selecto
        |> member_selecto(get(spec, :source), member_name)
        |> apply_query(get(spec, :query), nil)
        |> Selecto.filter(correlation_filters)

      # The correlations are host scope on exact-compare adapters (where
      # they decide identity); elsewhere they compile as before.
      member =
        put_in(
          member.set[:host_filtered],
          List.wrap(member.set[:host_filtered]) ++ correlation_filters
        )

      # The declared output names are the lateral's columns (`lat.s`).
      member =
        %{member | config: Map.put(member.config || %{}, :preserve_projection_aliases, true)}
        |> exact_group_keys(Enum.map(correlations, fn {child, _parent} -> child end))

      pairs =
        Enum.map(correlations, fn {child, parent} -> {to_string(child), to_string(parent)} end)

      member |> scope_member(base_query) |> hold_member!(base_query, pairs)
    end

    %{
      source: source,
      join_type: atom(get(spec, :join_type) || :left),
      data_columns: output_types(selecto, get(spec, :source), get(spec, :query))
    }
  end

  # Output columns of a member query with their types, for registration.
  defp output_types(selecto, source, query) do
    columns = output_columns(query)

    selecto
    |> previous_fields(source, query, columns)
    |> then(fn types -> Enum.map(columns, &%{name: &1, type: types[atom(&1)].type}) end)
  end

  @doc false
  # On an exact-compare adapter (MySQL, MariaDB) a member's GROUP BY also
  # groups by the utf8mb4 byte image of every group key that may hold text
  # (declared text, or of unknown type; an expression is guarded by its
  # collation), so 't1', 'T1' and 't1 ' stay apart as PostgreSQL keeps them.
  # Every member has identity-paired output (a CTE's join key, a lateral's
  # correlations), and a key may reach that output aliased or wrapped in an
  # expression, so no key is exempt by name. The key itself is still
  # projected. Other adapters compile as before.
  def exact_group_keys(%Selecto{} = member, _paired_keys) do
    group_by = List.wrap(member.set[:group_by])

    if ExactCompare.enabled?(member) and group_by != [] do
      exact =
        for key <- group_by,
            not match?({:host_exact_bytes, _}, key),
            byte_groupable?(member, key),
            do: {:host_exact_bytes, key}

      if exact == [], do: member, else: put_in(member.set[:group_by], group_by ++ exact)
    else
      member
    end
  end

  # Known non-text columns group exactly already.
  defp byte_groupable?(member, key) when is_binary(key) or (is_atom(key) and not is_nil(key)) do
    case safe_field(member, to_string(key)) do
      %{type: type} -> ExactCompare.type_mode(type) != false
      _ -> true
    end
  end

  defp byte_groupable?(_member, _key), do: true

  defp safe_field(member, key) do
    Selecto.field(member, key)
  rescue
    _ -> nil
  end

  defp build(selecto, source, member_name, query, previous) do
    selecto
    |> member_selecto(source, member_name)
    |> apply_query(query, previous)
  end

  # A Selecto rooted at the named relation of the parent domain's schemas. The domain wrote
  # the member and is refused if one shows a withheld column, so its filters, groups, orders
  # and keys may use one.
  defp member_selecto(selecto, source, member_name) do
    schema =
      schema(selecto, source) ||
        raise ArgumentError, "query member source #{inspect(source)} is not a domain schema"

    domain =
      RelatedRowFilter.unredacted_domain(%{
        name: to_string(source),
        source: Map.put(schema, :associations, %{}),
        schemas: %{},
        joins: %{}
      })

    member =
      Selecto.configure!(domain, Map.get(selecto, :runtime) || :compile_only,
        adapter: selecto.adapter,
        mode: if(Selecto.Policy.strict?(selecto), do: :strict, else: :permissive),
        domain_sql: if(is_map(selecto.policy), do: selecto.policy.domain_sql, else: :declared),
        validate: Selecto.Policy.strict?(selecto)
      )

    # A member is marked with the tenant field of its relation, if any, so the
    # root's tenant scope can be applied when the root is compiled (see
    # scope_member/2). It belongs to the query that reads it
    # (Selecto.Tenant.Nested), also without one. A refusal says the member's name.
    set =
      Map.merge(member.set, %{
        query_member: to_string(member_name),
        query_member_tenant_field: Selecto.Tenant.domain_tenant_field(domain)
      })

    %{member | set: set}
  end

  defp schema(selecto, source) do
    schemas = Map.get(selecto.domain, :schemas, %{})

    Map.get(schemas, source) || Map.get(schemas, to_string(source)) ||
      Map.get(schemas, atom(source))
  end

  @doc false
  # A member reads its own relation, so the root's tenant scope does not reach
  # it through any join. When the member's relation declares tenant_field, the
  # root's tenant conditions are re-expressed on that field and required of the
  # member. A scoped root whose tenant condition cannot be carried fails closed
  # rather than reading every tenant's rows.
  # Where that field is the second tenant column of the root's domain, the first
  # one, if the member's relation has it, is required of it too.
  def scope_member(%Selecto{set: %{query_member_tenant_field: field}} = member, root)
      when not is_nil(field) do
    %{domain: %{name: name, source: relation}} = member
    source = {root.domain.source, "selecto_root"}
    left_out = Selecto.Tenant.left_out_column(root, relation)

    :ok =
      Selecto.Tenant.Nested.ensure_reach!(root, source, {relation, name}, not is_nil(left_out))

    Enum.reduce([field | List.wrap(left_out)], member, &carry_tenant(&2, root, &1))
  end

  def scope_member(member, _root), do: member

  @doc false
  # Refuses a data member whose rows are not held to the tenant of the row they are
  # joined to. Each tenant column that the root is limited on, and that the member's
  # relation has, is either carried to the member as one and the same id, or compared
  # by the member's own join: `pairs` are its equalities, {member field, root field}.
  # Without a tenant on the root nothing holds them together.
  def hold_member!(member, %Selecto{set: %{unfinished: true}}, _pairs), do: member

  def hold_member!(%Selecto{set: %{query_member_tenant_field: field}} = member, root, pairs)
      when not is_nil(field) do
    relation = member.domain.source
    columns = Selecto.Tenant.domain_tenant_columns(root)
    left_out = Selecto.Tenant.left_out_column(root, relation)

    limits =
      root |> Selecto.Tenant.Scope.of(:host) |> Selecto.Tenant.Scope.root_limits()

    cond do
      columns == [] ->
        member

      limits == [] ->
        refuse_member!(member, hd(columns), field)

      true ->
        for %{column: column, outer: outer, values: values} <- limits,
            own = if(match?([_, _], columns), do: column, else: field),
            own in fields_of(relation),
            not (match?([_id], values) and own in [field, left_out]),
            is_nil(outer) or {own, outer} not in pairs,
            do: refuse_member!(member, column, own)

        member
    end
  end

  def hold_member!(member, _root, _pairs), do: member

  defp fields_of(relation), do: Enum.map(relation[:fields] || [], &to_string/1)

  # An execute call returns the refusal as an error.
  @spec refuse_member!(map(), term(), term()) :: no_return()
  defp refuse_member!(member, column, own) do
    Selecto.Builder.ScopeRefusal.missing_tenant!(
      "query member #{member.set.query_member} is not held to the #{column} of the row that it is joined to: " <>
        "bind one value, or select #{own} in the member and compare it with #{column} in its join",
      %{member: member.set.query_member, domain: member.domain.name, tenant_field: own}
    )
  end

  @doc false
  # The equalities {member field, root field} of the joins of the CTE member `spec`,
  # for the plain fields that its body `member` selects. A CTE that is joined more than
  # once has only those that every join makes. The steps of a recursive member follow
  # rows of any tenant that its body admits, so its joins pair nothing.
  def cte_pairs(_member, _root, %{type: :recursive}), do: []

  def cte_pairs(member, root, spec) do
    outputs = Enum.map(Map.get(spec, :columns) || [], &to_string/1)

    fields =
      for {column, field} when is_binary(field) or is_atom(field) <-
            Enum.zip(outputs, List.wrap(member.set[:selected])),
          into: %{},
          do: {column, to_string(field)}

    joins =
      for {_id, %{source_kind: :cte} = join} <- Map.get(root.set, :dynamic_joins) || %{},
          to_string(join.source) == to_string(spec.name),
          do: join |> join_keys() |> Enum.flat_map(&member_pair(&1, fields))

    case joins do
      [] -> []
      [first | rest] -> Enum.filter(first, fn pair -> Enum.all?(rest, &(pair in &1)) end)
    end
  end

  defp join_keys(%{requires_join: root}) when root not in [:selecto_root, "selecto_root"], do: []

  defp join_keys(%{on: [_ | _] = conditions}) do
    for %{left: left, right: right} = condition <- conditions,
        to_string(Map.get(condition, :operator, "=")) == "=",
        do: {right, left}
  end

  defp join_keys(join), do: [{join.my_key, join.owner_key}]

  defp member_pair({output, outer}, fields)
       when (is_binary(output) or is_atom(output)) and (is_binary(outer) or is_atom(outer)) do
    for field <- List.wrap(fields[to_string(output)]), do: {field, to_string(outer)}
  end

  defp member_pair(_keys, _fields), do: []

  defp carry_tenant(member, root, field) do
    case Selecto.Tenant.carry_conditions(root, field) do
      :unscoped ->
        member

      {:ok, carried} ->
        Enum.reduce(carried, member, &Selecto.Tenant.require_tenant_filter(&2, &1))

      :error ->
        message =
          "query member #{member.set.query_member} reads a tenant-scoped relation but the root tenant scope cannot be applied to it"

        # Selecto.with_lateral/3 makes its own error of what is raised while it checks a body.
        if root.set[:unfinished],
          do: raise(Selecto.PolicyViolation, type: :missing_tenant_scope, message: message)

        Selecto.Builder.ScopeRefusal.missing_tenant!(message, %{
          member: member.set.query_member,
          domain: member.domain.name,
          tenant_field: to_string(field)
        })
    end
  end

  defp apply_query(selecto, query, previous) do
    selecto
    |> Selecto.replace_select(Enum.map(get(query, :select), &selection(&1, previous)))
    |> maybe(get(query, :filter), &member_filter(&1, filter(&2)))
    |> maybe(get(query, :group_by), &Selecto.group_by(&1, &2))
    |> maybe(get(query, :order_by), fn acc, orders ->
      Selecto.order_by(acc, Enum.map(orders, &order/1))
    end)
    |> maybe(get(query, :limit), &Selecto.limit(&1, &2))
  end

  # An authored member filter is host scope: it is
  # recorded as host evidence so it compiles under every scope rule.
  defp member_filter(selecto, filter) do
    selecto = Selecto.filter(selecto, filter)
    filters = List.wrap(Map.get(selecto.set, :filtered)) -- List.wrap(selecto.set[:host_filtered])
    put_in(selecto.set[:host_filtered], List.wrap(selecto.set[:host_filtered]) ++ filters)
  end

  defp maybe(selecto, nil, _fun), do: selecto
  defp maybe(selecto, value, fun), do: fun.(selecto, value)

  defp selection(field, _previous) when is_binary(field) or is_atom(field), do: to_string(field)

  defp selection(entry, previous) when is_map(entry) do
    as = to_string(get(entry, :as))

    cond do
      not is_nil(get(entry, :value)) ->
        X.as({:computed_value, previous_fields_in(get(entry, :value), previous)}, as)

      to_string(get(entry, :aggregate)) == "count" and is_nil(get(entry, :field)) ->
        X.as(X.count("*"), as)

      Core.scalar_string(get(entry, :aggregate)) in @aggregates ->
        fun = String.to_existing_atom(to_string(get(entry, :aggregate)))
        X.as(apply(X, fun, [to_string(get(entry, :field))]), as)

      # The same refusal validation gives (check_query!/2), also when a
      # domain is configured without validation.
      true ->
        raise ArgumentError, "selection needs :value or a supported :aggregate"
    end
  end

  # ["previous", column] reads the recursive CTE's previous level, joined into
  # the step under the CTE's own name.
  defp previous_fields_in(["previous", column], cte_name) when is_binary(cte_name),
    do: ["field", "#{cte_name}.#{column}"]

  defp previous_fields_in(list, cte_name) when is_list(list),
    do: Enum.map(list, &previous_fields_in(&1, cte_name))

  defp previous_fields_in(value, _cte_name), do: value

  defp order([field, direction]),
    do:
      if(to_string(direction) == "desc",
        do: X.desc(to_string(field)),
        else: X.asc(to_string(field))
      )

  defp order(field), do: X.asc(to_string(field))

  defp filter([op | args]) when op in ["and", "or", :and, :or] do
    items =
      if match?([list] when is_list(list) and is_list(hd(list)), args), do: hd(args), else: args

    {atom(op), Enum.map(items, &filter/1)}
  end

  defp filter(["not", operand]), do: {:not, filter(operand)}
  defp filter(ast), do: ComputedPredicates.to_filter(ast)

  # Field types for the CTE columns the recursive step reads, taken from the
  # base selection in the same position.
  defp previous_fields(selecto, source, base, columns) do
    schemas = Map.get(selecto.domain, :schemas, %{})
    schema = Map.get(schemas, source) || Map.get(schemas, to_string(source)) || %{}
    schema_columns = Map.get(schema, :columns, %{})

    base
    |> get(:select)
    |> Enum.zip(columns)
    |> Map.new(fn {entry, column} ->
      type =
        cond do
          is_binary(entry) or is_atom(entry) ->
            column_type(schema_columns, entry)

          match?(["literal", _, _], get(entry, :value)) ->
            entry |> get(:value) |> List.last() |> atom()

          get(entry, :aggregate) in ["count", :count] ->
            :integer

          true ->
            :string
        end

      {atom(column), %{type: type}}
    end)
  end

  defp column_type(columns, field) do
    column =
      Map.get(columns, field) || Map.get(columns, to_string(field)) ||
        Map.get(columns, atom(field)) || %{}

    Map.get(column, :type, :string)
  end

  defp output_columns(query) do
    Enum.map(get(query, :select), fn
      field when is_binary(field) or is_atom(field) -> to_string(field)
      entry -> to_string(get(entry, :as))
    end)
  end

  defp recursive?(spec), do: get(spec, :kind) in [:recursive, "recursive"]

  defp check_source!(spec) do
    source = get(spec, :source)

    unless (is_binary(source) or is_atom(source)) and not is_nil(source),
      do: raise(ArgumentError, "data members require a source schema")
  end

  defp check_keys!(map, keys) do
    unless is_map(map) and Enum.all?(keys, &(not is_nil(get(map, &1)))),
      do: raise(ArgumentError, "expected keys #{inspect(keys)}")
  end

  defp check_query!(query, allow_previous?) do
    unless is_map(query), do: raise(ArgumentError, "member query must be a map")

    unknown = query |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in @query_keys))

    if unknown != [],
      do: raise(ArgumentError, "member query has unsupported keys #{inspect(unknown)}")

    select = get(query, :select)

    unless is_list(select) and select != [],
      do: raise(ArgumentError, "member query select must be a non-empty list")

    Enum.each(select, fn
      field when is_binary(field) or is_atom(field) ->
        :ok

      entry when is_map(entry) ->
        if is_nil(get(entry, :as)), do: raise(ArgumentError, "computed selections need :as")

        cond do
          not is_nil(get(entry, :value)) ->
            if not allow_previous? and contains_previous?(get(entry, :value)),
              do: raise(ArgumentError, "previous is available only in a recursive step")

          Core.scalar_string(get(entry, :aggregate)) in @aggregates ->
            :ok

          true ->
            raise ArgumentError, "selection needs :value or a supported :aggregate"
        end

      _ ->
        raise ArgumentError, "invalid member selection"
    end)
  end

  defp contains_previous?(["previous" | _]), do: true
  defp contains_previous?(list) when is_list(list), do: Enum.any?(list, &contains_previous?/1)
  defp contains_previous?(_), do: false

  defp keyword(nil), do: nil

  defp keyword(map) when is_map(map),
    do: Enum.map(map, fn {k, v} -> {atom(k), join_value(k, v)} end)

  defp join_value(key, value)
       when key in [:owner_key, :related_key, "owner_key", "related_key", :type, "type"],
       do: atom(value)

  defp join_value(_key, value), do: value

  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp get(_map, _key), do: nil

  defp atom(value) when is_atom(value), do: value
  defp atom(value) when is_binary(value), do: Selecto.Identifier.to_atom!(value)
end
