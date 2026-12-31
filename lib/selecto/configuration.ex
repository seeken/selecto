defmodule Selecto.Configuration do
  @moduledoc """
  Low-level domain configuration and initialization used by `Selecto`.

  Application code should use `Selecto.configure/3` for tagged results or
  `Selecto.configure!/3` for raising construction. This implementation module
  returns a raw `%Selecto{}` and raises during validation or initialization;
  it does not provide the facade's public error normalization.

  This module handles domain validation, connection pooling, and adapter
  initialization for the public configuration facade.
  """

  alias Selecto.Builder.GeneratedName
  alias Selecto.Builder.Provenance
  alias Selecto.DB.Adapter
  alias Selecto.Domain.Check.TenantPaths
  alias Selecto.Domain.Contract
  alias Selecto.Domain.Relations
  alias Selecto.Domain.SharedTables
  alias Selecto.Domain.Shorthand.Computed
  alias Selecto.Domain.TableFilters
  alias Selecto.Domain.V3
  alias Selecto.Runtime.Connections
  alias Selecto.Runtime.Context
  alias Selecto.Schema.Column
  alias Selecto.Schema.Join

  @doc """
  Build a raw Selecto structure for the public configuration facade.

  This lower-level entrypoint raises on validation and initialization failures.
  Application code should use `Selecto.configure/3` or `Selecto.configure!/3`
  instead; those functions define the public tagged-result and raising contracts.

  ## Parameters

  - `domain` - Domain configuration map (see domain configuration docs)
  - `connection_input` - Adapter-specific connection options, an Ecto repo,
    a live connection pid/name, or a pooled connection reference.
  - `opts` - Configuration options

  ## Options

  - `:validate` - (boolean, default: true) Whether to validate the domain configuration
  - `:pool` - (boolean, default: false) Whether to enable connection pooling
  - `:pool_options` - Connection pool configuration options
  - `:adapter` - database adapter module. It must be passed explicitly unless
    the host application configures `config :selecto, :default_adapter, ...`.
  - `:rollup_sort_fix` - (`true | false | :auto`, default: `:auto`) whether to
    wrap `GROUP BY ROLLUP ... ORDER BY` queries in a compatibility subquery;
    `:auto` delegates version-specific behavior to the configured adapter.
  - `:public_read_timeout` - milliseconds after which a read for a public caller ends
    (default: the adapter's); `0` for no limit of its own.
  - `:capabilities` - the names of the capabilities that the caller has (default: none). A
    column with another `capability` is withheld from them, as one in `redact_fields` is.

  ## Implementation examples

  These examples call the raw implementation directly. Application callers
  should normally use the `Selecto` facade described above.

      # Basic usage (validation enabled by default)
      selecto =
        Selecto.Configuration.configure(domain, connection_input,
          adapter: MyApp.SelectoAdapter
        )

      # With connection pooling
      selecto =
        Selecto.Configuration.configure(domain, connection_input,
          adapter: MyApp.SelectoAdapter,
          pool: true
        )

      # Disable validation for performance
      selecto =
        Selecto.Configuration.configure(domain, connection_input,
          adapter: MyApp.SelectoAdapter,
          validate: false
        )
  """
  @spec configure(Selecto.Types.domain(), term(), keyword()) :: Selecto.Types.t()
  def configure(domain, connection_input, opts \\ []) do
    configure_input(domain, nil, connection_input, opts)
  end

  @doc false
  # For a part of a configured domain, as a retarget or a nested query reads it. The paths
  # between tenants were judged with the whole, which shows whose rows an owned child has.
  @spec configure_part(Selecto.Types.domain(), term(), keyword()) :: Selecto.Types.t()
  def configure_part(domain, connection_input, opts) do
    configure_input(domain, :part, connection_input, opts)
  end

  @doc false
  @spec configure_registered(
          Selecto.Types.domain(),
          Selecto.Domain.Ref.t(),
          term(),
          keyword()
        ) :: Selecto.Types.t()
  def configure_registered(domain, %Selecto.Domain.Ref{} = ref, connection_input, opts) do
    configure_input(domain, ref, connection_input, opts)
  end

  defp configure_input(domain, domain_ref, connection_input, opts) do
    Selecto.OptionsValidator.validate_configure_opts!(opts)
    :ok = Selecto.Policy.ensure_configuration_options!(opts)

    {whole?, domain_ref} =
      if domain_ref == :part, do: {false, nil}, else: {true, domain_ref}

    domain = domain |> runtime_domain!() |> refuse_paths!(domain, whole?)

    validate? = Keyword.get(opts, :validate, true)
    use_pool? = Keyword.get(opts, :pool, false)
    adapter = resolve_adapter!(opts, connection_input)

    {connection_input, db_context_config} =
      Selecto.DBContext.split_connection_options(connection_input)

    {opts, option_context_config} = Selecto.DBContext.split_connection_options(opts)
    runtime_declared? = match?(%Context{metadata: %{db_context_config: _}}, connection_input)

    if option_context_config && (db_context_config || runtime_declared?),
      do: raise(Selecto.DBContext.error(:invalid_db_context))

    db_context_config = db_context_config || option_context_config

    pool_options = opts |> Keyword.get(:pool_options, []) |> Keyword.put_new(:adapter, adapter)

    extension_specs = Selecto.Extensions.from_domain(domain)

    domain =
      domain
      |> Selecto.Extensions.merge_domain_extensions(extension_specs)
      |> then(
        &if(extension_specs == [],
          do: &1,
          else: &1 |> validate_relations!() |> refuse_paths!(&1, whole?)
        )
      )

    # Judged above. No query reads it.
    {domain, shared_words} = SharedTables.take_word(domain)

    if domain_ref do
      # Registry validation already runs both Selecto.Domain.validate and
      # Selecto.DomainValidator; do not validate the same domain twice.
      :ok = Selecto.Domain.Registry.validate_domain!(domain, domain_ref)
    else
      if validate? do
        Selecto.DomainValidator.validate_domain!(domain)
      end
    end

    # Whatever :validate says: an entry that names no field would leave the
    # field it was meant for readable.
    domain = Selecto.Domain.Redaction.normalize!(domain)
    domain = Selecto.PathAliases.normalize!(domain)
    :ok = Selecto.Domain.LookupVisibility.check!(domain)

    # A part is of the caller of the whole, whose domain has this already.
    {domain, caller_requires} =
      if whole?,
        do:
          Selecto.Domain.CallerCapabilities.withhold(domain, Keyword.get(opts, :capabilities, [])),
        else: {domain, nil}

    # Validate and build metadata before acquiring a connection. Invalid
    # declarations must not open an adapter-owned resource on their way out.
    config = configure_domain(domain, extension_specs)

    config =
      config
      |> Map.put(:domain_relations, Relations.index(domain))
      |> Map.put(:domain_text, Provenance.domain_text(domain))
      |> Map.put(:joins_text, Provenance.joins_text_index(Map.get(config, :joins, %{})))
      |> precompute_sql_metadata(adapter)

    config =
      if shared_words == [], do: config, else: Map.put(config, :shared_words, shared_words)

    config =
      if caller_requires,
        do: Map.put(config, :caller_requires, caller_requires),
        else: config

    policy = Selecto.Policy.new!(domain, config, opts)

    # Handle connection pooling
    final_connection_input =
      if use_pool? and not match?({:pool, _}, connection_input) and
           not match?(%Context{}, connection_input) do
        case Selecto.ConnectionPool.start_pool(connection_input, pool_options) do
          {:ok, pool_ref} ->
            {:pool, pool_ref}

          {:error, reason} ->
            raise Selecto.Error.normalize(
                    Selecto.Error.from_driver(
                      reason,
                      Selecto.AdapterSupport.normalize_error(adapter, reason)
                    )
                  )
        end
      else
        connection_input
      end

    connected = initialize_connection!(adapter, final_connection_input)

    {connection, runtime} =
      case connected do
        %Context{adapter: ^adapter, connection: connection} = runtime -> {connection, runtime}
        connection -> {connection, runtime_context(adapter, connection, final_connection_input)}
      end

    runtime =
      if db_context_config do
        %{runtime | metadata: Map.put(runtime.metadata, :db_context_config, db_context_config)}
      else
        runtime
      end

    rollup_sort_fix = resolve_rollup_sort_fix(adapter, connection, opts)

    config = Map.put(config, :rollup_sort_fix, rollup_sort_fix)

    config =
      case Keyword.fetch(opts, :public_read_timeout) do
        {:ok, timeout} -> Map.put(config, :public_read_timeout, timeout)
        :error -> config
      end

    config =
      case Keyword.get(opts, :capabilities, []) do
        [] -> config
        names -> Map.put(config, :capabilities, Enum.uniq(names))
      end

    %Selecto{
      runtime: runtime,
      adapter: adapter,
      connection: connection,
      domain: domain,
      domain_ref: domain_ref,
      config: config,
      extensions: extension_specs,
      policy: policy,
      set: %{
        selected: Map.get(domain, :required_selected, []),
        filtered: [],
        required_filters: Map.get(domain, :required_filters, []),
        post_retarget_filters: [],
        order_by:
          if(caller_requires,
            do: caller_requires.orders,
            else: Map.get(domain, :required_order_by, [])
          ),
        group_by: Map.get(domain, :required_group_by, [])
      }
    }
  end

  # A schema 2 document (string keys, "schema_version" => 2) is checked against
  # the schema 2 rules, whatever :validate says, because its runtime form
  # depends on them; it is then configured as its runtime form. Every other
  # domain, including an Elixir-authored `schema_version: 2` map, is read as
  # authored.
  @doc false
  @spec runtime_domain!(term()) :: term()
  def runtime_domain!(domain) do
    domain
    |> runtime_form!()
    |> validate_tenant_requirement!()
    |> validate_relations!()
    |> expand_computed_shorthand!()
  end

  # Invalid requirement shapes cannot silently disable a scope obligation,
  # even when legacy structural validation is disabled.
  defp validate_tenant_requirement!(domain) when is_map(domain) do
    case Contract.tenant_requirement_errors(domain) ++
           Selecto.Domain.DeclaredTenants.requirement_errors(domain) do
      [] ->
        domain

      errors ->
        raise Selecto.DomainValidator.ValidationError,
          message: Enum.map_join(errors, "; ", & &1.message),
          errors: errors
    end
  end

  defp validate_tenant_requirement!(domain), do: domain

  # Whatever :validate says: the mark lets a write through without its tenant, so a
  # table that has a tenant column may not carry it. Reads go by the tenant column of the
  # table's own definition, so what the write settings name has to stand there.
  # Nor may an association own rows that its declaration does not tie to one parent, or a
  # table state a filter that names more than its own columns.
  defp validate_relations!(domain) do
    case Selecto.Domain.DeclaredTenants.errors(domain) ++
           Selecto.Domain.Ownership.errors(domain) ++ TableFilters.errors(domain) do
      [] ->
        TableFilters.normalize(domain)

      errors ->
        raise Selecto.DomainValidator.ValidationError,
          message: Enum.map_join(errors, "; ", & &1.message),
          errors: errors
    end
  end

  # Whatever :validate says: a table that all tenants share may not lead to a tenant's.
  # `authored` is the domain as it was given, so that the error names its places.
  defp refuse_paths!(domain, _authored, false), do: domain

  defp refuse_paths!(%{schema_version: 3, v3_document: _} = domain, _authored, true), do: domain

  defp refuse_paths!(domain, authored, true) do
    case TenantPaths.errors(authored) do
      [] ->
        domain

      errors ->
        raise Selecto.DomainValidator.ValidationError,
          message: Enum.map_join(errors, "; ", & &1.message),
          errors: errors
    end
  end

  # temporal_delta and bucket computed columns run as the expression columns
  # they stand for; a declaration that does not expand refuses the domain,
  # whatever :validate says.
  defp expand_computed_shorthand!(domain) do
    case Computed.expand(domain) do
      {domain, []} ->
        domain

      {_domain, errors} ->
        raise Selecto.DomainValidator.ValidationError,
          message:
            "Domain validation failed:\n" <>
              Enum.map_join(errors, "\n", fn %{message: message} -> "  - #{message}" end)
    end
  end

  defp runtime_form!(domain) do
    cond do
      is_map(domain) and Map.has_key?(domain, "schema_version") and V3.Check.version_3?(domain) ->
        V3.Compile.compile!(domain, validate: true)

      is_map(domain) and Map.has_key?(domain, "schema_version") ->
        raise Selecto.DomainValidator.ValidationError,
          message: "Only Domain v3 (schema_version: 3) documents are supported",
          errors: [
            %{code: :invalid_schema_version, pointer: "/schema_version", path: ["schema_version"]}
          ]

      true ->
        domain
    end
  end

  defp resolve_adapter!(opts, connection_input) do
    configured_adapter =
      Keyword.get(opts, :adapter) ||
        Context.adapter(connection_input) ||
        Selecto.AdapterSupport.default_adapter()

    case configured_adapter do
      adapter when is_atom(adapter) and not is_nil(adapter) ->
        unless Code.ensure_loaded?(adapter) do
          raise ArgumentError,
                "adapter #{inspect(adapter)} is unavailable; install its separate adapter package " <>
                  "and select it explicitly"
        end

        Adapter.validate_contract!(adapter)
        adapter

      _ ->
        raise ArgumentError,
              "Selecto.configure/3 requires an explicit :adapter or a configured " <>
                "application default"
    end
  end

  defp initialize_connection!(adapter, %Context{
         adapter: adapter,
         connection: connection
       }),
       do: connection

  defp initialize_connection!(adapter, %Context{adapter: context_adapter}) do
    raise ArgumentError,
          "configured adapter #{inspect(adapter)} does not match runtime context adapter " <>
            inspect(context_adapter)
  end

  # A generic pool wraps a single adapter connection, and adapters resolve its
  # `%{adapter: _, connection: _}` reference themselves. An adapter-managed pool
  # (the adapter implements start_pool/3) means something only to that adapter,
  # whose execute/4, stream/4 and rollup_sort_fix/1 take the `{:pool, pool_ref}`
  # tuple, so it stays wrapped.
  defp initialize_connection!(adapter, {:pool, %{adapter: adapter, connection: _} = pool_ref}),
    do: pool_ref

  defp initialize_connection!(adapter, {:pool, %{adapter: adapter}} = pool), do: pool

  defp initialize_connection!(adapter, connection_input) do
    unless Selecto.AdapterSupport.callback_available?(adapter, :connect, 1) do
      raise ArgumentError, "adapter #{inspect(adapter)} does not implement connect/1"
    end

    case adapter.connect(connection_input) do
      {:ok, connection} ->
        connection

      {:error, %Selecto.Error{} = error} ->
        raise Selecto.Error.normalize(error)

      {:error, %{code: _code} = error} ->
        raise Selecto.Error.normalize(error)

      {:error, reason} ->
        raise Selecto.Error.normalize(
                Selecto.Error.from_driver(
                  reason,
                  Selecto.AdapterSupport.normalize_error(adapter, reason)
                )
              )
    end
  end

  defp runtime_context(
         adapter,
         connection,
         %Context{adapter: adapter, connection: connection} = runtime
       ),
       do: runtime

  defp runtime_context(adapter, connection, connection_input),
    do: Connections.opened_with(Context.new(adapter, connection), connection_input)

  defp resolve_rollup_sort_fix(adapter, connection, opts) do
    case Keyword.get(opts, :rollup_sort_fix, :auto) do
      value when value in [true, false] ->
        value

      _auto_or_invalid ->
        auto_rollup_sort_fix(adapter, connection)
    end
  end

  defp auto_rollup_sort_fix(adapter, connection) do
    if Selecto.AdapterSupport.callback_available?(adapter, :rollup_sort_fix, 1) do
      adapter.rollup_sort_fix(connection)
    else
      false
    end
  end

  @doc """
  Configure Selecto from an Ecto repository and schema.

  This convenience function automatically introspects the Ecto schema
  and configures Selecto with the appropriate domain and database connection.

  ## Parameters

  - `repo` - The Ecto repository module (e.g., MyApp.Repo)
  - `schema` - The Ecto schema module to use as the source table
  - `opts` - Configuration options (passed to EctoAdapter.configure/3)

  ## Examples

      # Basic usage
      selecto =
        Selecto.Configuration.from_ecto(MyApp.Repo, MyApp.User,
          adapter: MyApp.SelectoAdapter
        )

      # With joins and options
      selecto = Selecto.Configuration.from_ecto(MyApp.Repo, MyApp.User,
        adapter: MyApp.SelectoAdapter,
        joins: [:posts, :profile],
        redact_fields: [:password_hash]
      )
  """
  @spec from_ecto(module(), module(), keyword()) :: Selecto.Types.t()
  def from_ecto(repo, schema, opts \\ []) do
    Selecto.EctoAdapter.configure(repo, schema, opts)
  end

  @doc """
  Generate the selecto configuration from a domain map.

  Processes domain configuration to extract fields, joins, and filters.
  This is called internally during configure/3.
  """
  @spec configure_domain(Selecto.Types.domain()) :: Selecto.Types.processed_config()
  def configure_domain(%{source: _source} = domain) do
    configure_domain(domain, Selecto.Extensions.from_domain(domain))
  end

  @spec configure_domain(Selecto.Types.domain(), [{module(), keyword()}]) ::
          Selecto.Types.processed_config()
  def configure_domain(%{source: _source} = domain, extension_specs)
      when is_list(extension_specs) do
    domain = domain |> Selecto.Domain.Redaction.normalize!() |> default_association_fields()
    source = domain.source
    primary_key = source.primary_key

    {query_domain, values_relations} = prepare_values_schemas(domain)

    fields =
      Column.configure_columns(
        :selecto_root,
        Selecto.Domain.ContractExport.public_fields(source),
        source,
        domain
      )

    joins =
      source
      |> Join.recurse_joins(query_domain)
      |> Map.new(fn {id, join} ->
        values = Map.get(values_relations, to_string(join.source))
        {id, if(values, do: Map.put(join, :values_relation, values), else: join)}
      end)

    {joins, withheld} = withheld_columns(joins, source, domain)

    # Combine fields from Joins into fields list
    fields =
      List.flatten([fields | Enum.map(Map.values(joins), fn e -> e.fields end)])
      |> Enum.reduce(%{}, fn m, acc -> Map.merge(m, acc) end)

    # Extra filters (all normal fields can be a filter)
    # These are custom filters passed to Selecto Components
    filters = Map.get(domain, :filters, %{})

    filters =
      Enum.reduce(
        Map.values(joins),
        filters,
        fn e, acc ->
          Map.merge(Map.get(e, :filters, %{}), acc)
        end
      )
      |> Enum.map(fn {f, v} -> {f, Map.put(v, :id, f)} end)
      |> Enum.into(%{})

    %{
      source: source,
      source_table: source.source_table,
      primary_key: primary_key,
      columns: fields,
      joins: joins,
      filters: filters,
      functions: Map.get(domain, :functions, %{}),
      domain_data: Map.get(domain, :domain_data),
      extensions: extension_specs,
      withheld: withheld
    }
  end

  # The columns no query names, for the columns the domain defines over them
  # (Selecto.Builder.Provenance.declared_body/1). Nil when nothing is withheld.
  defp withheld_columns(joins, source, domain) do
    by_join =
      for {id, %{withheld_fields: fields}} <- joins,
          map_size(fields) > 0,
          into: %{},
          do: {id, fields}

    root = Column.withheld_columns(:selecto_root, source, domain)
    columns = Enum.reduce(Map.values(by_join), root, &Map.merge(&2, &1))
    joins = Map.new(joins, fn {id, join} -> {id, Map.delete(join, :withheld_fields)} end)

    {joins, if(columns != %{}, do: %{columns: columns, joins: by_join})}
  end

  # The canonical domain format names an association by its key; the join
  # builder also reads that name as `field`. When a portable domain omits
  # `field`, derive it from the association key. An explicit `field` is kept,
  # because existing domains may name the join differently from the key.
  #
  # Each relation's `redact_fields` also becomes the full withheld list: a
  # column marked `redacted` is withheld like a listed field, and a relation
  # that leaves `redact_fields` out withholds nothing else.
  defp default_association_fields(domain) do
    domain
    |> Map.update!(:source, &(&1 |> default_relation_association_fields() |> withhold()))
    |> Map.update(:schemas, %{}, fn
      schemas when is_map(schemas) ->
        Map.new(schemas, fn {name, schema} ->
          {name, schema |> default_relation_association_fields() |> withhold()}
        end)

      other ->
        other
    end)
  end

  defp default_relation_association_fields(%{associations: associations} = relation)
       when is_map(associations) do
    %{
      relation
      | associations:
          Map.new(associations, fn
            {name, association} when is_map(association) ->
              {name, Map.put_new(association, :field, name)}

            other ->
              other
          end)
    }
  end

  defp default_relation_association_fields(relation), do: relation

  defp withhold(relation) when is_map(relation),
    do: Map.put(relation, :redact_fields, Selecto.Domain.redacted_fields(relation))

  defp withhold(relation), do: relation

  defp prepare_values_schemas(domain) do
    {schemas, values_relations} =
      Enum.reduce(Map.get(domain, :schemas, %{}), {%{}, %{}}, fn {id, schema},
                                                                 {schemas, relations} ->
        case Map.fetch(schema, :values) do
          {:ok, rows} ->
            # Named by its content, so a nested query whose values schema has the
            # same id and other rows gets another name: no WITH can hide it
            # behind an enclosing one (MariaDB lets the enclosing one win).
            table = GeneratedName.values(id, Map.get(schema, :fields), rows)

            schema =
              schema
              |> Map.put(:source_table, table)
              |> Map.put_new(:redact_fields, [])

            {
              Map.put(schemas, id, schema),
              Map.put(relations, table, %{fields: schema.fields, rows: rows})
            }

          :error ->
            {Map.put(schemas, id, schema), relations}
        end
      end)

    {Map.put(domain, :schemas, schemas), values_relations}
  end

  # Precompute adapter quoting flags, JSON-column presence, and per-column
  # qualified SQL selectors once at domain load so query compilation avoids
  # re-checking adapter callbacks and re-quoting identifiers on every call.
  defp precompute_sql_metadata(config, adapter) do
    bare_names? = Selecto.SqlName.bare_names?(adapter)
    joins = Map.get(config, :joins, %{})
    columns = Map.get(config, :columns, %{})

    probe_selecto = %{
      adapter: adapter,
      config: %{precomputed_adapter: adapter, adapter_bare_names?: bare_names?}
    }

    {updated_columns, has_json?} =
      Enum.reduce(columns, {%{}, false}, fn {col_key, col}, {acc, json?} ->
        is_json? = is_map(col) and Map.get(col, :type) in [:json, :jsonb]
        next_json? = json? or is_json?

        updated_col =
          if is_map(col) and not is_map_key(col, :select) do
            maybe_put_quoted_selector(col, joins, probe_selecto)
          else
            col
          end

        {Map.put(acc, col_key, updated_col), next_json?}
      end)

    config
    |> Map.put(:columns, updated_columns)
    |> Map.put(:precomputed_adapter, adapter)
    |> Map.put(:adapter_bare_names?, bare_names?)
    |> Map.put(:has_json_columns?, has_json?)
  end

  defp maybe_put_quoted_selector(col, joins, probe_selecto) do
    field = Map.get(col, :field)
    requires_join = Map.get(col, :requires_join, :selecto_root)

    cond do
      is_nil(field) or not (is_binary(field) or is_atom(field)) ->
        col

      requires_join == :selecto_root ->
        field_str = if is_atom(field), do: Atom.to_string(field), else: field

        if Selecto.Builder.Sql.Helpers.valid_identifier?(field_str) do
          Map.put(
            col,
            :quoted_selector,
            "selecto_root." <>
              Selecto.Builder.Sql.Helpers.quote_identifier(probe_selecto, field_str)
          )
        else
          col
        end

      is_atom(requires_join) or is_binary(requires_join) ->
        join_info = Map.get(joins, requires_join) || Map.get(joins, to_string(requires_join))

        if is_map(join_info) and Map.get(join_info, :join_type) == :star_dimension and
             Map.get(join_info, :display_fallback) in [:dimension_key, "dimension_key"] do
          col
        else
          join_str =
            if is_atom(requires_join), do: Atom.to_string(requires_join), else: requires_join

          field_str = if is_atom(field), do: Atom.to_string(field), else: field

          if Selecto.Builder.Sql.Helpers.valid_identifier?(join_str) and
               Selecto.Builder.Sql.Helpers.valid_identifier?(field_str) do
            q_join = Selecto.Builder.Sql.Helpers.quote_identifier(probe_selecto, join_str)
            q_field = Selecto.Builder.Sql.Helpers.quote_identifier(probe_selecto, field_str)
            Map.put(col, :quoted_selector, q_join <> "." <> q_field)
          else
            col
          end
        end

      true ->
        col
    end
  end
end
