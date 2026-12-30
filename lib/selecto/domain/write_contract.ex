defmodule Selecto.Domain.WriteContract do
  @moduledoc """
  Compiles the explicit, fail-closed write surface of a Selecto domain.

  Read-domain structure and database introspection never grant write access.
  A caller receives a contract only when the domain declares a non-empty
  `writes.operations` registry; only operations it explicitly enables are
  executable. A domain without that registry fails with
  `:write_policy_missing`.

  `writes.fields` grants assignment fields. A contract compiles without it so
  a domain may enable deletes alone, but `require_write_policy/2` refuses every
  other operation with `:write_policy_missing` until the fields are declared.
  There is no permissive mode.
  """

  alias Selecto.Domain
  alias Selecto.Domain.Check.TenantPaths
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.WriteContract.Cache
  alias Selecto.Domain.WriteScope
  alias Selecto.Rule.Contract
  alias Selecto.Write.Error

  @operation_ids %{
    "insert" => :insert,
    "update" => :update,
    "delete" => :delete,
    "upsert" => :upsert
  }

  @type t :: %__MODULE__{
          source: map(),
          operations: %{optional(atom()) => map()},
          declared_operations: map(),
          fields: %{optional(String.t()) => map()},
          scope: map(),
          scope_conflict?: boolean(),
          scope_unreadable?: boolean(),
          relationships: map(),
          constraints: term(),
          transitions: map(),
          rules: Selecto.Rule.Contract.t(),
          fingerprint: String.t() | nil,
          path_errors: [map()],
          fields_declared?: boolean()
        }

  @typedoc """
  A domain paired with the write contract compiled from it.

  Selecto builds this pair itself and passes it along within one write, so the
  contract is looked up once. Callers pass `nil`, the default.
  """
  @type known :: {term(), t()}

  @enforce_keys [:source, :operations, :fields]
  defstruct source: %{},
            operations: %{},
            declared_operations: %{},
            fields: %{},
            scope: %{},
            scope_conflict?: false,
            scope_unreadable?: false,
            relationships: %{},
            constraints: %{},
            transitions: %{},
            rules: nil,
            fingerprint: nil,
            row_revision: nil,
            host_bound_fields: %{},
            unique_keys: %{},
            path_errors: [],
            fields_declared?: false

  @doc """
  Compiles the write contract of a domain or configured Selecto value.

  The result for a given domain term is computed once and reused for any
  domain that is exactly equal to it; a changed domain compiles afresh.
  """
  @spec compile(term()) :: {:ok, t()} | {:error, Error.t()}
  def compile(%Selecto{domain: domain}), do: compile(domain)
  def compile(domain) when is_map(domain), do: Cache.fetch(domain, &compile_uncached/1)
  def compile(input), do: compile_uncached(input)

  @doc false
  # Pairs a domain with its compiled contract, so that one write can hand the
  # contract on instead of fetching it again at each step. A domain that does
  # not compile has no pair.
  @spec known(term(), known() | nil) :: known() | nil
  def known(domain, previous \\ nil) do
    case compile(domain, previous) do
      {:ok, contract} -> {domain, contract}
      {:error, _error} -> nil
    end
  end

  @doc false
  # `compile/1`, answered from `known` when that contract was compiled from
  # exactly this domain term. A name or fingerprint is never compared, so any
  # other domain, however similar, compiles as usual.
  @spec compile(term(), known() | nil) :: {:ok, t()} | {:error, Error.t()}
  def compile(domain, {known_domain, %__MODULE__{} = contract}) when known_domain === domain,
    do: {:ok, contract}

  def compile(domain, _known), do: compile(domain)

  @doc false
  # The uncached compilation, a pure function of its input.
  @spec compile_uncached(term()) :: {:ok, t()} | {:error, Error.t()}
  def compile_uncached(input) do
    with {:ok, normalized} <- normalized_domain(input),
         {:ok, writes} <- explicit_writes(normalized),
         :ok <- validate_ownership(normalized),
         {:ok, operations} <- compile_operations(writes),
         {:ok, fields} <- compile_fields(writes, normalized),
         :ok <- validate_field_masks(fields),
         :ok <- validate_legacy_fields(fields),
         {:ok, scope} <- compile_scope(writes, normalized),
         {:ok, rules} <- Contract.compile_normalized(normalized) do
      {:ok,
       %__MODULE__{
         source: Map.get(normalized, :source, %{}),
         operations: operations,
         declared_operations: map_section(writes, :operations),
         fields: fields,
         scope: scope,
         scope_conflict?: scope_conflict?(writes),
         scope_unreadable?: scope_unreadable?(writes),
         relationships: map_section(writes, :relationships),
         constraints: map_section(writes, :constraints),
         transitions: map_section(writes, :transitions),
         rules: rules,
         fingerprint: Map.get(normalized, :domain_fingerprint),
         row_revision: Core.map_value(writes, :row_revision),
         host_bound_fields: map_section(writes, :host_bound_fields),
         unique_keys: map_section(writes, :unique_keys),
         path_errors: TenantPaths.errors(input),
         fields_declared?: map_size(fields) > 0
       }}
    end
  end

  @spec operation_enabled?(t(), atom()) :: boolean()
  def operation_enabled?(%__MODULE__{operations: operations}, operation)
      when is_atom(operation) do
    match?(%{enabled: true}, Map.get(operations, operation))
  end

  @doc """
  Requires the declared write policy that `operation` depends on.

  Every operation needs `writes.operations`, which `compile/1` already
  requires. Every operation except a delete also needs `writes.fields`;
  without it the write fails with `:write_policy_missing`.
  """
  @spec require_write_policy(t(), atom()) :: :ok | {:error, Error.t()}
  def require_write_policy(%__MODULE__{}, :delete), do: :ok
  def require_write_policy(%__MODULE__{fields_declared?: true}, _operation), do: :ok

  def require_write_policy(%__MODULE__{}, operation) do
    {:error,
     Error.new(:write_policy_missing, "domain declares no writes.fields",
       details: %{operation: operation, required: [:writes, :fields]}
     )}
  end

  @doc false
  # Refuses a domain whose tables lead from one tenant to another. For the domain that is
  # written, not for one nested in it, which is judged with the whole.
  @spec safe_paths(t()) :: :ok | {:error, Error.t()}
  def safe_paths(%__MODULE__{path_errors: []}), do: :ok

  def safe_paths(%__MODULE__{path_errors: [error | _others] = errors}) do
    {:error,
     Error.new(:invalid_domain, error.message,
       details: %{code: error.code, path: error.path, errors: errors}
     )}
  end

  @spec field_spec(t(), atom() | String.t()) :: map() | nil
  def field_spec(%__MODULE__{fields: fields}, field), do: Map.get(fields, Core.field_id(field))

  @doc """
  Whether the domain grants `field` to `operation`: by the field's own flag
  (`insertable` for insert and upsert, `updatable` for update), and by the
  `fields` list of the operation where `writes.operations` has one. An upsert
  can insert, so a list of `insert` holds for it too.

  This is the grant only. The narrowing flags in `field_spec/2` still apply:
  a write consumer refuses `server_managed` fields for every caller write and
  `immutable` fields on update, sets `write_once` fields only while they are
  `NULL`, and never rewrites any of them in an upsert's conflict update.
  """
  @spec writable?(t(), atom(), atom() | String.t()) :: boolean()
  def writable?(%__MODULE__{} = contract, operation, field)
      when operation in [:insert, :upsert] do
    match?(%{insertable: true}, field_spec(contract, field)) and
      lists_field?(contract.declared_operations, operation, field)
  end

  def writable?(%__MODULE__{} = contract, :update, field) do
    match?(%{updatable: true}, field_spec(contract, field)) and
      lists_field?(contract.declared_operations, :update, field)
  end

  def writable?(%__MODULE__{}, _operation, _field), do: false

  @doc false
  # Whether the `fields` lists of a `writes.operations` registry leave `field` to
  # `operation`. An operation without a list leaves every field; a value that is
  # not a list names none.
  @spec lists_field?(term(), atom(), atom() | String.t()) :: boolean()
  def lists_field?(operations, :upsert, field) do
    listed?(operations, :upsert, field) and listed?(operations, :insert, field)
  end

  def lists_field?(operations, operation, field), do: listed?(operations, operation, field)

  defp listed?(operations, operation, field) do
    case operations |> Core.map_value(operation) |> Core.map_value(:fields) do
      nil -> true
      fields when is_list(fields) -> Core.field_in_list?(fields, field)
      _unreadable -> false
    end
  end

  @doc """
  Returns the authored foreign-key policies keyed by normalized local field.

  A policy is portable data, not SQL. `source` identifies where the local
  value may come from (`:input` or `{:context, key}`), while `references`
  names the relation and field an adapter must guard or enforce.
  """
  @spec foreign_keys(t()) :: %{optional(String.t()) => map()}
  def foreign_keys(%__MODULE__{constraints: constraints}) when is_map(constraints) do
    constraints
    |> map_section(:foreign_keys)
    |> case do
      foreign_keys when is_map(foreign_keys) ->
        Map.new(foreign_keys, fn {field, spec} ->
          {Core.field_id(field), normalize_foreign_key_spec(spec)}
        end)

      _ ->
        %{}
    end
  end

  def foreign_keys(%__MODULE__{}), do: %{}

  defp normalized_domain(%{domain: %{}, schema_version: _} = normalized), do: {:ok, normalized}
  defp normalized_domain(%Selecto{domain: domain}), do: normalized_domain(domain)

  defp normalized_domain(%{v3_document: v3} = compiled) when is_map(v3) do
    case Domain.validate_part(v3) do
      {:ok, normalized, _diagnostics} ->
        {:ok,
         %{
           normalized
           | domain: compiled,
             source: Map.get(compiled, :source, normalized.source),
             schemas: Map.get(compiled, :schemas, normalized.schemas),
             joins: Map.get(compiled, :joins, normalized.joins),
             writes: Map.get(compiled, :writes, normalized.writes),
             # With those that stand in the columns.
             rules: Map.get(compiled, :rules, %{})
         }}

      {:error, diagnostics} ->
        {:error,
         Error.new(:invalid_domain, "domain does not satisfy the Selecto contract",
           details: %{errors: diagnostics.errors}
         )}
    end
  end

  defp normalized_domain(domain) when is_map(domain) do
    explicit_version = Map.get(domain, "schema_version", Map.get(domain, :schema_version))

    cond do
      Selecto.Domain.V3.Check.version_3?(domain) ->
        case Selecto.Domain.V3.Compile.compile(domain, validate: true) do
          {:ok, compiled} ->
            normalized_domain(compiled)

          {:error, findings} ->
            {:error,
             Error.new(:invalid_domain, "domain does not satisfy the Selecto contract",
               details: %{errors: findings}
             )}
        end

      explicit_version in [1, 2] or Map.has_key?(domain, "schema_version") ->
        {:error,
         Error.new(:invalid_domain, "domain does not satisfy the Selecto contract",
           details: %{
             errors: [
               %{
                 code: :invalid_schema_version,
                 pointer: "/schema_version",
                 path: ["schema_version"],
                 message: "schema_version must be 3"
               }
             ]
           }
         )}

      true ->
        validate_runtime_elixir_domain(domain)
    end
  end

  defp normalized_domain(other) do
    {:error,
     Error.new(:invalid_domain, "expected a Selecto domain or configured Selecto value",
       details: %{input: other}
     )}
  end

  defp validate_runtime_elixir_domain(domain) do
    case Domain.validate_runtime(domain) do
      {:ok, normalized, _diagnostics} ->
        {:ok, normalized}

      {:error, diagnostics} ->
        contract_validation_error(diagnostics.errors)
    end
  end

  defp contract_validation_error(errors) do
    message =
      Enum.find_value(errors, "domain does not satisfy the Selecto contract", fn
        %{path: [:writes, :scope, :tenant, :required], message: message} -> message
        _ -> nil
      end)

    {:error, Error.new(:invalid_domain, message, details: %{errors: errors})}
  end

  defp explicit_writes(normalized) do
    writes = Map.get(normalized, :writes, %{})
    operations = map_section(writes, :operations)

    cond do
      not is_map(writes) ->
        {:error,
         Error.new(:write_policy_missing, "domain does not declare a write contract",
           details: %{required: [:writes, :operations]}
         )}

      not is_map(operations) or map_size(operations) == 0 ->
        {:error,
         Error.new(:write_policy_missing, "domain declares no writes.operations",
           details: %{required: [:writes, :operations]}
         )}

      true ->
        {:ok, writes}
    end
  end

  defp compile_operations(writes) do
    operations = map_section(writes, :operations)

    with :ok <-
           ensure_unique_registry_ids(
             operations,
             :duplicate_write_operation_id,
             [:writes, :operations]
           ) do
      Enum.reduce_while(operations, {:ok, %{}}, fn {operation_id, spec}, {:ok, acc} ->
        with {:ok, operation} <- normalize_operation(operation_id),
             true <- is_map(spec) do
          normalized = normalize_map_keys(spec)

          if Map.get(normalized, :enabled) == true do
            {:cont, {:ok, Map.put(acc, operation, normalized)}}
          else
            {:cont, {:ok, acc}}
          end
        else
          false ->
            {:halt,
             {:error,
              Error.new(:invalid_domain, "write operation configuration must be a map",
                details: %{operation: operation_id, spec: spec}
              )}}

          {:error, _} = error ->
            {:halt, error}
        end
      end)
    end
  end

  defp compile_fields(writes, normalized) do
    fields = map_section(writes, :fields)
    source_fields = Core.relation_fields(Map.get(normalized, :source, %{})) |> MapSet.new()

    cond do
      not is_map(fields) ->
        {:error, Error.new(:invalid_domain, "writes.fields must be a map")}

      map_size(fields) == 0 ->
        {:ok, %{}}

      true ->
        with :ok <-
               ensure_unique_registry_ids(
                 fields,
                 :duplicate_write_field_id,
                 [:writes, :fields]
               ) do
          Enum.reduce_while(fields, {:ok, %{}}, fn {field, spec}, {:ok, acc} ->
            field_id = Core.field_id(field)

            cond do
              not MapSet.member?(source_fields, field_id) ->
                {:halt,
                 {:error,
                  Error.new(:invalid_domain, "write field is not defined on the source relation",
                    details: %{field: field}
                  )}}

              not is_map(spec) ->
                {:halt,
                 {:error,
                  Error.new(:invalid_domain, "write field specification must be a map",
                    details: %{field: field, spec: spec}
                  )}}

              true ->
                {:cont, {:ok, Map.put(acc, field_id, normalize_map_keys(spec))}}
            end
          end)
        end
    end
  end

  defp validate_legacy_fields(fields) do
    invalid =
      Enum.find(fields, fn {_field, spec} ->
        Map.has_key?(spec, :constraints) or Map.has_key?(spec, "constraints") or
          Enum.any?(
            [:validators, "validators"],
            &(Map.has_key?(spec, &1) and is_nil(Map.get(spec, &1)))
          )
      end)

    case invalid do
      nil ->
        :ok

      {field, _} ->
        {:error,
         Error.new(:invalid_field_rules, "Unenforced field validation; use field rules",
           details: %{
             code: :invalid_field_rules,
             field: field,
             path: ["writes", "fields", field],
             replacement: :rules
           }
         )}
    end
  end

  @doc false
  def field_mask_errors(fields) do
    Enum.map(invalid_field_masks(fields), fn %{field: field, option: option} ->
      %{
        code: :invalid_write_field_operation,
        path: ["writes", "fields", field, Atom.to_string(option)]
      }
    end)
  end

  defp invalid_field_masks(fields) do
    for {field, spec} <- fields,
        key <- [:required_on, :forbidden_on],
        value = Core.map_value(spec, key),
        not is_nil(value),
        not (is_list(value) and
               Enum.all?(
                 value,
                 &(&1 in [:insert, :update, :upsert, "insert", "update", "upsert"])
               )),
        do: %{field: field, option: key}
  end

  defp validate_field_masks(fields) do
    invalid = invalid_field_masks(fields)

    case invalid do
      [] ->
        :ok

      errors ->
        {:error,
         Error.new(:invalid_domain, "Invalid write field operation mask",
           details: %{errors: errors}
         )}
    end
  end

  defp ensure_unique_registry_ids(registry, code, path) when is_map(registry) do
    duplicates =
      registry
      |> Enum.filter(fn {id, _spec} -> Core.field_ref?(id) end)
      |> Enum.group_by(fn {id, _spec} -> Core.field_id(id) end, fn {id, _spec} -> id end)
      |> Enum.filter(fn {_normalized_id, authored_ids} -> length(authored_ids) > 1 end)
      |> Enum.sort_by(fn {normalized_id, _authored_ids} -> normalized_id end)

    case duplicates do
      [] ->
        :ok

      [{normalized_id, authored_ids} | _rest] ->
        {:error,
         Error.new(:invalid_domain, "write registry contains ambiguous normalized identifiers",
           details: %{
             code: code,
             path: path,
             normalized_id: normalized_id,
             authored_ids: Enum.sort_by(authored_ids, &inspect/1)
           }
         )}
    end
  end

  defp compile_scope(writes, normalized) do
    scope = map_section(writes, :scopes, nil) || map_section(writes, :scope)
    source = Map.get(normalized, :source, %{})

    with {:ok, shared?} <- compile_shared(normalized),
         {:ok, compiled} <- compile_tenant_scope(scope, normalized) do
      compiled = if shared?, do: Map.put(compiled, :shared, true), else: compiled

      case WriteScope.may_leave(scope, source) do
        {:ok, []} ->
          {:ok, compiled}

        {:ok, fields} ->
          {:ok, Map.put(compiled, :may_leave, fields)}

        {:error, message} ->
          {:error,
           Error.new(:invalid_domain, message, details: %{path: [:writes, :scope, :may_leave]})}
      end
    end
  end

  # `writes.scopes` is another spelling of `writes.scope`. A domain that has both
  # and does not say the same in them loads, and its writes are refused.
  defp scope_conflict?(writes) do
    case {map_section(writes, :scope, nil), map_section(writes, :scopes, nil)} do
      {scope, scopes} when is_nil(scope) or is_nil(scopes) -> false
      {scope, scopes} -> plain(scope) != plain(scopes)
    end
  end

  # Such a domain loads too when it says `false`, which names no limit and is none.
  defp scope_unreadable?(writes) do
    Enum.any?([:scope, :scopes], fn key ->
      scope = map_section(writes, key, nil)
      not is_nil(scope) and not is_map(scope)
    end)
  end

  defp plain(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {plain(key), plain(value)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)

  defp plain(value) when is_atom(value) and not is_boolean(value) and not is_nil(value),
    do: Atom.to_string(value)

  defp plain(value), do: value

  defp validate_ownership(normalized) do
    domain = Map.get(normalized, :domain, normalized)

    case Selecto.Domain.Ownership.errors(normalized) ++ Selecto.Domain.TableFilters.errors(domain) do
      [] ->
        :ok

      [error | _others] ->
        {:error,
         Error.new(:invalid_domain, error.message, details: Map.take(error, [:path, :code]))}
    end
  end

  defp compile_shared(normalized) do
    domain = Map.get(normalized, :domain, normalized)

    with {:ok, shared?} <- WriteScope.shared(domain),
         [] <- Selecto.Domain.DeclaredTenants.errors(domain) do
      {:ok, shared?}
    else
      {:error, message} ->
        {:error,
         Error.new(:invalid_domain, message, details: %{path: [:writes, :scope, :shared]})}

      [conflict | _others] ->
        {:error,
         Error.new(:invalid_domain, conflict.message,
           details: Map.take(conflict, [:path, :tenant_path, :relation, :code])
         )}
    end
  end

  defp compile_tenant_scope(scope, normalized) do
    case map_section(scope, :tenant, nil) do
      nil ->
        {:ok, %{}}

      tenant when is_map(tenant) ->
        field = Core.map_value(tenant, :field)
        source_fields = Core.relation_fields(Map.get(normalized, :source, %{}))

        with :ok <- WriteScope.tenant_required(tenant),
             true <- Core.field_ref?(field) and Core.field_in_list?(source_fields, field) do
          {:ok, %{tenant: Map.put(normalize_map_keys(tenant), :required, true)}}
        else
          {:error, message} ->
            {:error, Error.new(:invalid_domain, message)}

          false ->
            {:error,
             Error.new(:invalid_domain, "tenant scope field must exist on the source relation",
               details: %{field: field}
             )}
        end

      other ->
        {:error,
         Error.new(:invalid_domain, "tenant scope must be a map", details: %{tenant: other})}
    end
  end

  defp normalize_operation(operation) do
    case Map.fetch(@operation_ids, Core.field_id(operation)) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        {:error,
         Error.new(:invalid_domain, "unknown write operation", details: %{operation: operation})}
    end
  end

  defp map_section(map, key, default \\ %{})

  defp map_section(map, key, default) when is_map(map) do
    case Core.fetch_map_value(map, key) do
      :__missing__ -> default
      value -> value
    end
  end

  defp map_section(_map, _key, default), do: default

  defp normalize_map_keys(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      normalized_key =
        case key do
          key when is_atom(key) -> key
          "enabled" -> :enabled
          "insertable" -> :insertable
          "updatable" -> :updatable
          "required" -> :required
          "field" -> :field
          key -> key
        end

      Map.put(acc, normalized_key, value)
    end)
  end

  defp normalize_foreign_key_spec(spec) when is_map(spec) do
    spec = normalize_map_keys(spec)

    # Beside a string key, an atom key without a value would hide it.
    if Map.has_key?(spec, "references"),
      do: spec,
      else: Map.update(spec, :references, nil, &normalize_map_keys_if_map/1)
  end

  defp normalize_foreign_key_spec(spec), do: spec

  defp normalize_map_keys_if_map(value) when is_map(value), do: normalize_map_keys(value)
  defp normalize_map_keys_if_map(value), do: value
end
