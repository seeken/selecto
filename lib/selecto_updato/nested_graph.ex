defmodule SelectoUpdato.NestedGraph do
  @moduledoc """
  Compiles domain-governed nested input into a portable `Selecto.Write.Graph`.

  Relationship policy comes exclusively from `writes.relationships`. Nested
  keys that are not explicitly writable fail closed in the ordinary flat
  command compiler. This module never emits SQL or inspects an adapter.
  """

  alias Selecto.Builder.{ExactCompare, ScopeRefusal}
  alias Selecto.Builder.Sql.Where
  alias Selecto.Domain.Contract.Shared.Core, as: ContractCore
  alias Selecto.Domain.Redaction
  alias Selecto.Domain.WriteContract
  alias Selecto.Rule.Contract, as: RuleContract
  alias Selecto.Rule.Evaluator
  alias Selecto.Rule.Legacy
  alias Selecto.Write.{AssociationRows, Command, Graph, ParentTenants, RecordRequest, RecordState}
  alias Selecto.Write.Graph.{Binding, Node, Row}
  alias SelectoUpdato.{DomainInput, Error, Limits, Operation, PortableCommand, QueryEnforcement}

  @max_nesting_depth 32

  @type row_ref :: {String.t(), String.t(), atom() | String.t()}

  @spec nested?(Operation.t(), WriteContract.known() | nil) :: boolean()
  def nested?(%Operation{} = operation, known \\ nil) do
    case detect_nested(operation, known) do
      {:ok, _contract, nested?} -> nested?
      :error -> false
    end
  end

  @doc false
  @spec detect_nested(Operation.t(), WriteContract.known() | nil) ::
          {:ok, WriteContract.t(), boolean()} | :error
  def detect_nested(%Operation{} = operation, known \\ nil) do
    payload = payload(operation)

    with true <- is_map(payload),
         {:ok, contract} <- WriteContract.compile(operation.domain, known) do
      relationship_keys = contract.relationships |> Map.keys() |> MapSet.new(&to_string/1)

      {:ok, contract,
       Enum.any?(Map.keys(payload), &MapSet.member?(relationship_keys, to_string(&1))) or
         (operation.type == :upsert and SelectoUpdato.DeclaredFlags.collections?(contract)) or
         SelectoUpdato.RuleValidation.collection_rules?(contract, operation.type)}
    else
      _ -> :error
    end
  end

  @spec compile(Operation.t(), keyword()) :: {:ok, Graph.t(), map()} | {:error, Error.t()}
  def compile(operation, opts \\ []),
    do: compile_internal(operation, PortableCommand.public_options(opts))

  @doc false
  def compile_internal(%Operation{} = operation, opts, known \\ nil) when is_list(opts) do
    Selecto.Rule.Budget.with_scope(fn -> compile_scoped(operation, opts, known) end)
  end

  defp compile_scoped(operation, opts, known) do
    with {:ok, domain} <- DomainInput.normalize_write_authoring(operation.domain),
         operation = %{operation | domain: domain},
         :ok <- SelectoUpdato.WriteContract.validate_writes_shape(domain),
         {:ok, contract} <- compile_contract(operation.domain, known),
         # A graph rooted in a read-only source writes nothing, even one that
         # only anchors on an existing parent to add owned children.
         :ok <- SelectoUpdato.ReadOnlySource.check(contract, operation.type),
         known = {operation.domain, contract},
         {:ok, flat_payload, nested_payload} <- split_payload(payload(operation), contract),
         :ok <- ensure_root_changes(operation, flat_payload, nested_payload),
         {:ok, root_operation} <- put_payload(operation, flat_payload),
         {:ok, root_command, context} <-
           PortableCommand.compile_flat_internal(root_operation, opts, known),
         {:ok, root_key} <- primary_key(operation.domain),
         {:ok, root_command} <- resolve_root_upsert(root_command, root_key, contract, opts),
         root_command = ensure_returning(root_command, [root_key]),
         root_row = %Row{
           id: "root",
           path: [],
           command: root_command,
           reference_only: operation.reference_only == true
         },
         root_node = %Node{
           id: "root",
           path: [],
           relation: root_command.relation,
           strategy: :ordered,
           rows: [root_row],
           field_types: field_types(contract),
           metadata: %{operation: operation.type}
         },
         root_filters = PortableCommand.graph_tenant_filters(root_operation, contract),
         graph_opts =
           opts
           |> Keyword.replace_lazy(:candidate_state_provider, &ParentTenants.loader/1)
           |> Keyword.replace_lazy(:record_state_provider, &ParentTenants.loader/1)
           |> Keyword.put(:context, context)
           |> Keyword.put(:candidate_parent_command, root_command)
           |> Keyword.put(:collection_rule_operation, operation.type)
           |> Keyword.put(:collection_parent_field_types, field_types(contract))
           |> Keyword.put(
             :graph_root_tenant,
             PortableCommand.graph_root_tenant(root_operation, context, known)
           )
           |> Keyword.update(
             :graph_limits,
             %Limits.Graph{root: operation.domain, root_filters: root_filters},
             &%{&1 | root: operation.domain, root_filters: root_filters}
           )
           |> limit_children(root_operation, contract, nil)
           |> Keyword.put(
             :shared_parent?,
             contract.scope[:shared] == true and not is_nil(context_value(context, :tenant_id))
           ),
         {:ok, child_nodes} <-
           compile_relationships(
             operation.domain,
             contract,
             nested_payload,
             root_command.operation,
             {"root", "root", root_key},
             [],
             graph_opts,
             1
           ),
         child_nodes = Enum.map(child_nodes, &after_parents/1),
         [root_node | child_nodes] = return_tenants([root_node | child_nodes]),
         child_nodes = propagate_bound_scope(root_node, child_nodes, operation, graph_opts),
         {:ok, graph} <-
           Graph.new([root_node | child_nodes], {"root", "root"},
             metadata: %{
               contract_fingerprint: contract.fingerprint,
               root_returning: operation.returning || :none,
               membership_parent_lock: membership_parent_lock(root_command.operation, root_key)
             }
           ),
         {:ok, graph} <- Selecto.Write.Members.limit(graph, operation.members) do
      {:ok, graph, context}
    else
      {:error, %Selecto.Write.Error{} = error} ->
        {:error, Error.new(error.type, error.message, details: error.details)}

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  defp resolve_root_upsert(%Command{operation: :upsert} = command, key, contract, opts) do
    loader = Keyword.get(opts, :candidate_state_provider)

    if is_function(loader, 1) do
      opts = Keyword.put(opts, :collection_parent_field_types, field_types(contract))

      with {:ok, branch, scoped} <-
             SelectoUpdato.DeclaredFlags.parent_branch(:upsert, command, key, loader, opts) do
        case branch do
          :insert ->
            {:ok,
             %{
               command
               | operation: :insert,
                 metadata: strip_upsert(command.metadata),
                 required_capabilities: [:insert]
             }}

          :update ->
            fields =
              Map.get(command.metadata, :upsert_update_fields, []) |> Enum.map(&to_string/1)

            assignments = Enum.filter(command.assignments, &(to_string(&1.field) in fields))

            {:ok,
             %{
               scoped
               | assignments: assignments,
                 metadata: command.metadata |> strip_upsert() |> updated_guards(fields),
                 required_capabilities: [:update]
             }}
        end
      end
    else
      {:error,
       Error.new(:validation, "Nested upsert needs protected branch state",
         details: %{code: :required_data_rule_pending, path: [], stage: :candidate}
       )}
    end
  end

  defp resolve_root_upsert(command, _key, _contract, _opts), do: {:ok, command}

  # The row that an upsert finds keeps its key and the references that it does not
  # assign, so only the guards of the updated fields are left.
  defp updated_guards(metadata, fields) do
    guards =
      metadata
      |> Map.get(:foreign_key_guards, [])
      |> Enum.filter(&(&1[:generated] != true and to_string(&1.field) in fields))

    if guards == [],
      do: Map.delete(metadata, :foreign_key_guards),
      else: Map.put(metadata, :foreign_key_guards, guards)
  end

  defp strip_upsert(metadata),
    do:
      Map.drop(metadata, [
        :conflict_target,
        :declared_conflict_targets,
        :upsert_update_fields,
        :protected_upsert_receipt,
        :protected_upsert_subject
      ])

  # A nested update or delete changes the membership of a collection that is
  # owned by the selected root row.  The portable graph makes that obligation
  # explicit so an adapter can acquire the same parent lock even when no
  # candidate rule happened to request prior child rows.  Inserts create their
  # parent inside this graph, so there is no existing membership to protect.
  defp membership_parent_lock(operation, root_key) when operation in [:update, :delete],
    do: %{parent_key: root_key}

  defp membership_parent_lock(_operation, _root_key), do: nil

  defp compile_relationships(
         domain,
         contract,
         nested_payload,
         parent_operation,
         parent_ref,
         parent_path,
         opts,
         depth
       ) do
    with :ok <- validate_nesting_depth(depth, parent_path),
         :ok <-
           validate_omitted_collections(
             domain,
             contract,
             nested_payload,
             parent_operation,
             parent_ref,
             parent_path,
             opts
           ) do
      nested_payload
      |> Enum.sort_by(fn {relationship, _value} -> to_string(relationship) end)
      |> Enum.reduce_while({:ok, []}, fn {relationship, value}, {:ok, nodes} ->
        spec = relationship_spec(contract.relationships, relationship)

        case compile_relationship(
               domain,
               contract,
               relationship,
               spec,
               value,
               parent_operation,
               parent_ref,
               parent_path,
               opts,
               depth
             ) do
          {:ok, relationship_nodes} -> {:cont, {:ok, nodes ++ relationship_nodes}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp validate_omitted_collections(
         parent_domain,
         contract,
         payload,
         operation,
         {_node, _row, parent_key},
         path,
         opts
       ) do
    submitted = MapSet.new(Map.keys(payload), &to_string/1)
    rule_operation = Keyword.fetch!(opts, :collection_rule_operation)

    Enum.reduce_while(contract.relationships, :ok, fn {name, spec}, :ok ->
      # Bounds describe the collection of a retained parent. Deleting that
      # parent does not mutate its omitted descendants into an empty candidate.
      # Explicitly applicable rule bindings still follow their operation masks.
      if ((operation != :delete and SelectoUpdato.DeclaredFlags.collection?(spec)) or
            SelectoUpdato.RuleValidation.relationship_rules?(contract, name, rule_operation)) and
           not MapSet.member?(submitted, to_string(name)) do
        result =
          with {:ok, domain, child_contract, limits} <- child_domain(spec, opts, path),
               {:ok, limits} <-
                 limit_by_engine(false, domain, child_contract, limits, opts, path),
               child = %Operation{domain: domain, filters: [], limits: limits},
               {:ok, relation} <- relation([], child_contract, path),
               {:ok, key} <- child_key(spec, path),
               {:ok, tenants} <- parent_tenants(contract, child_contract, opts, path),
               {:ok, identity} <- identity_fields(spec, domain, operation, path),
               {:ok, trusted} <- trusted_scope(false, child, opts, path),
               {:ok, scope} <-
                 collection_scope_predicate(child_contract, child, opts, trusted.filters),
               {:ok, required} <- QueryEnforcement.compile(child, child_contract),
               {:ok, association} <-
                 association(
                   {parent_domain, contract},
                   name,
                   {child_contract, relation, key},
                   parent_key,
                   opts
                 ) do
            scope = combine_scope_predicates(scope, required)

            collection_opts =
              opts
              |> Keyword.put(:collection_field_types, field_types(child_contract))
              |> Keyword.put(:collection_fields, declared_fields(child_contract))
              |> Keyword.put(:collection_path, path ++ [normalize_path_segment(name)])
              |> Keyword.put(:collection_scope_predicate, scope)
              |> Keyword.put(:collection_association, association)
              |> Keyword.put(
                :collection_ownership,
                ownership(opts, parent_key, key, tenants)
              )
              |> Keyword.put(
                :collection_scope_columns,
                QueryEnforcement.candidate_columns(child, opts)
              )

            with {:ok, []} <-
                   SelectoUpdato.RuleValidation.validate_nested_collection(
                     operation,
                     contract,
                     name,
                     [],
                     :delta,
                     path ++ [normalize_path_segment(name)],
                     identity,
                     Map.keys(field_types(child_contract)),
                     parent_key,
                     relation,
                     key,
                     collection_opts
                   ) do
              if operation == :delete do
                :ok
              else
                SelectoUpdato.DeclaredFlags.validate(
                  spec,
                  [],
                  operation,
                  :delta,
                  name,
                  identity,
                  Map.keys(field_types(child_contract)),
                  parent_key,
                  relation,
                  key,
                  collection_opts
                )
              end
            end
          end

        if result == :ok, do: {:cont, :ok}, else: {:halt, result}
      else
        {:cont, :ok}
      end
    end)
  end

  defp compile_relationship(
         parent_domain,
         parent_contract,
         relationship,
         spec,
         value,
         parent_operation,
         {parent_node, parent_row, parent_key},
         parent_path,
         opts,
         depth
       ) do
    path = parent_path ++ [normalize_path_segment(relationship)]

    with {:ok, cardinality} <- cardinality(spec, path),
         {:ok, representation, entries} <-
           relationship_entries(value, cardinality, spec, parent_operation, path),
         :ok <-
           validate_relationship_policy(
             spec,
             relationship,
             parent_operation,
             representation,
             path
           ),
         {:ok, child_domain, child_contract, limits} <- child_domain(spec, opts, path),
         opts = Keyword.update!(opts, :shared_parent?, &(&1 and tenantless?(child_contract))),
         :ok <- readonly_child(child_contract, relationship, parent_operation, path),
         :ok <- bound_by_primary_key(spec, parent_key, path),
         :ok <- PortableCommand.ensure_readable_scope(child_contract),
         {:ok, strategy} <- strategy(spec, parent_operation, representation, path),
         delete_missing? = strategy == :sync and delete_missing?(spec, representation),
         strategy = if(strategy == :sync and not delete_missing?, do: :ordered, else: strategy),
         written? = delete_missing? or entries != [],
         {:ok, limits} <-
           limit_by_engine(written?, child_domain, child_contract, limits, opts, path),
         child = %Operation{domain: child_domain, filters: [], limits: limits},
         :ok <- required_tenant(written?, child, child_contract, opts),
         :ok <- shared_child(written?, child_contract, opts, path),
         {:ok, child_required} <- QueryEnforcement.compile(child, child_contract),
         {:ok, child_key} <- child_key(spec, path),
         {:ok, tenants} <- parent_tenants(parent_contract, child_contract, opts, path),
         {:ok, child_relation} <- relation([], child_contract, path),
         {:ok, identity_fields} <- identity_fields(spec, child_domain, parent_operation, path),
         {:ok, predicate_fields} <- predicate_fields(spec, identity_fields, path),
         {:ok, scope} <- trusted_scope(written?, child, opts, path),
         {:ok, collection_scope} <-
           collection_scope_predicate(child_contract, child, opts, scope.filters),
         collection_scope = combine_scope_predicates(collection_scope, child_required),
         {:ok, association} <-
           association(
             {parent_domain, parent_contract},
             relationship,
             {child_contract, child_relation, child_key},
             parent_key,
             opts
           ),
         collection_opts =
           opts
           |> Keyword.put(:collection_field_types, field_types(child_contract))
           |> Keyword.put(:collection_fields, declared_fields(child_contract))
           |> Keyword.put(:collection_path, path)
           |> Keyword.put(
             :collection_delete_missing,
             value(spec, :delete_missing) == true or
               value(value(spec, :write, %{}), :omission) in [:delete_missing, "delete_missing"]
           )
           |> Keyword.put(:collection_scope_predicate, collection_scope)
           |> Keyword.put(:collection_association, association)
           |> Keyword.put(:collection_ownership, ownership(opts, parent_key, child_key, tenants))
           |> Keyword.put(
             :collection_scope_columns,
             QueryEnforcement.candidate_columns(child, opts)
           ),
         {:ok, entries} <-
           prepare_upserts(
             entries,
             child,
             child_contract,
             parent_operation,
             relationship,
             identity_fields,
             parent_key,
             child_relation,
             child_key,
             collection_opts
           ),
         {:ok, entries} <-
           SelectoUpdato.RuleValidation.validate_nested_collection(
             parent_operation,
             parent_contract,
             relationship,
             entries,
             representation,
             path,
             identity_fields,
             Map.keys(field_types(child_contract)),
             parent_key,
             child_relation,
             child_key,
             collection_opts
           ),
         node_id = path_id(path),
         {:ok, rows_and_nested} <-
           compile_rows(
             entries,
             child,
             child_contract,
             child_key,
             {parent_node, parent_row, parent_key},
             path,
             cardinality,
             identity_fields,
             predicate_fields,
             Keyword.put(opts, :association, association),
             tenants
           ),
         {rows, nested_by_row} = Enum.unzip(rows_and_nested),
         :ok <-
           SelectoUpdato.DeclaredFlags.validate(
             spec,
             normalized_candidate_entries(entries, rows),
             parent_operation,
             representation,
             relationship,
             identity_fields,
             Map.keys(field_types(child_contract)),
             parent_key,
             child_relation,
             child_key,
             collection_opts
           ),
         :ok <-
           final_collection_candidate(
             parent_operation,
             parent_contract,
             relationship,
             entries,
             rows,
             representation,
             path,
             identity_fields,
             child_contract,
             parent_key,
             child_relation,
             child_key,
             collection_opts
           ),
         :ok <- validate_child_operations(spec, rows, path),
         :ok <- validate_delete_missing_policy(spec, child_contract, delete_missing?, path),
         :ok <- unread_deletes(child_contract, delete_missing?, path),
         {:ok, deleted_scope} <-
           PortableCommand.bind_filter_times(collection_scope, scope, opts),
         {:ok, sync_predicate} <-
           sync_predicate(
             strategy,
             child_key,
             parent_ref(parent_node, parent_row, parent_key),
             AssociationRows.narrow(deleted_scope, association)
           ),
         {:ok, relation} <- relation(rows, child_contract, path),
         node = %Node{
           id: node_id,
           path: path,
           relation: relation,
           strategy: strategy,
           rows: rows,
           identity_fields: identity_fields,
           field_types: field_types(child_contract),
           sync_predicate: sync_predicate,
           delete_missing?: delete_missing?,
           metadata:
             %{
               relationship: to_string(relationship),
               ownership: value(spec, :ownership),
               mutation_mode: representation,
               identity_mapping?: identity_mapping?(spec)
             }
             |> put_tenants(tenants, parent_node, parent_row)
             |> put_scope_fields(
               PortableCommand.scope_fields(
                 scope,
                 effective_child_contract(child_contract, child, opts)
               )
             )
             |> put_bound_scope(bound_cleanup?(collection_scope, rows, opts))
             |> put_hidden_identity(identity_fields, child_domain)
         },
         {:ok, descendant_nodes} <-
           compile_descendants(
             nested_by_row,
             child_domain,
             child_contract,
             node_id,
             limit_children(
               opts,
               %Operation{domain: value(spec, :domain)},
               child_contract,
               SelectoUpdato.WriteContract.relation_name(child_contract.source)
             )
             |> put_ownership(parent_key, child_key, tenants),
             depth
           ) do
      {:ok, [node | descendant_nodes]}
    end
  end

  defp prepare_upserts(
         entries,
         %Operation{domain: domain} = child,
         contract,
         operation,
         relationship,
         identity,
         parent_key,
         relation,
         child_key,
         opts
       ) do
    if Enum.any?(entries, &(&1.operation == :upsert)) do
      parent = Keyword.fetch!(opts, :candidate_parent_command)
      bound = bound_values(contract, child, opts)

      with {:ok, state, owner} <-
             SelectoUpdato.DeclaredFlags.prior(
               operation,
               parent,
               relationship,
               identity,
               Map.keys(field_types(contract)),
               parent_key,
               relation,
               child_key,
               opts
             ) do
        Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, result} ->
          if entry.operation == :upsert do
            with {:ok, op} <-
                   SelectoUpdato.Upsert.apply_domain_conflict_policy(
                     SelectoUpdato.upsert(SelectoUpdato.new(domain), entry.attrs)
                   ) do
              target = op.conflict_target
              given = Map.new(entry.attrs, fn {field, value} -> {to_string(field), value} end)
              attrs = bound |> Map.merge(given) |> Map.put(to_string(child_key), owner)

              entry =
                entry
                |> Map.put(:conflict_target, stated_target(target, given, bound))
                |> Map.put(:sought_key, Map.take(given, Enum.map(target, &to_string/1)))

              matches =
                Enum.filter(state.rows, fn row ->
                  Enum.all?(target, fn f ->
                    key = to_string(f)
                    value = Map.get(attrs, key)
                    not is_nil(value) and Map.get(row, key, Map.get(row, f)) == value
                  end)
                end)

              case matches do
                [] ->
                  {:cont, {:ok, result ++ [Map.put(entry, :owned_prior, nil)]}}

                [row] ->
                  {:cont, {:ok, result ++ [Map.put(entry, :owned_prior, row)]}}

                _ ->
                  {:halt,
                   {:error, graph_error("ambiguous child conflict identity", [relationship], %{})}}
              end
            else
              error -> {:halt, error}
            end
          else
            {:cont, {:ok, result ++ [entry]}}
          end
        end)
      end
    else
      {:ok, entries}
    end
  end

  # The tenant and the site that a new row takes when the entry leaves them out. A stored
  # row is found by them as well.
  defp bound_values(contract, child, opts) do
    scope = effective_child_contract(contract, child, opts).scope
    tenant_id = opts |> Keyword.get(:context, %{}) |> context_value(:tenant_id)

    tenant =
      for field <- [get_in(scope, [:tenant, :field]), scope[:root_tenant_column]],
          not is_nil(field) and not is_nil(tenant_id),
          do: {to_string(field), tenant_id}

    site =
      case scope[:site_pin] do
        %{field: field, values: [value]} -> [{to_string(field), value}]
        _none -> []
      end

    Map.new(site ++ tenant)
  end

  # The fields by which the entry is told from its siblings, without those that it leaves
  # to the bound scope: every row of the collection has the same value there.
  defp stated_target(target, given, bound) do
    left_out = &(is_map_key(bound, to_string(&1)) and not is_map_key(given, to_string(&1)))

    case Enum.reject(target, left_out) do
      [] -> target
      stated -> stated
    end
  end

  # Split only the execution command after upsert governance has approved both
  # branches. Existing owned rows receive an identity-and-parent guarded update;
  # absent rows use plain INSERT so a foreign conflict can never be updated.
  defp scope_child_upsert(%Command{operation: :upsert} = command, entry, identity, association) do
    metadata =
      Map.drop(command.metadata, [
        :conflict_target,
        :declared_conflict_targets,
        :upsert_update_fields,
        :protected_upsert_receipt,
        :protected_upsert_subject
      ])

    case Map.get(entry, :owned_prior) do
      nil ->
        %{command | operation: :insert, metadata: metadata, required_capabilities: [:insert]}

      prior ->
        fields = Map.get(command.metadata, :upsert_update_fields, []) |> Enum.map(&to_string/1)
        assignments = Enum.filter(command.assignments, &(to_string(&1.field) in fields))

        predicate =
          Enum.map(identity, fn field ->
            {:eq, {:field, to_string(field)},
             {:literal, Map.get(prior, to_string(field), Map.get(prior, field))}}
          end)

        %{
          command
          | operation: :update,
            assignments: assignments,
            predicate: AssociationRows.narrow({:and, predicate}, association),
            metadata: updated_guards(metadata, fields),
            required_capabilities: [:update]
        }
    end
  end

  defp scope_child_upsert(command, _entry, _identity, _association), do: command

  # The children that the association of this name takes to the parent, or nil for all.
  defp association({domain, contract}, name, {child_contract, child, child_key}, key, opts) do
    parent = Keyword.fetch!(opts, :candidate_parent_command)
    edge = %{parent: parent.relation, parent_key: key, child: child, child_key: child_key}

    with {:ok, association} <-
           AssociationRows.new(
             contract.source,
             value(domain, :schemas, %{}),
             name,
             child_contract.source,
             edge
           ),
         do: {:ok, AssociationRows.before(association, parent)}
  end

  # The tenant columns that a child shares with its parent: those of the same name, or
  # the only one of each. Where the engine's own tenant binds both, no row of another
  # tenant can be the parent. Where both declare tenants and none is shared, nothing says
  # whose the child is, and it is refused.
  defp parent_tenants(parent, child, opts, path) do
    above = PortableCommand.tenant_columns(parent)
    own = PortableCommand.tenant_columns(child)
    fields = child.source |> ContractCore.relation_fields() |> Enum.map(&to_string/1)
    named = if length(above) > 1, do: own ++ fields, else: own
    bound? = not is_nil(opts |> Keyword.get(:context, %{}) |> context_value(:tenant_id))

    two? = opts |> graph_limits() |> Map.get(:root) |> two_tenant_columns?()

    case {above, own, Enum.filter(above, &(&1 in named))} do
      {[], _own, _shared} ->
        {:ok, []}

      {_above, [], _shared} ->
        {:ok, []}

      # Below a root with two, the one is the tenant and the other the site.
      {[one], [other], []} when not bound? and not two? ->
        {:ok, [{one, other}]}

      {_above, _own, []} when bound? ->
        {:ok, []}

      {_above, _own, []} ->
        {:error,
         graph_error(
           "a nested domain has to name one of its tenant columns like one of its parent",
           path,
           %{code: :invalid_domain, fields: own, parent_fields: above},
           :invalid_domain
         )}

      {_above, _own, shared} ->
        pairs = Enum.map(shared, &{&1, &1})
        {:ok, Enum.reject(pairs, &(bound? and &1 == {hd(above), hd(own)}))}
    end
  end

  defp two_tenant_columns?(nil), do: false

  defp two_tenant_columns?(root) do
    tenant = root |> value(:source, %{}) |> value(:tenant_field)

    scope =
      root |> value(:writes) |> value(:scope) |> value(:tenant) |> value(:field)

    tenant != nil and scope != nil and to_string(tenant) != to_string(scope)
  end

  defp put_tenants(metadata, [], _node, _row), do: metadata

  defp put_tenants(metadata, tenants, node, row),
    do: Map.put(metadata, :parent_tenants, ParentTenants.sources(tenants, node, row))

  # A row returns the tenant that its children take from it. The result of the write has
  # only what the caller asked for (`root_returning`).
  defp return_tenants(nodes) do
    sources =
      for node <- nodes,
          metadata <- [node.metadata | Enum.map(node.rows, & &1.metadata)],
          %{from: {:generated, from, row, field}} <- ParentTenants.of(metadata),
          uniq: true,
          do: {{from, row}, field}

    fields = Enum.group_by(sources, &elem(&1, 0), &elem(&1, 1))

    for node <- nodes do
      rows =
        for row <- node.rows do
          command = ensure_returning(row.command, Map.get(fields, {node.id, row.id}, []))
          %{row | command: command}
        end

      %{node | rows: rows}
    end
  end

  # Each row is written after its parent.
  defp after_parents(%Node{} = node) do
    rows =
      Enum.map(node.rows, fn row ->
        %{row | command: Map.update!(row.command, :predicate, &AssociationRows.written/1)}
      end)

    %{node | rows: rows, sync_predicate: AssociationRows.written(node.sync_predicate)}
  end

  defp final_collection_candidate(
         operation,
         contract,
         relationship,
         entries,
         rows,
         representation,
         path,
         identity_fields,
         child_contract,
         parent_key,
         relation,
         child_key,
         opts
       ) do
    if Keyword.get(opts, :native_rule_candidate?, false) do
      normalized =
        normalized_candidate_entries(entries, rows)

      with {:ok, validated} <-
             SelectoUpdato.RuleValidation.validate_nested_collection(
               operation,
               contract,
               relationship,
               normalized,
               representation,
               path,
               identity_fields,
               Map.keys(field_types(child_contract)),
               parent_key,
               relation,
               child_key,
               opts
             ),
           true <- validated == normalized do
        :ok
      else
        false ->
          {:error,
           Error.new(:validation, "collection normalization changed an approved child command",
             details: %{code: :required_data_rule_pending, path: path}
           )}

        {:error, _} = error ->
          error
      end
    else
      :ok
    end
  end

  defp compile_rows(
         entries,
         %Operation{domain: child_domain, limits: limits},
         child_contract,
         child_key,
         {parent_node, parent_row, parent_key},
         relationship_path,
         cardinality,
         identity_fields,
         predicate_fields,
         opts,
         tenants
       ) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, rows} ->
      attrs = Map.fetch!(entry, :attrs)
      semantic_operation = Map.fetch!(entry, :operation)
      path_segment = entry_path_segment(entry, identity_fields, index)

      row_path =
        if cardinality == :one,
          do: relationship_path,
          else: relationship_path ++ [path_segment]

      row_id = unique_row_id(entry, identity_fields, index)

      with :ok <- validate_nested_entry(attrs, row_path),
           :ok <- reject_generated_field(attrs, child_key, row_path),
           {:ok, flat_payload, nested_payload} <- split_payload(attrs, child_contract),
           :ok <-
             SelectoUpdato.RuleValidation.keep_sought_key(entry, child_contract, flat_payload),
           {:ok, child_operation} <-
             child_operation(
               child_domain,
               flat_payload,
               semantic_operation,
               identity_fields,
               predicate_fields,
               row_path
             ),
           child_operation =
             SelectoUpdato.row_revision(child_operation, Map.get(entry, :row_revision)),
           {:ok, child_operation} <-
             bind_trusted_scope(%{child_operation | limits: limits}, opts, row_path),
           child_operation = limit_references(child_operation, opts),
           child_opts =
             opts
             |> Keyword.put(:graph_bound_fields, [child_key])
             |> put_ownership(parent_key, child_key, tenants),
           {:ok, command, _context} <-
             PortableCommand.compile_flat_internal(
               child_operation,
               child_opts,
               {child_domain, child_contract}
             ) do
        command = scope_child_upsert(command, entry, identity_fields, opts[:association])
        command = ensure_returning(command, identity_fields)
        command = ensure_returning_for_nested(command, child_domain, nested_payload)

        binding = %Binding{
          field: child_key,
          from_node: parent_node,
          from_row: parent_row,
          from_field: parent_key
        }

        row = %Row{
          id: row_id,
          path: row_path,
          command: command,
          bindings: [binding],
          metadata:
            put_tenants(
              %{
                identity: identity_values(attrs, identity_fields),
                client_identity: Map.get(entry, :client_identity),
                semantic_operation:
                  if(semantic_operation == :upsert,
                    do: :upsert,
                    else: effective_semantic_operation(semantic_operation, command.operation)
                  )
              },
              tenants,
              parent_node,
              parent_row
            )
        }

        held? =
          semantic_operation == :upsert or not is_nil(child_operation.row_revision) or
            (command.operation == :update and
               SelectoUpdato.RuleValidation.requires_record_state?(:update, child_contract))

        # The command does what an upsert came down to. The rules are still those of
        # the upsert.
        rule_operation = if semantic_operation == :upsert, do: :upsert, else: command.operation

        nested_row = {row_id, row_path, rule_operation, nested_payload, command, held?}
        {:cont, {:ok, rows ++ [{row, nested_row}]}}
      else
        {:error, %Error{} = error} ->
          {:halt, {:error, prefix_nested_rule_error(error, row_path)}}
      end
    end)
  end

  defp compile_descendants(nested_by_row, child_domain, child_contract, node_id, opts, depth) do
    Enum.reduce_while(nested_by_row, {:ok, []}, fn
      {_row_id, _row_path, _rule_operation, nested, _command, _held?}, {:ok, nodes}
      when map_size(nested) == 0 and map_size(child_contract.relationships) == 0 ->
        {:cont, {:ok, nodes}}

      {row_id, row_path, rule_operation, nested, command, held?}, {:ok, nodes} ->
        nested_opts =
          opts
          |> Keyword.put(:candidate_parent_command, command)
          |> Keyword.put(:collection_rule_operation, rule_operation)
          |> Keyword.put(:collection_parent_field_types, field_types(child_contract))

        with {:ok, parent_key} <- primary_key(child_domain),
             :ok <- if(held?, do: :ok, else: hold_owner(command, parent_key, opts)),
             {:ok, child_nodes} <-
               compile_relationships(
                 child_domain,
                 child_contract,
                 nested,
                 command.operation,
                 {node_id, row_id, parent_key},
                 row_path,
                 nested_opts,
                 depth + 1
               ) do
          {:cont, {:ok, nodes ++ child_nodes}}
        else
          {:error, _} = error -> {:halt, error}
        end
    end)
  end

  defp put_ownership(opts, parent_key, child_key, tenants) do
    ownership = ownership(opts, parent_key, child_key, tenants)
    Keyword.put(opts, :record_state_ownership, ownership)
  end

  defp ownership(opts, parent_key, child_key, tenants) do
    %{
      parent_command: Keyword.fetch!(opts, :candidate_parent_command),
      parent_key: parent_key,
      child_key: child_key,
      tenants: tenants,
      above: Keyword.get(opts, :record_state_ownership)
    }
  end

  # The rows below a stored child are found through its key. The child must first
  # be known to belong to its own parent, or they would be read, and judged by a
  # rule, for a row that the graph may not reach. A child whose own stored row was
  # read, for a rule, a revision or an upsert, is known to belong to it.
  defp hold_owner(%Command{operation: operation} = command, key, opts)
       when operation in [:update, :delete] do
    case Keyword.get(opts, :record_state_provider) do
      nil ->
        :ok

      provider ->
        request = %RecordRequest{
          operation: :update,
          relation: command.relation,
          predicate: command.predicate,
          metadata: command.metadata,
          context: Keyword.get(opts, :context) || %{},
          fields: [to_string(key)],
          ownership: Keyword.fetch!(opts, :record_state_ownership)
        }

        with {:error, %Selecto.Write.Error{} = error} <- provider.(request) do
          {:error, Error.new(error.type, error.message, details: error.details)}
        else
          {:ok, %RecordState{}} -> :ok
        end
    end
  end

  defp hold_owner(_command, _key, _opts), do: :ok

  defp validate_nesting_depth(depth, _path) when depth <= @max_nesting_depth, do: :ok

  defp validate_nesting_depth(depth, path) do
    {:error,
     graph_error(
       "nested write exceeds the maximum relationship depth",
       path,
       %{depth: depth, max_depth: @max_nesting_depth}
     )}
  end

  # Bound status flows from the root, or from any node, to every descendant
  # write and delete at every depth: if the root or any
  # node is bound (engine tenant, trusted pin, query enforcement, a scoped
  # collection, a bound command), every node is marked `bound_scope` (its
  # delete-missing cleanup runs the bound delete contract) and every row
  # command carries `bound_scope`: explicit delta deletes, link_delta
  # Unlinks, and descendant inserts and updates, so the adapter
  # refuses statement-level triggers and rules for each.
  defp propagate_bound_scope(%Node{} = root_node, child_nodes, %Operation{} = operation, opts) do
    nodes = [root_node | child_nodes]

    bound? =
      not is_nil(operation.query_enforcement) or
        bound_cleanup?(nil, Enum.flat_map(nodes, & &1.rows), opts) or
        Enum.any?(nodes, &(Map.get(&1.metadata || %{}, :bound_scope) == true))

    if bound? do
      Enum.map(child_nodes, fn node ->
        %{
          node
          | metadata: Map.put(node.metadata || %{}, :bound_scope, true),
            rows: Enum.map(node.rows, &bind_row/1)
        }
      end)
    else
      child_nodes
    end
  end

  defp bind_row(%Row{command: %Command{} = command} = row),
    do: %{
      row
      | command: %{command | metadata: Map.put(command.metadata || %{}, :bound_scope, true)}
    }

  defp bind_row(row), do: row

  # A delete-missing cleanup is a bound-scope delete when the
  # collection is scoped (tenant or required filters), a trusted pin or
  # engine tenant governs the graph, or the parent or any child command is
  # itself bound (post-image, query enforcement, tenant fields).
  defp bound_cleanup?(collection_scope, rows, opts) do
    parent = Keyword.get(opts, :candidate_parent_command)
    context = Keyword.get(opts, :context) || %{}

    commands =
      [parent | Enum.map(rows, &Map.get(&1, :command))]
      |> Enum.filter(&match?(%Command{}, &1))

    not is_nil(collection_scope) or
      not is_nil(Keyword.get(opts, :graph_root_tenant)) or
      not is_nil(map_get(context, :tenant_id)) or
      map_get(context, :required_filters) not in [nil, []] or
      Keyword.get(opts, :required_filters) not in [nil, []] or
      Enum.any?(commands, &bound_command?/1)
  end

  defp bound_command?(%Command{metadata: metadata}) when is_map(metadata) do
    Enum.any?(
      [:post_image, :bound_scope, :query_enforcement, :tenant_fields, :insert_admission],
      &(Map.get(metadata, &1) not in [nil, [], false])
    )
  end

  defp bound_command?(_command), do: false

  defp map_get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp map_get(_map, _key), do: nil

  # The cleanup has no row's command to take them from when the list is empty.
  defp put_scope_fields(metadata, []), do: metadata
  defp put_scope_fields(metadata, fields), do: Map.put(metadata, :tenant_fields, fields)

  # The caller is not told the stored value of an identity field that the domain hides.
  defp put_hidden_identity(metadata, identity_fields, domain) do
    withheld = Redaction.root_fields(domain)

    case Enum.filter(identity_fields, &MapSet.member?(withheld, to_string(&1))) do
      [] -> metadata
      hidden -> Map.put(metadata, :hidden_identity, hidden)
    end
  end

  defp put_bound_scope(metadata, true), do: Map.put(metadata, :bound_scope, true)
  defp put_bound_scope(metadata, false), do: metadata

  # A trusted context's required filters bound every graph child as they
  # bound the root: each joins the child's pre-image (its filters) and its
  # post-image (trusted scope), so a child row outside the pin is neither
  # read, written nor left behind. A child whose relation lacks a pinned
  # column cannot be bound and refuses the graph.
  defp bind_trusted_scope(%Operation{domain: domain} = child, opts, path) do
    filters = SelectoUpdato.Tenant.requested_required_filters(child, opts)
    source = Map.get(domain, :source, Map.get(domain, "source")) || %{}

    unbound =
      filters
      |> Enum.flat_map(&ExactCompare.comparison_fields/1)
      |> Enum.map(&(&1 |> String.split(".") |> List.last()))
      |> missing_fields(source)

    if unbound == [] do
      child = Enum.reduce(filters, child, &SelectoUpdato.Tenant.require_tenant_filter(&2, &1))
      trusted = filters ++ graph_limits(opts).tenant_filters
      {:ok, %{child | limits: Limits.trust(child.limits, trusted, :context)}}
    else
      unbound_child(unbound, path)
    end
  end

  # A child domain with `tenant_required` that the write changes takes the tenant
  # bound for the whole write, or a trusted required filter on its own tenant field.
  defp required_tenant(false, _child, _contract, _opts), do: :ok

  defp required_tenant(true, %Operation{domain: domain, limits: limits}, contract, opts) do
    context = Keyword.get(opts, :context, %{})

    SelectoUpdato.Tenant.ensure_required_tenant(
      domain,
      [context, SelectoUpdato.Tenant.execution_context_tenant(context)],
      Limits.Source.required(nil, limits) ++
        graph_limits(opts).tenant_filters ++
        SelectoUpdato.Tenant.requested_required_filters(%Operation{}, opts),
      SelectoUpdato.WriteContract.relation_name(contract.source)
    )
  end

  # Below a table that all tenants share, no key ties a row to the bound tenant. A
  # child there names its own tenant or is shared itself.
  defp shared_child(written?, contract, opts, path) do
    if written? and opts[:shared_parent?] and contract.scope[:shared] != true do
      {:error,
       Error.new(
         :missing_tenant_scope,
         "nothing limits the rows of #{inspect(Enum.map_join(path, ".", &to_string/1))} to the " <>
           "tenant, as all tenants share the table above; declare the child's tenant_field or, " <>
           "if all tenants share its table too, set writes.scope.shared in its domain",
         details: %{
           code: :missing_tenant_scope,
           reason: :child_of_shared_table,
           path: path
         }
       )}
    else
      :ok
    end
  end

  defp tenantless?(contract) do
    is_nil(ContractCore.map_value(contract.source, :tenant_field)) and
      is_nil(get_in(contract.scope, [:tenant, :field]))
  end

  # The required filters of the engine's tenant hold every child that is written, in
  # any form that a query takes. Those of the engine's domain hold a child on the
  # same relation.
  # A collection that isn't written is only checked, for what can limit it.
  defp limit_by_engine(false, domain, contract, limits, opts, path) do
    with {:error, _unbound} <- limit_by_engine(true, domain, contract, limits, opts, path),
         do: {:ok, limits}
  end

  defp limit_by_engine(true, domain, contract, limits, opts, path) do
    own = List.wrap(Limits.Source.required(domain, limits))
    {entries, kept} = Limits.Source.for_child(graph_limits(opts), contract.source, own)
    columns = entries |> Enum.map(& &1.condition) |> PortableCommand.filter_columns()

    case missing_fields(columns, contract.source) do
      [] -> {:ok, Limits.carry(limits, entries, kept)}
      unbound -> unbound_child(unbound, path)
    end
  end

  # A graph that is compiled without an engine has none of an engine's limits.
  defp graph_limits(opts), do: Keyword.get(opts, :graph_limits, %Limits.Graph{})

  defp missing_fields(names, source) do
    fields = source |> ContractCore.relation_fields() |> Enum.map(&to_string/1)
    names |> Enum.uniq() |> Enum.reject(&(&1 in fields)) |> Enum.sort()
  end

  defp unbound_child(fields, path) do
    {:error,
     Error.new(:missing_tenant_scope, "a graph child cannot be bound to the trusted scope",
       details: %{code: :trusted_scope_unbound_child, path: path, fields: fields}
     )}
  end

  # The trusted filters for the stored rows that a collection is compared with
  # and for those that a sync deletes, the same as for the rows that it names.
  defp trusted_scope(false, child, opts, path) do
    with {:error, _unbound} <- trusted_scope(true, child, opts, path), do: {:ok, child}
  end

  defp trusted_scope(true, child, opts, path), do: bind_trusted_scope(child, opts, path)

  defp child_operation(domain, attrs, :upsert, _identity_fields, _predicate_fields, _path) do
    {:ok, SelectoUpdato.upsert(SelectoUpdato.new(domain), attrs)}
  end

  defp child_operation(domain, attrs, operation, _identity_fields, _predicate_fields, _path)
       when operation in [:insert, :create, :link] do
    {:ok, SelectoUpdato.insert(SelectoUpdato.new(domain), attrs)}
  end

  defp child_operation(domain, attrs, operation, identity_fields, predicate_fields, path)
       when operation in [:update, :auto] do
    identity = identity_values(attrs, identity_fields)

    if map_size(identity) == length(identity_fields) do
      with {:ok, predicate} <- required_identity_values(attrs, predicate_fields, path) do
        changes = drop_fields(attrs, predicate_fields)

        build_child_update(changes, domain, predicate, path)
      end
    else
      if operation == :auto do
        {:ok, SelectoUpdato.insert(SelectoUpdato.new(domain), attrs)}
      else
        {:error,
         graph_error("nested child update requires its complete stable identity", path, %{
           identity_fields: identity_fields
         })}
      end
    end
  rescue
    error in ArgumentError ->
      {:error,
       Error.new(:invalid_graph, "nested relationship identity is invalid",
         details: %{path: path, error: Exception.message(error)}
       )}
  end

  defp child_operation(domain, attrs, operation, identity_fields, predicate_fields, path)
       when operation in [:delete, :unlink] do
    with {:ok, _identity} <- required_identity_values(attrs, identity_fields, path),
         {:ok, predicate} <- required_identity_values(attrs, predicate_fields, path) do
      delete =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.filters(Enum.map(predicate, fn {field, value} -> {field, value} end))
        |> SelectoUpdato.delete()

      {:ok, delete}
    end
  rescue
    error in ArgumentError ->
      {:error,
       Error.new(:invalid_graph, "nested relationship identity is invalid",
         details: %{path: path, error: Exception.message(error)}
       )}
  end

  defp child_operation(_domain, _attrs, operation, _identity_fields, _predicate_fields, path) do
    {:error,
     graph_error("nested relationship operation is unsupported", path, %{operation: operation})}
  end

  defp split_payload(payload, contract) when is_map(payload) do
    relationships = contract.relationships

    {flat, nested} =
      Enum.reduce(payload, {%{}, %{}}, fn {key, value}, {flat, nested} ->
        case relationship_spec(relationships, key) do
          nil -> {Map.put(flat, key, value), nested}
          _spec -> {flat, Map.put(nested, key, value)}
        end
      end)

    {:ok, flat, nested}
  end

  defp split_payload(payload, _contract) do
    {:error,
     Error.new(:invalid_graph, "nested write payload must be a map", details: %{actual: payload})}
  end

  defp put_payload(%Operation{type: type} = operation, payload) when type in [:insert, :upsert],
    do: {:ok, %{operation | attrs: payload}}

  defp put_payload(%Operation{type: :update} = operation, payload),
    do: {:ok, %{operation | changes: payload}}

  defp payload(%Operation{type: type, attrs: attrs}) when type in [:insert, :upsert], do: attrs
  defp payload(%Operation{type: :update, changes: changes}), do: changes
  defp payload(%Operation{}), do: nil

  defp ensure_root_changes(%Operation{type: :update, reference_only: true}, flat, _nested)
       when map_size(flat) > 0 do
    {:error,
     Error.new(:invalid_graph, "anchor update must not include root scalar changes",
       details: %{fields: Map.keys(flat)}
     )}
  end

  defp ensure_root_changes(%Operation{type: :update, reference_only: true}, _flat, nested)
       when map_size(nested) == 0 do
    {:error,
     Error.new(:invalid_graph, "anchor update requires at least one nested relationship change")}
  end

  defp ensure_root_changes(%Operation{type: :update, reference_only: true}, _flat, _nested),
    do: :ok

  defp ensure_root_changes(%Operation{type: :update}, payload, _nested)
       when map_size(payload) == 0 do
    {:error,
     Error.new(:invalid_graph, "nested root update requires at least one writable scalar change")}
  end

  defp ensure_root_changes(%Operation{}, _payload, _nested), do: :ok

  defp validate_relationship_policy(spec, relationship, operation, representation, path)
       when is_map(spec) do
    ownership = canonical_ownership(value(spec, :ownership))
    allowed_modes = declared_mutation_modes(spec)
    allowed_operations = allowed_semantic_operations(spec)
    required_operation = parent_required_operation(operation, representation)

    cond do
      not relationship_operations_declared?(spec) ->
        {:error,
         Error.new(
           :write_policy_missing,
           "nested relationship declares no allowed_ops or write operations",
           details: %{
             relationship: relationship,
             path: path,
             required: [:writes, :relationships, relationship, :allowed_ops]
           }
         )}

      not relationship_writable?(spec) ->
        relationship_error("nested relationship is not writable", relationship, path,
          type: :write_relation_mismatch
        )

      ownership == :shared_association ->
        {:error, shared_relationship_error(relationship, path)}

      representation == :link_delta and ownership != :join_association ->
        relationship_error(
          "link_delta requires join association policy",
          relationship,
          path
        )

      invalid_composition_ownership?(representation, ownership) ->
        relationship_error(
          "nested create, update, and delete require composition ownership",
          relationship,
          path
        )

      undeclared_mutation_mode?(allowed_modes, representation) ->
        relationship_error(
          "mutation representation is not allowed for nested relationship",
          relationship,
          path,
          representation: representation,
          allowed_modes: allowed_modes
        )

      missing_relationship_operation?(required_operation, allowed_operations) ->
        relationship_error("operation is not allowed for nested relationship", relationship, path,
          type: :write_operation_not_enabled,
          operation: required_operation,
          allowed_operations: allowed_operations
        )

      true ->
        :ok
    end
  end

  defp validate_relationship_policy(
         _spec,
         relationship,
         _operation,
         _representation,
         path
       ),
       do: relationship_error("nested relationship policy must be a map", relationship, path)

  defp validate_child_operations(spec, rows, path) do
    explicit? = is_map(value(spec, :write))

    allowed =
      if explicit?, do: allowed_semantic_operations(spec), else: legacy_allowed_operations(spec)

    rows
    |> Enum.map(fn row ->
      if explicit?, do: Map.get(row.metadata, :semantic_operation), else: row.command.operation
    end)
    |> Enum.uniq()
    |> Enum.find(&(&1 not in allowed))
    |> case do
      nil ->
        :ok

      operation ->
        {:error,
         graph_error(
           "nested child operation is not allowed by relationship policy",
           path,
           %{operation: operation, allowed_operations: allowed},
           :write_operation_not_enabled
         )}
    end
  end

  defp validate_delete_missing_policy(_spec, _child_contract, false, _path), do: :ok

  # Both the relationship and the child's own domain must allow the delete.
  defp validate_delete_missing_policy(spec, child_contract, true, path) do
    explicit? = is_map(value(spec, :write))

    allowed =
      if explicit?, do: allowed_semantic_operations(spec), else: legacy_allowed_operations(spec)

    cond do
      :delete not in allowed ->
        {:error,
         graph_error(
           "delete_missing requires nested delete permission",
           path,
           %{operation: :delete, allowed_operations: allowed},
           :write_operation_not_enabled
         )}

      not Selecto.Domain.WriteContract.operation_enabled?(child_contract, :delete) ->
        {:error,
         graph_error(
           "delete_missing requires that the child domain enables delete",
           path,
           %{operation: :delete, allowed_operations: allowed},
           :write_operation_not_enabled
         )}

      true ->
        :ok
    end
  end

  defp unread_deletes(_child_contract, false, _path), do: :ok

  defp unread_deletes(child_contract, true, path),
    do: SelectoUpdato.RuleValidation.ensure_unread_deletes(child_contract, path)

  # A read-only child source is refused before its rows are read, compiled or
  # cleaned up; the relationship policy has already answered first.
  defp readonly_child(child_contract, relationship, operation, path) do
    if SelectoUpdato.ReadOnlySource.readonly?(child_contract),
      do:
        {:error,
         SelectoUpdato.ReadOnlySource.error(child_contract.source, operation, %{
           relationship: relationship,
           path: path
         })},
      else: :ok
  end

  # Below a write, its limits hold its children, next to those from above. A child
  # names its relation, the root nil.
  defp limit_children(opts, operation, contract, relation) do
    context = Keyword.fetch!(opts, :context)
    tenant = PortableCommand.graph_tenant_limits(operation, contract, context)
    limits = {tenant, PortableCommand.graph_host_limits(operation, contract), relation}
    Keyword.update!(opts, :graph_limits, &%{&1 | parents: &1.parents ++ [limits]})
  end

  defp limit_references(operation, opts) do
    above =
      for {_tenant, {declared, host}, _relation} <- graph_limits(opts).parents,
          do: {declared, Enum.map(host, & &1.condition)}

    %{operation | limits: %{operation.limits | above: above, graph: graph_limits(opts).root}}
  end

  # The limits of each parent above on its tenant columns hold each child that has
  # such a column, so it is read, written and cleaned up under them.
  defp child_domain(spec, opts, path) do
    case value(spec, :domain) do
      domain when is_map(domain) ->
        with {:ok, contract} <- compile_contract(domain),
             {:ok, limits} <- carried_limits(contract, opts, path),
             {:ok, filters} <- carried_filters(contract, opts, path),
             {:ok, others} <- tenant_of_child(contract, limits, filters, opts, path) do
          entries = limits ++ filters ++ others
          # The child's own domain cannot let its rows leave them.
          kept = entries |> conditions() |> QueryEnforcement.filter_fields(domain)
          {:ok, domain, contract, Limits.carry(%Limits{}, entries, kept)}
        end

      _other ->
        {:error,
         Error.new(
           :write_policy_missing,
           "nested relationship must declare a child domain with its own write contract",
           details: %{path: path, required: [:domain]}
         )}
    end
  end

  defp carried_limits(contract, opts, path) do
    graph_limits(opts).parents
    |> flat_map_ok(fn {{columns, limits}, _host, _relation} ->
      flat_map_ok(limits, fn limit ->
        case PortableCommand.carry_tenant_limits({columns, [limit.condition]}, contract) do
          {:ok, conditions} -> {:ok, Enum.map(conditions, &%{limit | condition: &1})}
          {:error, column} -> unbound_limit([column], path)
        end
      end)
    end)
  end

  # A condition with two origins is there twice.
  defp conditions(limits), do: limits |> Enum.map(& &1.condition) |> Enum.uniq()

  defp flat_map_ok(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, results} ->
      case fun.(item) do
        {:ok, more} -> {:cont, {:ok, results ++ more}}
        error -> {:halt, error}
      end
    end)
  end

  # A child that has none of a filter's columns belongs to its parent.
  defp carried_filters(contract, opts, path) do
    fields = contract.source |> ContractCore.relation_fields() |> Enum.map(&to_string/1)

    graph_limits(opts).root_filters
    |> Enum.reduce_while({:ok, []}, fn {filter, columns}, {:ok, carried} ->
      case {columns -- fields, columns} do
        {[], _columns} -> {:cont, {:ok, carried ++ [filter]}}
        {columns, columns} -> {:cont, {:ok, carried}}
        {_missing, columns} -> {:halt, unbound_limit(columns, path)}
      end
    end)
  end

  defp unbound_limit(columns, path) do
    {:error,
     Error.new(
       :missing_tenant_scope,
       "a graph child cannot be bound to a tenant limit that reads other columns too",
       details: %{code: :trusted_scope_unbound_child, path: path, fields: columns}
     )}
  end

  # What the host says about a column of a parent that a child declares as its
  # tenant was meant for the child too. The ids that the child is held to, by the
  # bound tenant or by a parent's own tenant column, have to lie within it.
  # Without any, a trusted filter that allows only some ids of the column holds
  # the child, together with the host's. Anything else is refused.
  defp tenant_of_child(contract, limits, filters, opts, path) do
    graph_limits(opts).parents
    |> flat_map_ok(fn {_tenant, host, relation} ->
      tenant_under(host, relation, contract, limits, filters, opts, path)
    end)
  end

  defp tenant_under({declared, limits_above}, relation, contract, limits, filters, opts, path) do
    columns = PortableCommand.tenant_columns(contract)
    host = Enum.map(limits_above, & &1.condition)
    {limits, filters} = {conditions(limits), conditions(filters)}

    trusted =
      SelectoUpdato.Tenant.requested_required_filters(%Operation{}, opts) ++
        graph_limits(opts).tenant_filters

    # The trusted filters reach the child by themselves.
    host = host -- Enum.flat_map(trusted, &PortableCommand.conjuncts/1)

    # A parent that declares no tenant has none to carry.
    {left, named} =
      if declared == [], do: {host, trusted}, else: {host -- filters, trusted ++ filters}

    root = Keyword.get(opts, :graph_root_tenant) || %{}
    held = limits ++ bound_tenant(columns, root[:field], Keyword.get(opts, :context, %{}))

    flat_map_ok(columns -- declared, fn column ->
      limits = Enum.filter(host, &PortableCommand.reads_field?(&1, column))
      carry = Enum.filter(left, &(&1 in limits))
      type = ExactCompare.declared_type_of(contract.source, column)

      cond do
        limits == [] ->
          {:ok, []}

        ids = allowed_ids(held, column, type) ->
          if Enum.all?(limits, &within?(ids, &1, column, type, relation)),
            do: {:ok, []},
            else: unbound_tenant(column, declared, relation, path)

        allowed_ids(named, column, type) &&
            Enum.all?(carry, &PortableCommand.reads_only_field?(&1, column)) ->
          {:ok, Enum.filter(limits_above, &(&1.condition in carry))}

        true ->
          unbound_tenant(column, declared, relation, path)
      end
    end)
  end

  # The bound tenant holds the child's own tenant column and the root's.
  defp bound_tenant([], _root_column, _context), do: []

  defp bound_tenant([first | _] = columns, root_column, context) do
    case context_value(context, :tenant_id) do
      nil -> []
      id -> for column <- columns, column in [first, root_column], do: {column, id}
    end
  end

  # The ids that the filters allow, or nil where they name none.
  defp allowed_ids(filters, column, type) do
    case Selecto.Tenant.column_conditions(filters, column) do
      {[], _rest} ->
        nil

      {sets, _rest} ->
        sets
        |> Enum.map(&MapSet.new(&1, fn id -> typed_id(id, type) end))
        |> Enum.reduce(&MapSet.intersection/2)
    end
  end

  # A child above that is held to one tenant has rows of that tenant only, or none,
  # whatever else its own filters say.
  defp within?(ids, limit, column, type, relation) when not is_nil(relation) do
    case {MapSet.to_list(ids), Selecto.Tenant.column_conditions([limit], column)} do
      {[id], {sets, _rest}} ->
        Enum.all?(sets, &(id in MapSet.new(&1, fn id -> typed_id(id, type) end)))

      _other ->
        within?(ids, limit, column, type, nil)
    end
  end

  defp within?(ids, limit, column, type, nil) do
    with {[_ | _], []} <- Selecto.Tenant.column_conditions([limit], column),
         limit_ids when not is_nil(limit_ids) <- allowed_ids([limit], column, type) do
      MapSet.subset?(ids, limit_ids)
    else
      _other -> false
    end
  end

  # Normalize tenant ids using the column's declared type (matching Selecto.Tenant.Scope).
  defp typed_id(id, :decimal) do
    case if(is_binary(id), do: Selecto.DecimalText.parse(id), else: Decimal.cast(id)) do
      {:ok, decimal} -> Decimal.normalize(decimal)
      :error -> id
    end
  end

  defp typed_id(id, type) when type in [:string, :text] and is_number(id), do: to_string(id)

  defp typed_id(id, type) do
    Where.typed_value(type, id)
  rescue
    _refusal in ScopeRefusal -> id
  end

  defp unbound_tenant(column, declared, relation, path) do
    parent = if relation, do: "the domain of #{relation}", else: "the root"

    remedy =
      if declared == [],
        do:
          "bind the tenant with Selecto.with_tenant(engine, %{tenant_id: id, " <>
            "tenant_field: #{inspect(column)}}) or the write's context, or declare " <>
            "#{column} as the tenant_field of #{parent} and filter by it",
        else: "declare #{column} as the tenant of #{parent} too, and filter by it"

    {:error,
     Error.new(
       :missing_tenant_scope,
       "the filters on #{if relation, do: relation, else: "the root"} do not limit the tenant of " <>
         "#{inspect(Enum.map_join(path, ".", &to_string/1))}; #{remedy}",
       details: %{code: :unbound_child_tenant, path: path, fields: [column]}
     )}
  end

  # The rows are bound to the primary key of their parent. A relationship that names
  # another key means other rows, which may be another tenant's.
  defp bound_by_primary_key(spec, primary_key, path) do
    declared = value(spec, :parent_key)

    if is_nil(declared) or
         (valid_identifier?(declared) and to_string(declared) == to_string(primary_key)) do
      :ok
    else
      {:error,
       graph_error(
         "the parent_key of a relationship that is written must be the parent's primary key",
         path,
         %{code: :invalid_domain, parent_key: declared, primary_key: primary_key},
         :invalid_domain
       )}
    end
  end

  defp child_key(spec, path) do
    key = value(spec, :child_key, value(spec, :foreign_key))

    if valid_identifier?(key),
      do: {:ok, key},
      else:
        {:error, graph_error("nested relationship must declare child_key", path, %{actual: key})}
  end

  defp cardinality(spec, path) do
    case value(spec, :cardinality) do
      cardinality when cardinality in [:one, "one"] ->
        {:ok, :one}

      cardinality when cardinality in [:many, "many"] ->
        {:ok, :many}

      other ->
        {:error,
         graph_error("nested relationship has invalid cardinality", path, %{actual: other})}
    end
  end

  defp relationship_entries(value, cardinality, spec, parent_operation, path) do
    with {:ok, representation, payload} <-
           detect_representation(value, cardinality, spec, parent_operation, path),
         {:ok, entries} <-
           representation_entries(representation, payload, cardinality, spec, path),
         :ok <- validate_max_rows(entries, spec, representation, parent_operation, path),
         :ok <- validate_unique_entry_ids(entries, spec, path),
         :ok <- validate_relationship_validation(entries, spec, representation, path) do
      {:ok, representation, entries}
    end
  end

  defp detect_representation(value, cardinality, spec, parent_operation, path) do
    declared = declared_mutation_modes(spec)
    explicit_authored? = is_map(value) and has_field?(value, :mode)
    explicit_value = if explicit_authored?, do: value(value, :mode)
    explicit = normalize_mutation_mode(explicit_value)

    inferred =
      inferred_representation(explicit, value, declared, cardinality, parent_operation)

    cond do
      explicit_authored? and is_nil(explicit) ->
        {:error,
         graph_error("nested mutation representation is unknown", path, %{
           representation: explicit_value,
           declared_modes: declared
         })}

      declared == [] or inferred in declared ->
        {:ok, inferred, unwrap_representation_payload(value, inferred)}

      true ->
        {:error,
         graph_error(
           "nested mutation representation is not declared by the relationship",
           path,
           %{
             representation: inferred,
             declared_modes: declared
           }
         )}
    end
  end

  defp representation_entries(:append_only, payload, cardinality, spec, path) do
    with {:ok, values} <- collection_values(payload, cardinality, path),
         {:ok, values} <- validate_item_bounds(values, spec, path, cardinality_max(cardinality)),
         :ok <- validate_mutation_count(values, spec, path) do
      {:ok, Enum.map(values, &entry(:create, &1, spec))}
    end
  end

  defp representation_entries(:full_set, payload, cardinality, spec, path) do
    with {:ok, values} <- collection_values(payload, cardinality, path),
         {:ok, values} <- validate_item_bounds(values, spec, path, cardinality_max(cardinality)),
         :ok <- validate_mutation_count(values, spec, path) do
      {:ok,
       Enum.map(values, fn
         %{"$operation" => "upsert", "values" => attrs} -> entry(:upsert, attrs, spec)
         attrs -> entry(:auto, attrs, spec)
       end)}
    end
  end

  defp representation_entries(:delta, payload, _cardinality, spec, path) when is_map(payload) do
    with {:ok, creates} <- operation_values(payload, :create, path),
         {:ok, updates} <- operation_values(payload, :update, path),
         {:ok, deletes} <- operation_values(payload, :delete, path),
         {:ok, upserts} <- operation_values(payload, :upsert, path),
         entries =
           Enum.map(creates, &entry(:create, &1, spec)) ++
             Enum.map(updates, &entry(:update, &1, spec)) ++
             Enum.map(deletes, &entry(:delete, &1, spec)) ++
             Enum.map(upserts, &entry(:upsert, &1, spec)),
         :ok <- validate_mutation_count(entries, spec, path) do
      {:ok, entries}
    end
  end

  defp representation_entries(:replace_one, payload, :one, spec, path) when is_map(payload) do
    explicit_operations =
      [:create, :update, :delete]
      |> Enum.flat_map(fn operation ->
        case value(payload, operation) do
          nil -> []
          item when is_map(item) -> [{operation, item}]
          item -> [{:invalid, {operation, item}}]
        end
      end)

    invalid = Enum.find(explicit_operations, &match?({:invalid, _}, &1))

    cond do
      match?({:invalid, _}, invalid) ->
        {:invalid, {operation, actual}} = invalid

        {:error,
         graph_error("replace_one operation payload must be a map", path, %{
           operation: operation,
           actual: actual
         })}

      length(explicit_operations) > 1 ->
        {:error,
         graph_error(
           "replace_one accepts exactly one create, update, or delete intent",
           path,
           %{}
         )}

      length(explicit_operations) == 1 ->
        [{operation, item}] = explicit_operations
        {:ok, [entry(operation, item, spec)]}

      true ->
        operation = if complete_identity?(payload, spec), do: :update, else: :create
        {:ok, [entry(operation, payload, spec)]}
    end
  end

  defp representation_entries(:link_delta, payload, _cardinality, spec, path)
       when is_map(payload) do
    with {:ok, links} <- operation_values(payload, :link, path),
         {:ok, unlinks} <- operation_values(payload, :unlink, path),
         entries =
           Enum.map(links, &entry(:link, &1, spec)) ++
             Enum.map(unlinks, &entry(:unlink, &1, spec)),
         :ok <- validate_mutation_count(entries, spec, path) do
      if entries == [] do
        {:error, graph_error("link_delta requires at least one link or unlink", path, %{})}
      else
        {:ok, entries}
      end
    end
  end

  defp representation_entries(representation, payload, cardinality, _spec, path) do
    {:error,
     graph_error("nested mutation payload does not match its declared representation", path, %{
       representation: representation,
       cardinality: cardinality,
       actual: payload
     })}
  end

  defp collection_values(payload, :many, _path) when is_list(payload), do: {:ok, payload}
  defp collection_values(nil, :one, _path), do: {:ok, []}
  defp collection_values(payload, :one, _path) when is_map(payload), do: {:ok, [payload]}

  defp collection_values(payload, cardinality, path) do
    {:error,
     graph_error("nested mutation payload has invalid collection cardinality", path, %{
       cardinality: cardinality,
       actual: payload
     })}
  end

  defp operation_values(payload, operation, path) do
    case value(payload, operation, []) do
      values when is_list(values) ->
        if Enum.all?(values, &is_map/1) do
          {:ok, values}
        else
          {:error,
           graph_error("nested delta operation must contain maps", path, %{
             operation: operation,
             actual: values
           })}
        end

      value when is_map(value) ->
        {:ok, [value]}

      value ->
        {:error,
         graph_error("nested delta operation must contain maps", path, %{
           operation: operation,
           actual: value
         })}
    end
  end

  defp validate_item_bounds(entries, spec, path, cardinality_max) do
    write = value(spec, :write, %{})

    min =
      value(
        write,
        :min_items,
        value(
          spec,
          :min_items,
          if(truthy?(value(spec, :required, false)) or truthy?(value(write, :required, false)),
            do: 1,
            else: 0
          )
        )
      )

    max = value(write, :max_items, value(spec, :max_items, cardinality_max))

    cond do
      not is_integer(min) or min < 0 ->
        {:error, graph_error("nested relationship min_items is invalid", path, %{actual: min})}

      invalid_max_items?(max, min) ->
        {:error, graph_error("nested relationship max_items is invalid", path, %{actual: max})}

      true ->
        {:ok, entries}
    end
  end

  # `max_rows` bounds the rows that a parent has after the write. They are known
  # where the parent is new or the write names all of them. Any other write that
  # may add a row is refused, as the stored rows are not counted here.
  defp validate_max_rows(entries, spec, representation, parent_operation, path) do
    maximum = value(spec, :max_rows)

    known? =
      parent_operation == :insert or
        (representation == :full_set and delete_missing?(spec, representation))

    adds? = Enum.any?(entries, &(&1.operation not in [:update, :delete, :unlink]))

    cond do
      is_nil(maximum) ->
        :ok

      not is_integer(maximum) or maximum < 1 ->
        {:error, graph_error("nested relationship max_rows is invalid", path, %{actual: maximum})}

      known? and length(entries) > maximum ->
        {:error,
         graph_error("nested mutation exceeds the declared max_rows", path, %{
           maximum: maximum,
           actual: length(entries)
         })}

      not known? and adds? ->
        {:error,
         graph_error("nested mutation cannot be checked against max_rows", path, %{
           maximum: maximum
         })}

      true ->
        :ok
    end
  end

  defp validate_mutation_count(entries, spec, path) do
    maximum = spec |> value(:write, %{}) |> value(:max_mutations)

    cond do
      is_nil(maximum) ->
        :ok

      not is_integer(maximum) or maximum < 1 ->
        {:error,
         graph_error("nested relationship max_mutations is invalid", path, %{actual: maximum})}

      length(entries) > maximum ->
        {:error,
         graph_error("nested mutation exceeds its declared mutation bound", path, %{
           maximum: maximum,
           actual: length(entries)
         })}

      true ->
        :ok
    end
  end

  defp unwrap_representation_payload(payload, representation)
       when representation in [:delta, :link_delta],
       do: payload

  defp unwrap_representation_payload(payload, :replace_one) when is_map(payload) do
    value(payload, :value, payload)
  end

  defp unwrap_representation_payload(payload, :full_set) when is_map(payload) do
    value(payload, :items, value(payload, :set, payload))
  end

  defp unwrap_representation_payload(payload, :append_only) when is_map(payload) do
    value(payload, :items, value(payload, :create, payload))
  end

  defp unwrap_representation_payload(payload, _representation), do: payload

  defp declared_mutation_modes(spec) do
    write = value(spec, :write, %{})

    modes =
      write
      |> value(:modes, [])
      |> List.wrap()
      |> Enum.map(&normalize_mutation_mode/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    cond do
      modes != [] -> modes
      value(spec, :strategy) in [:sync, "sync"] -> [:full_set, :delta, :append_only]
      true -> []
    end
  end

  defp normalize_mutation_mode(value)
       when value in [:append_only, "append_only", :append, "append"],
       do: :append_only

  defp normalize_mutation_mode(value) when value in [:delta, "delta"], do: :delta
  defp normalize_mutation_mode(value) when value in [:full_set, "full_set"], do: :full_set

  defp normalize_mutation_mode(value) when value in [:replace_one, "replace_one"],
    do: :replace_one

  defp normalize_mutation_mode(value) when value in [:link_delta, "link_delta"], do: :link_delta
  defp normalize_mutation_mode(_value), do: nil

  defp delta_payload?(payload) when is_map(payload),
    do: Enum.any?([:create, :update, :delete], &has_field?(payload, &1))

  defp delta_payload?(_payload), do: false

  defp link_delta_payload?(payload) when is_map(payload),
    do: Enum.any?([:link, :unlink], &has_field?(payload, &1))

  defp link_delta_payload?(_payload), do: false

  defp cardinality_max(:one), do: 1
  defp cardinality_max(:many), do: nil

  defp entry(operation, attrs, spec) when is_map(attrs) do
    client_field = value(spec, :client_identity)
    stable_paths? = is_map(value(spec, :write)) or not is_nil(client_field)

    client_identity =
      case client_field do
        nil ->
          nil

        field ->
          case fetch_field(attrs, field) do
            {:ok, value} -> value
            :error -> nil
          end
      end

    revision = value(attrs, :"$row_revision")
    attrs = drop_fields(attrs, ["$row_revision"])
    attrs = if is_nil(client_field), do: attrs, else: drop_fields(attrs, [client_field])

    %{
      operation: operation,
      attrs: attrs,
      row_revision: revision,
      client_identity: client_identity,
      stable_paths?: stable_paths?
    }
  end

  defp entry(operation, attrs, _spec),
    do: %{operation: operation, attrs: attrs, client_identity: nil, stable_paths?: false}

  defp validate_unique_entry_ids(entries, spec, path) do
    identity_fields = value(spec, :identity_fields, []) |> List.wrap()
    client_field = value(spec, :client_identity)

    missing_client =
      if is_nil(client_field) do
        nil
      else
        missing_client_identity(entries, identity_fields)
      end

    missing_link_identity =
      Enum.find(entries, fn entry ->
        entry.operation == :link and is_nil(entry_identity_token(entry, identity_fields))
      end)

    identities =
      entries
      |> Enum.map(&entry_identity_token(&1, identity_fields))
      |> Enum.reject(&is_nil/1)

    duplicate =
      identities
      |> Enum.frequencies()
      |> Enum.find_value(fn
        {identity, count} when count > 1 -> identity
        _entry -> nil
      end)

    cond do
      missing_client ->
        {:error,
         graph_error("nested create requires a stable client identity", path, %{
           client_identity_field: client_field
         })}

      missing_link_identity ->
        {:error,
         graph_error("nested link requires its complete shared identity", path, %{
           identity_fields: identity_fields
         })}

      duplicate ->
        {:error,
         graph_error("nested mutation contains a duplicate stable identity", path, %{
           identity: duplicate
         })}

      true ->
        :ok
    end
  end

  defp validate_relationship_validation(entries, spec, representation, path) do
    case value(spec, :validation, %{}) do
      policy when policy in [nil, %{}] ->
        :ok

      policy when is_map(policy) ->
        with :ok <- validate_relationship_validation_keys(policy, path),
             :ok <- validate_field_rules(entries, value(policy, :field_rules, []), spec, path),
             :ok <- validate_unique_fields(entries, value(policy, :unique_fields, []), spec, path) do
          validate_aggregate_rules(
            entries,
            value(policy, :aggregate_rules, []),
            representation,
            spec,
            path
          )
        end

      policy ->
        {:error,
         graph_error("nested relationship validation policy must be a map", path, %{
           actual: policy
         })}
    end
  end

  defp validate_relationship_validation_keys(policy, path) do
    allowed = ~w(field_rules unique_fields aggregate_rules)
    unknown = Enum.map(Map.keys(policy), &to_string/1) -- allowed

    if unknown == [] do
      :ok
    else
      {:error,
       graph_error("nested relationship validation policy is unsupported", path, %{
         unsupported_keys: Enum.sort(unknown)
       })}
    end
  end

  defp validate_field_rules(_entries, [], _spec, _path), do: :ok

  defp validate_field_rules(entries, rules, spec, path) when is_list(rules) do
    Enum.reduce_while(rules, :ok, fn rule, :ok ->
      case validate_field_rule(entries, rule, spec, path) do
        :ok -> {:cont, :ok}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  defp validate_field_rules(_entries, rules, _spec, path) do
    {:error, graph_error("nested field validation rules must be a list", path, %{actual: rules})}
  end

  defp validate_field_rule(entries, rule, spec, path) when is_map(rule) do
    field = value(rule, :field)
    type = value(rule, :type)

    cond do
      not valid_identifier?(field) ->
        {:error, graph_error("nested field validation field is invalid", path, %{field: field})}

      type not in [:number, "number"] ->
        {:error, graph_error("nested field validation type is unsupported", path, %{type: type})}

      true ->
        validate_number_field_entries(entries, rule, field, spec, path)
    end
  end

  defp validate_field_rule(_entries, rule, _spec, path) do
    {:error, graph_error("nested field validation rule must be a map", path, %{actual: rule})}
  end

  defp validate_number_field_entries(entries, rule, field, spec, path) do
    identity_fields = value(spec, :identity_fields, []) |> List.wrap()

    tests_result = Legacy.input_test(rule)

    case tests_result do
      {:ok, test} ->
        with {:ok, compiled} <- RuleContract.compile_test(test) do
          validate_compiled_number_entries(entries, field, identity_fields, path, rule, compiled)
        end

      {:error, unsupported} ->
        {:error,
         graph_error("nested field validation rule is unsupported", path, %{
           rule: unsupported
         })}
    end
  end

  defp evaluate_nested_field_test(compiled, authored, field, path) do
    case Evaluator.evaluate_test(compiled, authored) do
      :passed ->
        :ok

      {:failed, details} ->
        {:error,
         graph_error("nested field violates its declared rule", path, %{
           field: to_string(field),
           rule: details
         })}

      {:error, details} ->
        {:error,
         graph_error("nested field rule could not be evaluated", path, %{
           field: to_string(field),
           rule: details
         })}
    end
  end

  defp validate_unique_fields(_entries, [], _spec, _path), do: :ok

  defp validate_unique_fields(entries, fields, spec, path) when is_list(fields) do
    fields = Enum.map(fields, &to_string/1)

    if fields == [] or Enum.any?(fields, &(String.trim(&1) == "")) do
      {:error, graph_error("nested unique-fields validation is invalid", path, %{fields: fields})}
    else
      candidates =
        entries
        |> Enum.with_index()
        |> Enum.reject(fn {entry, _index} -> entry.operation in [:delete, :unlink] end)
        |> Enum.map(fn {entry, index} ->
          values = Enum.map(fields, &authored_value(entry.attrs, &1))
          {values, entry, index}
        end)
        |> Enum.reject(fn {values, _entry, _index} -> Enum.any?(values, &(&1 in [nil, ""])) end)

      test = %{
        op: "collection.unique_by",
        paths: Enum.map(fields, &[&1])
      }

      with {:ok, compiled} <- RuleContract.compile_test(test),
           :passed <-
             Evaluator.evaluate_test(
               compiled,
               Enum.map(candidates, fn {_values, entry, _index} -> entry.attrs end)
             ) do
        :ok
      else
        {:failed, %{code: :duplicate_collection_value}} ->
          {values, entry, index} = duplicate_candidate(candidates)
          identity_fields = value(spec, :identity_fields, []) |> List.wrap()
          item_path = path ++ [entry_path_segment(entry, identity_fields, index)]

          {:error,
           graph_error("nested relationship contains duplicate cross-child values", item_path, %{
             fields: fields,
             values: values
           })}

        {:failed, details} ->
          {:error,
           graph_error("nested unique-fields rule could not be satisfied", path, %{
             fields: fields,
             rule: details
           })}

        {:error, details} ->
          {:error,
           graph_error("nested unique-fields rule could not be evaluated", path, %{
             fields: fields,
             rule: details
           })}
      end
    end
  end

  defp validate_unique_fields(_entries, fields, _spec, path) do
    {:error,
     graph_error("nested unique-fields validation must be a list", path, %{actual: fields})}
  end

  defp duplicate_candidate(candidates) do
    candidates
    |> Enum.group_by(fn {values, _entry, _index} -> values end)
    |> Enum.find_value(fn
      {values, [_first, {_values, entry, index} | _rest]} -> {values, entry, index}
      _pair -> nil
    end)
  end

  defp validate_aggregate_rules(_entries, [], _representation, _spec, _path), do: :ok

  defp validate_aggregate_rules(entries, rules, representation, spec, path)
       when is_list(rules) do
    Enum.reduce_while(rules, :ok, fn rule, :ok ->
      case validate_aggregate_rule(entries, rule, representation, spec, path) do
        :ok -> {:cont, :ok}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  defp validate_aggregate_rules(_entries, rules, _representation, _spec, path) do
    {:error,
     graph_error("nested aggregate validation rules must be a list", path, %{actual: rules})}
  end

  defp validate_aggregate_rule(entries, rule, representation, spec, path) when is_map(rule) do
    operation = value(rule, :operation)
    field = value(rule, :field)
    representations = value(rule, :representations, [:full_set]) |> List.wrap()
    representations = Enum.map(representations, &normalize_mutation_mode/1)

    cond do
      operation not in [:sum, "sum"] ->
        {:error,
         graph_error("nested aggregate validation operation is unsupported", path, %{
           operation: operation
         })}

      not valid_identifier?(field) ->
        {:error,
         graph_error("nested aggregate validation field is invalid", path, %{field: field})}

      Enum.any?(representations, &is_nil/1) ->
        {:error,
         graph_error("nested aggregate validation representations are invalid", path, %{
           representations: value(rule, :representations)
         })}

      representation not in representations ->
        :ok

      true ->
        validate_canonical_aggregate_sum(entries, rule, field, spec, path)
    end
  end

  defp validate_aggregate_rule(_entries, rule, _representation, _spec, path) do
    {:error, graph_error("nested aggregate validation rule must be a map", path, %{actual: rule})}
  end

  defp validate_canonical_aggregate_sum(entries, rule, field, _spec, path) do
    test = %{
      op: "collection.sum",
      path: [field],
      min: value(rule, :minimum),
      max: value(rule, :maximum)
    }

    values =
      entries
      |> Enum.reject(&(&1.operation in [:delete, :unlink]))
      |> Enum.map(& &1.attrs)

    with {:ok, compiled} <- RuleContract.compile_test(test),
         :passed <- Evaluator.evaluate_test(compiled, values) do
      :ok
    else
      {:failed, details} ->
        canonical_aggregate_failure(details, rule, field, path)

      {:error, details} ->
        {:error,
         graph_error("nested aggregate rule could not be compiled or evaluated", path, %{
           field: to_string(field),
           rule: details
         })}
    end
  end

  defp canonical_aggregate_failure(%{code: :invalid_collection_sum} = details, rule, field, path) do
    direction = Map.fetch!(details, :direction)
    boundary = if direction == :minimum, do: value(rule, :minimum), else: value(rule, :maximum)

    message =
      if direction == :minimum,
        do: "nested aggregate is below its declared minimum",
        else: "nested aggregate exceeds its declared maximum"

    {:error,
     graph_error(message, path, %{
       direction => boundary,
       field: to_string(field),
       actual: canonical_aggregate_actual(Map.fetch!(details, :actual))
     })}
  end

  defp canonical_aggregate_failure(details, _rule, field, path) do
    {:error,
     graph_error("nested aggregate violates its declared rule", path, %{
       field: to_string(field),
       rule: details
     })}
  end

  defp canonical_aggregate_actual(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} ->
        if Decimal.equal?(decimal, Decimal.round(decimal, 0)),
          do: Decimal.to_integer(decimal),
          else: Decimal.to_string(decimal, :normal)

      _other ->
        value
    end
  end

  defp canonical_aggregate_actual(value), do: value

  defp authored_value(map, field) do
    case fetch_field(map, field) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp entry_identity_token(%{client_identity: value}, _identity_fields) when not is_nil(value),
    do: {:client, to_string(value)}

  defp entry_identity_token(%{attrs: attrs}, identity_fields) do
    identity = identity_values(attrs, identity_fields)

    if identity_fields != [] and map_size(identity) == length(identity_fields) do
      {:server,
       Enum.map(identity_fields, fn field -> {to_string(field), Map.fetch!(identity, field)} end)}
    end
  end

  defp entry_identity_token(_entry, _identity_fields), do: nil

  defp complete_identity?(payload, spec) do
    fields = value(spec, :identity_fields, []) |> List.wrap()
    fields != [] and map_size(identity_values(payload, fields)) == length(fields)
  end

  defp entry_path_segment(entry, identity_fields, index) do
    case entry_identity_token(entry, identity_fields) do
      {:client, value} ->
        "client_id=#{value}"

      {:server, values} ->
        Enum.map_join(values, ",", fn {field, value} -> "#{field}=#{value}" end)

      nil ->
        if(entry.stable_paths?, do: "index=#{index}", else: index)
    end
  end

  defp unique_row_id(entry, identity_fields, index) do
    if entry.stable_paths? do
      operation = entry.operation |> normalize_semantic_operation() |> Atom.to_string()
      "#{operation}:#{entry_path_segment(entry, identity_fields, index)}"
    else
      Integer.to_string(index)
    end
  end

  defp required_identity_values(attrs, fields, path) do
    identity = identity_values(attrs, fields)

    if map_size(identity) == length(fields) do
      {:ok, identity}
    else
      missing = Enum.reject(fields, &Map.has_key?(identity, &1))

      {:error,
       graph_error(
         "nested child mutation requires its complete identity and conflict fields",
         path,
         %{
           missing_fields: missing
         }
       )}
    end
  end

  defp delete_missing?(spec, :full_set) do
    write = value(spec, :write, %{})

    value(write, :omission) in [:delete_missing, "delete_missing"] or
      truthy?(value(spec, :delete_missing, false))
  end

  defp delete_missing?(_spec, _representation), do: false

  defp identity_mapping?(spec) do
    output = value(spec, :output, %{})
    truthy?(value(output, :identity_mapping, not is_nil(value(spec, :client_identity))))
  end

  defp identity_fields(spec, domain, operation, path)
       when operation in [:insert, :update, :upsert, :delete] do
    case value(spec, :identity_fields, []) |> List.wrap() do
      [] ->
        case primary_key(domain) do
          {:ok, key} -> {:ok, [key]}
          {:error, _} = error -> error
        end

      fields ->
        if Enum.all?(fields, &valid_identifier?/1) do
          {:ok, fields}
        else
          {:error,
           graph_error("nested sync identity fields are invalid", path, %{actual: fields})}
        end
    end
  end

  defp identity_fields(_spec, _domain, operation, path),
    do:
      {:error,
       graph_error("nested relationship operation is unsupported", path, %{operation: operation})}

  defp predicate_fields(spec, identity_fields, path) do
    conflict = value(spec, :conflict, %{})

    conflict_fields =
      value(conflict, :child_fields, value(conflict, :child_field, []))
      |> List.wrap()

    fields = Enum.uniq_by(identity_fields ++ conflict_fields, &to_string/1)

    if Enum.all?(fields, &valid_identifier?/1) do
      {:ok, fields}
    else
      {:error,
       graph_error("nested conflict identity fields are invalid", path, %{actual: fields})}
    end
  end

  defp strategy(_spec, :insert, _representation, _path), do: {:ok, :ordered}

  defp strategy(_spec, :update, :full_set, _path), do: {:ok, :sync}

  defp strategy(_spec, operation, representation, _path)
       when operation in [:update, :upsert] and
              representation in [:append_only, :delta, :replace_one, :link_delta],
       do: {:ok, :ordered}

  defp strategy(_spec, operation, representation, path),
    do:
      {:error,
       graph_error("nested mutation strategy is unsupported", path, %{
         operation: operation,
         representation: representation
       })}

  # What limits the rows of a child collection to its tenant, with the trusted
  # `filters`: those that are read as rule candidates, and those that a sync
  # deletes.
  defp collection_scope_predicate(contract, child, opts, filters) do
    effective =
      contract
      |> effective_child_contract(child, opts)
      |> PortableCommand.pin_trusted_sites(filters)

    context = %{tenant_id: opts |> Keyword.get(:context, %{}) |> context_value(:tenant_id)}

    with {:ok, predicates} <- PortableCommand.scope_predicates(filters, effective, context),
         do: {:ok, Enum.reduce(predicates, nil, &combine_scope_predicates(&2, &1))}
  end

  defp effective_child_contract(contract, child, opts) do
    tenant_id = opts |> Keyword.get(:context, %{}) |> context_value(:tenant_id)
    PortableCommand.effective_tenant_contract(contract, child, %{tenant_id: tenant_id}, opts)
  end

  defp sync_predicate(:ordered, _child_key, _parent_ref, _scope), do: {:ok, nil}

  defp sync_predicate(:sync, child_key, generated_parent, scope) do
    ownership = {:eq, {:field, child_key}, generated_parent}
    {:ok, combine_scope_predicates(ownership, scope)}
  end

  defp combine_scope_predicates(nil, right), do: right
  defp combine_scope_predicates(left, nil), do: left
  defp combine_scope_predicates(left, right), do: {:and, [left, right]}

  defp ensure_returning_for_nested(command, domain, nested_payload)
       when map_size(nested_payload) > 0 do
    case primary_key(domain) do
      {:ok, key} -> ensure_returning(command, [key])
      _ -> command
    end
  end

  defp ensure_returning_for_nested(command, _domain, _nested_payload), do: command

  defp ensure_returning(%Command{returning: :all} = command, _fields), do: command
  defp ensure_returning(%Command{} = command, []), do: command

  defp ensure_returning(%Command{returning: :none} = command, fields),
    do: %{command | returning: fields}

  defp ensure_returning(%Command{returning: returning} = command, fields) when is_list(returning),
    do: %{command | returning: Enum.uniq_by(returning ++ fields, &to_string/1)}

  defp primary_key(domain) do
    source = value(domain, :source, %{})
    key = value(source, :primary_key, value(domain, :primary_key, :id))

    if valid_identifier?(key),
      do: {:ok, key},
      else: {:error, Error.new(:invalid_graph, "nested domain must declare a primary key")}
  end

  defp relation([%Row{command: command} | _], _contract, _path), do: {:ok, command.relation}

  defp relation([], contract, path) do
    source = contract.source
    relation = SelectoUpdato.WriteContract.relation_name(source)

    if valid_identifier?(relation) and SelectoUpdato.WriteContract.relation_valid?(source) do
      {:ok, relation}
    else
      {:error,
       graph_error(
         "a nested child domain must name its table, and the schema of it once, in source_table or in source_schema",
         path,
         %{actual: relation}
       )}
    end
  end

  defp reject_generated_field(attrs, child_key, path) do
    if has_field?(attrs, child_key) do
      {:error,
       graph_error("caller cannot supply a generated relationship foreign key", path, %{
         field: child_key
       })}
    else
      :ok
    end
  end

  defp identity_values(attrs, fields) when is_map(attrs) do
    Enum.reduce(fields, %{}, fn field, values ->
      case fetch_field(attrs, field) do
        {:ok, value} when not is_nil(value) -> Map.put(values, field, value)
        _ -> values
      end
    end)
  end

  defp identity_values(_attrs, _fields), do: %{}

  defp drop_fields(attrs, fields) do
    rejected = MapSet.new(fields, &to_string/1)
    Map.reject(attrs, fn {key, _value} -> MapSet.member?(rejected, to_string(key)) end)
  end

  defp relationship_spec(relationships, key) when is_map(relationships) do
    Enum.find_value(relationships, fn {candidate, spec} ->
      if to_string(candidate) == to_string(key), do: spec
    end)
  end

  defp compile_contract(domain, known \\ nil) do
    case WriteContract.compile(domain, known) do
      {:ok, contract} -> {:ok, contract}
      {:error, error} -> {:error, Error.new(error.type, error.message, details: error.details)}
    end
  end

  defp parent_ref(node, row, field), do: {:generated, node, row, field}

  # The columns of the table. A computed one is not stored, so no adapter is asked for it.
  defp field_types(contract) do
    for {field, spec} <- value(contract.source, :columns, %{}),
        is_nil(value(spec, :computed)),
        type = value(spec, :type),
        is_atom(type) or is_binary(type),
        into: %{},
        do: {field, type}
  end

  # All fields that a rule may read, computed ones too: it stays pending with those.
  defp declared_fields(contract), do: Map.keys(value(contract.source, :columns, %{}))

  # The node of a relationship called `root` is not the root of the graph.
  defp path_id([name]) when name in [:root, "root"], do: "/root"

  defp path_id(path) do
    Enum.map_join(path, "/", fn
      index when is_integer(index) -> Integer.to_string(index)
      segment -> to_string(segment)
    end)
  end

  defp normalize_path_segment(segment) when is_atom(segment) or is_binary(segment), do: segment

  @doc false
  # The deepest relationship level a nested write may reach.
  @spec max_nesting_depth() :: pos_integer()
  def max_nesting_depth, do: @max_nesting_depth

  @doc false
  # Whether an edge passes the first two relationship-policy checks: it
  # declares its operations and is writable.
  @spec relationship_admits_writes?(term()) :: boolean()
  def relationship_admits_writes?(spec) when is_map(spec),
    do: relationship_operations_declared?(spec) and relationship_writable?(spec)

  def relationship_admits_writes?(_spec), do: false

  @doc false
  # Whether the rows of a relationship are shared, so that no write through the
  # parent may touch them.
  @spec shared_relationship?(term()) :: boolean()
  def shared_relationship?(spec) when is_map(spec),
    do: canonical_ownership(value(spec, :ownership)) == :shared_association

  def shared_relationship?(_spec), do: false

  @doc false
  @spec shared_relationship_error(term(), [term()]) :: Error.t()
  def shared_relationship_error(relationship, path) do
    Error.new(
      :write_operation_not_enabled,
      "a shared association permits no write: its rows do not belong to the parent; " <>
        "link and unlink need a link table with ownership join_association",
      details: %{relationship: relationship, path: path, ownership: :shared_association}
    )
  end

  # An edge's operations come from its explicit `write` policy or its
  # `allowed_ops`; an edge that declares neither has no write policy.
  defp relationship_operations_declared?(spec) do
    is_map(value(spec, :write)) or value(spec, :allowed_ops) != nil
  end

  # One that is switched off writes nothing, whatever else it says.
  defp relationship_writable?(spec) do
    write = value(spec, :write, %{})
    enabled = value(spec, :enabled)

    (is_nil(enabled) or truthy?(enabled)) and
      (truthy?(value(spec, :writable, value(spec, :enabled, false))) or
         (is_map(write) and List.wrap(value(write, :modes, [])) != []))
  end

  # A relationship may use the `write` flags and the short form `allowed_ops`. An
  # operation needs one of them, and neither may leave it out: a flag that is there
  # and not true, or a list without the operation, refuses it.
  defp allowed_semantic_operations(spec) do
    write = value(spec, :write, %{})
    listed = legacy_allowed_operations(spec)
    listed? = value(spec, :allowed_ops) != nil

    flag = fn operation ->
      case value(write, operation) do
        nil -> nil
        value -> truthy?(value)
      end
    end

    rows =
      for {operation, listed_as} <- [create: :insert, update: :update, delete: :delete],
          flag.(operation) != false,
          if(listed?, do: listed_as in listed, else: flag.(operation)),
          do: operation

    links = for operation <- [:reorder, :link, :unlink], flag.(operation), do: operation

    upsert =
      if :upsert in listed and flag.(:create) != false and flag.(:update) != false,
        do: [:upsert],
        else: []

    rows ++ links ++ upsert
  end

  defp legacy_allowed_operations(spec) do
    spec
    |> value(:allowed_ops, [])
    |> List.wrap()
    |> Enum.map(&normalize_operation/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp parent_required_operation(:insert, _representation), do: :create
  defp parent_required_operation(:update, :append_only), do: :create
  defp parent_required_operation(_operation, _representation), do: nil

  defp canonical_ownership(value) when value in [:owned, "owned", :composition, "composition"],
    do: :composition

  defp canonical_ownership(value)
       when value in [
              :shared_reference,
              "shared_reference",
              :shared_association,
              "shared_association"
            ],
       do: :shared_association

  defp canonical_ownership(value)
       when value in [:join_only, "join_only", :join_association, "join_association"],
       do: :join_association

  defp canonical_ownership(value) when value in [:derived, "derived"], do: :derived
  defp canonical_ownership(value) when value in [:deferred, "deferred"], do: :deferred
  defp canonical_ownership(_value), do: nil

  defp effective_semantic_operation(:auto, :insert), do: :create
  defp effective_semantic_operation(:auto, :update), do: :update
  defp effective_semantic_operation(operation, _command_operation), do: operation

  defp normalize_semantic_operation(:auto), do: :upsert
  defp normalize_semantic_operation(:create), do: :create
  defp normalize_semantic_operation(:link), do: :link
  defp normalize_semantic_operation(:unlink), do: :unlink
  defp normalize_semantic_operation(operation), do: operation

  defp normalize_operation(value) when value in [:insert, "insert"], do: :insert
  defp normalize_operation(value) when value in [:nested_insert, "nested_insert"], do: :insert
  defp normalize_operation(value) when value in [:update, "update"], do: :update
  defp normalize_operation(value) when value in [:nested_update, "nested_update"], do: :update
  defp normalize_operation(value) when value in [:delete, "delete"], do: :delete
  defp normalize_operation(value) when value in [:upsert, "upsert"], do: :upsert
  defp normalize_operation(_value), do: nil

  defp context_value(context, key) when is_map(context) do
    Map.get(context, key, Map.get(context, to_string(key)))
  end

  defp value(map, key, default \\ nil)

  defp value(map, key, default) when is_map(map) do
    Map.get(map, key, Map.get(map, to_string(key), default))
  end

  defp value(_map, _key, default), do: default

  defp fetch_field(map, field) when is_map(map) do
    Enum.find_value(map, :error, fn {key, value} ->
      if to_string(key) == to_string(field), do: {:ok, value}
    end)
  end

  defp has_field?(map, field), do: match?({:ok, _}, fetch_field(map, field))
  defp truthy?(value), do: value in [true, "true", 1, "1"]

  defp valid_identifier?(value),
    do: is_atom(value) or (is_binary(value) and String.trim(value) != "")

  defp relationship_error(message, relationship, path, details \\ []) do
    {type, details} = Keyword.pop(details, :type, :invalid_graph)

    {:error,
     Error.new(type, message,
       details: Map.merge(%{relationship: relationship, path: path}, Map.new(details))
     )}
  end

  defp graph_error(message, path, details, type \\ :invalid_graph),
    do: Error.new(type, message, details: Map.put(details, :path, path))

  defp prefix_nested_rule_error(%Error{details: details} = error, row_path)
       when is_map(details) do
    if details[:code] in [:data_rule_failed, :required_data_rule_pending, :data_rule_error] do
      outcomes =
        Enum.map(Map.get(details, :outcomes, []), fn outcome ->
          Map.update(outcome, :path, row_path, &(row_path ++ &1))
        end)

      first_path = outcomes |> List.first() |> then(&(&1 && Map.get(&1, :path)))
      relative_path = Map.get(details, :path)
      prefixed_path = if is_list(relative_path), do: row_path ++ relative_path, else: row_path

      %{
        error
        | details:
            details |> Map.put(:outcomes, outcomes) |> Map.put(:path, first_path || prefixed_path)
      }
    else
      error
    end
  end

  defp invalid_nested_entry(path),
    do: {:error, graph_error("nested relationship items must be maps", path, %{})}

  defp validate_nested_entry(entry, _path) when is_map(entry), do: :ok
  defp validate_nested_entry(_entry, path), do: invalid_nested_entry(path)

  defp normalized_child_assignments(row) do
    Map.new(row.command.assignments, fn %{field: field, value: {:literal, value}} ->
      {to_string(field), value}
    end)
  end

  defp build_child_update(changes, domain, predicate, path) do
    if map_size(changes) == 0 do
      {:error,
       graph_error(
         "nested child update requires at least one writable scalar change",
         path,
         %{}
       )}
    else
      operation =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(changes)
        |> SelectoUpdato.filters(Enum.map(predicate, fn {field, value} -> {field, value} end))

      {:ok, operation}
    end
  end

  defp validate_compiled_number_entries(entries, field, identity_fields, path, rule, compiled) do
    entries
    |> Enum.with_index()
    |> Enum.reject(fn {entry, _index} -> entry.operation in [:delete, :unlink] end)
    |> Enum.reduce_while(:ok, fn {entry, index}, :ok ->
      authored = authored_value(entry.attrs, field)

      item_path =
        path ++ [entry_path_segment(entry, identity_fields, index), to_string(field)]

      result =
        if authored in [nil, ""] and not truthy?(value(rule, :required, false)) do
          :ok
        else
          evaluate_nested_field_test(compiled, authored, field, item_path)
        end

      case result do
        :ok -> {:cont, :ok}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  defp inferred_representation(explicit, value, declared, cardinality, parent_operation) do
    cond do
      explicit ->
        explicit

      delta_payload?(value) and :delta in declared ->
        :delta

      link_delta_payload?(value) ->
        :link_delta

      cardinality == :one and :replace_one in declared ->
        :replace_one

      insert_append_only?(value, parent_operation, declared) ->
        :append_only

      full_set_payload?(value, declared) ->
        :full_set

      append_only_payload?(value, declared) ->
        :append_only

      declared != [] ->
        List.first(declared)

      parent_operation == :insert ->
        :append_only

      true ->
        :full_set
    end
  end

  defp insert_append_only?(value, parent_operation, declared) do
    is_list(value) and parent_operation == :insert and :append_only in declared
  end

  defp full_set_payload?(value, declared) do
    is_list(value) and :full_set in declared
  end

  defp append_only_payload?(value, declared) do
    is_list(value) and :append_only in declared
  end

  defp invalid_max_items?(max, min) do
    not is_nil(max) and (not is_integer(max) or max < min)
  end

  defp missing_client_identity(entries, identity_fields) do
    Enum.find(entries, fn entry ->
      (entry.operation == :create or
         (entry.operation == :auto and
            is_nil(entry_identity_token(entry, identity_fields)))) and
        is_nil(entry.client_identity)
    end)
  end

  defp normalized_candidate_entries(entries, rows) do
    Enum.zip(entries, rows)
    |> Enum.map(fn {entry, row} ->
      values =
        normalized_child_assignments(row)

      attrs = Map.new(entry.attrs, fn {field, value} -> {to_string(field), value} end)
      %{entry | attrs: Map.merge(attrs, values)}
    end)
  end

  defp invalid_composition_ownership?(representation, ownership) do
    representation != :link_delta and ownership != :composition
  end

  defp undeclared_mutation_mode?(allowed_modes, representation) do
    allowed_modes != [] and representation not in allowed_modes
  end

  defp missing_relationship_operation?(required_operation, allowed_operations) do
    not is_nil(required_operation) and required_operation not in allowed_operations
  end
end
