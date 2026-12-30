defmodule Selecto do
  @derive {Inspect, only: [:runtime, :adapter, :set, :tenant, :policy]}
  defstruct [
    :runtime,
    :adapter,
    :connection,
    :domain,
    :domain_ref,
    :provider,
    :provider_context,
    :config,
    :set,
    :extensions,
    :tenant,
    :policy,
    # Required filters the host put on a root that declares no tenant field
    # (Selecto.Tenant.tenant_limits/1).
    tenant_limits: [],
    # A public read without a tenant (Selecto.Tenant.require_read_boundary/2):
    # it is refused where it reaches a relation that has one. `:rehearsal` in
    # Selecto.Tenant.rehearse_read/3, where no statement is sent.
    shared_only: false,
    # A read for a public caller (Selecto.Tenant.require_read_boundary/2).
    public_read: false
  ]

  @doc "Bind a validated ISO date, timestamp or symbolic date token to all relative reads in this query."
  def as_of(query, value), do: Selecto.ReadClock.bind(query, value)

  @doc "Set the IANA timezone used by calendar periods and relative reads."
  def timezone(query, zone), do: Selecto.ReadClock.timezone(query, zone)

  alias Selecto.Advanced.CaseExpression
  alias Selecto.Advanced.LateralJoin
  alias Selecto.Advanced.ValuesClause
  alias Selecto.Builder.Sql
  alias Selecto.Configuration.Provider
  alias Selecto.PathAliases.Names
  alias Selecto.Query.Plan
  alias Selecto.Query.Runtime
  alias Selecto.QueryMembers

  # import Selecto.Types - removed to avoid circular dependency

  @type t :: Selecto.Types.t()

  @moduledoc """
  Selecto is an adapter-neutral query builder for Elixir. It builds governed,
  composable SQL through an explicitly configured database adapter.

  ## Domain Configuration

  Selecto is configured using a domain map. This map defines the database schema,
  including tables, columns, and associations. Here is an example of a domain map:

      %{
        source: %{
          source_table: "users",
          primary_key: :id,
          fields: [:id, :name, :email, :age, :active, :created_at, :updated_at],
          redact_fields: [],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string},
            email: %{type: :string},
            age: %{type: :integer},
            active: %{type: :boolean},
            created_at: %{type: :utc_datetime},
            updated_at: %{type: :utc_datetime}
          },
          associations: %{
            posts: %{
              queryable: :posts,
              field: :posts,
              owner_key: :id,
              related_key: :user_id
            }
          }
        },
        schemas: %{
          posts: %{
            source_table: "posts",
            primary_key: :id,
            fields: [:id, :title, :body, :user_id, :created_at, :updated_at],
            redact_fields: [],
            columns: %{
              id: %{type: :integer},
              title: %{type: :string},
              body: %{type: :string},
              user_id: %{type: :integer},
              created_at: %{type: :utc_datetime},
              updated_at: %{type: :utc_datetime}
            },
            associations: %{
              tags: %{
                queryable: :post_tags,
                field: :tags,
                owner_key: :id,
                related_key: :post_id
              }
            }
          },
          post_tags: %{
            source_table: "post_tags",
            primary_key: :id,
            fields: [:id, :name, :post_id],
            redact_fields: [],
            columns: %{
              id: %{type: :integer},
              name: %{type: :string},
              post_id: %{type: :integer}
            }
          }
        },
        name: "User",
        default_selected: ["name", "email"],
        default_aggregate: [{"id", %{"format" => "count"}}],
        required_filters: [{"active", true}],
        joins: %{
          posts: %{
            type: :left,
            name: "posts",
            parameters: [
              {:tag, :name}
            ],
            joins: %{
              tags: %{
                type: :left,
                name: "tags"
              }
            }
          }
        },
        filters: %{
          "active" => %{
            name: "Active",
            type: "boolean",
            default: true
          }
        }
      }

  Configure the domain with a host-owned connection and the installed adapter
  package. Pass the adapter module explicitly:

      selecto = Selecto.configure!(domain, connection, adapter: MyApp.SelectoAdapter)

  The core does not install a driver or set an application default adapter.
  See the README Quick Start for a complete runnable PostgreSQL example.

  ## Query Execution

  Selecto provides two execution patterns for better error handling and control flow:

  ### Safe Execution (Non-raising)

  Use `execute/2` and `execute_one/2` for applications that prefer explicit error handling:

      # Multiple rows
      case Selecto.execute(selecto) do
        {:ok, {rows, columns, aliases}} ->
          # Process successful results
          Enum.map(rows, &process_row/1)

        {:error, %Selecto.Error{} = error} ->
          # Handle database errors gracefully
          Logger.error("Query failed: \#{inspect(error)}")
          {:error, :database_error}
      end

      # Single row (useful for COUNT, aggregate queries, or lookups)
      case Selecto.execute_one(selecto) do
        {:ok, {row, aliases}} ->
          # Process single row
          extract_values(row, aliases)

        {:error, %Selecto.Error{type: :no_results}} ->
          # Handle empty result set
          {:error, :not_found}

        {:error, %Selecto.Error{type: :multiple_results}} ->
          # Handle unexpected multiple rows
          {:error, :ambiguous_result}
      end

  ### Error Types

  All execution functions return structured `Selecto.Error` for consistent error handling:

  - `{:error, %Selecto.Error{type: :connection_error}}` - Database connection failures
  - `{:error, %Selecto.Error{type: :query_error}}` - SQL execution errors
  - `{:error, %Selecto.Error{type: :no_results}}` - execute_one/2 when 0 rows returned
  - `{:error, %Selecto.Error{type: :multiple_results}}` - execute_one/2 when >1 rows returned
  - `{:error, %Selecto.Error{type: :timeout_error}}` - Query timeout failures

  """

  @doc """
  Configure a domain with a host-owned connection and an explicit adapter.

  Returns `{:ok, engine}` or `{:error, %Selecto.Error{}}` for domain validation
  and connection refusals. Use `configure!/3` when construction should raise.
  Invalid programmer options raise `NimbleOptions.ValidationError` or
  `ArgumentError` in both variants, as the options validator specifies. Unknown
  extension options are left to the adapter/provider. Host callbacks keep their
  exception identity.

  Options include `:adapter`, `:validate` (default true), `:pool` (default false),
  `:pool_options`, `:rollup_sort_fix` (`:auto`, true, false), `:mode`
  (`:permissive`, `:strict`), `:domain_sql` (`:declared`, `:forbid`),
  `:public_read_timeout` (milliseconds for a read of a public caller, `0` for no limit of
  its own; the default is the adapter's), `:capabilities` (those that the caller has, by
  default none; a column with another `capability` is withheld), and a trusted `:provider` module. Borrowed connections and supervised pools remain owned by
  the host. Disabling validation does not bypass governance requirements.

      {:ok, engine} = Selecto.configure(domain, MyApp.SelectoPool,
        adapter: MyApp.SelectoAdapter)
  """
  @spec configure(term(), term(), keyword()) :: {:ok, t()} | {:error, Selecto.Error.t()}
  def configure(domain, connection_input, opts \\ []) do
    configured(fn ->
      case Keyword.pop(opts, :provider) do
        {nil, opts} ->
          Selecto.OptionsValidator.validate_configure_opts!(opts)
          ensure_configuration_domain!(domain)
          Selecto.Configuration.configure(domain, connection_input, opts)

        {provider, opts} ->
          Provider.configure(provider, domain, connection_input, opts)
      end
    end)
  end

  @doc """
  The names of the capabilities that the caller of this engine has: those that the host gave
  as `capabilities:` to `configure/3`. Give them again when you configure another engine from
  the domain of this one, for the same caller.

      Selecto.configure!(engine.domain, connection,
        adapter: engine.adapter,
        capabilities: Selecto.capabilities(engine)
      )
  """
  @spec capabilities(t()) :: [String.t()]
  def capabilities(%Selecto{config: config}), do: Map.get(config, :capabilities, [])

  @doc false
  # Only for a part of the domain of a configured engine; see
  # `Selecto.Configuration.configure_part/3`.
  @spec configure_part!(term(), term(), keyword()) :: t()
  def configure_part!(domain, connection_input, opts) do
    case configured(fn ->
           Selecto.Configuration.configure_part(domain, connection_input, opts)
         end) do
      {:ok, engine} -> engine
      {:error, error} -> raise error
    end
  end

  defp configured(configure) do
    {:ok, configure.()}
  rescue
    error in Selecto.DomainValidator.ValidationError ->
      Selecto.Error.public_result(
        {:error,
         Selecto.Error.new(
           :configuration_error,
           error.message,
           code: Selecto.Domain.Check.TenantPaths.code(error.errors),
           details: %{errors: configuration_diagnostics(error.errors || [])}
         )}
      )

    error in Selecto.PolicyViolation ->
      configuration_policy_refusal(error)

    error in Selecto.Error ->
      Selecto.Error.public_result({:error, error})
  end

  @doc "Configure a domain, raising `Selecto.Error` for a recoverable refusal."
  @spec configure!(term(), term(), keyword()) :: t()
  def configure!(domain, connection_input, opts \\ []) do
    case configure(domain, connection_input, opts) do
      {:ok, engine} -> engine
      {:error, error} -> raise error
    end
  end

  defp ensure_configuration_domain!(domain) when is_map(domain), do: :ok

  defp ensure_configuration_domain!(_domain) do
    raise Selecto.Error.new(:configuration_error, "Expected a domain map",
            code: :invalid_domain,
            details: %{expected: :map}
          )
  end

  defp configuration_policy_refusal(error) do
    {:error,
     Selecto.Error.new(:validation_error, error.message,
       code: error.type,
       details: %{path: error.path}
     )}
  end

  defp configuration_diagnostics(errors) do
    Enum.map(errors, fn
      %{} = error -> Map.take(error, [:code, :path, :field])
      {kind, _context} when is_atom(kind) -> %{code: kind}
      _error -> %{code: :invalid_domain}
    end)
  end

  @doc """
  Rebinds an already authorized query to a host-owned transaction connection.

  Only the runtime handle changes. Domain, policy, tenant scope, filters, and
  compiled query state remain intact. The caller must pass a connection for
  the same adapter and use it only inside its transaction lifetime.
  """
  @spec with_runtime_connection(t(), term()) :: t()
  def with_runtime_connection(
        %Selecto{runtime: %Selecto.Runtime.Context{} = runtime} = selecto,
        connection
      )
      when not is_nil(connection) do
    %{
      selecto
      | connection: connection,
        runtime: Selecto.Runtime.Connections.rebind(runtime, connection)
    }
  end

  def with_runtime_connection(_selecto, _connection),
    do: raise(ArgumentError, "expected a configured Selecto query and transaction connection")

  @doc """
  Configures Selecto from a server-owned domain registry.

  Unlike `configure/3`, this boundary never accepts an authored map from the
  caller. It resolves an opaque domain id through `:registry`, validates the
  portable and runtime contracts, revalidates after extension composition, and
  records a `%Selecto.Domain.Ref{}` on the configured value.

  The registry may be supplied explicitly or configured with
  `config :selecto, :domain_registry, MyApp.SelectoDomains.Registry`.

      Selecto.configure_registered!("orders", MyApp.Repo,
        registry: MyApp.SelectoDomains.Registry,
        mode: :strict
      )

  `:domain_context` must be a server-owned map. Registered configuration always
  validates and rejects `validate: false`.
  """
  @spec configure_registered(
          Selecto.Domain.Registry.id() | Selecto.Domain.Ref.t(),
          term(),
          keyword()
        ) ::
          {:ok, t()} | {:error, Selecto.Error.t()}
  def configure_registered(domain_id_or_ref, connection_input, opts \\ []) do
    {:ok, do_configure_registered(domain_id_or_ref, connection_input, opts)}
  rescue
    error in Selecto.PolicyViolation ->
      configuration_policy_refusal(error)

    error in Selecto.Error ->
      Selecto.Error.public_result({:error, error})

    error in Selecto.Domain.RegistryError ->
      Selecto.Error.public_result(
        {:error,
         Selecto.Error.new(
           :configuration_error,
           error.message,
           code: error.reason,
           details: error.details
         )}
      )

    error in Selecto.DomainValidator.ValidationError ->
      Selecto.Error.public_result(
        {:error,
         Selecto.Error.new(
           :configuration_error,
           error.message,
           code: Selecto.Domain.Check.TenantPaths.code(error.errors),
           details: %{errors: configuration_diagnostics(error.errors || [])}
         )}
      )
  end

  @doc "Configure a registered domain, raising on domain or connection refusals."
  @spec configure_registered!(
          Selecto.Domain.Registry.id() | Selecto.Domain.Ref.t(),
          term(),
          keyword()
        ) :: t()
  def configure_registered!(domain_id_or_ref, connection_input, opts \\ []) do
    case configure_registered(domain_id_or_ref, connection_input, opts) do
      {:ok, engine} -> engine
      {:error, error} -> raise error
    end
  end

  defp do_configure_registered(domain_id_or_ref, connection_input, opts) do
    if Keyword.get(opts, :validate, true) == false do
      raise ArgumentError, "registered Selecto domains require validation; remove validate: false"
    end

    {registry, domain_id} = registered_domain_target(domain_id_or_ref, opts)
    context = Keyword.get(opts, :domain_context, %{})
    configure_opts = Keyword.drop(opts, [:registry, :domain_context])

    Selecto.OptionsValidator.validate_configure_opts!(configure_opts)
    {domain, ref} = Selecto.Domain.Registry.resolve!(registry, domain_id, context)

    Selecto.Configuration.configure_registered(domain, ref, connection_input, configure_opts)
  end

  defp registered_domain_target(%Selecto.Domain.Ref{} = ref, opts) do
    case Keyword.get(opts, :registry) do
      nil ->
        {ref.registry, ref.id}

      registry when registry == ref.registry ->
        {registry, ref.id}

      _registry ->
        raise ArgumentError, "registry option does not match the supplied domain reference"
    end
  end

  defp registered_domain_target(domain_id, opts) do
    registry =
      Keyword.get(opts, :registry) ||
        Application.get_env(:selecto, :domain_registry)

    if is_nil(registry) do
      raise ArgumentError,
            "configure_registered/3 requires :registry or config :selecto, :domain_registry"
    end

    {registry, domain_id}
  end

  @doc """
  Releases a Selecto connection through its configured adapter.

  Call this only when the caller owns the connection. Borrowed pids, named
  connections, repositories, pools, and runtime contexts retain their original
  lifecycle. Adapters without an explicit disconnect callback require no
  action and return `:ok`.
  """
  @spec disconnect(t()) :: :ok | {:error, term()}
  def disconnect(%__MODULE__{adapter: adapter, connection: connection}) do
    if Selecto.AdapterSupport.callback_available?(adapter, :disconnect, 1) do
      adapter.disconnect(connection)
    else
      :ok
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
          Selecto.from_ecto(MyApp.Repo, MyApp.User,
            adapter: MyApp.SelectoAdapter
          )

        # With joins and options
        selecto = Selecto.from_ecto(MyApp.Repo, MyApp.User,
          adapter: MyApp.SelectoAdapter,
          joins: [:posts, :profile],
          redact_fields: [:password_hash]
        )

        # With validation
        selecto =
          Selecto.from_ecto(MyApp.Repo, MyApp.User,
            adapter: MyApp.SelectoAdapter,
            validate: true
          )
  """
  def from_ecto(repo, schema, opts \\ []) do
    Selecto.Configuration.from_ecto(repo, schema, opts)
  end

  ### Delegate to Selecto.Fields module
  @spec filters(t()) :: %{String.t() => term()}
  defdelegate filters(selecto), to: Selecto.Fields

  @spec columns(t()) :: map()
  defdelegate columns(selecto), to: Selecto.Fields

  @spec joins(t()) :: map()
  defdelegate joins(selecto), to: Selecto.Fields

  @spec source_table(t()) :: Selecto.Types.table_name() | nil
  defdelegate source_table(selecto), to: Selecto.Fields

  @spec domain(t()) :: Selecto.Types.domain()
  defdelegate domain(selecto), to: Selecto.Fields

  @doc "Returns registry provenance for a registered domain, or `nil` for a raw-map domain."
  @spec domain_ref(t()) :: Selecto.Domain.Ref.t() | nil
  def domain_ref(%__MODULE__{domain_ref: ref}), do: ref

  @spec domain_data(t()) :: term()
  defdelegate domain_data(selecto), to: Selecto.Fields

  @spec detail_actions(t()) :: %{optional(atom() | String.t()) => map()}
  defdelegate detail_actions(selecto), to: Selecto.Fields

  @spec field(t(), Selecto.Types.field_name()) :: map() | nil
  defdelegate field(selecto, field_name), to: Selecto.Fields

  @spec extensions(t()) :: [{module(), keyword()}]
  defdelegate extensions(selecto), to: Selecto.Fields

  @doc "Returns the portable named query library configured by the domain."
  @spec query_library(t()) :: Selecto.QueryLibrary.library()
  defdelegate query_library(selecto), to: Selecto.QueryLibrary, as: :library

  @doc "Applies a named row-membership segment to a query."
  @spec apply_segment(t(), Selecto.QueryLibrary.definition_id(), map() | keyword()) :: t()
  defdelegate apply_segment(selecto, segment_id, params \\ %{}), to: Selecto.QueryLibrary

  @doc "Applies a named result projection to a query."
  @spec apply_projection(
          t(),
          Selecto.QueryLibrary.definition_id() | [Selecto.QueryLibrary.definition_id()]
        ) :: t()
  defdelegate apply_projection(selecto, projection_id), to: Selecto.QueryLibrary

  @doc "Applies a named deterministic ordering to a query."
  @spec apply_ordering(t(), Selecto.QueryLibrary.definition_id()) :: t()
  defdelegate apply_ordering(selecto, ordering_id), to: Selecto.QueryLibrary

  @doc "Applies a named query view and its composed definitions."
  @spec apply_view(t(), Selecto.QueryLibrary.definition_id(), map() | keyword()) :: t()
  defdelegate apply_view(selecto, view_id, params \\ %{}), to: Selecto.QueryLibrary

  @doc "Returns named query definitions already applied to a query."
  @spec applied_query_library(t()) :: map()
  defdelegate applied_query_library(selecto), to: Selecto.QueryLibrary, as: :applied

  @doc """
  Enhanced field resolution with disambiguation and error handling.

  Provides detailed field information and helpful error messages.
  """
  @spec resolve_field(t(), Selecto.FieldResolver.field_reference()) ::
          {:ok, map()} | {:error, term()}
  defdelegate resolve_field(selecto, field), to: Selecto.Fields

  @doc """
  Get all available fields across all joins and the source table.
  """
  @spec available_fields(t()) :: %{String.t() => map()}
  defdelegate available_fields(selecto), to: Selecto.Fields

  @doc """
  Infer the SQL type of an expression.

  Returns the type of a field, function, literal, or complex expression.
  Useful for type checking, validation, and UI components that need type information.

  ## Examples

      # Field type lookup
      {:ok, :string} = Selecto.infer_type(selecto, "product_name")

      # Aggregate function
      {:ok, :bigint} = Selecto.infer_type(selecto, {:count, "*"})

      # Numeric aggregate
      {:ok, :decimal} = Selecto.infer_type(selecto, {:sum, "price"})

      # Literal
      {:ok, :integer} = Selecto.infer_type(selecto, {:literal, 42})
  """
  @spec infer_type(t(), term()) :: {:ok, Selecto.TypeSystem.sql_type()} | {:error, term()}
  defdelegate infer_type(selecto, expression), to: Selecto.TypeSystem

  @doc """
  Build a registered scalar or predicate UDF expression.

  This is a convenience wrapper around the normalized `{:udf, function_id, args}`
  shape used by selectors and filters.

  ## Examples

      Selecto.udf("similarity", ["name", "Acme"])
      Selecto.udf(:matches_name, ["name", "Acme%"])
  """
  @spec udf(atom() | String.t(), [term()] | term()) :: tuple()
  def udf(function_id, args \\ []) do
    Selecto.Expr.udf(function_id, args)
  end

  @doc """
  Build a registered table-UDF expression for lateral joins and named laterals.

  ## Examples

      Selecto.udf_table("nearby_points", ["location", 500])
      Selecto.udf_table(:nearby_points, ["location", 500])
  """
  @spec udf_table(atom() | String.t(), [term()] | term()) :: tuple()
  def udf_table(function_id, args \\ []) do
    {:udf_table, Selecto.UDF.normalize_id(function_id), List.wrap(args)}
  end

  @doc """
  Verify one registered function signature through the configured adapter.

  The adapter receives normalized signature metadata but never the supplied
  runtime argument values. `:mode` may be `:off`, `:warn` (default), or
  `:strict`. Connected database verification is adapter-specific and does not
  execute the function.
  """
  @spec verify_function(t(), atom() | String.t(), [term()], keyword()) ::
          {:ok, Selecto.FunctionVerification.Report.t()} | {:error, Selecto.Error.t()}
  def verify_function(selecto, function_id, args \\ [], opts \\ []) do
    call_site = Keyword.get(opts, :call_site, :select)
    Selecto.FunctionVerification.verify(selecto, function_id, args, call_site, opts)
  end

  @doc """
  Check if two SQL types are compatible for comparisons or assignments.

  ## Examples

      true = Selecto.types_compatible?(:integer, :decimal)
      false = Selecto.types_compatible?(:string, :boolean)
  """
  @spec types_compatible?(Selecto.TypeSystem.sql_type(), Selecto.TypeSystem.sql_type()) ::
          boolean()
  defdelegate types_compatible?(type1, type2), to: Selecto.TypeSystem, as: :compatible?

  @doc """
  Get the type category for a given SQL type.

  Categories: :numeric, :string, :boolean, :datetime, :json, :array, :binary, :uuid, :unknown
  """
  @spec type_category(Selecto.TypeSystem.sql_type()) :: Selecto.TypeSystem.type_category()
  defdelegate type_category(type), to: Selecto.TypeSystem

  @doc """
  The short names that the domain declares for association paths, each with its
  path. See `Selecto.PathAliases`.

      Selecto.path_aliases(selecto)
      # => %{"manager" => "assignee.manager"}
  """
  @spec path_aliases(t()) :: %{optional(String.t()) => String.t()}
  defdelegate path_aliases(selecto), to: Selecto.PathAliases, as: :aliases

  @doc """
  The full path of a field name, the name that results and the domain's own lists
  use. A name that starts with no path alias is returned as it is.

      Selecto.full_path(selecto, "manager.name")
      # => "assignee.manager.name"
  """
  @spec full_path(t(), String.t() | atom()) :: String.t()
  defdelegate full_path(selecto, name), to: Selecto.PathAliases

  @doc """
  Get field suggestions for autocomplete or error recovery.
  """
  @spec field_suggestions(t(), String.t()) :: [String.t()]
  defdelegate field_suggestions(selecto, partial_name), to: Selecto.Fields

  @spec set(t()) :: Selecto.Types.query_set()
  defdelegate set(selecto), to: Selecto.Fields

  @doc """
  Enable a join from the domain configuration or add a custom join dynamically.

  This allows adding joins at runtime that either:
  - Enable predefined joins from the domain configuration
  - Add completely custom joins not in the domain

  ## Parameters

  - `join_id` - The join identifier (atom)
  - `options` - Optional configuration overrides

  ## Options

  - `:type` - Join type (:left, :inner, :right, :full). Default: :left
  - `:source` - Source table name (required for custom joins)
  - `:on` - Join conditions as list of maps with :left and :right keys
  - `:owner_key` - The key on the parent table
  - `:related_key` - The key on the joined table
  - `:fields` - Map of field configurations to expose from the joined table

  ## Tenant scope

  A custom join (`:source`) carries no domain metadata, so Selecto applies no
  tenant scope to its table: under `with_tenant/2` the root is filtered and the
  joined table is not. Filter the joined table yourself, or declare the join on
  the domain, whose tables the tenant scope covers. A
  `Selecto.DynamicJoin.join_subquery/4` keeps the inner query's own tenant scope
  and its domain's required filters.

  ## Examples

      # Enable domain-configured join
      selecto |> Selecto.join(:category)

      # Custom join with explicit configuration
      selecto |> Selecto.join(:audit_log,
        source: "audit_logs",
        on: [%{left: "id", right: "record_id"}],
        type: :left,
        fields: %{
          action: %{type: :string},
          created_at: %{type: :naive_datetime}
        }
      )
  """
  @spec join(t(), atom(), keyword()) :: t()
  defdelegate join(selecto, join_id, options \\ []), to: Selecto.DynamicJoin

  @doc """
  Create a parameterized instance of an existing join.

  Parameterized joins allow the same association to be joined multiple times
  with different filter conditions. The parameter creates a unique instance
  that can be referenced using dot notation: `join_name:parameter.field_name`

  ## Parameters

  - `join_id` - Base join identifier to parameterize
  - `parameter` - Unique parameter value to identify this instance
  - `options` - Filter conditions and options

  ## Examples

      # Create parameterized join for electronics products
      selecto
      |> Selecto.join_parameterize(:products, "electronics", category_id: 1)
      |> Selecto.select(["products:electronics.product_name"])

      # Multiple parameterized instances for comparison
      selecto
      |> Selecto.join_parameterize(:orders, "active", status: "active")
      |> Selecto.join_parameterize(:orders, "completed", status: "completed")
      |> Selecto.select([
          "orders:active.total as active_total",
          "orders:completed.total as completed_total"
        ])
  """
  @spec join_parameterize(t(), atom(), String.t() | atom(), keyword()) :: t()
  defdelegate join_parameterize(selecto, join_id, parameter, options \\ []),
    to: Selecto.DynamicJoin

  @doc """
  Join with another Selecto query as a subquery.

  This creates a join using a separate Selecto query as the right side,
  enabling complex subquery joins for aggregations and derived tables.

  ## Parameters

  - `join_id` - Identifier for this join
  - `join_selecto` - The Selecto struct to use as subquery
  - `options` - Join configuration

  ## Options

  - `:type` - Join type (:left, :inner, :right, :full). Default: :left
  - `:on` - Join conditions referencing the subquery alias

  ## Examples

      # Create a subquery for aggregated data
      order_totals = Selecto.configure!(order_domain, connection)
      |> Selecto.select(["customer_id", {:sum, "total", as: "total_spent"}])
      |> Selecto.group_by(["customer_id"])

      # Join aggregated subquery to main query
      selecto
      |> Selecto.join_subquery(:customer_totals, order_totals,
          on: [%{left: "customer_id", right: "customer_id"}]
        )
      |> Selecto.select(["name", "customer_totals.total_spent"])
  """
  @spec join_subquery(t(), atom(), t(), keyword()) :: t()
  defdelegate join_subquery(selecto, join_id, join_selecto, options \\ []),
    to: Selecto.DynamicJoin

  @doc """
  Apply a named subquery preset from `domain.query_members.subqueries`.

  This resolves a preconfigured subquery member and applies
  `Selecto.join_subquery/4` with optional overrides.

  ## Examples

      selecto
      |> Selecto.with_subquery(:high_value_orders)

      selecto
      |> Selecto.with_subquery(:high_value_orders, type: :left)
  """
  @spec with_subquery(t(), atom() | String.t(), keyword() | map()) :: t()
  def with_subquery(selecto, member_id, opts \\ [])

  def with_subquery(selecto, member_id, opts)
      when (is_atom(member_id) or is_binary(member_id)) and (is_list(opts) or is_map(opts)) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_subquery)
    normalized_overrides = QueryMembers.normalize_opts(opts)
    {member_name, raw_spec} = QueryMembers.fetch!(selecto, :subqueries, member_id)
    spec = QueryMembers.normalize_spec(raw_spec)

    :ok =
      Selecto.Policy.ensure_named_member_allowed!(
        selecto,
        :subqueries,
        member_name,
        normalized_overrides
      )

    kind = Map.get(spec, :kind, :join)

    if kind != :join do
      raise ArgumentError,
            "Named subquery '#{member_name}' has unsupported kind #{inspect(kind)}. Only :join is currently supported."
    end

    query_source =
      QueryMembers.resolve_override_or_spec_value(
        normalized_overrides,
        spec,
        [:query, :query_builder],
        [:query, :query_builder]
      )

    join_selecto =
      QueryMembers.evaluate_query!(query_source, selecto, :subqueries, member_name)

    join_id =
      normalized_overrides
      |> Keyword.get(:join_id, Map.get(spec, :join_id, member_name))
      |> QueryMembers.normalize_values_join_id()

    default_options =
      []
      |> QueryMembers.maybe_put_keyword(:type, Map.get(spec, :type))
      |> QueryMembers.maybe_put_keyword(
        :on,
        QueryMembers.normalize_subquery_on(Map.get(spec, :on))
      )
      |> Keyword.merge(
        QueryMembers.ensure_keyword_opts(Map.get(spec, :options, []), :subqueries, member_name)
      )

    override_options =
      QueryMembers.merge_member_options(
        normalized_overrides,
        :subqueries,
        member_name,
        [:query, :query_builder, :join_id, :kind]
      )

    override_options =
      if Keyword.has_key?(override_options, :on) do
        Keyword.update!(override_options, :on, &QueryMembers.normalize_subquery_on/1)
      else
        override_options
      end

    final_options =
      default_options
      |> Keyword.merge(override_options)
      |> Selecto.Policy.put_member_origin(:subqueries, member_name)
      |> Selecto.Policy.put_domain_keys(not Keyword.has_key?(override_options, :on))

    selecto
    |> Selecto.Policy.record_named_member(:subqueries, member_name)
    |> Selecto.join_subquery(join_id, join_selecto, final_options)
  end

  @doc """
  Append fields in order, preserving duplicates. Empty input is a no-op.

  For macro-free query composition, prefer importing `Selecto.Expr` and using
  string field paths plus runtime helper constructors.

  `{:raw_sql, sql}` is a trusted escape hatch for application-authored SQL.
  Selecto passes that SQL through verbatim, so never construct it from user,
  partner, request, or other untrusted input. Prefer normal selectors and
  parameterized expressions whenever possible.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.select(["order_number", "customer.name", as(sum("total"), "customer_total")])
      |> Selecto.select(count_distinct("customer.id"))
  """
  @spec select(t(), [Selecto.Types.selector()]) :: t()
  @spec select(t(), Selecto.Types.selector()) :: t()
  defdelegate select(selecto, fields_or_field), to: Selecto.Query

  @doc "Replace selections explicitly; empty input restores the initial selection."
  @spec replace_select(t(), [Selecto.Types.selector()] | Selecto.Types.selector()) :: t()
  defdelegate replace_select(selecto, fields_or_field), to: Selecto.Query

  @doc "Restore the initial selection without changing required predicates or tenant scope."
  @spec clear_select(t()) :: t()
  defdelegate clear_select(selecto), to: Selecto.Query

  @doc """
  Compile a nested selection shape and attach it to the query.

  This is an opt-in structured selection API. Use `execute_shape/2` to
  materialize results into the same list/tuple structure.

  Nested lists/tuples that only reference a single joined schema are treated as
  subselect nodes.
  """
  @spec select_shape(t(), list() | tuple()) :: t()
  defdelegate select_shape(selecto, shape), to: Selecto.SelectionShape

  @doc """
  Execute a query configured with `select_shape/2` and return shaped rows.

  Returns `{:ok, shaped_rows}` where each row mirrors the selection shape.
  """
  @spec execute_shape(t(), Selecto.Types.execute_options()) ::
          {:ok, list()} | {:error, Selecto.Error.t()}
  def execute_shape(selecto, opts \\ []) do
    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           do: Selecto.SelectionShape.execute_shape(selecto, opts)

    Selecto.Error.public_result(selecto, result)
  end

  @doc """
  AND caller filters in call order. Empty input is a no-op; OR remains explicit.

  For macro-free query composition, prefer importing `Selecto.Expr` and using
  runtime filter helpers.

  `{:raw_sql_filter, iodata}` is a trusted escape hatch and is not validated or
  parameterized by Selecto. Never construct it from untrusted input.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.filter(eq("status", "delivered"))
      |> Selecto.filter(compact_and([not_null("customer.id"), gte("total", 100)]))
  """
  @spec filter(t(), [Selecto.Types.filter()]) :: t()
  @spec filter(t(), Selecto.Types.filter()) :: t()
  defdelegate filter(selecto, filters_or_filter), to: Selecto.Query

  @doc "Replace regular caller filters, preserving required, host and tenant authority."
  @spec replace_filter(t(), [Selecto.Types.filter()] | Selecto.Types.filter()) :: t()
  defdelegate replace_filter(selecto, filters_or_filter), to: Selecto.Query

  @doc "Clear regular caller filters, preserving required, host and tenant authority."
  @spec clear_filter(t()) :: t()
  defdelegate clear_filter(selecto), to: Selecto.Query

  @doc """
  Return required filters currently attached to the query.

  This includes domain-level required filters and tenant-scope required filters
  attached at runtime.
  """
  @spec required_filters(t()) :: [Selecto.Types.filter()]
  defdelegate required_filters(selecto), to: Selecto.Query

  @doc """
  Bind a scalar trusted tenant using the domain's `source.tenant_field`.
  The binding constrains reads and writes and supplies omitted insert tenant
  values. Rebinding or contradictory required predicates refuse. Structured
  contexts remain available for prefix/advanced scope configuration and retain
  their obligations on later calls. Hosts must authenticate this value.
  """
  @spec with_tenant(
          t(),
          map() | keyword() | String.t() | integer() | Decimal.t() | atom() | nil
        ) :: t()
  defdelegate with_tenant(selecto, tenant_context), to: Selecto.Tenant

  @doc """
  Start a governed write bound to this configured engine and its tenant.
  Uses the `SelectoUpdato` modules bundled with `selecto`. Compose with its native
  insert/update/delete/upsert helpers, then call `SelectoUpdato.execute/1`
  or `SelectoUpdato.preview/1` without repeating the engine.

  The write keeps to the limits of the host on the engine. Its projection, order,
  limit and offset are ignored. An engine with ordinary filters, joins other than
  left ones, set operations or grouping raises a `Selecto.Error` with the code
  `:query_rule_unsupported_source`: put such conditions into `SelectoUpdato.filter/2`
  or guard the write with `SelectoUpdato.enforce_query/2`.
  """
  def write(%Selecto{} = selecto), do: updato_call(:new, [selecto])

  @doc """
  Start a named domain action bound to this engine. Use Updato's `target/2`,
  `inputs/2`, `preview/1` and `execute/1`; authorization runs freshly per phase.
  Uses the `SelectoUpdato` modules bundled with `selecto`.
  """
  def action(%Selecto{} = selecto, name), do: updato_call(:action, [selecto, name])

  defp updato_call(function, args) do
    module = SelectoUpdato

    if Code.ensure_loaded?(module) and function_exported?(module, function, length(args)),
      do: apply(module, function, args),
      else:
        raise(
          ArgumentError,
          "this operation requires the SelectoUpdato modules bundled with selecto"
        )
  end

  @doc """
  Run a callback on an adapter-owned transaction connection.

  A returned callback value is opaque, including an error tuple. Use
  `rollback/2` to abort explicitly. A failed public operation on this transaction's
  engine marks its own scope failed even when ignored; a failed nested transaction
  also marks its parent. Unrelated engines and configuration refusals do not mark
  this scope. Rollback completes before return.
  Host exceptions, throws and exits propagate after rollback. The scoped engine
  and its streams belong to this callback process and lifetime; streams check
  that scope when enumeration starts or resumes. Outstanding suspended streams
  are halted in the owning process before commit or rollback. A failed or
  uncertain COMMIT is never retried.
  """
  @spec transaction(t(), (t() -> term()), keyword()) ::
          {:ok, term()} | {:error, Selecto.Error.t()}
  defdelegate transaction(selecto, callback, opts \\ []), to: Selecto.Transaction, as: :run

  @doc """
  Abort the active transaction and return its reason after rollback.

  A `Selecto.Error` is returned unchanged. Other host reasons are retained in
  `details.reason` with code `:rolled_back` and type `:transaction_rollback`.
  The default reason is `:rollback`.
  """
  @spec rollback(t()) :: no_return()
  @spec rollback(t(), term()) :: no_return()
  defdelegate rollback(selecto, reason \\ :rollback), to: Selecto.Transaction

  @doc """
  Bind another configured `Selecto` engine to an active transaction engine.

  Only the runtime connection and active transaction scope change; `target`'s
  domain, tenant scope, policy, and filters remain intact. Both engines must use
  the same database adapter, and `tx_selecto` must belong to an active
  transaction in the calling process (either a `Selecto.transaction/3` callback
  or an active host transaction).

  When `tx_selecto` comes from `Selecto.transaction/3`, failures on the joined
  engine poison and roll back the shared transaction, streams created from it
  are cleaned up on transaction teardown, and the joined engine expires with
  `:stale_transaction` once the callback returns.
  """
  @spec join_transaction(t(), t()) :: {:ok, t()} | {:error, Selecto.Error.t()}
  defdelegate join_transaction(target, tx_selecto), to: Selecto.Transaction, as: :join

  @doc """
  Same as `join_transaction/2`, raising `Selecto.Error` on refusal.
  """
  @spec join_transaction!(t(), t()) :: t()
  defdelegate join_transaction!(target, tx_selecto), to: Selecto.Transaction, as: :join!

  @doc """
  Read tenant context from query state.
  """
  @spec tenant(t()) :: map() | nil
  defdelegate tenant(selecto), to: Selecto.Tenant

  @doc """
  Apply tenant scope as required filters.
  """
  @spec apply_tenant_scope(t(), keyword()) :: t()
  defdelegate apply_tenant_scope(selecto, opts \\ []), to: Selecto.Tenant

  @doc """
  Add a required tenant filter to query state.
  """
  @spec require_tenant_filter(t(), Selecto.Types.filter()) :: t()
  @spec require_tenant_filter(t(), atom() | String.t(), term()) :: t()
  def require_tenant_filter(selecto, {_, _} = filter) do
    Selecto.Tenant.require_tenant_filter(selecto, filter)
  end

  def require_tenant_filter(selecto, tenant_field, tenant_id) do
    Selecto.Tenant.require_tenant_filter(selecto, tenant_field, tenant_id)
  end

  @doc """
  Append filters explicitly to the pre-retarget filter list.

  These filters stay attached to the original root side when using `retarget/3`.
  """
  @spec pre_retarget_filter(t(), [Selecto.Types.filter()]) :: t()
  @spec pre_retarget_filter(t(), Selecto.Types.filter()) :: t()
  defdelegate pre_retarget_filter(selecto, filters_or_filter), to: Selecto.Query

  @doc """
  Append filters explicitly to the post-retarget filter list.

  These filters apply to the retargeted target root.
  """
  @spec post_retarget_filter(t(), [Selecto.Types.filter()]) :: t()
  @spec post_retarget_filter(t(), Selecto.Types.filter()) :: t()
  defdelegate post_retarget_filter(selecto, filters_or_filter), to: Selecto.Query

  @doc """
  Read pre-retarget filters from the query set (`set.filtered`).
  """
  @spec pre_retarget_filters(t()) :: [Selecto.Types.filter()]
  defdelegate pre_retarget_filters(selecto), to: Selecto.Query

  @doc """
  Read post-retarget filters from the query set (`set.post_retarget_filters`).
  """
  @spec post_retarget_filters(t()) :: [Selecto.Types.filter()]
  defdelegate post_retarget_filters(selecto), to: Selecto.Query

  @doc """
  Return query filters from current filter buckets.

  Options:
  - `:include_post_retarget` (default: `true`)
  """
  @spec query_filters(t(), keyword()) :: [Selecto.Types.filter()]
  defdelegate query_filters(selecto, opts \\ []), to: Selecto.Query

  @doc """
  Return whether tenant scope is required for this query.
  """
  @spec tenant_required?(t(), keyword()) :: boolean()
  defdelegate tenant_required?(selecto, opts \\ []), to: Selecto.Tenant

  @doc """
  Validate tenant scope and return `:ok` or structured validation error.
  """
  @spec validate_tenant_scope(t(), keyword()) :: :ok | {:error, Selecto.Error.t()}
  defdelegate validate_tenant_scope(selecto, opts \\ []), to: Selecto.Tenant, as: :validate_scope

  @doc """
  Raise if tenant scope is required and missing.
  """
  @spec ensure_tenant_scope!(t(), keyword()) :: :ok
  defdelegate ensure_tenant_scope!(selecto, opts \\ []), to: Selecto.Tenant, as: :ensure_scope!

  @doc """
  Add to the Order By clause.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.order_by([asc("inserted_at"), desc("priority")])
  """
  @spec order_by(t(), [Selecto.Types.order_spec()]) :: t()
  @spec order_by(t(), Selecto.Types.order_spec()) :: t()
  defdelegate order_by(selecto, orders), to: Selecto.Query

  @doc """
  Add to the Group By clause.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.group_by(["customer.name"])
      |> Selecto.group_by(rollup(["status"]))

      # every combination of the dimensions, with the GROUPING() marker
      selecto
      |> Selecto.select(["region", "channel", {:count}, {:field, {:grouping, ["region", "channel"]}, "marker"}])
      |> Selecto.group_by(cube(["region", "channel"]))

      # explicit grouping sets; [] is the grand total
      selecto |> Selecto.group_by(grouping_sets([["region"], ["channel"], []]))

  A cube or grouping sets must be the query's only grouping; malformed ones
  raise `ArgumentError`. See `Selecto.GroupingSets` for the limits and for
  the refusals made when the query is compiled.
  """
  @spec group_by(t(), [Selecto.Types.field_name()]) :: t()
  @spec group_by(t(), Selecto.Types.field_name()) :: t()
  defdelegate group_by(selecto, groups), to: Selecto.Query

  @doc """
  The query's grouping dimensions and grouping sets, each set as positions
  into the dimensions, for any grouping mode (no SQL is involved):

      selecto |> Selecto.group_by(cube(["region", "channel"])) |> Selecto.grouping_set_positions()
      #=> %{dimensions: ["region", "channel"], sets: [[0, 1], [0], [1], []]}

      selecto |> Selecto.group_by(rollup(["region", "channel"])) |> Selecto.grouping_set_positions()
      #=> %{dimensions: ["region", "channel"], sets: [[0, 1], [0], []]}

  See `Selecto.GroupingSets.positions/1`.
  """
  @spec grouping_set_positions(t()) :: Selecto.GroupingSets.expansion()
  defdelegate grouping_set_positions(selecto), to: Selecto.GroupingSets, as: :positions

  @doc """
  Limit the number of rows returned by the query.

  ## Examples

      # Limit to 10 rows
      selecto |> Selecto.limit(10)

      # Limit with offset for pagination
      selecto |> Selecto.limit(10) |> Selecto.offset(20)
  """
  @spec limit(t(), non_neg_integer()) :: t()
  defdelegate limit(selecto, limit_value), to: Selecto.Query

  @doc """
  Set the offset for the query results.

  ## Examples

      # Skip first 20 rows
      selecto |> Selecto.offset(20)

      # Pagination: page 3 with 10 items per page
      selecto |> Selecto.limit(10) |> Selecto.offset(20)
  """
  @spec offset(t(), non_neg_integer()) :: t()
  defdelegate offset(selecto, offset_value), to: Selecto.Query

  @doc "Remove root LIMIT and OFFSET while preserving the filtered query."
  defdelegate unpaginate(selecto), to: Selecto.Query

  @doc "Build an unpaginated root-row count input while preserving membership filters."
  defdelegate root_count_query(selecto, field), to: Selecto.Query

  @doc "Keep authorized root membership for a page or the full filtered set."
  defdelegate root_membership_query(selecto, field, scope), to: Selecto.Query

  @doc """
  Retarget the query to focus on a different table while preserving existing context.

  This allows you to retarget a Selecto query from the source table to any joined
  table, while preserving existing filters through subqueries.

  ## Examples

      # Retarget from events to orders while preserving event filters
      selecto
      |> Selecto.filter([{"event_id", 123}])
      |> Selecto.retarget("attendees.orders")
      |> Selecto.select(["product_name", "quantity"])

  ## Options

  - `:strategy` - Context subquery strategy: `:in` (default) or `:exists`.

  Invalid targets or options raise `Selecto.Retarget.Error`.

  See `Selecto.Retarget` module for more details.
  """
  def retarget(selecto, target_schema, opts \\ []) do
    Selecto.Retarget.retarget(selecto, target_schema, opts)
  end

  @doc """
  Add subselect fields to return related data as aggregated arrays.

  This prevents result set denormalization while maintaining relational context
  by returning related data in adapter-supported collection formats.

  ## Examples

      # Basic subselect - get orders as JSON for each attendee
      selecto
      |> Selecto.select(["attendee.name"])
      |> Selecto.subselect(["order.product_name", "order.quantity"])

      # With custom configuration
      selecto
      |> Selecto.subselect([
           %{
             fields: ["product_name", "quantity"],
             target_schema: :order,
             format: :json_agg,
             alias: "order_items"
           }
         ])

  ## Options

  - `:format` - Aggregation format (`:json_agg`, `:array_agg`, `:string_agg`, `:count`)
  - `:alias_prefix` - Prefix for generated field aliases

  See `Selecto.Subselect` module for more details.
  """
  def subselect(selecto, field_specs, opts \\ []) do
    Selecto.Subselect.subselect(selecto, field_specs, opts)
  end

  @spec gen_sql(t(), keyword()) :: {String.t(), list(), list()}
  def gen_sql(selecto, opts) do
    sql = Selecto.Tenant.Prefix.compile(selecto, fn -> Sql.build(selecto, opts) end)
    ensure_gen_sql_tenant_scope!(selecto, opts)
    sql
  end

  @doc false
  # gen_sql/2, also returning the joins the query resolved in join order (nil
  # for set operations). The executor's complexity check reads them instead
  # of resolving the joins again.
  @spec gen_sql_with_joins(t(), keyword()) :: {String.t(), list(), list(), list() | nil}
  def gen_sql_with_joins(selecto, opts) do
    compiled =
      Selecto.Tenant.Prefix.compile(selecto, fn -> Sql.build_with_joins(selecto, opts) end)

    ensure_gen_sql_tenant_scope!(selecto, opts)
    compiled
  end

  # A required, mismatched or ambiguous tenant scope fails closed here as in
  # to_sql/2 and execute/2; `validate_tenant: false` opts out explicitly.
  defp ensure_gen_sql_tenant_scope!(selecto, opts) do
    if Keyword.get(opts, :validate_tenant, true) do
      Selecto.Tenant.ensure_scope!(selecto, opts)
    end
  end

  @doc """
    Generate and run the query, returning {:ok, result} or {:error, reason}.

    Non-raising version that returns tagged tuples for better error handling.
    Result format: {:ok, {rows, columns, aliases}} | {:error, reason}

    ## Examples

        case Selecto.execute(selecto) do
          {:ok, {rows, columns, aliases}} ->
            # Handle successful query
            process_results(rows, columns)
          {:error, reason} ->
            # Handle database error
            Logger.error("Query failed: \#{inspect(reason)}")
        end
  """
  @spec execute(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          Selecto.Types.safe_execute_result()
  def execute(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_execute_opts!(opts)

    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           :ok <- Selecto.Tenant.Prefix.execution(selecto, opts) do
        if Selecto.Tenant.rehearsal?(selecto),
          do: Selecto.Tenant.rehearsed(selecto, {:ok, {[], [], []}}),
          else:
            Selecto.Executor.execute(selecto, Selecto.Tenant.merge_execution_opts(selecto, opts))
      end

    Selecto.Error.public_result(selecto, result)
  end

  @doc """
  Execute a query and return results with metadata including SQL, params, and execution time.

  ## Parameters

  - `selecto` - The Selecto struct containing connection and query info
  - `opts` - Execution options

  ## Returns

  - `{:ok, result, metadata}` - Successful execution with results and metadata
  - `{:error, error}` - Execution failure with detailed error

  The metadata map includes:
  - `:sql` - The generated SQL query string
  - `:params` - The query parameters
  - `:execution_time` - Query execution time in milliseconds

  ## Examples

      case Selecto.execute_with_metadata(selecto) do
        {:ok, {rows, columns, aliases}, _metadata} ->
          # Process successful results with metadata
          handle_results(rows, columns, aliases)
        {:error, error} ->
          # Handle database error
          Logger.error("Query failed: \#{inspect(error)}")
      end
  """
  @spec execute_with_metadata(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          {:ok, Selecto.Types.execute_result(), map()} | {:error, Selecto.Error.t()}
  def execute_with_metadata(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_execute_opts!(opts)

    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           :ok <- Selecto.Tenant.Prefix.execution(selecto, opts) do
        if Selecto.Tenant.rehearsal?(selecto),
          do: Selecto.Tenant.rehearsed(selecto, {:ok, {[], [], []}, %{}}),
          else:
            Selecto.Executor.execute_with_metadata(
              selecto,
              Selecto.Tenant.merge_execution_opts(selecto, opts)
            )
      end

    Selecto.Error.public_result(selecto, result)
  end

  @doc """
  Execute an exact count of the rows produced by an unpaginated query.

  This preserves the query's filters and grouping by counting its compiled SQL
  as a derived table. Metadata includes the count SQL, parameters, and timing.
  """
  @spec execute_count_with_metadata(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          {:ok, non_neg_integer(), map()} | {:error, Selecto.Error.t()}
  def execute_count_with_metadata(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_execute_opts!(opts)

    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           :ok <- Selecto.Tenant.Prefix.execution(selecto, opts) do
        if Selecto.Tenant.rehearsal?(selecto),
          do: Selecto.Tenant.rehearsed(selecto, {:ok, 0, %{}}),
          else:
            Selecto.Executor.execute_count_with_metadata(
              selecto,
              Selecto.Tenant.merge_execution_opts(selecto, opts)
            )
      end

    Selecto.Error.public_result(selecto, result)
  end

  @doc "Execute a database-side sum over one named projection of a governed query."
  @spec execute_projection_sum_with_metadata(t(), binary(), Selecto.Types.execute_options()) ::
          {:ok, term(), map()} | {:error, Selecto.Error.t()}
  def execute_projection_sum_with_metadata(selecto, column, opts \\ []) do
    Selecto.OptionsValidator.validate_execute_opts!(opts)

    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           :ok <- Selecto.Tenant.Prefix.execution(selecto, opts) do
        Selecto.Executor.execute_projection_sum_with_metadata(
          selecto,
          column,
          Selecto.Tenant.merge_execution_opts(selecto, opts)
        )
      end

    Selecto.Error.public_result(selecto, result)
  end

  @doc """
  Execute a query as a database-backed stream.

  Returns a stream of `{row, columns, aliases}` tuples for incremental result
  consumption.

  ## Options

  - `:max_rows` - adapter stream batch-size hint (default `500`)
  - `:receive_timeout` - stream consumer wait timeout in ms (default `60000`)
  - `:queue_timeout` - internal task yield timeout in ms (default `100`)
  - `:stream_timeout` - transaction timeout for cursor execution (default `30000`)

  ## Notes

  - Streaming requires `adapter.stream/4` support.
  - The configured adapter owns cursor, transaction, pool, and repository
    semantics and returns structured errors for unsupported runtime contexts.
  - A failure before the stream is returned comes back as `{:error, error}`.
    Once `{:ok, stream}` is returned, a failure while the stream is enumerated
    (a parameter the driver cannot encode, a server error, a timeout) raises
    `Selecto.Error`, whose `type`, `message` and `details` are those of
    the `Selecto.Error` the non-stream entry points return for the same failure.
  - On a transaction engine, enumeration and resumed continuations stay within
    that engine's process and lifetime. Any suspended native resource is halted
    before the scope commits or rolls back.
  """
  @spec execute_stream(Selecto.Types.t(), keyword()) :: Selecto.Types.safe_execute_stream_result()
  def execute_stream(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_execute_opts!(opts)

    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           :ok <- Selecto.Tenant.Prefix.execution(selecto, opts) do
        Selecto.Executor.execute_stream(
          selecto,
          Selecto.Tenant.merge_execution_opts(selecto, opts)
        )
      end

    result = Selecto.Transaction.scope_stream(selecto, result)
    Selecto.Error.public_result(selecto, result)
  end

  @doc """
  Execute a query as a database-backed stream of row batches.

  Like `execute_stream/2` (same options, admission, tenant scope, read clock,
  transaction scope and error contract), but each element is one batch,
  `{rows, columns, aliases}`, in the shape `execute/2` returns: `rows` is a
  list of at most `:max_rows` rows (default `500`), each a list of cells in
  selection order. Batches are never empty, and concatenating every batch's
  rows yields exactly the rows `execute/2` returns for the same query.

  An adapter that declares `supports?(:stream_batches)` hands its driver's
  batches over whole (PostgreSQL: one `Postgrex.stream/4` portal fetch per
  batch), so a consumer such as a CSV export holds one batch at a time and
  pays one hand-off per batch rather than per row. Any other stream-capable
  adapter (or a provider) is batched from its row stream.
  """
  @spec stream_batches(Selecto.Types.t(), keyword()) ::
          Selecto.Types.safe_execute_stream_result()
  def stream_batches(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_execute_opts!(opts)

    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           :ok <- Selecto.Tenant.Prefix.execution(selecto, opts) do
        Selecto.Executor.stream_batches(
          selecto,
          Selecto.Tenant.merge_execution_opts(selecto, opts)
        )
      end

    result = Selecto.Transaction.scope_stream(selecto, result)
    Selecto.Error.public_result(selecto, result)
  end

  @doc """
    Execute a query expecting exactly one row, returning `{:ok, {row, aliases}}`
    or `{:error, %Selecto.Error{}}`.

    Useful for queries that should return a single record (e.g., with LIMIT 1 or aggregate functions).
    Returns an error if zero rows or multiple rows are returned.

    ## Examples

        case Selecto.execute_one(selecto) do
          {:ok, {row, aliases}} ->
            # Handle single row result
            process_single_result(row, aliases)
          {:error, %Selecto.Error{type: :no_results}} ->
            # Handle case where no rows were found
          {:error, %Selecto.Error{type: :multiple_results}} ->
            # Handle case where multiple rows were found
          {:error, error} ->
            # Handle database or other errors
        end
  """
  @spec execute_one(Selecto.Types.t(), Selecto.Types.execute_options()) ::
          Selecto.Types.safe_execute_one_result()
  def execute_one(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_execute_opts!(opts)

    result =
      with :ok <- Selecto.Transaction.validate_scope(selecto),
           :ok <- Selecto.Tenant.Prefix.execution(selecto, opts) do
        Selecto.Executor.execute_one(selecto, Selecto.Tenant.merge_execution_opts(selecto, opts))
      end

    Selecto.Error.public_result(selecto, result)
  end

  @doc """
  Generate SQL without executing - useful for debugging and caching.

  Supports optional readability controls:
  - `pretty: true`
  - `highlight: :ansi | :markdown`
  """
  @spec to_sql(t(), keyword()) :: {String.t(), list()}
  def to_sql(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_to_sql_opts!(opts)
    Selecto.Query.to_sql(selecto, opts)
  end

  @doc """
  Format SQL output for readability.
  """
  @spec format_sql(String.t(), keyword()) :: String.t()
  defdelegate format_sql(sql, opts \\ []), to: Selecto.SQL.Formatter, as: :format

  @doc """
  Apply optional highlighting to SQL (`:ansi` or `:markdown`).
  """
  @spec highlight_sql(String.t(), :ansi | :markdown | nil) :: String.t()
  defdelegate highlight_sql(sql, style), to: Selecto.SQL.Formatter, as: :highlight

  @doc """
  Run EXPLAIN for a query and return plan details.
  """
  @spec explain(t(), keyword()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  def explain(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_diagnostic_opts!(opts)
    Selecto.Diagnostics.explain(selecto, opts)
  end

  @doc """
  Run EXPLAIN ANALYZE for a query and return plan details.
  """
  @spec explain_analyze(t(), keyword()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  def explain_analyze(selecto, opts \\ []) do
    Selecto.OptionsValidator.validate_diagnostic_opts!(opts)
    Selecto.Diagnostics.explain_analyze(selecto, opts)
  end

  @doc """
  Add a window function to the query.

  Window functions provide analytical capabilities over a set of rows related to
  the current row, without grouping rows into a single result. The fields a
  window reads, in its function, `partition_by` and `order_by`, are fields of
  the query, written as `select/2` writes them; give a declared name as it is,
  without quotes. SQL text is refused.

  ## Examples

      # Add row numbers within each category
      selecto |> Selecto.window_function(:row_number,
        over: [partition_by: ["category"], order_by: ["created_at"]])

      # Calculate running total
      selecto |> Selecto.window_function(:sum, ["amount"],
        over: [partition_by: ["user_id"], order_by: ["date"]],
        as: "running_total")

      # Get previous value for comparison
      selecto |> Selecto.window_function(:lag, ["amount", 1],
        over: [partition_by: ["user_id"], order_by: ["date"]],
        as: "prev_amount")
  """
  def window_function(selecto, function, arguments \\ [], options) do
    Selecto.Window.add_window_function(selecto, function, arguments, options)
  end

  @doc """
  Define a named window, written as `WINDOW name AS (...)`.

  Window functions refer to it with `over: name`, or extend it with
  `over: [window: name, order_by: ..., frame: ...]`. Another named window can
  build on it with `window: name`.

  ## Examples

      selecto
      |> Selecto.window(:by_region, partition_by: ["region"], order_by: [{"amount", :desc}])
      |> Selecto.window_function(:rank, over: :by_region, as: "region_rank")
      |> Selecto.window_function(:sum, ["amount"],
        over: [window: :by_region, frame: {:rows, :unbounded_preceding, :current_row}],
        as: "running_total")
  """
  def window(selecto, name, options \\ []) do
    Selecto.Window.define_window(selecto, name, options)
  end

  @doc """
  Filter rows on window function results (`QUALIFY`), naming each window by
  its `as:` alias.

  DuckDB writes a native `QUALIFY`; other adapters filter a derived table. See
  `Selecto.Window.add_qualify/2` for the filter forms.

  ## Examples

      # Top three orders per region
      selecto
      |> Selecto.window_function(:row_number,
        over: [partition_by: ["region"], order_by: [{"amount", :desc}]], as: "rn")
      |> Selecto.qualify([{"rn", {:<=, 3}}])
  """
  def qualify(selecto, filters) do
    Selecto.Window.add_qualify(selecto, filters)
  end

  @doc """
  Sample the query's root relation with a governed `TABLESAMPLE`.

  The sample is taken where the root relation is read, before joins,
  filters and grouping. A `seed:` makes it `REPEATABLE`: the same seed
  returns the same rows while the table's storage is unchanged. See
  `Selecto.Reproducibility` for every option and adapter.

  ## Options

    * `:method` - `:bernoulli` (default), `:system`, or `:reservoir`
      (DuckDB only)
    * `:percent` - a finite number in `(0, 100]` (Bernoulli and System)
    * `:rows` - a positive integer (reservoir)
    * `:seed` - an integer in `[0, 2_147_483_647]`
    * `:repeatable` - `true` requires `:seed`
    * `:bind` - `:literal` (default) or `:param` (PostgreSQL)

  ## Examples

      # FROM "events" "selecto_root" TABLESAMPLE BERNOULLI (25) REPEATABLE (42)
      selecto |> Selecto.tablesample(method: :bernoulli, percent: 25, seed: 42)

      # FROM "events" "selecto_root" TABLESAMPLE SYSTEM (50)
      selecto |> Selecto.tablesample(method: :system, percent: 50)
  """
  @spec tablesample(t(), keyword()) :: t()
  def tablesample(selecto, opts) do
    Selecto.Reproducibility.tablesample(selecto, opts)
  end

  @doc """
  Opt the query into a parallel floating-point determinism mode.

  `parallel_float: :ordered` compiles float `SUM`/`AVG`/`STDDEV`/`VARIANCE`
  as ordered aggregates (`SUM(x ORDER BY x)`, or `order_key:` fields);
  `:numeric` accumulates them exactly (`CAST(SUM(CAST(x AS NUMERIC)) AS
  DOUBLE PRECISION)`); `:single_worker` leaves the SQL unchanged and has
  `Selecto.Reproducibility.run/3` disable parallel workers for the
  transaction. See `Selecto.Reproducibility` for why parallel plans make
  float aggregates non-reproducible.

  ## Examples

      selecto
      |> Selecto.reproducibility(parallel_float: :numeric)
      |> Selecto.select([{:sum, "reading"}])
  """
  @spec reproducibility(t(), keyword()) :: t()
  def reproducibility(selecto, opts) do
    Selecto.Reproducibility.configure(selecto, opts)
  end

  @doc """
  Add an UNNEST operation to expand array columns into rows.

  UNNEST transforms array values into a set of rows, one for each array element.
  Can optionally include ordinality to track position in the array.

  ## Examples

      # Basic unnest
      selecto |> Selecto.unnest("tags", as: "tag")

      # Unnest with ordinality (includes position)
      selecto |> Selecto.unnest("tags", as: "tag", ordinality: "tag_position")

      # Multiple unnests (will be cross-joined)
      selecto
      |> Selecto.unnest("tags", as: "tag")
      |> Selecto.unnest("categories", as: "category")
  """
  def unnest(selecto, array_field, opts \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :unnest)
    :ok = Selecto.Policy.ensure_source_origin_allowed!(selecto, :unnest, opts)
    public_opts = Selecto.Policy.strip_internal_options(opts)
    array_field = Names.selectors(selecto, array_field)
    Selecto.QueryValidator.validate_unnest_source!(selecto, array_field)

    alias_name = Keyword.get(public_opts, :as, "unnested_#{array_field}")
    ordinality = Keyword.get(public_opts, :ordinality)
    :ok = Names.refuse_source!(selecto, alias_name)

    unnest_spec = %{
      field: array_field,
      alias: alias_name,
      ordinality: ordinality
    }

    current_unnests = Map.get(selecto.set, :unnest, [])
    updated_selecto = put_in(selecto.set[:unnest], current_unnests ++ [unnest_spec])

    # Register the unnested field in the configuration
    # This allows it to be selected and used in GROUP BY
    current_columns = Map.get(updated_selecto.config, :columns, %{})

    # Add the unnested field as a column
    # The table function names its columns `value` and the ordinality alias
    # (`AS alias(value, ordinality)`), so the registered columns address them.
    unnested_column = %{
      name: alias_name,
      field: "value",
      requires_join: alias_name,
      # Default type for unnested array elements
      type: :text
    }

    # Also add ordinality column if requested
    columns_to_add =
      if ordinality do
        %{
          alias_name => unnested_column,
          "#{alias_name}_ordinality" => %{
            name: "#{alias_name}_ordinality",
            field: to_string(ordinality),
            requires_join: alias_name,
            select: sqlite_unnest_ordinality(selecto, alias_name),
            type: :integer
          }
        }
      else
        %{alias_name => unnested_column}
      end

    put_in(updated_selecto.config[:columns], Map.merge(current_columns, columns_to_add))
  end

  defp sqlite_unnest_ordinality(selecto, alias_name) do
    if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite do
      alias_sql = Selecto.SqlName.name(selecto.adapter, to_string(alias_name))
      key_sql = Selecto.SqlName.name(selecto.adapter, "key")
      "(#{alias_sql}.#{key_sql} + 1)"
    end
  end

  @doc """
  Add a MySQL `JSON_TABLE` rowset expansion to the query.

  This helper projects JSON-derived rows as a joinable rowset and registers the
  projected columns into the query config so they can be selected and filtered
  with qualified field references such as `item_rows.sku`.
  """
  @spec json_table(t(), atom() | String.t(), keyword() | map()) :: t()
  def json_table(selecto, source_field, opts \\ [])

  def json_table(selecto, source_field, opts) when is_map(opts) do
    json_table(selecto, source_field, Enum.into(opts, []))
  end

  def json_table(selecto, source_field, opts) when is_list(opts) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :json_table)
    source_field = Names.fields(selecto, source_field)
    Selecto.QueryValidator.validate_table_source!(selecto, source_field)

    alias_name = opts |> Keyword.fetch!(:as) |> to_string()
    path = Keyword.get(opts, :path, "$[*]")
    join_type = Keyword.get(opts, :join_type, :inner)

    columns =
      opts
      |> Keyword.fetch!(:columns)
      |> Enum.map(&normalize_json_table_column!/1)

    table_function =
      {:json_table, normalize_json_table_source(source_field), path, columns}

    selecto
    |> Selecto.lateral_join(join_type, table_function, alias_name)
    |> register_json_table_columns(alias_name, columns)
    |> upsert_lateral_by_alias(alias_name)
  end

  @doc """
  Add a SQLite JSON rowset expansion using `json_each` or `json_tree`.

  This helper registers the standard SQLite JSON rowset columns so they can be
  selected and filtered with qualified references such as `item_rows.value`.
  """
  @spec json_rowset(t(), atom() | String.t(), keyword() | map()) :: t()
  def json_rowset(selecto, source_field, opts \\ [])

  def json_rowset(selecto, source_field, opts) when is_map(opts) do
    json_rowset(selecto, source_field, Enum.into(opts, []))
  end

  def json_rowset(selecto, source_field, opts) when is_list(opts) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :json_rowset)
    source_field = Names.fields(selecto, source_field)
    Selecto.QueryValidator.validate_table_source!(selecto, source_field)

    alias_name = opts |> Keyword.fetch!(:as) |> to_string()
    path = Keyword.get(opts, :path)
    join_type = Keyword.get(opts, :join_type, :inner)
    function_name = Keyword.get(opts, :function, :json_each)

    table_function =
      case function_name do
        :json_each ->
          {:json_each, normalize_json_table_source(source_field), path}

        :json_tree ->
          {:json_tree, normalize_json_table_source(source_field), path}

        other ->
          raise ArgumentError,
                "SQLite JSON rowset function must be :json_each or :json_tree. Got: #{inspect(other)}"
      end

    selecto
    |> Selecto.lateral_join(join_type, table_function, alias_name)
    |> register_sqlite_json_rowset_columns(alias_name)
    |> upsert_lateral_by_alias(alias_name)
  end

  @doc """
  Add an adapter-aware text-search rank selector.

  This is the shared entry point for ranking support. Adapters can map it onto
  their native ranking primitives where available. The search text is bound as
  a parameter. Order by the rank through its `:as` alias (default `"fts_rank"`):

      selecto
      |> Selecto.text_search_rank(["search_document"], query: "lathe", as: "score")
      |> Selecto.order_by(Selecto.Expr.desc("score"))
  """
  @spec text_search_rank(t(), atom() | String.t() | [atom() | String.t()], keyword() | map()) ::
          t()
  def text_search_rank(selecto, fields, opts \\ []),
    do: Selecto.TextSearch.text_search_rank(selecto, fields, opts)

  @doc """
  Apply a named UNNEST preset from `domain.query_members.unnests`.

  ## Examples

      selecto
      |> Selecto.with_unnest(:product_tags)
  """
  @spec with_unnest(t(), atom() | String.t(), keyword() | map()) :: t()
  def with_unnest(selecto, member_id, opts \\ [])

  def with_unnest(selecto, member_id, opts)
      when (is_atom(member_id) or is_binary(member_id)) and (is_list(opts) or is_map(opts)) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_unnest)
    normalized_overrides = QueryMembers.normalize_opts(opts)
    {member_name, raw_spec} = QueryMembers.fetch!(selecto, :unnests, member_id)
    spec = QueryMembers.normalize_spec(raw_spec)

    :ok =
      Selecto.Policy.ensure_named_member_allowed!(
        selecto,
        :unnests,
        member_name,
        normalized_overrides
      )

    array_field =
      Keyword.get(
        normalized_overrides,
        :array_field,
        Keyword.get(
          normalized_overrides,
          :field,
          QueryMembers.map_get(spec, :array_field, :field)
        )
      )

    if is_nil(array_field) do
      raise ArgumentError,
            "Named UNNEST '#{member_name}' requires :array_field (or :field)."
    end

    alias_name =
      normalized_overrides
      |> Keyword.get(
        :as,
        Keyword.get(normalized_overrides, :alias, Keyword.get(normalized_overrides, :alias_name))
      ) || QueryMembers.values_member_alias(spec) || "unnested_#{array_field}"

    ordinality = Keyword.get(normalized_overrides, :ordinality, Map.get(spec, :ordinality))

    default_options =
      QueryMembers.ensure_keyword_opts(Map.get(spec, :options, []), :unnests, member_name)

    override_options =
      normalized_overrides
      |> Keyword.drop([
        :array_field,
        :field,
        :as,
        :alias,
        :alias_name,
        :ordinality,
        :options
      ])

    override_nested_options =
      QueryMembers.ensure_keyword_opts(
        Keyword.get(normalized_overrides, :options, :__missing__),
        :unnests,
        member_name
      )

    unnest_opts =
      default_options
      |> Keyword.put(:as, to_string(alias_name))
      |> QueryMembers.maybe_put_keyword(:ordinality, ordinality)
      |> Keyword.merge(override_options)
      |> Keyword.merge(override_nested_options)
      |> Selecto.Policy.put_member_origin(:unnests, member_name)

    selecto
    |> Selecto.Policy.record_named_member(:unnests, member_name)
    |> Selecto.unnest(array_field, unnest_opts)
    |> upsert_unnest_by_alias(to_string(alias_name))
  end

  defp upsert_unnest_by_alias(selecto, alias_name) do
    unnests = Map.get(selecto.set, :unnest, [])
    {matching, others} = Enum.split_with(unnests, &(Map.get(&1, :alias) == alias_name))

    case matching do
      [] ->
        selecto

      _ ->
        put_in(selecto.set[:unnest], others ++ [List.last(matching)])
    end
  end

  # DUPLICATE REMOVED - Consolidated with the version below that uses Advanced.CTE
  # This version accepted (selecto, cte_name, base_fn, recursive_fn, opts)
  # The consolidated version below now handles both parameter formats

  # DUPLICATE REMOVED - Consolidated with the version below that uses Advanced.LateralJoin
  # This version accepted (selecto, lateral_source, opts)
  # The consolidated version below now handles both parameter formats

  @doc """
  Create a UNION set operation between two queries.

  Combines results from multiple queries using UNION or UNION ALL.
  All queries must have compatible column counts and types, and be configured on
  the same connection: a statement runs on one (`:connection_mismatch`).
  The combined query remains composable with `order_by/2`, `limit/2`, and
  `offset/2`, and with further set operations. Other query mutations are
  rejected because a set result is a terminal structural query; outer ordering
  must reference a selected output column.

  ## Options

  - `:all` - Use UNION ALL to include duplicates (default: false)
  - `:column_mapping` - `{left, right}` names of columns that are paired. Columns
    always combine by position; a pair at different positions is refused

  ## Examples

      # Basic UNION (removes duplicates)
      query1 |> Selecto.union(query2)

      # UNION ALL (includes duplicates, faster)
      query1 |> Selecto.union(query2, all: true)

      # UNION with column mapping
      customers |> Selecto.union(vendors,
        column_mapping: [
          {"name", "company_name"},
          {"email", "contact_email"}
        ]
      )
  """
  def union(left_query, right_query, opts \\ []) do
    Selecto.SetOperations.union(left_query, right_query, opts)
  end

  @doc """
  Create an INTERSECT set operation between two queries.

  Returns only rows that appear in both queries.
  The combined query remains composable with `order_by/2`, `limit/2`, and
  `offset/2`, and with further set operations. Other query mutations are
  rejected because a set result is a terminal structural query; outer ordering
  must reference a selected output column.

  ## Options

  - `:all` - Use INTERSECT ALL to include duplicate intersections (default: false)
  - `:column_mapping` - `{left, right}` names of columns that are paired. Columns
    always combine by position; a pair at different positions is refused

  ## Examples

      # Find users who are both active and premium
      active_users |> Selecto.intersect(premium_users)

      # Include duplicate intersections
      query1 |> Selecto.intersect(query2, all: true)
  """
  def intersect(left_query, right_query, opts \\ []) do
    Selecto.SetOperations.intersect(left_query, right_query, opts)
  end

  @doc """
  Create an EXCEPT set operation between two queries.

  Returns rows from the first query that don't appear in the second query.
  The combined query remains composable with `order_by/2`, `limit/2`, and
  `offset/2`, and with further set operations. Other query mutations are
  rejected because a set result is a terminal structural query; outer ordering
  must reference a selected output column.

  ## Options

  - `:all` - Use EXCEPT ALL to include duplicates in difference (default: false)
  - `:column_mapping` - `{left, right}` names of columns that are paired. Columns
    always combine by position; a pair at different positions is refused

  ## Examples

      # Find free users (all users except premium)
      all_users |> Selecto.except(premium_users)

      # Include duplicates in difference
      query1 |> Selecto.except(query2, all: true)
  """
  def except(left_query, right_query, opts \\ []) do
    Selecto.SetOperations.except(left_query, right_query, opts)
  end

  @doc """
  Add a LATERAL join to the query.

  LATERAL joins allow the right side of the join to reference columns from the
  left side, enabling powerful correlated subquery patterns.

  ## Parameters

  - `join_type` - Type of join (`:left`, `:inner`, `:cross`, `:right`, `:full`).
    `:cross` takes no join condition and drops rows whose subquery is empty
  - `subquery_builder_or_function` - Function that builds correlated subquery or table function tuple.
    A read that the function runs takes the outer read's clock and ignores its own `timezone`.
  - `alias_name` - Alias for the LATERAL join results
  - `opts` - Additional options. `preserve_projection_aliases: true` publishes
    authored projection aliases and stable names for anonymous expressions in
    a direct subquery lateral; it defaults to `false`. Use
    `Selecto.Expr.lateral_field/2` to reference these derived columns.

  ## Examples

      # LATERAL join with correlated subquery
      selecto
      |> Selecto.lateral_join(
        :left,
        fn base_query ->
          Selecto.configure!(rental_domain, connection)
          |> Selecto.select([{:func, "COUNT", ["*"], as: "rental_count"}])
          |> Selecto.filter([{"customer_id", {:ref, "customer.customer_id"}}])
          |> Selecto.limit(5)
        end,
        "recent_rentals"
      )

      # LATERAL join with table function
      selecto
      |> Selecto.lateral_join(
        :inner,
        {:unnest, "film.special_features"},
        "features"
      )

      # LATERAL join with an adapter-supported table function
      selecto
      |> Selecto.lateral_join(
        :inner,
        {:function, :configured_row_source, [1, 10]},
        "numbers"
      )
  """
  # Consolidated version that handles both parameter formats:
  # 1. (selecto, lateral_source, opts) - where opts contains :as and :type
  # 2. (selecto, join_type, subquery_builder_or_function, alias_name, opts)
  def lateral_join(selecto, arg2, arg3 \\ [], arg4 \\ nil, arg5 \\ []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :lateral_join)

    # Determine which parameter format is being used
    {join_type, subquery_builder_or_function, alias_name, opts} =
      case {arg2, arg3, arg4, arg5} do
        # Format 1: (selecto, lateral_source, opts)
        {lateral_source, opts, nil, []} when is_list(opts) ->
          alias_name = Keyword.fetch!(opts, :as)
          join_type = Keyword.get(opts, :type, :left)
          {join_type, lateral_source, alias_name, opts}

        # Format 2: (selecto, join_type, subquery_builder_or_function, alias_name, opts)
        {join_type, subquery_builder_or_function, alias_name, opts} ->
          {join_type, subquery_builder_or_function, alias_name, opts}
      end

    :ok = Names.refuse_source!(selecto, alias_name)
    :ok = Selecto.Policy.ensure_source_origin_allowed!(selecto, :lateral, opts)
    public_opts = Selecto.Policy.strip_internal_options(opts)

    subquery_builder_or_function = Names.table_function(selecto, subquery_builder_or_function)

    # Handle different lateral source types
    lateral_spec =
      case subquery_builder_or_function do
        # Handle inline spec format from old version
        {:function, func_name, args, returns: returns} ->
          %{
            type: :table_function,
            function: func_name,
            arguments: args,
            returns: returns,
            alias: alias_name,
            join_type: join_type
          }

        {:udf_table, function_id, _args} = udf_table ->
          validate_lateral_udf!(selecto, function_id)
          LateralJoin.create_lateral_join(join_type, udf_table, alias_name, public_opts)

        # For other cases, use Advanced.LateralJoin
        _ ->
          LateralJoin.create_lateral_join(
            join_type,
            subquery_builder_or_function,
            alias_name,
            public_opts
          )
      end

    # Validate correlations
    case LateralJoin.validate_correlations(lateral_spec, selecto) do
      {:ok, validated_spec} ->
        selecto =
          maybe_register_lateral_source_columns(
            selecto,
            subquery_builder_or_function,
            to_string(alias_name),
            public_opts
          )
          |> maybe_register_data_lateral_columns(
            validated_spec.output_columns,
            to_string(alias_name)
          )

        # Add to selecto set
        current_lateral_joins = Map.get(selecto.set, :lateral_joins, [])
        updated_lateral_joins = current_lateral_joins ++ [validated_spec]

        put_in(selecto.set[:lateral_joins], updated_lateral_joins)

      {:error, correlation_error} ->
        raise correlation_error
    end
  end

  defp validate_lateral_udf!(selecto, function_id) do
    case Selecto.UDF.fetch(selecto, function_id) do
      {:ok, spec} ->
        validate_lateral_udf_spec!(function_id, spec)

      :error ->
        raise ArgumentError, "Unknown UDF '#{Selecto.UDF.normalize_id(function_id)}'"
    end
  end

  defp validate_lateral_udf_spec!(function_id, spec) do
    kind = Map.get(spec, :kind) || Map.get(spec, "kind")
    allowed_in = Map.get(spec, :allowed_in) || Map.get(spec, "allowed_in") || []

    if kind != :table do
      raise ArgumentError,
            "UDF '#{Selecto.UDF.normalize_id(function_id)}' must be kind :table to be used in lateral joins"
    end

    if :lateral not in allowed_in and :query_member not in allowed_in do
      raise ArgumentError,
            "UDF '#{Selecto.UDF.normalize_id(function_id)}' is not allowed in :lateral. Allowed: #{inspect(allowed_in)}"
    end
  end

  @doc """
  Apply a LATERAL source directly or resolve a named LATERAL preset from
  `domain.query_members.laterals`.

  ## Examples

      selecto
      |> Selecto.with_lateral(:recent_rentals)

      selecto
      |> Selecto.with_lateral(:recent_rentals, join_type: :inner)

      selecto
      |> Selecto.with_lateral(Selecto.udf_table("nearby_points", ["location", 500]),
        as: "nearby_points",
        join_type: :left
      )
  """
  @spec with_lateral(t(), atom() | String.t() | t() | tuple() | function(), keyword() | map()) ::
          t()
  def with_lateral(selecto, member_id, opts \\ [])

  def with_lateral(selecto, %Selecto{} = lateral_source, opts)
      when is_list(opts) or is_map(opts) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_lateral)
    :ok = Selecto.Policy.ensure_ad_hoc_source_allowed!(selecto, :lateral)
    apply_direct_lateral(selecto, lateral_source, opts)
  end

  def with_lateral(selecto, lateral_source, opts)
      when (is_tuple(lateral_source) or is_function(lateral_source)) and
             (is_list(opts) or is_map(opts)) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_lateral)
    :ok = Selecto.Policy.ensure_ad_hoc_source_allowed!(selecto, :lateral)
    apply_direct_lateral(selecto, lateral_source, opts)
  end

  def with_lateral(selecto, member_id, opts)
      when (is_atom(member_id) or is_binary(member_id)) and (is_list(opts) or is_map(opts)) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_lateral)
    normalized_overrides = QueryMembers.normalize_opts(opts)
    {member_name, raw_spec} = QueryMembers.fetch!(selecto, :laterals, member_id)
    spec = QueryMembers.normalize_spec(raw_spec)

    :ok =
      Selecto.Policy.ensure_named_member_allowed!(
        selecto,
        :laterals,
        member_name,
        normalized_overrides
      )

    lateral_source =
      Keyword.get(
        normalized_overrides,
        :query,
        Keyword.get(
          normalized_overrides,
          :source,
          Keyword.get(
            normalized_overrides,
            :lateral_source,
            QueryMembers.map_get(spec, :query, :source, :lateral_source)
          )
        )
      )

    lateral_source = QueryMembers.normalize_lateral_source!(lateral_source, selecto, member_name)

    alias_name =
      QueryMembers.resolve_alias_name(
        normalized_overrides,
        QueryMembers.values_member_alias(spec) || member_name
      )

    join_type =
      Keyword.get(
        normalized_overrides,
        :join_type,
        Keyword.get(
          normalized_overrides,
          :type,
          QueryMembers.map_get(spec, :join_type, :type) || :left
        )
      )

    join_type = QueryMembers.normalize_lateral_join_type!(join_type, member_name)

    default_options =
      QueryMembers.ensure_keyword_opts(Map.get(spec, :options, []), :laterals, member_name)

    override_options =
      QueryMembers.merge_member_options(
        normalized_overrides,
        :laterals,
        member_name,
        [:query, :source, :lateral_source, :as, :alias, :alias_name, :join_type, :type]
      )

    lateral_opts =
      default_options
      |> Keyword.merge(override_options)
      |> Selecto.Policy.put_member_origin(:laterals, member_name)

    selecto
    |> Selecto.Policy.record_named_member(:laterals, member_name)
    |> Selecto.lateral_join(join_type, lateral_source, to_string(alias_name), lateral_opts)
    |> maybe_register_lateral_source_columns(lateral_source, to_string(alias_name), lateral_opts)
    |> maybe_register_data_lateral_columns(Map.get(spec, :data_columns), to_string(alias_name))
    |> upsert_lateral_by_alias(to_string(alias_name))
  end

  # Data members (Selecto.QueryMembers.Data) declare their output columns.
  defp maybe_register_data_lateral_columns(selecto, nil, _alias_name), do: selecto

  defp maybe_register_data_lateral_columns(selecto, columns, alias_name),
    do: register_json_table_columns(selecto, alias_name, columns)

  defp apply_direct_lateral(selecto, lateral_source, opts) do
    normalized_overrides = QueryMembers.normalize_opts(opts)

    alias_name = QueryMembers.resolve_alias_name(normalized_overrides)

    if is_nil(alias_name) do
      raise ArgumentError,
            "Direct with_lateral/3 sources require :as, :alias, or :alias_name"
    end

    join_type =
      Keyword.get(
        normalized_overrides,
        :join_type,
        Keyword.get(normalized_overrides, :type, :left)
      )

    join_type = QueryMembers.normalize_lateral_join_type!(join_type, to_string(alias_name))

    lateral_opts =
      QueryMembers.merge_member_options(
        normalized_overrides,
        :laterals,
        to_string(alias_name),
        [:as, :alias, :alias_name, :join_type, :type]
      )

    lateral_source =
      QueryMembers.normalize_lateral_source!(lateral_source, selecto, to_string(alias_name))

    selecto
    |> Selecto.lateral_join(join_type, lateral_source, to_string(alias_name), lateral_opts)
    |> maybe_register_lateral_source_columns(lateral_source, to_string(alias_name), lateral_opts)
    |> upsert_lateral_by_alias(to_string(alias_name))
  end

  defp upsert_lateral_by_alias(selecto, alias_name) do
    laterals = Map.get(selecto.set, :lateral_joins, [])
    {matching, others} = Enum.split_with(laterals, &(Map.get(&1, :alias) == alias_name))

    case matching do
      [] ->
        selecto

      _ ->
        put_in(selecto.set[:lateral_joins], others ++ [List.last(matching)])
    end
  end

  defp normalize_json_table_source(field) when is_atom(field) do
    normalize_json_table_source(Atom.to_string(field))
  end

  defp normalize_json_table_source(field) when is_binary(field) do
    case String.split(field, ".", parts: 2) do
      [_prefix, _column] -> field
      [column] -> "selecto_root." <> column
    end
  end

  defp normalize_json_table_column!({name, :for_ordinality}) do
    %{name: to_string(name), for_ordinality: true, type: :integer}
  end

  defp normalize_json_table_column!({name, path}) when is_binary(path) do
    %{name: to_string(name), path: path, type: :string}
  end

  defp normalize_json_table_column!({name, path, type}) when is_binary(path) do
    %{name: to_string(name), path: path, type: type}
  end

  defp normalize_json_table_column!(%{name: name} = column) do
    column
    |> Map.put(:name, to_string(name))
    |> Map.put_new(:type, if(Map.get(column, :for_ordinality), do: :integer, else: :string))
  end

  defp normalize_json_table_column!(other) do
    raise ArgumentError,
          "JSON_TABLE columns must be tuples or maps. Got: #{inspect(other)}"
  end

  defp register_json_table_columns(selecto, alias_name, columns) do
    current_columns = Map.get(selecto.config, :columns, %{})

    columns_to_add =
      Enum.reduce(columns, %{}, fn %{name: name} = column, acc ->
        Map.put(acc, "#{alias_name}.#{name}", %{
          name: "#{alias_name}.#{name}",
          field: name,
          requires_join: alias_name,
          type: Map.get(column, :type, :string)
        })
      end)

    put_in(selecto.config[:columns], Map.merge(current_columns, columns_to_add))
  end

  defp register_sqlite_json_rowset_columns(selecto, alias_name) do
    current_columns = Map.get(selecto.config, :columns, %{})

    columns_to_add =
      Enum.reduce(sqlite_json_rowset_columns(), %{}, fn {name, type}, acc ->
        Map.put(acc, "#{alias_name}.#{name}", %{
          name: "#{alias_name}.#{name}",
          field: name,
          requires_join: alias_name,
          type: type
        })
      end)

    put_in(selecto.config[:columns], Map.merge(current_columns, columns_to_add))
  end

  defp register_udf_table_columns(selecto, alias_name, columns) do
    current_columns = Map.get(selecto.config, :columns, %{})

    columns_to_add =
      Enum.reduce(columns, %{}, fn {name, spec}, acc ->
        type =
          case spec do
            %{type: type} -> type
            %{"type" => type} -> type
            _ -> :unknown
          end

        Map.put(acc, "#{alias_name}.#{name}", %{
          name: "#{alias_name}.#{name}",
          field: to_string(name),
          requires_join: alias_name,
          type: type
        })
      end)

    put_in(selecto.config[:columns], Map.merge(current_columns, columns_to_add))
  end

  defp maybe_register_lateral_source_columns(
         selecto,
         {:json_table, _source_ref, _path, columns},
         alias_name,
         _opts
       ) do
    register_json_table_columns(selecto, alias_name, columns)
  end

  defp maybe_register_lateral_source_columns(
         selecto,
         {function_name, _source_ref, _path},
         alias_name,
         _opts
       )
       when function_name in [:json_each, :json_tree] do
    register_sqlite_json_rowset_columns(selecto, alias_name)
  end

  defp maybe_register_lateral_source_columns(
         selecto,
         {:udf_table, function_id, _args},
         alias_name,
         _opts
       ) do
    case Selecto.UDF.fetch(selecto, function_id) do
      {:ok, spec} ->
        returns = Map.get(spec, :returns) || Map.get(spec, "returns") || %{}
        columns = Map.get(returns, :columns) || Map.get(returns, "columns") || %{}
        register_udf_table_columns(selecto, alias_name, columns)

      :error ->
        raise ArgumentError, "Unknown UDF '#{Selecto.UDF.normalize_id(function_id)}'"
    end
  end

  defp maybe_register_lateral_source_columns(selecto, _lateral_source, _alias_name, _opts),
    do: selecto

  defp sqlite_json_rowset_columns do
    [
      {"key", :string},
      {"value", :json},
      {"type", :string},
      {"atom", :string},
      {"id", :integer},
      {"parent", :integer},
      {"fullkey", :string},
      {"path", :string}
    ]
  end

  @doc """
  Add a VALUES clause to create an inline table from literal data.

  VALUES clauses allow creating inline tables from literal values, useful for
  data transformations, lookup tables, and testing scenarios.

  ## Parameters

  - `selecto` - The Selecto struct
  - `data` - List of data rows (lists or maps)
  - `opts` - Options including `:columns` (explicit column names), `:as` (table alias),
    and optional `:join` configuration to auto-join the VALUES table

  ## Examples

      # Basic VALUES table with explicit columns
      selecto
      |> Selecto.with_values([
          ["PG", "Family Friendly", 1],
          ["PG-13", "Teen", 2],
          ["R", "Adult", 3]
        ],
        columns: ["rating_code", "description", "sort_order"],
        as: "rating_lookup"
      )

      # Map-based VALUES (columns inferred from keys)
      selecto
      |> Selecto.with_values([
          %{month: 1, name: "January", days: 31},
          %{month: 2, name: "February", days: 28},
          %{month: 3, name: "March", days: 31}
        ], as: "months")

      # VALUES with auto-join (fields inferred from VALUES columns)
      selecto
      |> Selecto.with_values([
          ["processing", "In Progress"],
          ["shipped", "In Transit"]
        ],
        columns: ["status", "status_label"],
        as: "status_labels",
        join: [owner_key: :status, related_key: :status]
      )
      |> Selecto.select(["order_number", "status_labels.status_label"])

      # Named VALUES member from domain.query_members.values
      selecto
      |> Selecto.with_values(:status_labels)
      |> Selecto.select(["order_number", "status_labels.status_label"])

      # Generated SQL:
      # WITH rating_lookup (rating_code, description, sort_order) AS (
      #   VALUES ('PG', 'Family Friendly', 1),
      #          ('PG-13', 'Teen', 2),
      #          ('R', 'Adult', 3)
      # )
  """
  def with_values(selecto, data_or_member, opts \\ [])

  def with_values(selecto, member_id, opts)
      when (is_atom(member_id) or is_binary(member_id)) and (is_list(opts) or is_map(opts)) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_values)
    normalized_overrides = QueryMembers.normalize_opts(opts)
    {member_name, raw_spec} = QueryMembers.fetch!(selecto, :values, member_id)
    spec = QueryMembers.normalize_spec(raw_spec)

    :ok =
      Selecto.Policy.ensure_named_member_allowed!(
        selecto,
        :values,
        member_name,
        normalized_overrides,
        [:rows, :data]
      )

    rows = named_values_rows!(spec, normalized_overrides, member_name)

    alias_name =
      normalized_overrides
      |> Keyword.get(
        :as,
        Keyword.get(normalized_overrides, :alias, Keyword.get(normalized_overrides, :alias_name))
      ) || QueryMembers.values_member_alias(spec) || member_name

    values_opts =
      []
      |> QueryMembers.maybe_put_keyword(
        :columns,
        Keyword.get(normalized_overrides, :columns, Map.get(spec, :columns))
      )
      |> Keyword.put(:as, to_string(alias_name))

    join_opts =
      QueryMembers.merge_join_opts(
        Map.get(spec, :join),
        if(Keyword.has_key?(normalized_overrides, :join),
          do: Keyword.get(normalized_overrides, :join),
          else: :__missing__
        ),
        &QueryMembers.normalize_values_join_opts/1
      )

    values_opts =
      if join_opts == :__missing__ do
        values_opts
      else
        Keyword.put(values_opts, :join, join_opts)
      end

    selecto
    |> Selecto.Policy.record_named_member(:values, member_name)
    |> apply_values_clause(rows, values_opts,
      upsert: true,
      policy_origin: Selecto.Policy.member_origin(:values, member_name),
      domain_keys: QueryMembers.domain_keys?(spec, normalized_overrides, join_opts)
    )
  end

  def with_values(selecto, data, opts) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :with_values)
    :ok = Selecto.Policy.ensure_ad_hoc_source_allowed!(selecto, :values)
    apply_values_clause(selecto, data, opts, upsert: false)
  end

  defp named_values_rows!(spec, overrides, member_name) do
    rows =
      case Keyword.get(overrides, :rows, Keyword.get(overrides, :data, :__missing__)) do
        :__missing__ -> Map.get(spec, :rows, Map.get(spec, :data))
        override -> override
      end

    if not is_list(rows) do
      raise ArgumentError,
            "Named VALUES '#{member_name}' requires list rows (use :rows or :data). Got: #{inspect(rows)}"
    end

    rows
  end

  defp apply_values_clause(selecto, data, opts, apply_opts) do
    values_spec = ValuesClause.create_values_clause(data, opts)
    :ok = Names.refuse_source!(selecto, values_spec.alias)

    selecto =
      if Keyword.get(apply_opts, :upsert, false) do
        upsert_values_clause(selecto, values_spec)
      else
        append_values_clause(selecto, values_spec)
      end

    maybe_join_values_clause(
      selecto,
      values_spec,
      Keyword.get(opts, :join),
      Keyword.get(apply_opts, :policy_origin),
      Keyword.get(apply_opts, :domain_keys, false)
    )
  end

  defp append_values_clause(selecto, values_spec) do
    current_values_clauses = Map.get(selecto.set, :values_clauses, [])
    updated_values_clauses = current_values_clauses ++ [values_spec]
    put_in(selecto, [Access.key(:set), :values_clauses], updated_values_clauses)
  end

  defp upsert_values_clause(selecto, values_spec) do
    current_values_clauses = Map.get(selecto.set, :values_clauses, [])

    updated_values_clauses =
      current_values_clauses
      |> Enum.reject(fn existing -> Map.get(existing, :alias) == values_spec.alias end)
      |> Kernel.++([values_spec])

    put_in(selecto, [Access.key(:set), :values_clauses], updated_values_clauses)
  end

  defp maybe_join_values_clause(selecto, _values_spec, join_opts, _origin, _domain_keys?)
       when join_opts in [nil, false],
       do: selecto

  defp maybe_join_values_clause(selecto, values_spec, join_opts, origin, domain_keys?) do
    {join_id, join_options} = build_values_join_options(values_spec, join_opts)

    join_options =
      case origin do
        {:domain_member, kind, member_name} ->
          Selecto.Policy.put_member_origin(join_options, kind, member_name)

        _ ->
          join_options
      end

    Selecto.join(selecto, join_id, Selecto.Policy.put_domain_keys(join_options, domain_keys?))
  end

  defp build_values_join_options(values_spec, true),
    do: build_values_join_options(values_spec, [])

  defp build_values_join_options(values_spec, join_opts) when is_map(join_opts) do
    values_spec
    |> build_values_join_options(QueryMembers.normalize_values_join_opts(join_opts))
  end

  defp build_values_join_options(values_spec, join_opts) when is_list(join_opts) do
    normalized_join_opts = QueryMembers.normalize_values_join_opts(join_opts)
    default_join_key = default_values_join_key(values_spec)

    owner_key = Keyword.get(normalized_join_opts, :owner_key, default_join_key)
    related_key = Keyword.get(normalized_join_opts, :related_key, owner_key)

    join_id =
      normalized_join_opts
      |> Keyword.get(:id, values_spec.alias)
      |> QueryMembers.normalize_values_join_id()

    join_options =
      normalized_join_opts
      |> Keyword.delete(:id)
      |> Keyword.put_new(:source, values_spec.alias)
      |> Keyword.put_new(:type, :left)
      |> Keyword.put_new(:owner_key, owner_key)
      |> Keyword.put_new(:related_key, related_key)
      |> Keyword.put_new(:fields, inferred_values_join_fields(values_spec))

    {join_id, join_options}
  end

  defp build_values_join_options(_values_spec, invalid_opts) do
    raise ArgumentError,
          ":join option for with_values/3 must be true, false, nil, a keyword list, or a map. Got: #{inspect(invalid_opts)}"
  end

  defp default_values_join_key(%{columns: [first_column | _]}), do: first_column

  defp default_values_join_key(%{columns: []}) do
    raise ArgumentError,
          "Cannot infer VALUES join key from empty columns. Provide join: [owner_key: ..., related_key: ...]."
  end

  defp inferred_values_join_fields(values_spec) do
    Enum.reduce(values_spec.columns, %{}, fn column, acc ->
      type = Map.get(values_spec.column_types, column, :string)
      Map.put(acc, column, %{type: type})
    end)
  end

  @doc """
  Add portable JSON operations to SELECT clauses through the configured adapter.

  Supports JSON path extraction, aggregation, construction, and manipulation operations.

  ## Parameters

  - `selecto` - The Selecto instance
  - `json_operations` - List of JSON operation tuples or single operation
  - `opts` - Options (reserved for future use)

  ## Examples

      # JSON path extraction
      selecto
      |> Selecto.json_select([
          {:json_extract, "metadata", "$.category", as: "category"},
          {:json_extract, "metadata", "$.specs.weight", as: "weight"}
        ])

      # JSON aggregation
      selecto
      |> Selecto.json_select([
          {:json_agg, "product_name", as: "products"},
          {:json_object_agg, "product_id", "price", as: "price_map"}
        ])
      |> Selecto.group_by(["category"])

      # Single JSON operation
      selecto
      |> Selecto.json_select({:json_extract, "data", "$.status", as: "status"})
  """
  def json_select(selecto, json_operations, opts \\ []),
    do: Selecto.JsonQuery.select(selecto, json_operations, opts)

  @doc """
  Add portable JSON operations to WHERE clauses through the configured adapter.

  Supports JSON containment, existence, and comparison operations.

  ## Parameters

  - `selecto` - The Selecto instance
  - `json_filters` - List of JSON filter tuples or single filter
  - `opts` - Options (reserved for future use)

  ## Examples

      # JSON containment and existence
      selecto
      |> Selecto.json_filter([
          {:json_contains, "metadata", %{"category" => "electronics"}},
          {:json_path_exists, "metadata", "$.specs.warranty"}
        ])

      # JSON path comparison
      selecto
      |> Selecto.json_filter([
          {:json_extract_text, "settings", "$.theme", {:=, "dark"}},
          {:json_extract, "data", "$.priority", {:>, 5}}
        ])

      # Single JSON filter
      selecto
      |> Selecto.json_filter({:json_exists, "tags", "electronics"})
  """
  def json_filter(selecto, json_filters, opts \\ []),
    do: Selecto.JsonQuery.filter(selecto, json_filters, opts)

  @doc """
  Add portable JSON operations to ORDER BY clauses through the configured adapter.

  ## Parameters

  - `selecto` - The Selecto instance
  - `json_sorts` - List of JSON sort tuples or single sort
  - `opts` - Options (reserved for future use)

  ## Examples

      # Sort by JSON path values
      selecto
      |> Selecto.json_order_by([
          {:json_extract, "metadata", "$.priority", :desc},
          {:json_extract_text, "data", "$.created_at", :asc}
        ])

      # Single JSON sort
      selecto
      |> Selecto.json_order_by({:json_extract, "settings", "$.sort_order"})
  """
  def json_order_by(selecto, json_sorts, opts \\ []),
    do: Selecto.JsonQuery.order_by(selecto, json_sorts, opts)

  @doc """
  Add a Common Table Expression (CTE) to the query using WITH clause.

  CTEs provide a way to create temporary named result sets that can be
  referenced within the main query, enabling query modularity and readability.

  ## Parameters

  - `selecto` - The Selecto instance
  - `name` - CTE name (must be valid SQL identifier)
  - `query_builder` - Function that returns a Selecto query for the CTE. It runs
    several times while one read is checked and compiled, so it should return the
    same query each time and have no side effects. A read that the builder runs
    takes the outer read's clock and ignores its own `timezone`.
  - `opts` - Options including :columns, :dependencies, and optional :join

  Join shortcut options (`:join`):
  - `true` - infer join keys from first declared CTE column
  - keyword/map - any `Selecto.join/3` options (`:type`, `:owner_key`, `:related_key`, `:on`, `:fields`)
  - `fields: :infer` - infer join fields from declared CTE columns

  ## Examples

      # Simple CTE for filtering
      selecto
      |> Selecto.with_cte("active_customers", fn ->
          Selecto.configure!(customer_domain, connection)
          |> Selecto.filter([{"active", true}])
        end,
        join: [owner_key: :customer_id, related_key: :customer_id]
      )
      |> Selecto.select(["film.title", "active_customers.first_name"])

      # CTE with explicit columns
      selecto
      |> Selecto.with_cte("customer_stats",
          fn ->
            Selecto.configure!(customer_domain, connection)
            |> Selecto.select(["customer_id", {:func, "COUNT", ["rental_id"], as: "rental_count"}])
            |> Selecto.join(:left, "rental", on: "customer.customer_id = rental.customer_id")
            |> Selecto.group_by(["customer_id"])
          end,
          columns: ["customer_id", "rental_count"]
        )

      # Named CTE member from domain.query_members.ctes
      selecto
      |> Selecto.with_cte(:active_customers)
      |> Selecto.select(["film.title", "active_customers.first_name"])

      # Generated SQL:
      # WITH active_customers AS (
      #   SELECT * FROM customer WHERE active = true
      # )
      # SELECT film.title, active_customers.first_name
      # FROM film
      # INNER JOIN active_customers ON rental.customer_id = active_customers.customer_id
  """
  def with_cte(selecto, member_id) when is_atom(member_id) or is_binary(member_id),
    do: Selecto.CteQuery.with_cte(selecto, member_id)

  def with_cte(selecto, member_id, opts)
      when (is_atom(member_id) or is_binary(member_id)) and (is_list(opts) or is_map(opts)),
      do: Selecto.CteQuery.with_cte(selecto, member_id, opts)

  def with_cte(selecto, name, query_builder, opts \\ []),
    do: Selecto.CteQuery.with_cte(selecto, name, query_builder, opts)

  @doc """
  Add a recursive Common Table Expression (CTE) to the query.

  Recursive CTEs enable hierarchical queries by combining an anchor query
  with a recursive query that references the CTE itself.

  ## Parameters

  - `selecto` - The Selecto instance
  - `name` - CTE name (must be valid SQL identifier)
  - `opts` - Options with :base_query, :recursive_query, and optional :join

  Join shortcut options (`:join`) follow `with_cte/4`.

  ## Examples

      # Hierarchical employee structure
      selecto
      |> Selecto.with_recursive_cte("employee_hierarchy",
          base_query: fn ->
            # Anchor: top-level managers
            Selecto.configure!(employee_domain, connection)
            |> Selecto.select(["employee_id", "name", "manager_id", {:literal, 0, as: "level"}])
            |> Selecto.filter([{"manager_id", nil}])
          end,
          recursive_query: fn cte_ref ->
            # Recursive: subordinates
            Selecto.configure!(employee_domain, connection)
            |> Selecto.select(["employee.employee_id", "employee.name", "employee.manager_id",
                              {:func, "employee_hierarchy.level + 1", as: "level"}])
            |> Selecto.join(:inner, cte_ref, on: "employee.manager_id = employee_hierarchy.employee_id")
          end,
          join: [owner_key: :employee_id, related_key: :employee_id]
        )
      |> Selecto.select([
          "employee_hierarchy.employee_id",
          "employee_hierarchy.name",
          "employee_hierarchy.level"
        ])
      |> Selecto.order_by([{"employee_hierarchy.level", :asc}, {"employee_hierarchy.name", :asc}])

      # Generated SQL:
      # WITH RECURSIVE employee_hierarchy AS (
      #   SELECT employee_id, name, manager_id, 0 as level
      #   FROM employee
      #   WHERE manager_id IS NULL
      #   UNION ALL
      #   SELECT employee.employee_id, employee.name, employee.manager_id, employee_hierarchy.level + 1
      #   FROM employee
      #   INNER JOIN employee_hierarchy ON employee.manager_id = employee_hierarchy.employee_id
      # )
      # SELECT employee_hierarchy.employee_id, employee_hierarchy.name, employee_hierarchy.level
      # FROM employee
      # INNER JOIN employee_hierarchy ON employee.employee_id = employee_hierarchy.employee_id
      # ORDER BY employee_hierarchy.level ASC, employee_hierarchy.name ASC
  """
  def with_recursive_cte(selecto, arg2, arg3, arg4 \\ nil, arg5 \\ []),
    do: Selecto.CteQuery.with_recursive_cte(selecto, arg2, arg3, arg4, arg5)

  @doc """
  Add multiple CTEs to the query in a single operation.

  Useful for complex queries that require multiple temporary result sets.
  CTEs will be automatically ordered based on their dependencies.

  ## Parameters

  - `selecto` - The Selecto instance
  - `cte_specs` - List of CTE specifications created with create_cte/3
  - `opts` - Options including :joins for auto-joining one or more CTEs

  Batch join shortcut options (`:joins`):
  - `true` - auto-join every provided CTE (default key inference)
  - list of entries where each entry is one of:
    - cte name (`"my_cte"` or `:my_cte`) to use inferred defaults
    - `{name, join_opts}` tuple
    - keyword/map with `:name` plus join options

  ## Examples

      # Multiple related CTEs
      active_customers_cte = Selecto.Advanced.CTE.create_cte("active_customers", fn ->
        Selecto.configure!(customer_domain, connection)
        |> Selecto.filter([{"active", true}])
      end)

      high_value_cte = Selecto.Advanced.CTE.create_cte("high_value_customers", fn ->
        Selecto.configure!(customer_domain, connection)
        |> Selecto.aggregate([{"payment.amount", :sum, as: "total_spent"}])
        |> Selecto.join(:inner, "payment", on: "customer.customer_id = payment.customer_id")
        |> Selecto.group_by(["customer.customer_id"])
        |> Selecto.having([{"total_spent", {:>, 100}}])
      end, dependencies: ["active_customers"])

      selecto
      |> Selecto.with_ctes([active_customers_cte, high_value_cte],
        joins: [
          [name: "active_customers", owner_key: :customer_id, related_key: :customer_id],
          [name: "high_value_customers", owner_key: :customer_id, related_key: :customer_id]
        ]
      )
      |> Selecto.select(["film.title", "high_value_customers.total_spent"])
  """
  def with_ctes(selecto, cte_specs, opts \\ []),
    do: Selecto.CteQuery.with_ctes(selecto, cte_specs, opts)

  @doc """
  Add a simple CASE expression to the select fields.

  Simple CASE expressions test a column against specific values and return
  corresponding results. This is useful for data transformation and categorization.

  ## Parameters

  - `selecto` - The Selecto instance
  - `column` - Field to test, named as in `select/2`: a root, joined (`"film.rating"`) or computed field
  - `when_clauses` - List of {value, result} tuples for WHEN conditions
  - `opts` - Options including :else and :as

  ## Examples

      # Simple CASE for film ratings
      selecto
      |> Selecto.case_select("film.rating", [
          {"G", "General Audience"},
          {"PG", "Parental Guidance"},
          {"PG-13", "Parents Strongly Cautioned"},
          {"R", "Restricted"}
        ], else: "Not Rated", as: "rating_description")
      |> Selecto.select(["film.title", "rating_description"])

      # Generated SQL:
      # SELECT film.title,
      #        CASE film.rating
      #          WHEN 'G' THEN 'General Audience'
      #          WHEN 'PG' THEN 'Parental Guidance'
      #          WHEN 'PG-13' THEN 'Parents Strongly Cautioned'
      #          WHEN 'R' THEN 'Restricted'
      #          ELSE 'Not Rated'
      #        END AS rating_description
  """
  def case_select(selecto, column, when_clauses, opts \\ []) do
    # Create CASE specification
    case_spec = CaseExpression.create_simple_case(column, when_clauses, opts)

    # Add to select fields
    case_field = {:case, case_spec}
    select(selecto, case_field)
  end

  @doc """
  Add a searched CASE expression to the select fields.

  Searched CASE expressions evaluate multiple conditions and return results
  based on the first true condition. This enables complex conditional logic.

  ## Parameters

  - `selecto` - The Selecto instance
  - `when_clauses` - List of {conditions, result} tuples
  - `opts` - Options including :else and :as

  ## Examples

      # Customer tier based on payment totals
      selecto
      |> Selecto.case_when_select([
          {[{"payment_total", {:>, 100}}], "Premium"},
          {[{"payment_total", {:between, 50, 100}}], "Standard"},
          {[{"payment_total", {:>, 0}}], "Basic"}
        ], else: "No Purchases", as: "customer_tier")
      |> Selecto.select(["customer.first_name", "customer_tier"])

      # Multiple conditions per WHEN clause
      selecto
      |> Selecto.case_when_select([
          {[{"film.rating", "R"}, {"film.length", {:>, 120}}], "Long Adult Film"},
          {[{"film.rating", "G"}, {"film.special_features", {:like, "%Family%"}}], "Family Film"}
        ], else: "Regular Film", as: "film_category")

      # Generated SQL:
      # SELECT customer.first_name,
      #        CASE
      #          WHEN payment_total > <param> THEN <param>
      #          WHEN payment_total BETWEEN <param> AND <param> THEN <param>
      #          WHEN payment_total > <param> THEN <param>
      #          ELSE <param>
      #        END AS customer_tier
  """
  def case_when_select(selecto, when_clauses, opts \\ []) do
    # Create CASE specification
    case_spec = CaseExpression.create_searched_case(when_clauses, opts)

    # Add to select fields
    case_field = {:case_when, case_spec}
    select(selecto, case_field)
  end

  @doc """
  Add array aggregation operations to select fields.

  Supports ARRAY_AGG, STRING_AGG, and other array aggregation functions
  with optional DISTINCT, ORDER BY, and filtering.

  ## Parameters

  - `selecto` - The Selecto instance
  - `array_operations` - List of array operation tuples or single operation
  - `opts` - Additional options

  ## Examples

      # Simple array aggregation
      selecto
      |> Selecto.array_select({:array_agg, "film.title", as: "film_titles"})

      # Array aggregation with DISTINCT and ORDER BY
      selecto
      |> Selecto.array_select({:array_agg, "actor.name",
          distinct: true,
          order_by: [{"actor.last_name", :asc}],
          as: "unique_actors"})

      # String aggregation with custom delimiter
      selecto
      |> Selecto.array_select({:string_agg, "tag.name",
          delimiter: ", ",
          as: "tag_list"})

      # Array length operation
      selecto
      |> Selecto.array_select({:array_length, "tags", 1, as: "tag_count"})
  """
  def array_select(selecto, array_operations, opts \\ []),
    do: Selecto.ArrayQuery.select(selecto, array_operations, opts)

  @doc """
  Add array filtering operations to WHERE clauses.

  Supports array containment, overlap, and equality operations.

  ## Parameters

  - `selecto` - The Selecto instance
  - `array_filters` - List of array filter tuples or single filter
  - `opts` - Additional options

  ## Examples

      # Array contains
      selecto
      |> Selecto.array_filter({:array_contains, "tags", ["featured", "new"]})

      # Array overlap (has any of the elements)
      selecto
      |> Selecto.array_filter({:array_overlap, "categories", ["electronics", "computers"]})

      # Array contained by
      selecto
      |> Selecto.array_filter({:array_contained, "permissions", ["read", "write", "admin"]})

      # Multiple filters
      selecto
      |> Selecto.array_filter([
          {:array_contains, "special_features", ["Trailers"]},
          {:array_overlap, "languages", ["English", "Spanish"]}
        ])
  """
  def array_filter(selecto, array_filters, opts \\ []),
    do: Selecto.ArrayQuery.filter(selecto, array_filters, opts)

  @doc """
  Add array manipulation operations to select fields.

  Supports array construction, modification, and transformation operations.

  ## Parameters

  - `selecto` - The Selecto instance
  - `array_operations` - List of array manipulation operations
  - `opts` - Additional options

  ## Examples

      # Array append
      selecto
      |> Selecto.array_manipulate({:array_append, "tags", "new-tag", as: "updated_tags"})

      # Array remove
      selecto
      |> Selecto.array_manipulate({:array_remove, "tags", "deprecated", as: "cleaned_tags"})

      # Array to string
      selecto
      |> Selecto.array_manipulate({:array_to_string, "tags", ", ", as: "tag_string"})
  """
  def array_manipulate(selecto, array_operations, opts \\ []),
    do: Selecto.ArrayQuery.manipulate(selecto, array_operations, opts)

  @doc """
  Build backend-neutral query intent from an approved document ShapeRelease.

  The host supplies `trusted_context: %{tenant_id: ...}` and, for continuation
  tokens, `cursor_secret:`. SQL query builders retain their established API.
  """
  def to_plan(release, relation, query \\ %{}, opts \\ []),
    do: Plan.new(release, relation, query, opts)

  @doc "Execute a validated source plan through an explicitly injected query adapter."
  def execute_plan(plan, adapter, connection, opts \\ []),
    do: Selecto.Error.public_result(Runtime.execute(plan, adapter, connection, opts))

  @doc "Preview source operations and enforced bounds without exposing values."
  def preview_plan(plan, adapter, connection, opts \\ []),
    do: Selecto.Error.public_result(Runtime.preview(plan, adapter, connection, opts))
end
