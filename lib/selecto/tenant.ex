defmodule Selecto.Tenant do
  @moduledoc """
  Multi-tenant helpers for Selecto query state.

  This module provides a lightweight tenant context contract for read-path
  queries. Tenant scope is enforced by appending tenant constraints to the
  query's required filter bucket (`set.required_filters`).

  An attached trusted tenant (`with_tenant/2` with a `:tenant_id`) limits every
  read, whether or not `apply_tenant_scope/2` was called: the SQL builder binds
  `tenant_field = tenant_id` onto the root, intersected with any required
  tenant conjunct (one that excludes it is `:tenant_scope_mismatch`); other
  filters are ANDed with it. It binds only the root's DECLARED tenant_field: a
  root without one, or a context naming another column, is refused with
  `:missing_tenant_scope`. `query_filters/2` carries the binding into
  query-scoped writes. Tenant relations joined across an untenanted hop of a
  scoped read are paired with the root's tenant column (by name in a
  two-column domain), or with a retarget origin's admitted values.

  An attached `prefix` is PostgreSQL read routing metadata: physical relations
  are schema-qualified, local CTE/VALUES names remain local. It must be an ASCII
  SQL identifier. Conflicting execution or declared schemas refuse. Unsupported
  adapters, retargets and host SQL fragments refuse. Declared table functions
  must name exactly this schema, which is quoted to preserve case. Scalar functions
  retain their declared SQL names, qualified or unqualified. The host owns what a
  scalar function body reads.
  Portable writes carrying prefix routing refuse `unsupported_feature`, including
  prefixes inside write tenant maps (a deliberate divergence: Perl ignores these
  map keys). Perl refuses any attached read context on writes; Elixir retains its
  existing governed row-tenant writes with an attached `tenant_id` context.
  Query-enforced writes
  refuse `query_source_mismatch`. Use an independently governed declared-schema
  domain for schema-scoped writes. A prefix never grants write authority.

  `tenant_boundary/2` is the tenant boundary that public surfaces (the API
  query and write handlers, canned pages and co-domain lookups) require on a
  domain that declares `source.tenant_field`; `tenant_conjunct?/2` is its
  positive-tenant-conjunct rule.
  """

  alias Selecto.Domain.SharedTables

  @default_tenant_field "tenant_id"
  @default_namespace "tenant"
  @max_decimal_exponent 1_000

  @typep column_conditions :: {[[term()]], [Selecto.Types.filter()]}

  @type tenant_context :: %{
          optional(:tenant_id) => term(),
          optional(:tenant_mode) => atom() | String.t(),
          optional(:tenant_field) => atom() | String.t(),
          optional(:prefix) => String.t(),
          optional(:namespace) => String.t(),
          optional(:required) => boolean(),
          optional(:required_filters) => [Selecto.Types.filter()]
        }

  @doc """
  Bind a scalar trusted tenant from the domain's declared field, or attach a
  structured prefix/advanced context while preserving existing obligations. A domain
  with `writes.scope.shared` has no such field: its tenant is that of `tenant_id`
  columns in nested rows. For another column give `%{tenant_id: id, tenant_field: field}`.
  A domain of shared tables only takes a tenant too. Its reads are the same with it as
  without. The tenant is refused where the domain names a table that it does not
  describe, declares a tenant or a scope key anywhere, or has a field called like the
  tenant column, for only the domain can say whose rows those are.
  """
  @spec with_tenant(
          Selecto.Types.t(),
          tenant_context() | keyword() | String.t() | integer() | Decimal.t() | atom() | nil
        ) ::
          Selecto.Types.t()
  def with_tenant(selecto, %Decimal{} = tenant_id), do: with_tenant(selecto, identity!(tenant_id))

  def with_tenant(_selecto, empty) when empty in [[], %{}], do: raise(empty_context())

  def with_tenant(selecto, tenant_id) when is_binary(tenant_id) or is_number(tenant_id) do
    if is_binary(tenant_id) and String.trim(tenant_id) == "",
      do: raise(ArgumentError, "tenant identity must be nonblank")

    cond do
      field = domain_tenant_field(selecto) ->
        bind_tenant(selecto, field, tenant_id)

      # The table has no tenant column. Its engine still has a tenant, for the
      # children of a write and for the database context.
      shared_table?(selecto.domain) or shared_tables_only?(selecto, @default_tenant_field) ->
        with_tenant(selecto, %{tenant_id: tenant_id})

      true ->
        raise(ArgumentError, "with_tenant requires source.tenant_field")
    end
  end

  def with_tenant(selecto, tenant_context) do
    context = normalize_domain_context(selecto, tenant_context)
    stored = tenant(selecto)
    ensure_context_compatible!(stored, context, :tenant)
    ensure_context_filters_agree!(selecto, context)
    selecto = attach_context(selecto, merge_contexts(stored, context))

    # Required filters the trusted context carries bound the query at once,
    # with or without a tenant_id; they are never left unapplied.
    (context || %{})
    |> Map.get(:required_filters, [])
    |> List.wrap()
    |> Enum.reduce(selecto, &require_tenant_filter(&2, &1))
  end

  defp bind_tenant(selecto, field, tenant_id) do
    context = normalize_context(%{tenant_id: tenant_id, tenant_field: field, required: true})
    stored = tenant(selecto)

    context =
      if stored,
        do: Map.put(context, :namespace, Map.get(stored, :namespace, @default_namespace)),
        else: context

    ensure_context_compatible!(stored, context, :tenant)

    if Enum.any?(
         required_tenant_values(Selecto.required_filters(selecto), field),
         fn values -> not Enum.any?(values, &(&1 === tenant_id)) end
       ),
       do: raise(ArgumentError, "tenant identity conflicts with required predicates")

    selecto
    |> attach_context(merge_contexts(stored, context))
    |> apply_tenant_scope()
  end

  # A trusted context whose tenant_id its own required filters exclude on the
  # tenant field is a typed tenant mismatch, refused when it is attached.
  defp ensure_context_filters_agree!(selecto, context) when is_map(context) do
    tenant_id = Map.get(context, :tenant_id)
    field = Map.get(context, :tenant_field) || domain_tenant_field(selecto)

    if defined_scalar?(tenant_id) and not is_nil(field) and
         Enum.any?(
           required_tenant_values(
             List.wrap(Map.get(context, :required_filters)),
             to_string(field)
           ),
           fn values -> not Enum.any?(values, &(to_string(&1) == to_string(tenant_id))) end
         ) do
      raise Selecto.PolicyViolation,
        type: :tenant_scope_mismatch,
        message: "the trusted tenant conflicts with the context's required filters"
    end

    :ok
  end

  defp ensure_context_filters_agree!(_selecto, _context), do: :ok

  defp normalize_domain_context(selecto, context) when is_map(context) do
    if Map.has_key?(context, :tenant_field) or Map.has_key?(context, "tenant_field"),
      do: normalize_context(context),
      else:
        normalize_context(
          Map.put(context, :tenant_field, domain_tenant_field(selecto) || @default_tenant_field)
        )
  end

  defp normalize_domain_context(selecto, context) when is_list(context) do
    ensure_unique_keyword_keys!(context)
    normalize_domain_context(selecto, Map.new(context))
  end

  defp normalize_domain_context(_selecto, context), do: normalize_context(context)

  defp attach_context(selecto, context) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_tenant)
    %{selecto | tenant: context}
  end

  defp required_tenant_values(filters, field) do
    Enum.flat_map(filters, fn
      {:and, nested} when is_list(nested) ->
        required_tenant_values(nested, field)

      {key, value} when is_atom(key) or is_binary(key) ->
        if key not in [:or, :not] and normalize_field(key) == field,
          do: tenant_value_set(value),
          else: []

      {key, op, value} when op in [:eq, :=, "=", :in, "in"] ->
        if normalize_field(key) == field, do: tenant_value_set(value), else: []

      _ ->
        []
    end)
  end

  defp tenant_value_set({op, value}) when op in [:eq, :=, "=", :in, "in"],
    do: tenant_value_set(value)

  defp tenant_value_set(values) when is_list(values), do: [values]

  defp tenant_value_set(value) when is_binary(value) or is_number(value) or is_nil(value),
    do: [[value]]

  defp tenant_value_set(_), do: []

  @doc """
  Read the tenant context from a Selecto query.
  """
  @spec tenant(Selecto.Types.t()) :: tenant_context() | nil
  def tenant(%{tenant: tenant_context}), do: tenant_context
  def tenant(_), do: nil

  @doc """
  Apply tenant scope to a query's required filter bucket.

  Options:

  - `:tenant` - explicit tenant context override
  - `:tenant_id` - explicit tenant id override
  - `:tenant_field` - explicit tenant field override
  - `:required_filters` - additional required filters
  """
  @spec apply_tenant_scope(Selecto.Types.t(), keyword()) :: Selecto.Types.t()
  def apply_tenant_scope(selecto, opts \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :apply_tenant_scope)
    ensure_unique_keyword_keys!(opts)

    stored_context = normalize_context(tenant(selecto))

    tenant_context =
      case Keyword.fetch(opts, :tenant) do
        {:ok, override} ->
          normalized_override = normalize_context(override)
          ensure_context_compatible!(stored_context, normalized_override, :tenant)
          merge_contexts(stored_context, normalized_override)

        :error ->
          if is_nil(stored_context) and Keyword.has_key?(opts, :tenant_id) do
            normalize_context(%{
              tenant_id: Keyword.fetch!(opts, :tenant_id),
              tenant_field: Keyword.get(opts, :tenant_field, @default_tenant_field)
            })
          else
            stored_context
          end
      end

    case tenant_context do
      nil ->
        selecto

      normalized_context ->
        selecto = %{selecto | tenant: normalized_context}

        additional_required =
          List.wrap(Map.get(normalized_context, :required_filters, [])) ++
            List.wrap(Keyword.get(opts, :required_filters, []))

        selecto =
          Enum.reduce(additional_required, selecto, fn filter, acc ->
            require_tenant_filter(acc, filter)
          end)

        context_field = Map.get(normalized_context, :tenant_field, @default_tenant_field)
        tenant_field = Keyword.get(opts, :tenant_field, context_field) |> normalize_field()
        ensure_override_match!(:tenant_field, context_field, tenant_field)

        context_id = Map.get(normalized_context, :tenant_id)
        tenant_id = opts |> Keyword.get(:tenant_id, context_id) |> identity!()
        ensure_override_match!(:tenant_id, context_id, tenant_id)

        if is_nil(tenant_id) or shared_tables_only?(selecto, tenant_field) do
          selecto
        else
          filter = {tenant_field, tenant_id}
          introduced? = filter not in Selecto.required_filters(selecto)
          selecto = append_required_filter(selecto, filter)

          if introduced? do
            generated = Map.get(selecto.set, :engine_tenant_filters, [])

            %{
              selecto
              | set:
                  Map.put(
                    selecto.set,
                    :engine_tenant_filters,
                    uniq_filters(generated ++ [filter])
                  )
            }
          else
            selecto
          end
        end
    end
  end

  @doc """
  Append a required filter to the query set.
  """
  @spec require_tenant_filter(Selecto.Types.t(), Selecto.Types.filter()) :: Selecto.Types.t()
  def require_tenant_filter(selecto, filter) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :require_tenant_filter)
    # An explicit host call is independent authority, even if the same
    # predicate was previously materialized by apply_tenant_scope/2.
    set = Map.get(selecto, :set, %{})

    set =
      if Map.has_key?(set, :engine_tenant_filters),
        do:
          Map.update!(
            set,
            :engine_tenant_filters,
            &Enum.reject(&1, fn generated -> generated === filter end)
          ),
        else: set

    %{selecto | set: set} |> record_limits([filter]) |> append_required_filter(filter)
  end

  defp append_required_filter(selecto, filter) do
    set = Map.get(selecto, :set, %{})
    current = Map.get(set, :required_filters, [])
    updated = uniq_filters(current ++ [filter])
    %{selecto | set: Map.put(set, :required_filters, updated)}
  end

  @doc """
  Append a required tenant filter from field + value.
  """
  @spec require_tenant_filter(Selecto.Types.t(), atom() | String.t(), term()) :: Selecto.Types.t()
  def require_tenant_filter(selecto, tenant_field, tenant_id) do
    require_tenant_filter(selecto, {normalize_field(tenant_field), tenant_id})
  end

  @doc false
  # A domain's `tenant_required` / `require_tenant`: a boolean, or 0/1 (a
  # number or a "0"/"1" string), as every runtime reads it.
  @spec requirement_value(term()) :: {:ok, boolean()} | :error
  def requirement_value(value) when is_boolean(value), do: {:ok, value}
  def requirement_value(value) when value in [0, "0"], do: {:ok, false}
  def requirement_value(value) when value in [1, "1"], do: {:ok, true}
  def requirement_value(_value), do: :error

  @doc false
  # The domain's requirement: `tenant_required`, else its alias.
  @spec domain_requirement(map()) :: {:ok, boolean()} | :error
  def domain_requirement(domain) do
    with :error <- requirement_value(map_get(domain, :tenant_required)),
         do: requirement_value(map_get(domain, :require_tenant))
  end

  @doc """
  Return whether tenant scope is required for this query.

  Precedence:

  1. `opts[:require_tenant]`
  2. tenant context `:required` / `:require_tenant`
  3. domain `:tenant_required` / `:require_tenant`
  4. inferred true for `tenant_mode` in shared-column/shared-rls/schema modes

  A domain of format 3 whose rows are a tenant's always requires one, whatever the
  options and the context say.
  """
  @spec tenant_required?(Selecto.Types.t(), keyword()) :: boolean()
  def tenant_required?(selecto, opts \\ []) do
    context = tenant(selecto) || %{}
    domain = Map.get(selecto, :domain, %{})
    domain_required = domain_requirement(domain)

    cond do
      always_required?(selecto) ->
        true

      is_boolean(Keyword.get(opts, :require_tenant)) ->
        Keyword.get(opts, :require_tenant)

      is_boolean(map_get(context, :required)) ->
        map_get(context, :required)

      is_boolean(map_get(context, :require_tenant)) ->
        map_get(context, :require_tenant)

      match?({:ok, _}, domain_required) ->
        elem(domain_required, 1)

      true ->
        tenant_mode_requires_scope?(map_get(context, :tenant_mode))
    end
  end

  # A document of format 3 says whose rows a table holds, and nothing lifts that.
  defp always_required?(%{domain: domain}) when is_map(domain),
    do: map_get(domain, :schema_version) == 3 and domain_requirement(domain) == {:ok, true}

  defp always_required?(_selecto), do: false

  @doc """
  Validate tenant scope requirements for read and derivation paths.

  Returns `:ok` when tenant scope is optional or present. Returns structured
  validation error when tenant scope is required but missing.
  """
  @spec validate_scope(Selecto.Types.t(), keyword()) :: :ok | {:error, Selecto.Error.t()}
  def validate_scope(selecto, opts \\ [])

  def validate_scope(%{tenant: nil, domain: domain, set: set} = selecto, [])
      when is_map(domain) and is_map(set) do
    if Map.get(domain, :required_filters, []) == [] and
         Map.get(set, :required_filters, []) == [] and
         domain_requirement(domain) != {:ok, true} do
      :ok
    else
      do_validate_scope(selecto, [])
    end
  end

  def validate_scope(selecto, opts), do: do_validate_scope(selecto, opts)

  defp do_validate_scope(selecto, opts) do
    tenant_context = tenant(selecto) || %{}

    case tenant_scope_status(selecto, opts) do
      :valid ->
        :ok

      {:invalid, reason, details} ->
        {:error,
         Selecto.Error.validation_error(
           "Tenant scope is #{reason}",
           Map.merge(
             %{
               tenant_mode: map_get(tenant_context, :tenant_mode),
               tenant_field: tenant_field(selecto, opts),
               tenant_id: map_get(tenant_context, :tenant_id),
               prefix: map_get(tenant_context, :prefix)
             },
             details
           )
         )}
    end
  end

  @doc """
  Raise when tenant scope is required and missing.
  """
  @spec ensure_scope!(Selecto.Types.t(), keyword()) :: :ok
  def ensure_scope!(selecto, opts \\ []) do
    case validate_scope(selecto, opts) do
      :ok -> :ok
      {:error, error} -> raise Selecto.Error.normalize(error)
    end
  end

  @doc """
  Return the tenant field that a domain's root declares as `source.tenant_field`, or `nil`.

  Accepts a Selecto query or a domain map. The field is returned as a string.
  """
  @spec domain_tenant_field(Selecto.Types.t() | map()) :: String.t() | nil
  def domain_tenant_field(%Selecto{domain: domain}), do: domain_tenant_field(domain)

  def domain_tenant_field(domain) when is_map(domain) do
    field = domain |> lenient_get(:source) |> lenient_get(:tenant_field)
    if field, do: normalize_field(field)
  end

  def domain_tenant_field(_domain), do: nil

  @doc false
  # The query's tenant conditions re-expressed on `target_field` of a relation
  # the query reads outside its own joins: a retarget target or a query member.
  #
  # Conjuncts carry by value: in a one-column domain from the root tenant
  # field, in a two-column domain only from the same-named column. A retargeted
  # query whose origin is scoped carries the origin's admitted values of that
  # column as a subquery. `:unscoped` when the query has no scope at all; `:error`
  # when it is scoped (or has required filters) but its scope cannot be carried
  # onto `target_field`.
  @spec carry_conditions(Selecto.Types.t(), atom() | String.t()) ::
          {:ok, [Selecto.Types.filter()]} | :unscoped | :error
  def carry_conditions(selecto, target_field) do
    :ok = Selecto.Tenant.Nested.ensure_unlimited!(selecto)
    target_field = normalize_field(target_field)
    required = scope_filters(selecto)

    carried =
      case source_tenant_column(selecto, target_field) do
        nil -> []
        column -> Enum.flat_map(required, &carry_conjunct(&1, column, target_field))
      end

    origin = retarget_origin(selecto)

    cond do
      carried != [] ->
        {:ok, carried}

      origin != nil and scoped?(origin) ->
        case Selecto.Retarget.origin_column_query(selecto, target_field) do
          {:ok, query} -> {:ok, [{target_field, {:subquery, :in, query}}]}
          :error -> :error
        end

      scoped?(selecto) ->
        :error

      required == [] ->
        :unscoped

      true ->
        :error
    end
  end

  @doc false
  # The root column whose values a relation's `target_field` takes: the root
  # tenant field in a one-column domain, the same-named tenant column the root
  # declares in a two-column domain, otherwise nil.
  @spec source_tenant_column(Selecto.Types.t(), atom() | String.t()) :: String.t() | nil
  def source_tenant_column(selecto, target_field) do
    target_field = normalize_field(target_field)
    root_field = domain_tenant_field(selecto)
    columns = domain_tenant_columns(selecto)

    cond do
      is_nil(root_field) -> nil
      length(columns) < 2 -> root_field
      target_field in columns and root_declares?(selecto, target_field) -> target_field
      true -> nil
    end
  end

  @doc false
  # Whether a read is tenant scoped: its root declares tenant_field and the
  # trusted engine tenant or a required positive tenant conjunct bounds one of
  # the domain's tenant columns, or it is a retarget of a scoped origin.
  @spec scoped?(Selecto.Types.t()) :: boolean()
  def scoped?(selecto) do
    root_scoped?(selecto) or
      case retarget_origin(selecto) do
        nil -> false
        origin -> scoped?(origin)
      end
  end

  @doc false
  # Whether the query's own root filters bound a tenant column.
  @spec root_scoped?(Selecto.Types.t()) :: boolean()
  def root_scoped?(selecto) do
    filters = scope_filters(selecto)

    not is_nil(domain_tenant_field(selecto)) and
      Enum.any?(domain_tenant_columns(selecto), &tenant_conjunct?(filters, &1))
  end

  @doc false
  # The filters that limit a query to a tenant. `:host` ones are required, bound
  # by the engine or recorded as host scope; `:all` adds the ordinary ones.
  @spec conditions(Selecto.Types.t(), :host | :all) :: [Selecto.Types.filter()]
  def conditions(selecto, :all), do: scope_filters(selecto)

  def conditions(selecto, :host) do
    host = Map.get(Map.get(selecto, :set) || %{}, :host_filtered)
    Selecto.Query.required_filters(selecto) ++ engine_filters(selecto) ++ List.wrap(host)
  end

  @doc false
  # What `filters` say about `column`: the value set of each positive conjunct,
  # and every other condition that mentions the column.
  @spec column_conditions([Selecto.Types.filter()], String.t()) :: column_conditions()
  def column_conditions(filters, column) do
    mentions = filters |> conjuncts() |> Enum.filter(&mentions_column?(&1, [column]))
    {positive, rest} = Enum.split_with(mentions, &conjunct?(&1, column))
    {Enum.flat_map(positive, &conjunct_value_sets(&1, column)), rest}
  end

  @doc false
  # The same for the host's conditions on tenant columns of joined relations, if
  # any of the query's `conditions` reads a joined relation at all.
  @spec joined_conditions(Selecto.Types.t(), [Selecto.Types.filter()]) ::
          [{String.t(), column_conditions()}]
  def joined_conditions(selecto, conditions) do
    if joined_filter?(conditions) do
      filters = selecto |> conditions(:host) |> conjuncts() |> Enum.filter(&joined_filter?/1)

      for column <- schema_tenant_fields(selecto),
          mentions = Enum.filter(filters, &mentions_joined?(&1, column)),
          mentions != [] do
        {positive, rest} = Enum.split_with(mentions, &joined_conjunct?/1)
        {column, {Enum.flat_map(positive, &conjunct_value_sets(&1, field_of(&1))), rest}}
      end
    else
      []
    end
  end

  defp conjuncts(filters) do
    Enum.flat_map(filters, fn
      {:and, nested} when is_list(nested) -> conjuncts(nested)
      filter -> [filter]
    end)
  end

  defp joined_filter?({:related_exists, _path, _condition}), do: true
  defp joined_filter?(term) when is_binary(term), do: String.contains?(term, ".")
  defp joined_filter?(term) when is_tuple(term), do: term |> Tuple.to_list() |> joined_filter?()
  defp joined_filter?(terms) when is_list(terms), do: Enum.any?(terms, &joined_filter?/1)
  defp joined_filter?(_term), do: false

  defp mentions_joined?({:related_exists, _path, condition}, column),
    do: mentions_column?(condition, [column]) or mentions_joined?(condition, column)

  defp mentions_joined?(term, column) when is_binary(term),
    do: String.ends_with?(term, "." <> column)

  defp mentions_joined?(term, column) when is_tuple(term),
    do: term |> Tuple.to_list() |> mentions_joined?(column)

  defp mentions_joined?(terms, column) when is_list(terms),
    do: Enum.any?(terms, &mentions_joined?(&1, column))

  defp mentions_joined?(_term, _column), do: false

  defp joined_conjunct?({field, _value} = filter) when is_binary(field),
    do: conjunct?(filter, field)

  defp joined_conjunct?(_filter), do: false

  defp field_of({field, _value}), do: field

  defp schema_tenant_fields(selecto) do
    schemas = selecto |> Selecto.domain() |> lenient_get(:schemas)

    for {_name, schema} <- schemas || %{},
        field = lenient_get(schema, :tenant_field),
        uniq: true,
        do: normalize_field(field)
  end

  @doc false
  # The column an attached tenant names.
  @spec context_field(Selecto.Types.t()) :: String.t()
  def context_field(selecto), do: tenant_field(selecto, [])

  @doc false
  # The names that a tenant's column may have for the query.
  @spec guarded_fields(Selecto.Types.t()) :: [String.t()]
  def guarded_fields(selecto), do: Enum.uniq([@default_tenant_field, context_field(selecto)])

  @doc false
  # The tenant id attached to the query, whether or not its root can bind it.
  @spec attached_tenant_id(Selecto.Types.t()) :: term() | nil
  def attached_tenant_id(selecto) do
    tenant_id = Map.get(tenant(selecto) || %{}, :tenant_id)
    if defined_scalar?(tenant_id), do: tenant_id
  end

  @doc false
  # The filters a host required of a query whose root declares no tenant field,
  # before or after it was retargeted. Such a query reads shared tables only.
  @spec tenant_limits(Selecto.Types.t()) :: [Selecto.Types.filter()]
  def tenant_limits(%Selecto{tenant_limits: own} = selecto) do
    case retarget_origin(selecto) do
      nil -> Enum.sort(own)
      origin -> Enum.sort(uniq_filters(own ++ tenant_limits(origin)))
    end
  end

  # The filters that scope a read: required, engine-bound and host-applied
  # filters, the same set tenant_boundary/2 accepts as a host scope. A request filter only ever adds binding.
  defp scope_filters(selecto) do
    set = Map.get(selecto, :set) || %{}

    uniq_filters(
      Selecto.Query.required_filters(selecto) ++
        engine_filters(selecto) ++ List.wrap(Map.get(set, :filtered, []))
    )
  end

  @doc false
  # Whether an unscoped read's filters nonetheless read a tenant column (for
  # example `tenant_id IN (7, 8)` under OR, NOT 9, or `< 9`): such a scope
  # cannot be carried across a shared hop and is refused rather than read
  # unbounded.
  @spec unprovable_scope?(Selecto.Types.t()) :: boolean()
  def unprovable_scope?(selecto) do
    columns = domain_tenant_columns(selecto)

    columns != [] and not scoped?(selecto) and
      Enum.any?(scope_filters(selecto), &mentions_column?(&1, columns))
  end

  defp mentions_column?({key, value}, columns) when is_atom(key) or is_binary(key) do
    (key not in [:and, :or, :not] and normalize_field(key) in columns) or
      mentions_column?(value, columns)
  end

  defp mentions_column?(term, columns) when is_tuple(term),
    do: term |> Tuple.to_list() |> mentions_column?(columns)

  defp mentions_column?(terms, columns) when is_list(terms),
    do:
      Enum.any?(terms, fn
        term when is_binary(term) -> term in columns
        term -> mentions_column?(term, columns)
      end)

  defp mentions_column?(_term, _columns), do: false

  @doc false
  def retarget_origin(%{set: %{retarget_state: %{origin: %Selecto{} = origin}}}), do: origin
  def retarget_origin(_selecto), do: nil

  defp root_declares?(selecto, field) do
    selecto
    |> Selecto.domain()
    |> lenient_get(:source)
    |> declares?(field)
  end

  defp declares?(source, field) do
    source
    |> lenient_get(:fields)
    |> List.wrap()
    |> Enum.any?(&(normalize_field(&1) == field))
  end

  @doc false
  # The domain's tenant columns: `source.tenant_field` and, when it differs,
  # the write scope tenant field (a two-column root). A retargeted domain keeps
  # its origin's columns under `:tenant_columns`.
  @spec domain_tenant_columns(Selecto.Types.t() | map()) :: [String.t()]
  def domain_tenant_columns(%Selecto{domain: domain}), do: domain_tenant_columns(domain)

  def domain_tenant_columns(domain) when is_map(domain) do
    case lenient_get(domain, :tenant_columns) do
      columns when is_list(columns) and columns != [] ->
        Enum.map(columns, &normalize_field/1)

      _ ->
        case domain_tenant_field(domain) do
          nil ->
            []

          field ->
            case domain_write_tenant_field(domain) do
              nil -> [field]
              ^field -> [field]
              write_field -> [field, write_field]
            end
        end
    end
  end

  def domain_tenant_columns(_domain), do: []

  @doc false
  # The tenant columns of a two-column domain that the host or the engine limits the
  # query on, and that `relation` stores beside its own tenant field: its rows are held
  # to them all the same. A column that is not limited stays free. A relation without a
  # tenant field is shared, and one whose own key has the name of a tenant column has no
  # tenant in it.
  @spec held_columns(Selecto.Types.t(), map() | nil) :: [String.t()]
  def held_columns(_selecto, nil), do: []

  def held_columns(selecto, relation) do
    query =
      case Map.get(Map.get(selecto, :set) || %{}, :related_row_tenant_scope) do
        {origin, _alias} -> origin
        _ -> selecto
      end

    with [tenant, scope] <- domain_tenant_columns(query),
         [field | _] = own when not is_nil(field) <-
           Enum.map([:tenant_field, :primary_key], &normalize_name(relation, &1)) do
      # Any filter on the tenant counts, only the host's on the second column.
      for {column, kind} <- [{tenant, :all}, {scope, :host}],
          column not in own,
          declares?(relation, column),
          Enum.any?(all_conditions(query, kind), &mentions_column?(&1, [column])),
          do: column
    else
      _one -> []
    end
  end

  defp normalize_name(relation, key) do
    case lenient_get(relation, key) do
      nil -> nil
      name -> normalize_field(name)
    end
  end

  # Those of a retargeted query are its origin's too.
  defp all_conditions(selecto, kind) do
    case retarget_origin(selecto) do
      nil -> conditions(selecto, kind)
      origin -> conditions(selecto, kind) ++ all_conditions(origin, kind)
    end
  end

  @doc false
  # The tenant column of a two-column domain, where the query is limited on it and
  # `relation` has it too but declares the domain's other one as its tenant field.
  @spec left_out_column(Selecto.Types.t(), map()) :: String.t() | nil
  def left_out_column(selecto, relation) do
    with [tenant, scope] <- domain_tenant_columns(selecto),
         ^scope <- domain_tenant_field(%{source: relation}),
         true <- Enum.any?(relation[:fields] || [], &(normalize_field(&1) == tenant)),
         [_ | _] <- Enum.filter(scope_filters(selecto), &mentions_column?(&1, [tenant])) do
      tenant
    else
      _none -> nil
    end
  end

  @doc false
  # Whether the domain declares no tenant column, on its root or elsewhere.
  @spec tenantless?(Selecto.Types.t()) :: boolean()
  def tenantless?(%{domain: domain} = selecto) do
    is_nil(domain_tenant_field(domain)) and is_nil(domain_write_tenant_field(domain)) and
      schema_tenant_fields(selecto) == []
  end

  @doc false
  # The engine tenant bound onto the root of every read: the
  # attached trusted tenant on the root's DECLARED tenant_field, when the
  # tenant context names that field. Anything else is unbindable and refused.
  @spec engine_filters(Selecto.Types.t()) :: [Selecto.Types.filter()]
  def engine_filters(%{tenant: nil}), do: []

  def engine_filters(selecto) do
    context = tenant(selecto) || %{}
    tenant_id = Map.get(context, :tenant_id)
    declared = domain_tenant_field(selecto)

    if defined_scalar?(tenant_id) and not is_nil(declared) and
         tenant_field(selecto, []) == declared,
       do: [{declared, tenant_id}],
       else: []
  end

  @doc false
  # A trusted tenant the root cannot bind: no declared tenant_field (a shared
  # root), or a context naming another column.
  @spec unbindable_tenant?(Selecto.Types.t()) :: boolean()
  def unbindable_tenant?(selecto) do
    tenant_without_column?(selecto) and
      not shared_tables_only?(selecto, tenant_field(selecto, []))
  end

  # What a read of shared tables may leave out, a write may not: only the mark
  # `writes.scope.shared` says that a tenant writes for all of them.
  defp unbindable_tenant?(selecto, :write),
    do: tenant_without_column?(selecto) and not shared_table?(selecto.domain)

  defp unbindable_tenant?(selecto, _access), do: unbindable_tenant?(selecto)

  defp tenant_without_column?(selecto) do
    context = tenant(selecto) || %{}

    defined_scalar?(Map.get(context, :tenant_id)) and engine_filters(selecto) == [] and
      not Selecto.RelatedRowFilter.shared_root_bound?(selecto)
  end

  @doc false
  # Whether a tenant has nothing to limit: every table that the domain, or the one it was
  # retargeted from, can reach is described there and shared by all tenants. A table with a
  # field called as the tenant's column may be a tenant's that does not say so. What the
  # host added by the name of a table or as SQL has to be known as well.
  @spec shared_tables_only?(Selecto.Types.t(), String.t()) :: boolean()
  def shared_tables_only?(selecto, field) do
    origin = retarget_origin(selecto)

    tenantless?(selecto) and
      SharedTables.only?(Selecto.domain(selecto), Enum.uniq([@default_tenant_field, field])) and
      known_additions?(selecto) and
      (is_nil(origin) or shared_tables_only?(origin, field))
  end

  @doc false
  # Whether everything that the query can read is described by its domain, or is a query
  # that is held to the tenant by itself (Selecto.Tenant.Nested).
  @spec described?(Selecto.Types.t()) :: boolean()
  def described?(selecto) do
    origin = retarget_origin(selecto)

    SharedTables.described?(Selecto.domain(selecto)) and known_additions?(selecto) and
      (is_nil(origin) or described?(origin))
  end

  defp known_additions?(selecto) do
    set = Map.get(selecto, :set) || %{}
    ctes = List.wrap(set[:ctes])

    Enum.all?(ctes, &is_map/1) and
      Enum.all?(set[:dynamic_joins] || %{}, &known_join?(&1, selecto, ctes)) and
      Enum.all?(List.wrap(set[:lateral_joins]), &known_lateral?/1)
  end

  defp known_join?({_id, %{join_type: :subquery}}, _selecto, _ctes), do: true

  defp known_join?({_id, %{source: source} = join}, selecto, ctes) do
    Enum.any?(ctes, &(to_string(Map.get(&1, :name)) == to_string(source))) or
      SharedTables.describes?(Selecto.domain(selecto), source, join[:is_custom] == true)
  end

  defp known_join?(_join, _selecto, _ctes), do: false

  # A function may read any table. The others take a value of the row apart.
  defp known_lateral?(%{table_function: {kind, _name, _args}})
       when kind in [:function, :udf_table],
       do: false

  defp known_lateral?(_lateral), do: true

  defp shared_table?(domain), do: Selecto.Domain.WriteScope.shared(domain) == {:ok, true}

  defp carry_conjunct({:and, filters}, root_field, target_field) when is_list(filters),
    do: Enum.flat_map(filters, &carry_conjunct(&1, root_field, target_field))

  defp carry_conjunct({field, value}, root_field, target_field)
       when is_binary(field) or is_atom(field) do
    if to_string(field) == root_field and carried_value?(value),
      do: [{target_field, value}],
      else: []
  end

  defp carry_conjunct(_filter, _root_field, _target_field), do: []

  defp carried_value?(value) when is_binary(value) or is_number(value), do: true
  defp carried_value?({:in, values}) when is_list(values) and values != [], do: true

  defp carried_value?({operator, value}) when operator in [:eq, :=, "="],
    do: is_binary(value) or is_number(value)

  defp carried_value?(values) when is_list(values) and values != [],
    do: Enum.all?(values, &(is_binary(&1) or is_number(&1)))

  defp carried_value?(_value), do: false

  @doc """
  Return whether `filters` hold a positive tenant conjunct on `tenant_field`.

  A positive tenant conjunct is an equality of the tenant field to a defined
  scalar (a string, number or boolean), or a nonempty IN list of defined
  scalars, either at the top level of the filter list or beneath `:and`.
  Conditions beneath `:or` or `:not`, `nil` values, references, subqueries and
  any other operator never count. A list of filters is read as a conjunction,
  as Selecto applies required and query filters.

  This is the query-enforced-write tenant rule, and it is the second way to
  satisfy `tenant_boundary/2`.
  """
  @spec tenant_conjunct?(Selecto.Types.filter() | [Selecto.Types.filter()], atom() | String.t()) ::
          boolean()
  def tenant_conjunct?(filters, tenant_field) when is_list(filters),
    do: Enum.any?(filters, &conjunct?(&1, normalize_field(tenant_field)))

  def tenant_conjunct?(filter, tenant_field),
    do: conjunct?(filter, normalize_field(tenant_field))

  @doc """
  Check the tenant boundary a public surface requires on a domain whose root has a
  tenant column (`domain_tenant_field/1`; certification specification 2.19.0).

  Public surfaces are the API query and write handlers, canned pages and
  co-domain lookups. Direct `Selecto.execute/2` reads are not public surfaces
  and remain available for trusted reads that span tenants.

  A surface has a boundary when either holds:

    1. The query carries a trusted tenant attached with `with_tenant/2` whose
       tenant field is the domain's tenant field. For writes the executor binds
       the tenant to that declared field, with or without `writes.scope.tenant`
       (on a two-column domain the scope column is not bound to it). For reads the caller ANDs the tenant into the read, as
       `require_read_boundary/2` does.
    2. The trusted host scope holds a positive tenant conjunct (see
       `tenant_conjunct?/2`). The trusted host scope is the domain and query
       required filters, the filters the host applied before handing the query
       to the surface, and any `:scope` the surface itself accepts. Request
       input never contributes to it, so call this before applying any.

  Options:

    * `:access` - `:read` (default) or `:write`.
    * `:scope` - a filter or list of filters the surface accepts from the host,
      such as a co-domain lookup scope.

  A trusted tenant attached to a read whose root cannot carry its tenant field
  (a shared root with no such field) is refused with `:missing_tenant_scope`
  rather than read unbounded or failed later as an unknown field. A domain in which no
  table has a tenant column has nothing to limit, and is read as without a tenant.

  Returns `{:ok, :not_required}` for a write where only `writes.scope.tenant` names the
  column and neither holds: the write itself then asks for its tenant.

  Returns `{:ok, :not_required}` when the root has no tenant column, except for
  a write to a table that all tenants share (`writes.scope.shared`) by an engine with a
  tenant: the tenant then bounds the children and references of the write. Returns
  `{:ok, {:tenant, tenant_id}}` when the trusted tenant bounds the surface,
  `{:ok, :host_scope}` when a tenant conjunct does, and otherwise an error whose
  `details.code` is `:missing_tenant_scope`.
  """
  @spec tenant_boundary(Selecto.Types.t(), keyword()) ::
          {:ok, :not_required | :host_scope | {:tenant, term()}} | {:error, Selecto.Error.t()}
  def tenant_boundary(selecto, opts \\ []) do
    access = Keyword.get(opts, :access, :read)

    unless access in [:read, :write],
      do: raise(ArgumentError, "tenant boundary access must be :read or :write")

    case domain_tenant_field(selecto) do
      nil ->
        tenant_id = attached_tenant_id(selecto)

        cond do
          access == :read and unbindable_tenant?(selecto) ->
            {:error, unbindable_tenant_error(selecto)}

          access == :write and not is_nil(tenant_id) and shared_table?(selecto.domain) ->
            {:ok, {:tenant, tenant_id}}

          true ->
            {:ok, :not_required}
        end

      field ->
        tenant_id = trusted_tenant(selecto, field)

        cond do
          # A trusted tenant on the declared tenant_field bounds reads and
          # writes alike; the write executor binds it.
          not is_nil(tenant_id) ->
            {:ok, {:tenant, tenant_id}}

          tenant_conjunct?(trusted_host_scope(selecto, opts), field) ->
            {:ok, :host_scope}

          true ->
            {:error,
             Selecto.Error.validation_error("Trusted tenant scope is required", %{
               code: :missing_tenant_scope,
               tenant_field: field
             })}
        end
    end
  end

  @doc """
  Require the read tenant boundary of `tenant_boundary/2` and AND a trusted
  tenant into the query's required filters when the tenant is the boundary.

  Returns the query to execute or the `:missing_tenant_scope` error. Accepts the
  same `:scope` option.

  A root that all tenants share is accepted without a tenant. The query then reads
  shared relations only: where it reaches one with a `tenant_field`, it is refused with
  `:missing_tenant_scope` when it is compiled, or before its first statement
  (`rehearse_read/3`). The domain's `required_filters` can name the tenant of a joined
  relation instead, such as `{"orders.tenant_id", 7}`. A query that did not pass here,
  the host's own, reads everything as before.

  Such a read also has the time limit of public reads, where the adapter or the host sets
  one (`:public_read_timeout` of `Selecto.configure/3`).
  """
  @spec require_read_boundary(Selecto.Types.t(), keyword()) ::
          {:ok, Selecto.Types.t()} | {:error, Selecto.Error.t()}
  def require_read_boundary(selecto, opts \\ []) do
    case tenant_boundary(selecto, Keyword.put(opts, :access, :read)) do
      {:ok, {:tenant, _tenant_id}} -> {:ok, selecto |> public_read() |> apply_tenant_scope()}
      {:ok, :not_required} -> {:ok, selecto |> shared_only() |> public_read()}
      {:ok, _boundary} -> {:ok, public_read(selecto)}
      {:error, _error} = error -> error
    end
  end

  defp public_read(%Selecto{} = selecto), do: mark_host_scope(%{selecto | public_read: true})
  defp public_read(source), do: mark_host_scope(source)

  # The root is shared and no tenant is known, so the read may reach shared
  # relations only. Which ones it reaches is known when it is compiled
  # (Selecto.Tenant.Nested.ensure_reach!/4).
  defp shared_only(%{shared_only: false} = selecto),
    do: %{selecto | shared_only: is_nil(attached_tenant_id(selecto))}

  defp shared_only(selecto), do: selecto

  @rehearsal {__MODULE__, :rehearsal}

  @doc """
  Runs a public read once without a database, to refuse it before its first statement.

  `require_read_boundary/2` accepts a shared root without a tenant, and the read is then
  refused where it reaches a relation that belongs to a tenant. A route that samples a
  clock first, or that sends several statements, calls this before them:

      with {:ok, query} <- Selecto.Tenant.require_read_boundary(engine),
           :ok <- Selecto.Tenant.rehearse_read(query, opts, read) do
        Selecto.ReadClock.with_read(query, opts, read)
      end

  `read` gets a query whose statements are compiled, not sent, and answered with no rows.
  What it returns or raises is dropped, except for the `:missing_tenant_scope` refusal.
  Without `read` the query itself is compiled. Any query other than such a shared root
  is not rehearsed: the answer is `:ok` at once.
  """
  @spec rehearse_read(Selecto.Types.t(), keyword(), (Selecto.Types.t() -> term())) ::
          :ok | {:error, Selecto.Error.t()}
  def rehearse_read(selecto, opts \\ [], read \\ &Selecto.to_sql/1) when is_function(read, 1) do
    if shared_only?(selecto) and not rehearsal?(selecto) do
      around = Process.put(@rehearsal, :ok)

      try do
        with {:ok, preview} <- Selecto.ReadClock.preview_stream(selecto, opts),
             do: read.(%{preview | shared_only: :rehearsal})

        Process.get(@rehearsal)
      rescue
        _error -> Process.get(@rehearsal)
      catch
        _kind, _reason -> Process.get(@rehearsal)
      after
        if around, do: Process.put(@rehearsal, around), else: Process.delete(@rehearsal)
      end
    else
      :ok
    end
  end

  @doc false
  # Keeps the first refusal of a rehearsal: the read may turn it into its own answer.
  def record_refusal(error) do
    if Process.get(@rehearsal) == :ok, do: Process.put(@rehearsal, {:error, error})
    :ok
  end

  @doc false
  def rehearsed(selecto, answer) do
    _ = Selecto.to_sql(selecto)
    answer
  end

  @doc false
  def rehearsal?(%{shared_only: :rehearsal}), do: true

  def rehearsal?(selecto) do
    case retarget_origin(selecto) do
      nil -> false
      origin -> rehearsal?(origin)
    end
  end

  @doc false
  # Whether the query, or the one it was retargeted from, may read shared relations only.
  @spec shared_only?(Selecto.Types.t()) :: boolean()
  def shared_only?(%{shared_only: mark}) when mark in [true, :rehearsal], do: true

  def shared_only?(selecto) do
    case retarget_origin(selecto) do
      nil -> false
      origin -> shared_only?(origin)
    end
  end

  # The boundary is accepted on the host's query before any request input is
  # applied (EngineHandler, generated APIs, co-domain lookups), so every filter
  # the query holds now is host scope: a host that scopes with
  # `Selecto.filter([{"org_key", "t1"}])` on a tenantless domain, or pins a
  # site, installed it. Recording them lets an exact-compare adapter (MySQL,
  # MariaDB) compare those fields exactly
  # (Selecto.Builder.ExactCompare.host_names/1); filters applied afterwards
  # (request filters) stay the caller's.
  @doc """
  Record every filter `selecto` holds now as host scope, so an exact-compare
  adapter (MySQL, MariaDB) compares their fields exactly. Call it on a
  host-assigned query before any user or request filters are applied
  (`require_read_boundary/2` does this when it accepts the boundary).
  """
  @spec mark_host_scope(Selecto.Types.t()) :: Selecto.Types.t()
  def mark_host_scope(selecto) do
    set = Map.get(selecto, :set) || %{}
    record_host_filters(selecto, List.wrap(Map.get(set, :filtered, [])))
  end

  @doc """
  Limit `selecto` by filters of the host, not of the caller.

  They filter as `Selecto.filter/2` does, and are recorded as the host's. A read
  compares their fields exactly also on MySQL and MariaDB, whose collations may
  ignore case, and a query that limits a write holds the written rows to them:

      engine
      |> Selecto.Tenant.host_filter({"region_id", {:in, user.region_ids}})
      |> Selecto.filter(request_filters)

  Use it for what the person may reach. See `docs/tenant_scope.md` for where such a
  limit counts in reads and writes.
  """
  @spec host_filter(Selecto.Types.t(), Selecto.Types.filter() | [Selecto.Types.filter()]) ::
          Selecto.Types.t()
  def host_filter(selecto, filters) do
    filters = List.wrap(filters)
    recorded = Selecto.PathAliases.Names.filters(selecto, Selecto.Expr.normalize(filters))
    selecto |> Selecto.filter(filters) |> record_host_filters(recorded)
  end

  defp record_host_filters(selecto, []), do: selecto

  defp record_host_filters(selecto, filters) do
    set = Map.get(selecto, :set) || %{}
    host = uniq_filters(List.wrap(Map.get(set, :host_filtered, [])) ++ filters)

    # Filters the domain declares itself say nothing about the host's tenant.
    declared = Map.get(selecto.domain, :required_filters) || []

    selecto
    |> Map.put(:set, Map.put(set, :host_filtered, host))
    |> record_limits(filters -- declared)
  end

  # A root that declares no tenant field cannot say what the host's filters
  # bind, so they are recorded for tenant_limits/1.
  defp record_limits(selecto, filters) do
    if is_nil(domain_tenant_field(selecto)),
      do: %{selecto | tenant_limits: uniq_filters(selecto.tenant_limits ++ filters)},
      else: selecto
  end

  @doc """
  Merge execution options with tenant-derived defaults.

  If no `:prefix` option is provided explicitly and tenant context includes a
  `:prefix`, the prefix is injected into execution opts.
  """
  @spec merge_execution_opts(Selecto.Types.t(), keyword()) :: keyword()
  def merge_execution_opts(selecto, opts \\ [])

  def merge_execution_opts(%{tenant: nil}, []), do: []

  def merge_execution_opts(selecto, opts) do
    ensure_unique_keyword_keys!(opts)

    case Selecto.Tenant.Prefix.execution(selecto, opts) do
      :ok ->
        case Selecto.Tenant.Prefix.attached(selecto) do
          nil -> opts
          prefix -> Keyword.put(opts, :prefix, prefix)
        end

      {:error, error} ->
        raise error
    end
  end

  @doc false
  @spec set_operation_scope(Selecto.Types.t()) :: term()
  def set_operation_scope(selecto) do
    context = tenant(selecto) || %{}
    field = tenant_field(selecto, [])
    filter_values = required_filter_scope_values(selecto, field) |> Enum.uniq() |> Enum.sort()
    prefix = map_get(context, :prefix)
    attached_tenant_id = map_get(context, :tenant_id)

    row_scope = %{
      attached_id: attached_tenant_id,
      field: field,
      filter_values: filter_values
    }

    row_scope =
      if is_nil(attached_tenant_id) and filter_values == [], do: nil, else: row_scope

    prefix_scope = if present_string?(prefix), do: prefix, else: nil

    case {prefix_scope, row_scope, tenant_required?(selecto)} do
      {nil, nil, true} ->
        :required_but_unscoped

      {nil, nil, false} ->
        :unscoped

      {scope_prefix, scope_row, _required?} ->
        {:tenant_scope, %{prefix: scope_prefix, row: scope_row}}
    end
  end

  @doc """
  Normalize tenant context input into a map with atom keys.
  """
  @spec normalize_context(
          tenant_context()
          | keyword()
          | String.t()
          | integer()
          | Decimal.t()
          | atom()
          | nil
        ) :: tenant_context() | nil
  def normalize_context(nil), do: nil
  def normalize_context(empty) when empty in [[], %{}], do: raise(empty_context())

  def normalize_context(tenant_id)
      when not is_map(tenant_id) and not is_list(tenant_id)
      when is_struct(tenant_id, Decimal) do
    %{
      tenant_id: identity!(tenant_id),
      tenant_field: @default_tenant_field,
      namespace: @default_namespace,
      required_filters: []
    }
  end

  def normalize_context(tenant_context) when is_list(tenant_context) do
    ensure_unique_keyword_keys!(tenant_context)

    tenant_context
    |> Enum.into(%{})
    |> normalize_context()
  end

  def normalize_context(tenant_context) when is_map(tenant_context) do
    ensure_identity!(tenant_context)
    ensure_unambiguous_aliases!(tenant_context)

    case Selecto.Tenant.Prefix.identifier(map_get(tenant_context, :prefix)) do
      :ok -> :ok
      {:error, error} -> raise error
    end

    tenant_id = map_get(tenant_context, :tenant_id)
    tenant_id = if is_nil(tenant_id), do: map_get(tenant_context, :id), else: tenant_id

    tenant_field =
      tenant_context
      |> map_get(:tenant_field)
      |> normalize_field()

    %{
      tenant_id: identity!(tenant_id),
      tenant_mode: map_get(tenant_context, :tenant_mode),
      tenant_field: tenant_field,
      prefix: map_get(tenant_context, :prefix),
      namespace: map_get(tenant_context, :namespace) || @default_namespace,
      required:
        case map_get(tenant_context, :required) do
          nil -> map_get(tenant_context, :require_tenant)
          value -> value
        end,
      required_filters: List.wrap(map_get(tenant_context, :required_filters) || [])
    }
  end

  @doc false
  # A tenant id as it is compared and bound: nonblank text or an integer. An atom is
  # its text, a `Decimal` its integer or, with a fraction, its text. Anything else
  # raises, a float as well: a tenant that can't be compared exactly would limit
  # nothing, or not what was meant.
  @spec identity!(term()) :: String.t() | integer() | nil
  def identity!(id) when is_nil(id) or is_integer(id), do: id

  def identity!(id) when is_binary(id) do
    if String.trim(id) == "", do: raise(invalid_identity(id)), else: id
  end

  def identity!(id) when is_atom(id) and not is_boolean(id), do: identity!(Atom.to_string(id))

  def identity!(%Decimal{coef: coef, exp: exp} = id)
      when is_integer(coef) and abs(exp) <= @max_decimal_exponent do
    if Decimal.integer?(id),
      do: Decimal.to_integer(id),
      else: Decimal.to_string(id, :normal)
  end

  def identity!(id), do: raise(invalid_identity(id))

  @doc false
  # A struct that holds no tenant, such as a date, is a mistake and not a context
  # without a tenant.
  @spec ensure_identity!(map()) :: :ok
  def ensure_identity!(context) do
    if is_struct(context) and not Enum.any?([:tenant_id, :id, :prefix], &is_map_key(context, &1)),
      do: raise(invalid_identity(context)),
      else: :ok
  end

  defp invalid_identity(id) do
    Selecto.Error.validation_error(
      "a tenant id must be nonblank text, an integer, a Decimal or an atom other than true and false",
      %{code: :invalid_tenant_scope, tenant_id: inspect(id, limit: 5, printable_limit: 50)}
    )
  end

  @doc false
  # An empty list or map names no tenant; nil is the way to say none.
  def empty_context do
    Selecto.Error.validation_error(
      "an empty tenant context names no tenant; give nil for none",
      %{code: :invalid_tenant_scope}
    )
  end

  defp map_get(map, key) when is_map(map) and is_atom(key) do
    case {Map.fetch(map, key), Map.fetch(map, Atom.to_string(key))} do
      {{:ok, value}, :error} ->
        value

      {:error, {:ok, value}} ->
        value

      {{:ok, value}, {:ok, value}} ->
        value

      {{:ok, left}, {:ok, right}} ->
        raise ArgumentError,
              "conflicting tenant context aliases #{inspect(key)} and #{inspect(Atom.to_string(key))}: " <>
                "#{inspect(left)} != #{inspect(right)}"

      {:error, :error} ->
        nil
    end
  end

  @context_keys [
    :tenant_id,
    :id,
    :tenant_mode,
    :tenant_field,
    :prefix,
    :namespace,
    :required,
    :require_tenant,
    :required_filters
  ]

  defp ensure_unambiguous_aliases!(context) do
    Enum.each(@context_keys, &map_get(context, &1))

    ensure_alias_match!(context, :tenant_id, :id)
    ensure_alias_match!(context, :required, :require_tenant)
    :ok
  end

  defp ensure_alias_match!(context, left_key, right_key) do
    left = map_get(context, left_key)
    right = map_get(context, right_key)

    if not is_nil(left) and not is_nil(right) and left != right do
      raise ArgumentError,
            "conflicting tenant context keys #{inspect(left_key)} and #{inspect(right_key)}: " <>
              "#{inspect(left)} != #{inspect(right)}"
    end
  end

  defp ensure_unique_keyword_keys!(opts) when is_list(opts) do
    duplicates =
      opts
      |> Keyword.keys()
      |> Enum.frequencies()
      |> Enum.filter(fn {_key, count} -> count > 1 end)
      |> Enum.map(&elem(&1, 0))

    if duplicates != [] do
      raise ArgumentError, "duplicate tenant option keys: #{inspect(Enum.sort(duplicates))}"
    end
  end

  defp ensure_context_compatible!(nil, _override, _source), do: :ok
  defp ensure_context_compatible!(_stored, nil, _source), do: :ok

  defp ensure_context_compatible!(stored, override, source) do
    for key <- [:tenant_id, :tenant_field, :prefix],
        left = Map.get(stored, key),
        right = Map.get(override, key),
        not is_nil(left) and not is_nil(right) and left !== right do
      raise ArgumentError,
            "#{source} override conflicts with attached tenant context for #{key}: " <>
              "#{inspect(left)} != #{inspect(right)}"
    end

    :ok
  end

  defp merge_contexts(nil, override), do: override
  defp merge_contexts(stored, nil), do: stored

  defp merge_contexts(stored, override) do
    merged =
      stored
      |> Map.merge(override, fn _key, stored_value, override_value ->
        if is_nil(override_value), do: stored_value, else: override_value
      end)
      |> Map.put(
        :required,
        Map.get(stored, :required) == true or Map.get(override, :required) == true
      )
      |> Map.put(
        :required_filters,
        uniq_filters(
          List.wrap(Map.get(stored, :required_filters)) ++
            List.wrap(Map.get(override, :required_filters))
        )
      )

    Map.put_new(merged, :namespace, @default_namespace)
  end

  defp ensure_override_match!(_key, nil, _override), do: :ok
  defp ensure_override_match!(_key, current, current), do: :ok

  defp ensure_override_match!(key, current, override) do
    raise ArgumentError,
          "#{key} override conflicts with attached tenant context: " <>
            "#{inspect(current)} != #{inspect(override)}"
  end

  defp normalize_field(nil), do: @default_tenant_field
  defp normalize_field(field) when is_atom(field), do: Atom.to_string(field)
  defp normalize_field(field) when is_binary(field), do: field
  defp normalize_field(field), do: to_string(field)

  defp tenant_mode_requires_scope?(mode) do
    normalized = mode |> to_string() |> String.downcase()
    normalized in ["shared_column", "shared_rls", "schema"]
  end

  defp tenant_scope_status(selecto, opts) do
    tenant_context = tenant(selecto) || %{}
    field = tenant_field(selecto, opts)
    required_values = required_filter_scope_values(selecto, field)
    has_prefix = map_get(tenant_context, :prefix) |> present_string?()
    tenant_id = map_get(tenant_context, :tenant_id)

    cond do
      not is_nil(tenant_id) and unbindable_tenant?(selecto, opts[:access]) ->
        {:invalid, "not bindable to the query root", %{code: :missing_tenant_scope}}

      has_prefix and is_nil(tenant_id) and required_values == [] ->
        :valid

      not is_nil(tenant_id) ->
        engine_status(selecto, field, tenant_id, required_values)

      required_values == [] and tenant_required?(selecto, opts) ->
        {:invalid, "required but missing", %{code: :tenant_scope_missing}}

      required_values == [] ->
        :valid

      always_required?(selecto) and not host_gave_tenant?(selecto) ->
        {:invalid, "required but missing", %{code: :tenant_scope_missing}}

      length(Enum.uniq(required_values)) > 1 ->
        {:invalid, "ambiguous", %{code: :tenant_scope_ambiguous, filter_values: required_values}}

      true ->
        :valid
    end
  end

  # Whether the host required a value of the domain's own tenant column. A condition such as
  # "not empty" or "not tenant 8" names no tenant, and what the domain itself requires of the
  # column comes from its author, who knows no caller.
  defp host_gave_tenant?(selecto) do
    set = Map.get(selecto, :set) || %{}
    own = Map.get(selecto.domain, :required_filters, [])
    field = domain_tenant_field(selecto)

    field != nil and
      set
      |> Map.get(:required_filters, [])
      |> Enum.reject(&(&1 in own))
      |> Enum.any?(&conjunct?(&1, field))
  end

  # A trusted tenant is bound onto the root of every read. A
  # required tenant conjunct that excludes it is a mismatch; one that admits it
  # is intersected. Ordinary filters (host or request) are ANDed with the
  # binding in SQL, so a disagreeing one simply matches no rows.
  defp engine_status(selecto, field, tenant_id, required_values) do
    scalars = Enum.filter(required_values, &defined_scalar?/1)

    excluding =
      selecto
      |> tenant_conjunct_value_sets(field)
      |> Enum.find(&(tenant_id not in &1))

    cond do
      length(Enum.uniq(scalars)) > 1 ->
        {:invalid, "ambiguous", %{code: :tenant_scope_ambiguous, filter_values: required_values}}

      excluding != nil ->
        {:invalid, "mismatched",
         %{
           code: :tenant_scope_mismatch,
           expected_tenant_id: tenant_id,
           filter_value: if(length(excluding) == 1, do: hd(excluding), else: excluding)
         }}

      true ->
        :valid
    end
  end

  # The admitted value set of each positive required conjunct on `field`.
  defp tenant_conjunct_value_sets(selecto, field) do
    selecto
    |> Selecto.Query.required_filters()
    |> Enum.flat_map(&conjunct_value_sets(&1, field))
  end

  defp conjunct_value_sets({:and, filters}, field) when is_list(filters),
    do: Enum.flat_map(filters, &conjunct_value_sets(&1, field))

  defp conjunct_value_sets({filter_field, value}, field)
       when is_atom(filter_field) or is_binary(filter_field) do
    if normalize_field(filter_field) == field and positive_tenant_value?(value),
      do: [conjunct_values(value)],
      else: []
  end

  defp conjunct_value_sets(_filter, _field), do: []

  defp conjunct_values({:in, values}), do: values
  defp conjunct_values({_operator, value}), do: [value]
  defp conjunct_values(values) when is_list(values), do: values
  defp conjunct_values(value), do: [value]

  defp tenant_field(selecto, opts) do
    tenant_context = tenant(selecto) || %{}

    opts
    |> Keyword.get(
      :tenant_field,
      map_get(tenant_context, :tenant_field) || domain_tenant_field(selecto) ||
        @default_tenant_field
    )
    |> normalize_field()
  end

  defp required_filter_scope_values(selecto, tenant_field) do
    set_required =
      selecto
      |> Map.get(:set, %{})
      |> Map.get(:required_filters, [])

    domain_required =
      selecto
      |> Map.get(:domain, %{})
      |> Map.get(:required_filters, [])

    (set_required ++ domain_required)
    |> Enum.flat_map(fn
      {field, value} when not is_nil(value) ->
        if normalize_field(field) == tenant_field, do: [value], else: []

      _ ->
        []
    end)
  end

  defp present_string?(value) when is_binary(value), do: byte_size(value) > 0
  defp present_string?(_), do: false

  # Boolean composition is matched before the field clauses, so an `:or` or
  # `:not` branch can never read as a field named "or" or "not".
  defp conjunct?({:and, filters}, field) when is_list(filters),
    do: Enum.any?(filters, &conjunct?(&1, field))

  defp conjunct?({operator, _filters}, _field) when operator in [:or, :not], do: false

  defp conjunct?({filter_field, value}, field)
       when is_atom(filter_field) or is_binary(filter_field),
       do: normalize_field(filter_field) == field and positive_tenant_value?(value)

  defp conjunct?(_filter, _field), do: false

  defp positive_tenant_value?({:in, values}) when is_list(values), do: defined_scalars?(values)

  defp positive_tenant_value?({operator, value}) when operator in [:eq, :=, "="],
    do: defined_scalar?(value)

  defp positive_tenant_value?(values) when is_list(values), do: defined_scalars?(values)
  defp positive_tenant_value?(value), do: defined_scalar?(value)

  defp defined_scalars?(values), do: values != [] and Enum.all?(values, &defined_scalar?/1)

  defp defined_scalar?(value), do: is_binary(value) or is_number(value) or is_boolean(value)

  defp unbindable_tenant_error(selecto) do
    Selecto.Error.validation_error("Trusted tenant scope is required", %{
      code: :missing_tenant_scope,
      tenant_field: tenant_field(selecto, []),
      reason: :tenant_field_not_on_root
    })
  end

  defp trusted_tenant(selecto, field) do
    context = tenant(selecto) || %{}
    tenant_id = Map.get(context, :tenant_id)

    if defined_scalar?(tenant_id) and normalize_field(Map.get(context, :tenant_field)) == field,
      do: tenant_id
  end

  defp domain_write_tenant_field(domain) do
    tenant = domain |> lenient_get(:writes) |> lenient_get(:scope) |> lenient_get(:tenant)

    case lenient_get(tenant, :field) || lenient_get(tenant, :tenant_field) do
      nil -> nil
      field -> normalize_field(field)
    end
  end

  defp trusted_host_scope(selecto, opts) do
    Selecto.Query.required_filters(selecto) ++
      Map.get(selecto.set, :filtered, []) ++ List.wrap(Keyword.get(opts, :scope))
  end

  defp lenient_get(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp lenient_get(_map, _key), do: nil

  defp uniq_filters(filters) do
    Enum.reduce(filters, [], fn filter, acc ->
      if filter in acc do
        acc
      else
        acc ++ [filter]
      end
    end)
  end
end
