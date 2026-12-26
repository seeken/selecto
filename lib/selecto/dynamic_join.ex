defmodule Selecto.DynamicJoin do
  @moduledoc """
  Handles dynamic join additions at runtime.

  This module enables adding joins to a Selecto query that aren't defined
  in the domain configuration. This is useful for:

  - Ad-hoc queries that need joins beyond the preconfigured domain
  - Programmatic query building where joins depend on runtime conditions
  - Parameterized joins where the same association needs different filters

  ## Examples

      # Enable a predefined join from the domain
      selecto |> Selecto.join(:category)

      # Enable a join with specific type override
      selecto |> Selecto.join(:orders, type: :inner)

      # Add a parameterized instance of a join
      selecto |> Selecto.join_parameterize(:products, "electronics", category: "Electronics")

      # Add a custom join not in the domain
      selecto |> Selecto.join(:audit_log,
        source: "audit_logs",
        on: [%{left: "id", right: "record_id"}],
        type: :left
      )
  """

  alias Selecto.Builder.Instant
  alias Selecto.Builder.Provenance
  alias Selecto.Domain.OnPaths
  alias Selecto.Domain.SharedTables
  alias Selecto.PathAliases.Names
  alias Selecto.Tenant.NestedRows

  @way_out "declare a computed column for it in the domain, or use a domain that does not withhold it"

  @doc """
  Enable a join from the domain configuration or add a custom join.

  ## Parameters

  - `selecto` - The Selecto struct
  - `join_id` - The join identifier (atom)
  - `options` - Optional configuration overrides

  ## Options

  - `:type` - Join type (:left, :inner, :right, :full). Default: :left
  - `:source` - Source table name (required for custom joins)
  - `:on` - Join conditions as list of maps with :left and :right keys. `left` may be
    the path of a column of a declared join (`"customer.region.id"`), which is then
    joined first; the table of `:source` has to be one that the domain describes and
    that all tenants share
  - `:owner_key` - The key on the parent table
  - `:related_key` - The key on the joined table
  - `:fields` - Map of field configurations to expose from the joined table.
    A `select` there reads what the query may read, and no field may name a
    column that the domain withholds, also when `:source` names its table. Declare the column in the
    domain, as a computed or custom column, to show such a value.

  ## Tenant scope

  A custom join (`:source`) carries no domain metadata, so Selecto applies no
  tenant scope to its table: under `Selecto.with_tenant/2` the root is
  filtered and the joined table is not. Filter the joined table yourself, or
  declare the join on the domain, whose tables the tenant scope covers. A
  `join_subquery/4` keeps the inner query's own tenant scope and its domain's
  required filters.

  ## Examples

      # Enable domain-configured join
      selecto |> Selecto.DynamicJoin.join(:category)

      # Custom join with explicit configuration
      selecto |> Selecto.DynamicJoin.join(:audit_log,
        source: "audit_logs",
        on: [%{left: "id", right: "record_id"}],
        type: :left,
        fields: %{
          action: %{type: :string},
          created_at: %{type: :naive_datetime}
        }
      )
  """
  @spec join(Selecto.t(), atom() | String.t(), keyword()) :: Selecto.t()
  def join(selecto, join_id, options \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :join)
    :ok = Selecto.Policy.ensure_join_allowed!(selecto, join_id, options)
    public_options = Selecto.Policy.strip_internal_options(options)

    # Check if this join already exists in the domain
    existing_join = get_in(selecto.config, [:joins, join_id])

    join_config =
      if existing_join do
        # Merge options into existing join config
        merge_join_options(existing_join, public_options)
      else
        # Create a new custom join config
        :ok = Names.refuse_source!(selecto, join_id)
        build_custom_join(selecto, join_id, public_options)
      end
      |> Selecto.Policy.annotate_origin(options)

    validate_cte_source!(selecto, join_id, join_config)

    join_config =
      join_config |> maybe_enrich_cte_join(selecto) |> declare_cte_instants(selecto)

    # Add to active joins in the set
    current_joins = Map.get(selecto.set, :active_joins, [])
    updated_joins = Enum.uniq(current_joins ++ [join_id])

    # Store the join config in dynamic_joins for SQL builder
    current_dynamic = Map.get(selecto.set, :dynamic_joins, %{})
    updated_dynamic = Map.put(current_dynamic, join_id, join_config)

    # Update the selecto struct
    selecto
    |> put_in([Access.key(:set), :active_joins], updated_joins)
    |> put_in([Access.key(:set), :dynamic_joins], updated_dynamic)
    |> register_dynamic_join_fields(join_id, join_config, Selecto.Policy.domain_keys?(options))
  end

  @doc """
  Create a parameterized instance of an existing join.

  Parameterized joins allow the same association to be joined multiple times
  with different filter conditions, useful for queries like:

  - "Products in Electronics category" vs "Products in Clothing category"
  - "Active orders" vs "Cancelled orders"
  - "Primary contacts" vs "Billing contacts"

  ## Parameters

  - `selecto` - The Selecto struct
  - `join_id` - Base join identifier to parameterize
  - `parameter` - Unique parameter value to identify this instance
  - `options` - Filter conditions and options

  ## Options

  - All options from `join/3` plus:
  - Any key that matches a filter in the join's filter config will be applied

  ## Examples

      # Create parameterized join for electronics products
      selecto
      |> Selecto.DynamicJoin.join_parameterize(:products, "electronics",
          category_id: 1,
          active: true
        )
      |> Selecto.select(["products:electronics.product_name"])

      # Multiple parameterized instances
      selecto
      |> Selecto.DynamicJoin.join_parameterize(:orders, "active", status: "active")
      |> Selecto.DynamicJoin.join_parameterize(:orders, "completed", status: "completed")
      |> Selecto.select([
          "orders:active.total as active_total",
          "orders:completed.total as completed_total"
        ])
  """
  @spec join_parameterize(Selecto.t(), atom(), String.t() | atom(), keyword()) :: Selecto.t()
  def join_parameterize(selecto, join_id, parameter, options \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :join_parameterize)
    # Create a unique identifier for this parameterized join
    param_join_id = "#{join_id}:#{parameter}"

    # Get the base join configuration
    base_join = get_in(selecto.config, [:joins, join_id])

    unless base_join do
      raise ArgumentError,
            "Cannot parameterize join #{inspect(join_id)} - not found in domain configuration"
    end

    # Extract filter options vs regular options
    {filters, join_opts} = split_filter_options(options, base_join)
    :ok = Selecto.Policy.ensure_parameterized_join_allowed!(selecto, join_id, join_opts)

    # Build parameterized join config
    param_config =
      base_join
      |> Map.put(:parameter, parameter)
      |> Map.put(:base_join, join_id)
      |> Map.put(:param_filters, Map.new(filters))
      |> merge_join_options(join_opts)

    # Update field names to use parameterized prefix
    param_config = update_field_names_for_param(param_config, param_join_id)

    # Add to active joins
    current_joins = Map.get(selecto.set, :active_joins, [])
    updated_joins = Enum.uniq(current_joins ++ [param_join_id])

    current_dynamic = Map.get(selecto.set, :dynamic_joins, %{})
    updated_dynamic = Map.put(current_dynamic, param_join_id, param_config)

    selecto
    |> put_in([Access.key(:set), :active_joins], updated_joins)
    |> put_in([Access.key(:set), :dynamic_joins], updated_dynamic)
    |> register_dynamic_join_fields(param_join_id, param_config)
  end

  @doc """
  Join with another Selecto query as a subquery.

  This creates a join using a separate Selecto query as the right side,
  enabling complex subquery joins.

  ## Parameters

  - `selecto` - The main Selecto struct
  - `join_id` - Identifier for this join
  - `join_selecto` - The Selecto struct to use as subquery
  - `options` - Join configuration

  ## Options

  - `:type` - Join type (:left, :inner, :right, :full). Default: :left
  - `:on` - Join conditions referencing the subquery alias

  ## Examples

      # Create a subquery for aggregated data
      order_totals = Selecto.configure!(order_domain, connection)
      |> Selecto.select(["customer_id", {:as, {:sum, "total"}, "total_spent"}])
      |> Selecto.group_by(["customer_id"])

      # Join to main query
      selecto
      |> Selecto.DynamicJoin.join_subquery(:customer_totals, order_totals,
          on: [%{left: "customer_id", right: "customer_id"}]
        )
      |> Selecto.select(["name", "customer_totals.total_spent"])
  """
  @spec join_subquery(Selecto.t(), atom(), Selecto.t(), keyword()) :: Selecto.t()
  def join_subquery(selecto, join_id, join_selecto, options \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :join_subquery)
    :ok = Names.refuse_source!(selecto, join_id)
    :ok = Selecto.Policy.ensure_subquery_join_allowed!(selecto, join_id, options)
    :ok = Selecto.Tenant.Nested.ensure!(selecto, join_selecto)
    public_options = Selecto.Policy.strip_internal_options(options)
    join_type = Keyword.get(public_options, :type, :left)
    on_conditions = Keyword.get(public_options, :on, [])

    # Generate SQL for the subquery
    {subquery_sql, _aliases, subquery_params} = subquery_sql(join_selecto)

    subquery_root_alias = build_subquery_root_alias(selecto, join_id, join_selecto)
    rewritten_subquery_sql = rewrite_subquery_root_alias(subquery_sql, subquery_root_alias)

    # Build subquery join config
    subquery_config =
      %{
        id: join_id,
        name: to_string(join_id),
        join_type: :subquery,
        subquery: rewritten_subquery_sql,
        subquery_query: join_selecto,
        subquery_params: subquery_params,
        subquery_adapter: join_selecto.adapter,
        subquery_root_alias: subquery_root_alias,
        # What the subquery reads, so an adapter resolves and guards its
        # relations as it does the outer query's (Selecto.Executor.read_queries/1).
        subquery_read: Map.take(join_selecto, [:domain, :config, :set]),
        on: on_conditions,
        type: join_type,
        requires_join: :selecto_root,
        # Extract field info from the subquery's selected aliases
        fields: extract_subquery_fields(join_selecto, join_id)
      }
      |> Selecto.Policy.annotate_origin(options)

    # Add to dynamic joins
    current_joins = Map.get(selecto.set, :active_joins, [])
    updated_joins = Enum.uniq(current_joins ++ [join_id])

    current_dynamic = Map.get(selecto.set, :dynamic_joins, %{})
    updated_dynamic = Map.put(current_dynamic, join_id, subquery_config)

    selecto
    |> put_in([Access.key(:set), :active_joins], updated_joins)
    |> put_in([Access.key(:set), :dynamic_joins], updated_dynamic)
    |> register_dynamic_join_fields(
      join_id,
      subquery_config,
      Selecto.Policy.domain_keys?(options)
    )
  end

  @doc false
  # The SQL of a joined query, whose computed columns carry their names.
  @spec subquery_sql(Selecto.t()) :: {String.t(), list(), list()}
  def subquery_sql(join_selecto) do
    join_selecto = NestedRows.exact_groups(join_selecto)
    names = Enum.map(join_selecto.set.selected, &computed_name/1)
    opts = if Enum.any?(names), do: [projection_names: names], else: []
    Selecto.gen_sql(join_selecto, opts)
  end

  # Private helpers

  defp merge_join_options(join_config, options) do
    Enum.reduce(options, join_config, fn
      {:type, type}, acc ->
        Map.put(acc, :type, type)

      {:source, source}, acc ->
        Map.put(acc, :source, source)

      {:source_kind, source_kind}, acc ->
        Map.put(acc, :source_kind, normalize_source_kind(source_kind))

      {:on, on}, acc ->
        Map.put(acc, :on, on)

      {:owner_key, key}, acc ->
        Map.put(acc, :owner_key, key)

      {:related_key, key}, acc ->
        Map.put(acc, :my_key, key)

      {:fields, fields}, acc ->
        Map.put(acc, :fields, query_fields(fields))

      _, acc ->
        acc
    end)
  end

  defp build_custom_join(selecto, join_id, options) do
    source =
      Keyword.get(options, :source) || raise ArgumentError, "Custom joins require :source option"

    on = Keyword.get(options, :on, [])
    type = Keyword.get(options, :type, :left)
    owner_key = Keyword.get(options, :owner_key, :id)
    related_key = Keyword.get(options, :related_key, "#{join_id}_id")
    fields = Keyword.get(options, :fields, %{})
    source_kind = options |> Keyword.get(:source_kind) |> normalize_source_kind()

    %{
      id: join_id,
      name: to_string(join_id),
      source: source,
      on: on,
      type: type,
      owner_key: owner_key,
      my_key: related_key,
      requires_join: :selecto_root,
      join_type: :custom,
      is_custom: true,
      fields: join_id |> build_field_configs(fields) |> query_fields(),
      filters: %{}
    }
    |> maybe_put_source_kind(source_kind)
    |> maybe_enrich_cte_join(selecto)
  end

  defp validate_cte_source!(selecto, join_id, %{source_kind: :cte, source: source}) do
    case get_cte_spec_by_name(selecto, source) do
      nil ->
        raise ArgumentError,
              "Join '#{join_id}' references CTE source '#{source}' but no such CTE is registered"

      _cte_spec ->
        :ok
    end
  end

  defp validate_cte_source!(_selecto, _join_id, _join_config), do: :ok

  defp maybe_enrich_cte_join(join_config, selecto) do
    source = Map.get(join_config, :source)

    case get_cte_spec_by_name(selecto, source) do
      nil ->
        join_config

      cte_spec ->
        cte_columns = normalize_cte_columns(Map.get(cte_spec, :columns))

        join_config
        |> Map.put(:source_kind, :cte)
        |> Map.put(:cte_name, Map.get(cte_spec, :name))
        |> Map.put(:cte_columns, cte_columns)
        |> maybe_infer_cte_fields(cte_columns)
    end
  end

  defp maybe_infer_cte_fields(join_config, []), do: join_config

  defp maybe_infer_cte_fields(join_config, cte_columns) do
    case Map.get(join_config, :fields) do
      fields when is_map(fields) and map_size(fields) > 0 ->
        join_config

      _ ->
        join_id = Map.fetch!(join_config, :id)

        inferred_fields =
          Enum.into(cte_columns, %{}, fn column ->
            field_key = "#{join_id}.#{column}"

            {field_key,
             %{
               name: column,
               field: column,
               requires_join: join_id,
               type: :any
             }}
          end)

        Map.put(join_config, :fields, inferred_fields)
    end
  end

  # The columns that hold instants in the CTE's query are read here as they are there.
  defp declare_cte_instants(%{cte_columns: [_ | _] = columns} = join_config, selecto) do
    with true <- Instant.zones?(selecto),
         %{} = cte_spec <- get_cte_spec_by_name(selecto, join_config.source),
         [query | _step] <- Selecto.Executor.cte_bodies(cte_spec) do
      declare_instants(join_config, declared_instants(query, columns))
    else
      _other -> join_config
    end
  end

  defp declare_cte_instants(join_config, _selecto), do: join_config

  @doc false
  # The step of a recursive CTE reads the columns as the CTE's first query exports them.
  def declare_recursion(step, cte_name, first, columns) do
    declared = declared_instants(first, columns)

    step
    |> Selecto.joins()
    |> Enum.filter(fn {_id, join} ->
      is_map(join) and is_map(join[:fields]) and to_string(join[:source]) == cte_name
    end)
    |> Enum.reduce(step, fn {id, join}, step ->
      register_dynamic_join_fields(step, id, declare_instants(join, declared))
    end)
  end

  defp declare_instants(join_config, declared) do
    update_in(join_config.fields, fn fields ->
      Map.new(fields, fn {key, field} -> {key, declare_instant(field, declared)} end)
    end)
  end

  defp declared_instants(query, columns) do
    selectors = Selecto.Builder.Sql.output_selectors(query)

    if length(selectors) == length(columns),
      do: Map.new(Enum.zip(columns, Enum.map(selectors, &Instant.declaration(query, &1)))),
      else: %{}
  end

  defp declare_instant(%{type: type} = field, declared)
       when type in [:any, :unknown, :utc_datetime, :utc_datetime_usec] do
    case Map.get(declared, to_string(field[:field])) do
      nil -> field
      instant when type in [:any, :unknown] -> Map.merge(field, instant)
      instant -> Map.merge(Map.delete(instant, :type), field)
    end
  end

  defp declare_instant(field, _declared), do: field

  defp get_cte_spec_by_name(selecto, cte_name) when is_atom(cte_name) do
    get_cte_spec_by_name(selecto, Atom.to_string(cte_name))
  end

  defp get_cte_spec_by_name(selecto, cte_name) when is_binary(cte_name) do
    selecto
    |> Map.get(:set, %{})
    |> Map.get(:ctes, [])
    |> Enum.find_value(fn
      %{} = spec ->
        if Map.get(spec, :name) == cte_name, do: spec

      # A raw CTE ({:raw_cte, sql, params}) whose text names it.
      raw ->
        if cte_name in Selecto.Executor.list_name(raw, Selecto.Executor.dialect(selecto)),
          do: %{name: cte_name, columns: nil}
    end)
  end

  defp get_cte_spec_by_name(_selecto, _cte_name), do: nil

  defp maybe_put_source_kind(join_config, nil), do: join_config

  defp maybe_put_source_kind(join_config, source_kind),
    do: Map.put(join_config, :source_kind, source_kind)

  defp normalize_source_kind(nil), do: nil
  defp normalize_source_kind(:cte), do: :cte
  defp normalize_source_kind(:table), do: :table
  defp normalize_source_kind("cte"), do: :cte
  defp normalize_source_kind("table"), do: :table
  defp normalize_source_kind(other), do: other

  defp normalize_cte_columns(columns) when is_list(columns), do: Enum.map(columns, &to_string/1)
  defp normalize_cte_columns(_columns), do: []

  defp build_field_configs(join_id, fields) do
    Enum.reduce(fields, %{}, fn {field_name, config}, acc ->
      field_key = "#{join_id}.#{field_name}"

      field_config =
        Map.merge(
          %{
            name: to_string(field_name),
            field: to_string(field_name),
            requires_join: join_id,
            type: :string
          },
          config
        )

      Map.put(acc, field_key, field_config)
    end)
  end

  # The query wrote these columns, not the domain's author: a `select` of theirs
  # reads only what the query itself may read.
  defp query_fields(fields) when is_map(fields) do
    Map.new(fields, fn
      {name, %{} = field} -> {name, Map.put(field, :defined_by_query, true)}
      other -> other
    end)
  end

  defp query_fields(fields), do: fields

  # Nor may they name a column that the domain withholds, on a declared join or on a table
  # that the join names itself. The domain's own columns may, unless the query reads them
  # from another table.
  defp refuse_withheld_fields!(selecto, join_id, join, declared) do
    joins = Map.put(Map.get(selecto.config, :joins, %{}), join_id, join)
    moved? = Map.has_key?(declared, :source) and declared.source != Map.get(join, :source)

    for {name, %{} = field} <- Map.get(join, :fields, %{}),
        moved? or Map.get(field, :defined_by_query) == true,
        parent = Map.get(field, :requires_join) || :selecto_root,
        column <- columns_read(field, name),
        {owner, column} = key_owner(to_string(column), parent, {join_id, join}, %{}),
        key_withheld?(selecto, joins, owner, column) do
      raise ArgumentError,
            "Field #{inspect(to_string(name))} of join #{inspect(join_id)} " <>
              "names a column that the domain withholds; " <> @way_out
    end

    :ok
  end

  # The columns that a field reads by name. A `select` checks the declared fields that it
  # reads by itself, but not a column that it names on a table of the query's own.
  defp columns_read(%{select: select}, _name) when is_binary(select),
    do: if(Provenance.name?(select), do: [select], else: [])

  defp columns_read(%{select: select}, _name) when not is_nil(select), do: refs(select)
  defp columns_read(field, name), do: [Map.get(field, :field) || Map.get(field, :name) || name]

  defp refs({:ref, name}) when is_binary(name) or is_atom(name), do: [name]
  defp refs(%_{}), do: []
  defp refs(term) when is_map(term), do: term |> Map.values() |> refs()
  defp refs(term) when is_tuple(term), do: term |> Tuple.to_list() |> refs()
  defp refs([head | tail]), do: refs(head) ++ refs(tail)
  defp refs(_term), do: []

  defp withheld_column?(withheld, owner, column) do
    columns =
      if owner == :selecto_root, do: withheld.columns, else: Map.get(withheld.joins, owner, %{})

    Enum.any?(columns, fn {_id, conf} ->
      Map.get(conf, :requires_join, :selecto_root) in [owner, nil] and
        String.downcase(to_string(Map.get(conf, :field) || Map.get(conf, :name))) == column
    end)
  end

  # Nor may they join on a column that the domain withholds. The keys and conditions that
  # the domain itself declares may name one, and so may SQL that the host wrote.
  defp refuse_withheld_keys!(selecto, join_id, join, declared) do
    joins = Map.get(selecto.config, :joins, %{})

    for {owner, name} <- query_keys(join_id, join, declared),
        key_withheld?(selecto, joins, owner, name) do
      OnPaths.invalid!(
        join_id,
        "#{inspect(to_string(name))} is a column that the domain withholds; " <> @way_out
      )
    end

    :ok
  end

  # What the query, not the domain, names for this join, as `{join, column}`.
  defp query_keys(join_id, join, declared) do
    same? = &(Map.get(declared, &1) == Map.get(join, &1))
    parent = Map.get(join, :requires_join) || :selecto_root
    own = {join_id, join}

    case Map.get(join, :on) do
      on when on in [nil, []] ->
        if(same?.(:owner_key), do: [], else: [{parent, Map.get(join, :owner_key)}]) ++
          if(same?.(:my_key) and same?.(:source), do: [], else: [{own, Map.get(join, :my_key)}])

      on when is_list(on) ->
        if same?.(:on) and same?.(:source) do
          []
        else
          for %{} = condition <- on,
              {side, owner} <- [left: parent, right: own],
              name = Map.get(condition, side),
              Provenance.name?(name),
              do: key_owner(to_string(name), owner, own, Map.get(join, :on_paths, %{}))
        end

      _other ->
        []
    end
  end

  defp key_owner(name, owner, {join_id, _join} = own, paths) do
    case {paths[name], String.split(name, ".", parts: 2)} do
      {{_join, _field} = named, _parts} -> named
      {nil, ["selecto_root", field]} -> {:selecto_root, field}
      {nil, [join, field]} -> {if(join == to_string(join_id), do: own, else: join), field}
      {nil, [_field]} -> {owner, name}
    end
  end

  defp key_withheld?(_selecto, _joins, _owner, nil), do: false

  defp key_withheld?(selecto, joins, owner, name) do
    column = name |> to_string() |> String.trim("\"") |> String.downcase()
    withheld = Map.get(selecto.config, :withheld)

    {id, join} =
      case owner do
        {id, join} -> {id, join}
        id -> Enum.find(joins, {id, %{}}, fn {other, _} -> to_string(other) == to_string(id) end)
      end

    # A custom join only names its table. So does an association's whose table the query changed.
    declared = Map.get(join, :base_join, id)
    table = if Map.get(join, :source_kind) != :cte, do: Map.get(join, :source)
    known = join |> Map.get(:relation, %{}) |> Map.get(:source_table)

    (is_map(withheld) and withheld_column?(withheld, declared, column)) or
      (table != known and SharedTables.withholds?(selecto.domain, table, column))
  end

  defp split_filter_options(options, join_config) do
    filter_names =
      join_config
      |> Map.get(:filters, %{})
      |> Map.keys()
      |> MapSet.new(&to_string/1)

    Enum.split_with(options, fn {key, _value} -> MapSet.member?(filter_names, to_string(key)) end)
  end

  defp update_field_names_for_param(config, param_join_id) do
    updated_fields =
      config.fields
      |> Enum.map(fn {_key, field_config} ->
        dot_key = "#{param_join_id}.#{field_config.field}"
        updated_config = Map.put(field_config, :requires_join, param_join_id)
        {dot_key, updated_config}
      end)
      |> Enum.into(%{})

    Map.put(config, :fields, updated_fields)
  end

  defp extract_subquery_fields(join_selecto, join_id) do
    # Extract selected fields from the subquery to make them available
    selected =
      for selector <- join_selecto.set.selected,
          field <- subquery_output_fields(selector),
          do: {field, Instant.declaration(join_selecto, selector)}

    windows =
      for %{alias: name} when not is_nil(name) <- Map.get(join_selecto.set, :window_functions, []),
          do: {to_string(name), %{}}

    for {field, declaration} <- selected ++ windows, into: %{} do
      column = %{name: field, field: field, requires_join: join_id, type: :unknown}
      {"#{join_id}.#{field}", Map.merge(column, declaration)}
    end
  end

  # The name of a computed column. A plain field keeps its own, and raw SQL
  # carries its own `AS`.
  defp computed_name({:field, _expression, opts} = selector) when is_list(opts),
    do: if(name = opts[:as], do: computed_name(put_elem(selector, 2, name)))

  defp computed_name({tag, expression, name})
       when tag in [:field, :as] and is_tuple(expression) and
              (is_binary(name) or (is_atom(name) and not is_nil(name))) do
    case expression do
      {raw, _sql} when raw in [:raw_sql, :raw] -> nil
      {:field, inner} when is_binary(inner) or is_atom(inner) -> nil
      _computed -> to_string(name)
    end
  end

  defp computed_name({:window, call, opts}) when is_tuple(call) and is_list(opts),
    do: if(name = opts[:as], do: to_string(name))

  defp computed_name(_selector), do: nil

  # A plain field keeps its own name in the subquery's SQL: register that, so a
  # reference to the alias fails as an unknown field instead of reaching the
  # database.
  defp subquery_output_fields({:as, selector, name}),
    do: subquery_output_fields({:field, selector, name})

  defp subquery_output_fields({:field, {:field, selector}, _alias})
       when is_binary(selector) or is_atom(selector),
       do: [subquery_output_field_name(selector)]

  defp subquery_output_fields({:field, selector, _alias})
       when is_binary(selector) or is_atom(selector),
       do: [subquery_output_field_name(selector)]

  defp subquery_output_fields({:field, _selector, alias_name})
       when is_binary(alias_name) or (is_atom(alias_name) and not is_nil(alias_name)),
       do: [to_string(alias_name)]

  defp subquery_output_fields({:field, _selector, opts}) when is_list(opts) do
    case Keyword.get(opts, :as) do
      nil -> []
      alias_name -> [to_string(alias_name)]
    end
  end

  defp subquery_output_fields({:field, selector}) do
    selector
    |> subquery_output_field_name()
    |> List.wrap()
  end

  defp subquery_output_fields({:row, _fields, alias_name}) do
    [to_string(alias_name)]
  end

  defp subquery_output_fields({_function, _args, opts}) when is_list(opts) do
    case Keyword.get(opts, :as) do
      nil -> []
      alias_name -> [to_string(alias_name)]
    end
  end

  defp subquery_output_fields(field) when is_binary(field) or is_atom(field) do
    [subquery_output_field_name(field)]
  end

  defp subquery_output_fields(_field), do: []

  defp subquery_output_field_name({:field, _selector, alias_name}) do
    to_string(alias_name)
  end

  defp subquery_output_field_name({:field, selector}) do
    subquery_output_field_name(selector)
  end

  defp subquery_output_field_name(field) when is_binary(field) or is_atom(field) do
    field
    |> to_string()
    |> String.split(".")
    |> List.last()
  end

  defp register_dynamic_join_fields(selecto, join_id, join_config, domain_keys? \\ false) do
    joins = Map.get(selecto.config, :joins, %{})
    declared = Map.get(joins, Map.get(join_config, :base_join, join_id), %{})
    join_config = OnPaths.resolve!(join_config, joins, selecto.domain)
    unless domain_keys?, do: refuse_withheld_keys!(selecto, join_id, join_config, declared)

    # Add the join's fields to the selecto config columns
    new_fields = Map.get(join_config, :fields, %{})
    :ok = refuse_withheld_fields!(selecto, join_id, join_config, declared)

    current_columns = Map.get(selecto.config, :columns, %{})
    updated_columns = Map.merge(current_columns, new_fields)

    # Also register the join in config.joins for SQL builder
    updated_joins = Map.put(joins, join_id, join_config)

    selecto
    |> put_in([Access.key(:config), :columns], updated_columns)
    |> put_in([Access.key(:config), :joins], updated_joins)
  end

  defp build_subquery_root_alias(selecto, join_id, join_selecto) do
    table_segment =
      join_selecto
      |> Selecto.source_table()
      |> normalize_alias_segment("source")

    join_segment = normalize_alias_segment(join_id, "join")
    base_alias = "subq_root_#{table_segment}_#{join_segment}"

    used_aliases =
      selecto
      |> existing_subquery_root_aliases(join_id)
      |> MapSet.new()

    ensure_unique_alias(base_alias, used_aliases)
  end

  defp existing_subquery_root_aliases(selecto, current_join_id) do
    selecto
    |> Map.get(:set, %{})
    |> Map.get(:dynamic_joins, %{})
    |> Enum.reject(fn {join_id, _config} -> join_id == current_join_id end)
    |> Enum.map(fn {_join_id, config} -> Map.get(config, :subquery_root_alias) end)
    |> Enum.filter(&is_binary/1)
  end

  defp ensure_unique_alias(base_alias, used_aliases) do
    if MapSet.member?(used_aliases, base_alias) do
      Stream.iterate(2, &(&1 + 1))
      |> Enum.find_value(fn suffix ->
        alias_name = "#{base_alias}_#{suffix}"

        if MapSet.member?(used_aliases, alias_name) do
          nil
        else
          alias_name
        end
      end)
    else
      base_alias
    end
  end

  defp normalize_alias_segment(value, fallback) do
    normalized =
      value
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "_")
      |> String.trim("_")

    if normalized == "", do: fallback, else: normalized
  end

  defp rewrite_subquery_root_alias(subquery_sql, alias_name) when is_binary(subquery_sql) do
    Regex.replace(~r/\bselecto_root\b/u, subquery_sql, alias_name)
  end
end
