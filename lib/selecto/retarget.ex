defmodule Selecto.Retarget do
  @moduledoc """
  Retarget moves a query's row grain from the domain root to the relation at
  a join path.

  The query's filters at the time of the retarget become its context. The
  retargeted query returns the distinct target rows that the original query's
  joined read reaches under that context and its required filters. A filter
  on a join of the path therefore constrains that join's rows: filtering
  attendees by name and retargeting to their orders returns those attendees'
  orders.

  `retarget/3` returns a query configured on a domain rooted at the target
  relation. Selections, filters, grouping, ordering, pagination, and
  subselects added afterwards resolve against the target and its own joins.
  The original query is kept as the context; `reset_retarget/1` returns it.

      selecto
      |> Selecto.filter({"region", "west"})
      |> Selecto.retarget("attendees.orders")
      |> Selecto.filter({"total", {:gt, 10}})
      |> Selecto.select(["id", "total", "product.name"])

  ## Target paths

  A target is the join path from the root (`"attendees.orders"`), which for a
  join of the root is its id (`:attendees`). A domain may declare a short name
  for a longer path (`Selecto.PathAliases`). Each hop keeps its declared join
  semantics. The target must be a table-backed relation
  whose primary key is one of its fields.

  ## Domain governance

  A domain's `retarget` section may declare `targets`, an allow-list keyed by
  join path with optional `label` and `default_selected`, and a
  `default_target`. When `targets` is declared, only those paths can be
  retargeted to.

  ## Tenant scope

  The context keeps the original required filters, including an applied
  tenant scope. When the target relation declares `tenant_field`, the root's
  tenant conditions are re-expressed on it and required of the target too. A
  scoped root whose tenant condition cannot be carried to a tenant-scoped
  target fails closed with `:missing_tenant_scope`.

  The `where` policy of the association that reaches the target is
  re-applied to the target rows, so a key that repeats across the policy's
  scopes never brings back rows the join excludes.

  ## Options

    * `:strategy` - `:in` (default) or `:exists`. Both return the same rows.
  """

  alias Selecto.Builder.Association
  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.Sql
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Domain.CallerCapabilities
  alias Selecto.SQL.Params

  alias Selecto.Types

  defmodule Error do
    @moduledoc "Raised when a retarget is not allowed or cannot be planned."
    defexception [:code, :message, details: %{}]
  end

  @strategies [:in, :exists]
  @context_alias "selecto_retarget_context"

  @doc """
  Retarget `selecto` to the relation at `target`.

  See the module documentation for semantics and options.
  """
  @spec retarget(Types.t(), atom() | String.t(), keyword()) :: Types.t()
  def retarget(%Selecto{} = selecto, target, opts \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :retarget)
    strategy = strategy!(opts)

    if has_retarget?(selecto) do
      fail!(:invalid_query, "a query can be retargeted only once")
    end

    ensure_root_sources_absent!(selecto)

    plan = plan!(selecto, Selecto.PathAliases.Names.association(selecto, target))

    retargeted =
      plan.domain
      |> Selecto.configure_part!(selecto.runtime, configure_options(selecto))
      |> carry_tenant_scope!(selecto, plan)

    # A public read stays one: its limits and its time limit go with it.
    retargeted = %{
      retargeted
      | public_read: selecto.public_read,
        set: Map.merge(retargeted.set, Map.take(selecto.set, [:as_of, :as_of_input, :timezone]))
    }

    put_in(retargeted.set[:retarget_state], %{
      path: plan.path,
      join: plan.join,
      target_schema: plan.target_schema,
      primary_key: plan.primary_key,
      scope_keys: plan.scope_keys ++ tenant_key(selecto, plan),
      policy: plan.policy,
      tenant_paired?: plan.tenant_paired?,
      strategy: strategy,
      origin: selecto
    })
  end

  # Ids may repeat for each tenant, so the tenant of a target is part of what names
  # its rows, unless the query and the target are limited to the same single tenant.
  defp tenant_key(selecto, plan) do
    field = Map.get(plan.relation, :tenant_field)
    columns = Selecto.Tenant.domain_tenant_columns(selecto)
    keys = [plan.primary_key | plan.scope_keys]

    cond do
      is_nil(field) or Enum.any?(keys, &(to_string(&1) == to_string(field))) -> []
      length(columns) < 2 and not is_nil(Selecto.Tenant.attached_tenant_id(selecto)) -> []
      true -> [field]
    end
  end

  @doc "Reroot existing target-prefixed output intent while preserving the original filters as context."
  def reroot_query(%Selecto{} = query, target, opts \\ []) do
    :ok = CallerCapabilities.check_groups!(query)
    output = retarget(query, target, opts)
    path = get_retarget_config(output).path
    selected = Enum.map(query.set.selected, &reroot_expression(&1, path))
    grouped = Enum.map(query.set.group_by, &reroot_group(&1, path))
    ordered = Enum.map(query.set.order_by, &reroot_order(&1, path))

    output
    |> Selecto.replace_select(selected)
    |> Selecto.group_by(grouped)
    |> Selecto.order_by(ordered)
  end

  defp reroot_field("*", _path), do: "*"

  defp reroot_field(field, path) when is_atom(field),
    do: reroot_field(Atom.to_string(field), path)

  defp reroot_field(field, path) when is_binary(field) do
    prefix = path <> "."

    if String.starts_with?(field, prefix),
      do: String.replace_prefix(field, prefix, ""),
      else: fail!(:invalid_query, "field is outside the retarget target")
  end

  defp reroot_expression({tag, value}, _path) when tag in [:literal, :param], do: {tag, value}
  defp reroot_expression({:literal_position, position}, _path), do: {:literal_position, position}

  defp reroot_expression({:field, expression, name}, path),
    do: {:field, reroot_expression(expression, path), name}

  defp reroot_expression({:field, expression}, path),
    do: {:field, reroot_expression(expression, path)}

  defp reroot_expression({:func, name, args}, path),
    do: {:func, name, Enum.map(args, &reroot_expression(&1, path))}

  defp reroot_expression({:func, name, args, opts}, path),
    do: {:func, name, Enum.map(args, &reroot_expression(&1, path)), opts}

  defp reroot_expression({:selecto_internal, tag, {:required_order, field}}, path),
    do: {:selecto_internal, tag, {:required_order, reroot_expression(field, path)}}

  defp reroot_expression({:selecto_internal, tag, {:group_spelling, field}}, path),
    do: {:selecto_internal, tag, {:group_spelling, reroot_expression(field, path)}}

  defp reroot_expression({:grouping, fields}, path),
    do: {:grouping, Enum.map(fields, &reroot_expression(&1, path))}

  defp reroot_expression({:case, branches, fallback}, path),
    do:
      {:case,
       Enum.map(branches, fn {filter, value} ->
         {reroot_filter(filter, path), reroot_expression(value, path)}
       end), reroot_expression(fallback, path)}

  defp reroot_expression({function, field}, path)
       when function in [:count, :count_distinct, :sum, :avg, :min, :max, :lower, :upper],
       do: {function, reroot_expression(field, path)}

  defp reroot_expression({function, field, filter}, path)
       when function in [:count, :sum, :avg, :min, :max],
       do: {function, reroot_expression(field, path), reroot_filter(filter, path)}

  defp reroot_expression({:count}, _path), do: {:count}

  defp reroot_expression(value, path) when is_binary(value) or is_atom(value),
    do: reroot_field(value, path)

  defp reroot_expression(value, _path) when is_number(value) or is_nil(value), do: value

  defp reroot_expression(_, _),
    do: fail!(:invalid_query, "unsupported retarget output expression")

  defp reroot_group({mode, fields}, path) when mode in [:rollup, :cube],
    do: {mode, Enum.map(fields, &reroot_expression(&1, path))}

  defp reroot_group({:grouping_sets, sets}, path),
    do:
      {:grouping_sets,
       Enum.map(sets, fn fields -> Enum.map(fields, &reroot_expression(&1, path)) end)}

  defp reroot_group(expression, path), do: reroot_expression(expression, path)

  @reroot_directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]
  defp reroot_order({field, direction}, path) when direction in @reroot_directions,
    do: {reroot_expression(field, path), direction}

  defp reroot_order({direction, field}, path) when direction in @reroot_directions,
    do: {direction, reroot_expression(field, path)}

  defp reroot_order(expression, path), do: reroot_expression(expression, path)

  defp reroot_filter(filters, path) when is_list(filters),
    do: Enum.map(filters, &reroot_filter(&1, path))

  defp reroot_filter({op, filters}, path) when op in [:and, :or],
    do: {op, reroot_filter(filters, path)}

  defp reroot_filter({:not, filter}, path), do: {:not, reroot_filter(filter, path)}

  defp reroot_filter({:related_exists, association}, path),
    do: {:related_exists, reroot_field(association, path)}

  defp reroot_filter({:related_exists, association, condition}, path),
    do: {:related_exists, reroot_field(association, path), condition}

  defp reroot_filter({field, value}, path),
    do: {reroot_field(field, path), reroot_operand(value, path)}

  defp reroot_operand({tag, field}, path) when tag in [:ref, :field],
    do: {tag, reroot_field(field, path)}

  defp reroot_operand(value, _path), do: value

  @doc "Whether `selecto` is a retargeted query."
  @spec has_retarget?(Types.t()) :: boolean()
  def has_retarget?(%{set: set}) when is_map(set), do: Map.has_key?(set, :retarget_state)
  def has_retarget?(_selecto), do: false

  @doc """
  The retarget of a retargeted query: its `path`, target `join` id,
  `target_schema`, target `primary_key`, `strategy`, and the `origin` query
  whose filters are the context. `nil` for an ordinary query.
  """
  @spec get_retarget_config(Types.t()) :: map() | nil
  def get_retarget_config(%{set: set}) when is_map(set), do: Map.get(set, :retarget_state)
  def get_retarget_config(_selecto), do: nil

  @doc "Return the query a retargeted query was retargeted from."
  @spec reset_retarget(Types.t()) :: Types.t()
  def reset_retarget(selecto) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :reset_retarget)

    case get_retarget_config(selecto) do
      %{origin: origin} -> origin
      nil -> selecto
    end
  end

  @doc """
  The context query of a retargeted query: the origin with its filters,
  selecting the target's primary key through the join path.
  """
  @spec context(Types.t()) :: Types.t()
  def context(selecto) do
    %{origin: origin, path: path, primary_key: primary_key} =
      config = get_retarget_config(selecto)

    # A target confined by scope keys repeats its primary key across scopes,
    # so the context also selects the scope keys that identify the row.
    selected = Enum.map([primary_key | scope_keys(config)], &"#{path}.#{&1}")

    set =
      origin.set
      |> Map.merge(%{selected: selected, order_by: [], group_by: []})
      |> Map.drop([
        :limit,
        :offset,
        :subselected,
        :window_functions,
        :named_windows,
        :qualify,
        :json_selects,
        :json_order_by,
        :array_operations
      ])
      |> Map.put(
        :retarget_context,
        if(Selecto.Tenant.root_scoped?(selecto), do: target_alias(origin, path))
      )

    %{origin | set: set, tenant_limits: Selecto.Tenant.tenant_limits(selecto)}
  end

  # The SQL alias of the join at `path`: another join may have its last name.
  defp target_alias(origin, path) do
    Enum.find_value(origin.config.joins, fn {id, join} ->
      if Enum.map_join(Map.get(join, :join_path, [id]), ".", &to_string/1) == path, do: id
    end)
  end

  @doc false
  # Whether `query` is the context of a retargeted query that is itself bound to
  # a tenant: the context then reaches no row of the target that the query does
  # not limit.
  @spec bound_context?(Types.t()) :: boolean()
  def bound_context?(%{set: %{retarget_context: join}}), do: not is_nil(join)
  def bound_context?(_query), do: false

  @doc false
  # Whether `target_alias` is the target in such a context.
  @spec bound_target?(Types.t(), String.t()) :: boolean()
  def bound_target?(query, target_alias),
    do: bound_context?(query) and to_string(query.set.retarget_context) == to_string(target_alias)

  @doc false
  # The WHERE condition that restricts a retargeted query to the target rows
  # its context reaches.
  @spec context_filter(Types.t()) :: Types.filter() | nil
  def context_filter(selecto) do
    case get_retarget_config(selecto) do
      nil ->
        nil

      config ->
        case policy_filter(selecto, config) do
          nil -> key_context_filter(selecto, config)
          policy -> {:and, [key_context_filter(selecto, config), policy]}
        end
    end
  end

  # The association `where` policy of the last hop confines the target rows
  # the join reaches (ADDENDUM 8). The context correlates on the target's key
  # (and scope keys) alone, and a key can repeat across the policy's scopes,
  # so the policy is re-applied to the outer target rows: with host
  # exactness on MySQL and MariaDB by each column's declared type, plainly
  # elsewhere (Selecto.Builder.Association.policy_conditions/4).
  defp policy_filter(selecto, config) do
    case Map.get(config, :policy) do
      policy when is_map(policy) and map_size(policy) > 0 ->
        conditions =
          Association.policy_conditions(
            selecto,
            "selecto_root",
            policy,
            Map.get(selecto.domain, :source)
          )

        Provenance.generated_filter(
          {:raw_sql_filter, ["(", Enum.intersperse(conditions, " AND "), ")"]}
        )

      _ ->
        nil
    end
  end

  defp key_context_filter(selecto, config) do
    hidden = Selecto.Domain.Redaction.root_fields(selecto.domain)

    if config.scope_keys != [] or to_string(config.primary_key) in hidden do
      scoped_context_filter(selecto, config)
    else
      visible_key_context_filter(selecto, config)
    end
  end

  defp visible_key_context_filter(selecto, config) do
    case config do
      %{strategy: :in, primary_key: primary_key} ->
        {to_string(primary_key), {:subquery, :in, context(selecto)}}

      %{strategy: :exists, primary_key: primary_key} ->
        # The context selects only the target key, so its one column carries
        # the key's name; correlate on it outside the derived table.
        {{sql, params}, marked?, _nodes} =
          Provenance.capture(fn -> Selecto.to_sql(context(selecto)) end)

        quote_id = &Helpers.quote_identifier(selecto, &1)
        key = quote_id.(to_string(primary_key))

        correlated =
          "select 1 from (#{sql}) #{quote_id.(@context_alias)} where " <>
            "#{quote_id.(@context_alias)}.#{key} = selecto_root.#{key}"

        context_filter({:exists, correlated, params}, marked?)
    end
  end

  defp scope_keys(config), do: Map.get(config, :scope_keys) || []

  # A target reached through scope keys (authored scope keys or a
  # tenant pair confine the association), or that has a tenant of its own,
  # is identified by its primary key AND those keys: the same id can belong to
  # several scopes. The outer query matches the whole tuple, at the context's
  # last hop; the context's own joins already pair every earlier hop. On
  # exact-compare adapters (MySQL, MariaDB) each text key also compares its
  # utf8mb4 bytes (Selecto.Builder.ExactCompare).
  defp scoped_context_filter(selecto, %{strategy: strategy, primary_key: primary_key} = config) do
    keys = [primary_key | scope_keys(config)]
    relation = Map.get(selecto.domain, :source)
    quote_id = &Helpers.quote_identifier(selecto, &1)
    context_alias = quote_id.(@context_alias)

    {{sql, _aliases, params}, marked?, _nodes} =
      Provenance.capture(fn ->
        context = context(selecto)
        hidden = Selecto.Domain.Redaction.root_fields(selecto.domain)
        # A private key can correlate a declared target without becoming a
        # caller selection. Only the generated subquery gets this projection.
        selected =
          Enum.zip_with(keys, context.set.selected, fn key, path ->
            if to_string(key) in hidden do
              join =
                target_alias(context, config.path) ||
                  fail!(:invalid_query, "missing retarget join")

              Provenance.internal_selector({:retarget_key, join, key})
            else
              path
            end
          end)

        Selecto.gen_sql(put_in(context.set.selected, selected), unique_projection_aliases: true)
      end)

    columns =
      keys
      |> Enum.with_index(1)
      |> Enum.map(fn {key, index} ->
        mode =
          if key == primary_key,
            do: false,
            else: ExactCompare.pair?(selecto, {relation, key}, {relation, key})

        {"selecto_root.#{quote_id.(to_string(key))}",
         "#{context_alias}.#{quote_id.(Sql.projection_alias(index))}", mode}
      end)

    case strategy do
      :exists ->
        conditions =
          Enum.map(columns, fn {outer, inner, mode} ->
            ExactCompare.eq(inner, outer, mode)
          end)

        correlated =
          IO.iodata_to_binary([
            "select 1 from (#{sql}) #{context_alias} where ",
            Enum.intersperse(conditions, " and ")
          ])

        context_filter({:exists, correlated, params}, marked?)

      :in ->
        outer = Enum.flat_map(columns, &tuple_terms(elem(&1, 0), elem(&1, 2)))
        inner = Enum.flat_map(columns, &tuple_terms(elem(&1, 1), elem(&1, 2)))
        rebound = Params.rebind_finalized(sql, params, selecto.adapter)

        context_filter(
          {:raw_sql_filter,
           [
             "(",
             Enum.intersperse(outer, ", "),
             ") in (select ",
             Enum.intersperse(inner, ", "),
             " from (",
             rebound,
             ") ",
             context_alias,
             ")"
           ]},
          marked?
        )
    end
  end

  # The filter wraps the context query's SQL: generated unless raw text
  # reached it.
  defp context_filter(filter, true), do: filter
  defp context_filter(filter, false), do: Provenance.generated_filter(filter)

  defp tuple_terms(column, false), do: [column]

  defp tuple_terms(column, mode),
    do: [column, ExactCompare.bytes(column, mode)]

  @doc """
  The domain's declared retarget targets, keyed by join path, or `nil` when
  the domain declares none.
  """
  @spec declared_targets(Types.t() | map()) :: %{String.t() => map()} | nil
  def declared_targets(%Selecto{domain: domain}), do: declared_targets(domain)

  def declared_targets(domain) when is_map(domain) do
    case domain |> Map.get(:retarget) |> section_value(:targets) do
      targets when is_map(targets) -> Map.new(targets, fn {k, v} -> {to_string(k), v} end)
      _ -> nil
    end
  end

  @doc """
  Calculate the join path from the domain root to `target_schema`, a join id
  in the domain's join tree or, failing that, a schema reached through the
  root's associations. Subselects use it to correlate related rows.
  """
  @spec calculate_join_path(Types.t(), atom()) :: {:ok, [atom()]} | {:error, String.t()}
  def calculate_join_path(selecto, target_schema) do
    domain = selecto.domain

    case find_join_path(Map.get(domain, :joins, %{}), target_schema, []) do
      {:ok, path} ->
        {:ok, path}

      :not_found ->
        case find_association_path(domain, :source, target_schema, []) do
          {:ok, path} -> {:ok, path}
          :not_found -> {:error, "No join path found from source to #{target_schema}"}
        end
    end
  end

  @doc "Validate that each join of `join_path` follows a declared association."
  @spec validate_retarget_path(Types.t(), [atom()]) :: :ok | {:error, String.t()}
  def validate_retarget_path(selecto, join_path) do
    case walk(selecto.domain, join_path) do
      {:ok, _hops} -> :ok
      {:error, _code, message} -> {:error, message}
    end
  end

  ## Planning

  defp plan!(selecto, target) do
    domain = selecto.domain
    path = resolve_path!(domain, target)
    path_string = Enum.map_join(path, ".", &to_string/1)

    case declared_targets(domain) do
      nil ->
        :ok

      targets ->
        unless Map.has_key?(targets, path_string) do
          fail!(:retarget_not_allowed, "retarget to #{path_string} is not allowed by the domain",
            path: path_string
          )
        end
    end

    validate_default_target!(domain, targets_or_nil(domain))

    hops =
      case walk(domain, path) do
        {:ok, hops} -> hops
        {:error, code, message} -> fail!(code, message, path: path_string)
      end

    %{schema_key: target_schema, relation: relation} = List.last(hops)

    if Map.has_key?(relation, :values) or not Map.has_key?(relation, :source_table) do
      fail!(
        :unsupported_feature,
        "retarget targets must be table-backed relations",
        path: path_string
      )
    end

    primary_key = Map.get(relation, :primary_key, :id)

    unless primary_key in List.wrap(Map.get(relation, :fields)) do
      fail!(:invalid_query, "the retarget target must expose its primary key", path: path_string)
    end

    join = List.last(path)

    %{
      path: path_string,
      join: join,
      target_schema: target_schema,
      primary_key: primary_key,
      scope_keys: target_scope_keys(List.last(hops), primary_key),
      policy: target_policy(List.last(hops)),
      tenant_paired?: tenant_paired?(domain, hops),
      relation: relation,
      domain: target_domain(domain, relation, path, join_subtree(domain, path))
    }
  end

  # Whether every hop pairs the tenant of one relation with that of the next, so
  # that a limit on the target holds for the root too.
  defp tenant_paired?(domain, hops) do
    length(Selecto.Tenant.domain_tenant_columns(domain)) == 1 and
      Enum.all?(hops, &Selecto.Tenant.domain_tenant_field(%{source: &1.relation}))
  end

  defp targets_or_nil(domain), do: declared_targets(domain)

  defp validate_default_target!(domain, targets) do
    case domain |> Map.get(:retarget) |> section_value(:default_target) do
      nil ->
        :ok

      default ->
        default = to_string(default)

        if is_map(targets) and not Map.has_key?(targets, default) do
          fail!(
            :invalid_retarget,
            "retarget default_target must be one of the declared targets",
            path: default
          )
        end

        resolve_path!(domain, default)
        :ok
    end
  end

  # A path of join ids follows the tree from the root.
  defp resolve_path!(domain, target) do
    joins = Map.get(domain, :joins, %{})

    segments =
      case target do
        atom when is_atom(atom) and not is_nil(atom) -> [to_string(atom)]
        string when is_binary(string) -> String.split(string, ".")
        _ -> fail!(:invalid_query, "retarget requires a join path")
      end

    unless Enum.all?(segments, &(&1 =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/)) do
      fail!(:invalid_query, "retarget requires a join path")
    end

    refuse_nested_id!(joins, segments)
    follow_joins!(joins, segments, [])
  end

  defp follow_joins!(_joins, [], acc), do: Enum.reverse(acc)

  defp follow_joins!(joins, [segment | rest], acc) do
    case Enum.find(joins || %{}, fn {id, _config} -> to_string(id) == segment end) do
      {id, config} ->
        follow_joins!(Map.get(config || %{}, :joins, %{}), rest, [id | acc])

      nil ->
        path = Enum.join(Enum.reverse([segment | Enum.map(acc, &to_string/1)]), ".")
        fail!(:unknown_association, "unknown join #{path}", path: path)
    end
  end

  # The first join named `target`, the root's own before a nested one.
  defp find_join_path(joins, target, []) do
    case join_paths(joins, to_string(target), []) do
      [] -> :not_found
      paths -> {:ok, Enum.min_by(paths, &min(length(&1), 2))}
    end
  end

  defp join_paths(joins, target, prefix) when is_map(joins) do
    Enum.flat_map(joins, fn {id, config} ->
      path = prefix ++ [id]
      nested = if is_map(config), do: join_paths(Map.get(config, :joins), target, path), else: []
      if to_string(id) == target, do: [path | nested], else: nested
    end)
  end

  defp join_paths(_joins, _target, _prefix), do: []

  defp find_association_path(_domain, schema, schema, _visited), do: {:ok, []}

  defp find_association_path(domain, from_schema, to_schema, visited) do
    relation =
      case from_schema do
        :source -> domain.source
        name -> Map.get(Map.get(domain, :schemas, %{}), name)
      end

    if is_nil(relation) or from_schema in visited do
      :not_found
    else
      relation
      |> Map.get(:associations, %{})
      |> Enum.reduce_while(:not_found, fn {name, association}, _acc ->
        find_next_association_path(domain, association, to_schema, from_schema, visited, name)
      end)
    end
  end

  # Follows each join's association from the root relation through the
  # domain's schemas.
  defp walk(domain, path) do
    path
    |> Enum.reduce_while({:ok, domain.source, []}, fn join, {:ok, relation, hops} ->
      association = relation |> Map.get(:associations, %{}) |> Map.get(join)
      queryable = association && Map.get(association, :queryable)
      target = queryable && Map.get(Map.get(domain, :schemas, %{}), queryable)

      cond do
        is_nil(association) ->
          {:halt, {:error, :unknown_association, "join #{join} does not follow an association"}}

        is_nil(target) ->
          {:halt, {:error, :unknown_association, "join #{join} names no domain schema"}}

        true ->
          {:cont,
           {:ok, target,
            hops ++
              [%{join: join, schema_key: queryable, relation: target, association: association}]}}
      end
    end)
    |> case do
      {:ok, _relation, []} -> {:error, :invalid_query, "retarget requires a join path"}
      {:ok, _relation, hops} -> {:ok, hops}
      {:error, _code, _message} = error -> error
    end
  end

  # The target-side scope keys of the association that reaches the target
  # (authored direct or through scope keys) that the target exposes.
  defp target_scope_keys(%{association: association, relation: relation}, primary_key) do
    through = association |> Map.get(:through) |> then(&if(is_map(&1), do: &1, else: %{}))
    fields = relation |> Map.get(:fields, []) |> List.wrap() |> Enum.map(&to_string/1)

    keys =
      [Map.get(association, :target_scope_key), Map.get(through, :target_scope_key)]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(&to_string/1)
      |> Enum.reject(&(to_string(&1) == to_string(primary_key)))

    # A scope key the target does not expose cannot identify its rows: refuse
    # rather than fall back to the key alone.
    case Enum.reject(keys, &(to_string(&1) in fields)) do
      [] ->
        keys

      missing ->
        fail!(
          :invalid_retarget,
          "the retarget target must expose the scope keys that confine it",
          scope_keys: Enum.map(missing, &to_string/1)
        )
    end
  end

  defp target_scope_keys(_hop, _primary_key), do: []

  # The association `where` policy that confines the target (the through
  # bridge's own policy is applied inside the context).
  defp target_policy(%{association: association}) do
    case Map.get(association, :where) || Map.get(association, "where") do
      policy when is_map(policy) -> policy
      _ -> %{}
    end
  end

  defp target_policy(_hop), do: %{}

  defp join_subtree(domain, path) do
    Enum.reduce(path, %{joins: Map.get(domain, :joins, %{})}, fn join, node ->
      node |> Map.get(:joins, %{}) |> Map.get(join, %{}) |> Kernel.||(%{})
    end)
    |> Map.get(:joins, %{})
  end

  # The domain rooted at the target relation: its own associations and the
  # join subtree below the target, over the same schemas.
  # A two-column domain keeps its tenant columns so every later hop still
  # pairs by name.
  defp target_domain(domain, relation, path, joins) do
    columns = Selecto.Tenant.domain_tenant_columns(domain)

    %{
      source: Map.put_new(relation, :associations, %{}),
      schemas: Map.get(domain, :schemas, %{}),
      joins: joins || %{},
      redact_fields: Selecto.Domain.Redaction.below(domain, path)
    }
    |> maybe_put(:name, Map.get(domain, :name))
    |> maybe_put(:tenant_columns, if(length(columns) > 1, do: columns))
  end

  defp configure_options(selecto) do
    policy = selecto.policy || %Selecto.Policy{}

    [adapter: selecto.adapter, mode: policy.mode, domain_sql: policy.domain_sql] ++
      Keyword.take(Map.to_list(selecto.config), [:public_read_timeout, :capabilities])
  end

  ## Tenant scope

  # A target relation that declares tenant_field gets the root's tenant
  # conditions on that field. A root whose required filters cannot reach it
  # fails closed rather than reading every tenant's target rows.
  defp carry_tenant_scope!(retargeted, origin, plan) do
    # A trusted tenant on a shared root is refused rather than bound, so no hop of the path, however deep, is read under it unbounded.
    require_bindable_shared_root!(origin, plan)

    # A trusted tenant the origin root cannot bind (a context naming another
    # column than the declared tenant_field) is refused here, typed.
    require_bindable_tenant_root!(origin, plan)

    root_field = Selecto.Tenant.domain_tenant_field(origin)
    columns = Selecto.Tenant.domain_tenant_columns(origin)
    target_field = plan.relation |> Map.get(:tenant_field) |> then(&(&1 && to_string(&1)))

    cond do
      # An untenanted target, or the scope column of a two-column domain
      # (bounded by the context path's by-name pairing), is bounded
      # by the context. The tenant relations and members it reaches later carry
      # the scoped origin's admitted tenants (origin_column_query/2). An origin whose scope cannot be carried is refused.
      is_nil(target_field) or (length(columns) > 1 and target_field != root_field) ->
        if not is_nil(root_field) and not Selecto.Tenant.scoped?(origin) and
             Selecto.Tenant.carry_conditions(origin, root_field) == :error do
          fail!(
            :missing_tenant_scope,
            "retarget to #{plan.path} cannot carry the root tenant scope",
            tenant_field: root_field
          )
        end

        retargeted

      true ->
        carry_target_scope!(retargeted, origin, plan, target_field)
    end
  end

  @doc false
  # The scoped origin of a retargeted query projected onto the root column
  # whose values a relation's `target_field` takes (by name in a two-column
  # domain): the admitted tenant set a tenant relation reached later from an
  # untenanted retarget target is bound to. `:error` when the
  # origin root has no such column.
  @spec origin_column_query(Types.t(), String.t()) :: {:ok, Types.t()} | :error
  def origin_column_query(selecto, target_field) do
    with %{origin: origin} <- get_retarget_config(selecto),
         column when is_binary(column) <-
           Selecto.Tenant.source_tenant_column(origin, target_field) do
      # The admitted tenant set is the whole origin's, not a sample of it.
      set =
        origin.set
        |> Map.merge(%{selected: [column], order_by: [], group_by: []})
        |> Map.drop([
          :tablesample,
          :limit,
          :offset,
          :subselected,
          :window_functions,
          :named_windows,
          :qualify,
          :json_selects,
          :json_order_by,
          :array_operations
        ])
        |> Map.put(:retarget_context, nil)

      {:ok, %{origin | set: set}}
    else
      _ -> :error
    end
  end

  defp carry_target_scope!(retargeted, origin, plan, target_field) do
    case Selecto.Tenant.carry_conditions(origin, target_field) do
      :unscoped ->
        retargeted

      :error ->
        fail!(
          :missing_tenant_scope,
          "retarget to #{plan.path} reads a tenant-scoped relation but the root tenant scope cannot be applied to it",
          tenant_field: target_field
        )

      {:ok, carried} ->
        retargeted =
          Enum.reduce(carried, retargeted, &Selecto.Tenant.require_tenant_filter(&2, &1))

        case Selecto.Tenant.tenant(origin) do
          nil -> retargeted
          tenant -> %{retargeted | tenant: Map.put(tenant, :tenant_field, target_field)}
        end
    end
  end

  ## Helpers

  defp strategy!(opts) do
    unknown = Keyword.keys(opts) -- [:strategy]

    if unknown != [] do
      fail!(:invalid_query, "retarget contains unsupported options #{inspect(unknown)}")
    end

    strategy = Keyword.get(opts, :strategy, :in)
    strategy = if is_binary(strategy), do: String.to_existing_atom(strategy), else: strategy

    unless strategy in @strategies do
      fail!(:invalid_query, "retarget strategy must be :in or :exists")
    end

    strategy
  rescue
    ArgumentError -> fail!(:invalid_query, "retarget strategy must be :in or :exists")
  end

  # Query sources and projections built for the root cannot follow the grain.
  defp ensure_root_sources_absent!(selecto) do
    present =
      [:ctes, :lateral_joins, :unnest, :values_clauses]
      |> Enum.filter(fn key -> Map.get(selecto.set, key) not in [nil, []] end)

    if present != [] do
      fail!(
        :invalid_query,
        "retarget must precede CTEs, lateral joins, unnest operations, and values clauses",
        sources: present
      )
    end
  end

  defp section_value(nil, _key), do: nil

  defp section_value(section, key) when is_map(section),
    do: Map.get(section, key, Map.get(section, to_string(key)))

  defp section_value(_section, _key), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @spec fail!(atom(), String.t()) :: no_return()
  @spec fail!(atom(), String.t(), keyword()) :: no_return()
  defp fail!(code, message, details \\ []) do
    raise Error, code: code, message: message, details: Map.new(details)
  end

  # The root's own join of that name, or the one nested join that has it.
  # The id of a nested join is no path. The message names the paths that end in it.
  defp refuse_nested_id!(joins, [id]) do
    paths = join_paths(joins, id, [])

    if paths != [] and not Enum.any?(paths, &match?([_root], &1)) do
      names =
        paths |> Enum.map(&Enum.map_join(&1, ".", fn id -> to_string(id) end)) |> Enum.sort()

      fail!(
        :unknown_association,
        "join #{id} is nested: use its path, #{Enum.join(names, " or ")}",
        path: id
      )
    end
  end

  defp refuse_nested_id!(_joins, _path), do: :ok

  defp find_next_association_path(domain, association, to_schema, from_schema, visited, name) do
    case find_association_path(
           domain,
           Map.get(association, :queryable),
           to_schema,
           [from_schema | visited]
         ) do
      {:ok, path} -> {:halt, {:ok, [name | path]}}
      :not_found -> {:cont, :not_found}
    end
  end

  defp require_bindable_shared_root!(origin, plan) do
    if is_nil(Selecto.Tenant.domain_tenant_field(origin)) and
         match?({:error, _}, Selecto.Tenant.tenant_boundary(origin)) do
      fail!(
        :missing_tenant_scope,
        "retarget to #{plan.path} cannot bind the trusted tenant to a shared root"
      )
    end
  end

  defp require_bindable_tenant_root!(origin, plan) do
    if Selecto.Tenant.engine_filters(origin) == [] and
         match?(
           {:error, %{details: %{code: :missing_tenant_scope}}},
           Selecto.Tenant.validate_scope(origin)
         ) do
      fail!(
        :missing_tenant_scope,
        "retarget to #{plan.path} cannot bind the trusted tenant to its root"
      )
    end
  end
end
