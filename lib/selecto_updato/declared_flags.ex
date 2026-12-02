defmodule SelectoUpdato.DeclaredFlags do
  @moduledoc false
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Write.{CandidateRequest, CandidateState, RecordRequest, RecordState}
  alias SelectoUpdato.Error

  def collection?(spec) do
    Core.map_value(spec, :required) == true or
      Enum.any?([:min_items, :max_items, :unique_by], &(not is_nil(option(spec, &1))))
  end

  defp option(spec, key),
    do: Core.map_value(Core.map_value(spec, :write) || %{}, key) || Core.map_value(spec, key)

  def collections?(contract),
    do: Enum.any?(contract.relationships, fn {_, s} -> collection?(s) end)

  def flat(contract, operation) when operation in [:insert, :upsert] do
    if Enum.any?(contract.relationships, fn {_, spec} ->
         Core.map_value(spec, :required) == true or (option(spec, :min_items) || 0) > 0
       end), do: invalid("Creation requires its declared child collection"), else: :ok
  end

  def flat(_, _), do: :ok

  def bound_contract(contract, opts) do
    fields = Keyword.get(opts, :graph_bound_fields, []) |> Enum.map(&to_string/1)

    %{
      contract
      | fields:
          Map.new(contract.fields, fn {field, spec} ->
            {field,
             if(field in fields,
               do: spec |> Map.put(:required, false) |> Map.put(:required_on, []),
               else: spec
             )}
          end)
    }
  end

  def validate(
        spec,
        entries,
        operation,
        representation,
        relationship,
        identity,
        fields,
        parent_key,
        child_relation,
        child_key,
        opts
      ) do
    if collection?(spec) do
      parent = Keyword.fetch!(opts, :candidate_parent_command)

      complete =
        representation in [:full_set, :replace_one] and
          Enum.all?(entries, &(&1.operation != :upsert))

      load =
        if complete do
          {:ok, [],
           assigned(parent, parent_key) || predicate_value(parent.predicate, parent_key) ||
             :generated_parent}
        else
          prior(
            operation,
            parent,
            relationship,
            identity,
            fields,
            parent_key,
            child_relation,
            child_key,
            opts
          )
        end

      with {:ok, prior, owner} <-
             load,
           entries =
             Enum.map(entries, fn entry ->
               %{entry | attrs: Map.put(entry.attrs, to_string(child_key), owner)}
             end),
           request = %CandidateRequest{
             operation: to_string(operation),
             representation: representation,
             relationship: to_string(relationship),
             path: [to_string(relationship)],
             parent_command: parent,
             parent_key: parent_key,
             child_relation: child_relation,
             child_key: child_key,
             identity_fields: Enum.map(identity, &to_string/1),
             fields: Enum.map(fields, &to_string/1),
             max_rows: 1000
           },
           {:ok, final, _} <-
             SelectoUpdato.CandidateState.materialize(
               fn _ ->
                 {:ok, %CandidateState{rows: prior, complete?: true, protection: :locked}}
               end,
               request,
               if(complete,
                 do:
                   Enum.filter(entries, &(&1.operation not in [:delete, :unlink]))
                   |> Enum.map(&%{&1 | operation: :create}),
                 else: entries
               )
             ),
           final =
             if(representation in [:full_set, :replace_one],
               do: kept(final, entries, identity),
               else: final
             ),
           :ok <- bounds(spec, final),
           :ok <- unique(spec, final) do
        :ok
      end
    else
      :ok
    end
  end

  defp prior(:insert, parent, _rel, _identity, _fields, parent_key, _relation, _key, _opts),
    do: {:ok, [], assigned(parent, parent_key) || :generated_parent}

  defp prior(operation, parent, rel, identity, fields, parent_key, relation, key, opts) do
    loader = Keyword.get(opts, :candidate_state_provider)

    with true <- is_function(loader, 1),
         {:ok, branch, parent} <- parent_branch(operation, parent, parent_key, loader, opts) do
      if branch == :insert do
        {:ok, [], assigned(parent, parent_key) || :generated_parent}
      else
        request = %CandidateRequest{
          operation: "update",
          representation: :delta,
          relationship: to_string(rel),
          path: [to_string(rel)],
          parent_command: parent,
          parent_key: parent_key,
          child_relation: relation,
          child_key: key,
          identity_fields: Enum.map(identity, &to_string/1),
          fields: Enum.map(fields, &to_string/1),
          field_types: Keyword.get(opts, :collection_field_types, %{}),
          scope_predicate: Keyword.get(opts, :collection_scope_predicate),
          max_rows: 1000
        }

        case loader.(request) do
          {:ok, %CandidateState{complete?: true, rows: rows, revision: revision}}
          when length(rows) <= 1000 ->
            owner = if is_map(revision), do: Map.get(revision, :parent_id), else: nil

            {:ok, rows,
             owner || assigned(parent, parent_key) ||
               predicate_value(parent.predicate, parent_key)}

          _ ->
            pending()
        end
      end
    else
      _ -> pending()
    end
  end

  defp parent_branch(:upsert, parent, key, loader, opts) do
    target = Map.get(parent.metadata, :conflict_target, [])

    terms =
      Enum.map(target, fn field ->
        {:eq, {:field, to_string(field)}, {:literal, assigned(parent, field)}}
      end)

    if terms == [] or Enum.any?(target, &is_nil(assigned(parent, &1))) do
      pending()
    else
      predicate = if length(terms) == 1, do: hd(terms), else: {:and, terms}

      request = %RecordRequest{
        operation: :upsert,
        relation: parent.relation,
        predicate: predicate,
        fields: [to_string(key)],
        context: Keyword.get(opts, :context, %{})
      }

      branch_result =
        case loader.(request) do
          {:ok, %RecordState{complete?: true, exists?: exists}} ->
            {:ok, if(exists, do: :update, else: :insert)}

          _ ->
            native = %Selecto.Write.UpsertCandidateRequest{
              command: parent,
              field_types: Keyword.get(opts, :collection_parent_field_types, %{}),
              dependencies: [to_string(key)],
              subject: make_ref(),
              context: Keyword.get(opts, :context, %{})
            }

            case loader.(native) do
              {:ok, %Selecto.Write.UpsertCandidateState{complete?: true, branch: branch}} ->
                {:ok, branch}

              _ ->
                pending()
            end
        end

      case branch_result do
        {:ok, branch} -> {:ok, branch, %{parent | operation: :update, predicate: predicate}}
        error -> error
      end
    end
  end

  defp parent_branch(_, parent, _key, _loader, _opts), do: {:ok, :update, parent}

  defp assigned(parent, field) do
    Enum.find_value(parent.assignments, fn
      %{field: f, value: {:literal, v}} -> if to_string(f) == to_string(field), do: v
      _ -> nil
    end)
  end

  defp predicate_value({:eq, {:field, f}, {:literal, v}}, field),
    do: if(to_string(f) == to_string(field), do: v)

  defp predicate_value({:and, terms}, field),
    do: Enum.find_value(terms, &predicate_value(&1, field))

  defp predicate_value(_, _), do: nil

  defp kept(rows, entries, identity) do
    keys = MapSet.new(entries, fn e -> Enum.map(identity, &Map.get(e.attrs, to_string(&1))) end)

    Enum.filter(rows, fn row ->
      MapSet.member?(keys, Enum.map(identity, &Map.get(row, to_string(&1))))
    end)
  end

  defp bounds(spec, rows) do
    min = option(spec, :min_items) || 0
    min = if Core.map_value(spec, :required) == true, do: max(1, min), else: min
    max = option(spec, :max_items)

    if length(rows) < min or (not is_nil(max) and length(rows) > max),
      do: invalid("Final collection violates item bounds"),
      else: :ok
  end

  defp unique(spec, rows) do
    Enum.reduce_while(Core.map_value(spec, :unique_by) || [], :ok, fn fields, :ok ->
      keys = Enum.map(rows, fn row -> Enum.map(fields, &Map.fetch(row, to_string(&1))) end)

      cond do
        Enum.any?(keys, fn tuple ->
          Enum.any?(tuple, fn
            {:ok, v} -> is_struct(v) or is_tuple(v) or is_map(v)
            :error -> true
          end)
        end) ->
          {:halt, pending()}

        length(keys) != MapSet.size(MapSet.new(keys)) ->
          {:halt, invalid("Final collection violates unique_by")}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp invalid(message), do: {:error, Error.new(:invalid_graph, message)}

  defp pending,
    do:
      {:error,
       Error.new(
         :required_data_rule_pending,
         "Complete protected collection state is unavailable"
       )}
end
