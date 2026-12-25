defmodule SelectoUpdato.DeclaredFlags do
  @moduledoc false
  alias Selecto.DecimalText
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Write.{CandidateRequest, CandidateState, RecordRequest, RecordState}
  alias SelectoUpdato.Error

  @moments ~w(datetime naive_datetime utc_datetime timestamp timestamptz)

  # `required` stands beside `write` or in it. Two values that differ are `:conflict`,
  # and a write that would have to follow one of them is refused.
  @spec required(term()) :: boolean() | :conflict
  def required(spec) do
    case {Core.map_value(spec, :required),
          Core.map_value(Core.map_value(spec, :write), :required)} do
      {one, other} when is_boolean(one) and is_boolean(other) and one != other -> :conflict
      {one, other} -> one == true or other == true
    end
  end

  def collection?(spec) do
    required(spec) != false or
      Enum.any?([:min_items, :max_items, :unique_by], &(not is_nil(option(spec, &1))))
  end

  defp option(spec, key),
    do: Core.map_value(Core.map_value(spec, :write) || %{}, key) || Core.map_value(spec, key)

  def collections?(contract),
    do: Enum.any?(contract.relationships, fn {_, s} -> collection?(s) end)

  def flat(contract, operation) when operation in [:insert, :upsert] do
    specs = Map.values(contract.relationships)

    cond do
      Enum.any?(specs, &(required(&1) == :conflict)) -> conflict()
      Enum.any?(specs, &(required(&1) or (option(&1, :min_items) || 0) > 0)) -> none_given()
      true -> :ok
    end
  end

  def flat(_, _), do: :ok

  defp none_given, do: invalid("Creation requires its declared child collection")

  defp conflict do
    {:error,
     Error.new(:invalid_domain, "A relationship states required twice, with two values",
       details: %{code: :relationship_required_conflict}
     )}
  end

  def bound_contract(contract, opts) do
    case Keyword.get(opts, :graph_bound_fields, []) do
      [] ->
        contract

      raw_fields ->
        fields = Enum.map(raw_fields, &to_string/1)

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
    result =
      if collection?(spec) and required(spec) != :conflict do
        parent = Keyword.fetch!(opts, :candidate_parent_command)

        # A full_set describes submitted membership, not deletion authority.
        # Existing rows are needed even for partial auto updates and non-PK upserts.
        new_set? =
          representation == :full_set and deletes_missing?(spec) and
            Enum.all?(entries, fn e ->
              e.operation in [:create, :insert, :link] or
                (e.operation == :auto and
                   not Enum.all?(
                     identity,
                     &(Map.has_key?(e.attrs, &1) or Map.has_key?(e.attrs, to_string(&1)))
                   ))
            end)

        load =
          prior(
            if(new_set?, do: :insert, else: operation),
            parent,
            relationship,
            identity,
            fields,
            parent_key,
            child_relation,
            child_key,
            opts
          )

        with {:ok, state, owner} <-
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
                   {:ok, state}
                 end,
                 request,
                 entries
               ),
             final =
               if(representation == :full_set and deletes_missing?(spec),
                 do: kept(final, entries, identity),
                 else: final
               ),
             :ok <- bounds(spec, final),
             :ok <- unique(spec, final, Keyword.get(opts, :collection_field_types, %{})) do
          :ok
        end
      else
        if required(spec) == :conflict, do: conflict(), else: :ok
      end

    case result do
      {:error, %Error{} = error} ->
        path = Keyword.get(opts, :collection_path, [to_string(relationship)])
        details = error.details |> Map.put(:path, path) |> Map.put_new(:code, error.type)
        {:error, %{error | details: details}}

      other ->
        other
    end
  end

  def prior(:insert, parent, _rel, _identity, _fields, parent_key, _relation, _key, _opts),
    do:
      {:ok, %CandidateState{rows: [], complete?: true, protection: :locked},
       assigned(parent, parent_key) || :generated_parent}

  def prior(operation, parent, rel, identity, fields, parent_key, relation, key, opts) do
    loader = Keyword.get(opts, :candidate_state_provider)

    with true <- is_function(loader, 1),
         {:ok, branch, parent} <- parent_branch(operation, parent, parent_key, loader, opts) do
      if branch == :insert do
        {:ok, %CandidateState{rows: [], complete?: true, protection: :locked},
         assigned(parent, parent_key) || :generated_parent}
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
          association: Keyword.get(opts, :collection_association),
          ownership: Keyword.get(opts, :collection_ownership),
          max_rows: 1000
        }

        case loader.(request) do
          {:ok,
           %CandidateState{
             complete?: true,
             rows: rows,
             revision: revision,
             protection: protection
           } = state}
          when is_list(rows) and length(rows) <= 1000 and
                 protection in [:snapshot, :locked, :serializable, :native_constraint] ->
            owner = if is_map(revision), do: Map.get(revision, :parent_id), else: nil

            owner =
              owner || assigned(parent, parent_key) ||
                predicate_value(parent.predicate, parent_key)

            with {:ok, owner} <- resolve_owner(owner, parent, parent_key, loader, opts),
                 {:ok, rows} <- scoped_rows(rows, request, revision, opts) do
              {:ok, %{state | rows: rows}, owner}
            end

          _ ->
            pending([to_string(rel)])
        end
      end
    else
      _ -> pending([to_string(rel)])
    end
  end

  def parent_branch(:upsert, parent, key, loader, opts) do
    target = Map.get(parent.metadata, :conflict_target, [])

    terms =
      Enum.map(target, fn field ->
        {:eq, {:field, to_string(field)}, {:literal, assigned(parent, field)}}
      end)

    if terms == [] or Enum.any?(target, &is_nil(assigned(parent, &1))) do
      pending()
    else
      identity = if length(terms) == 1, do: hd(terms), else: {:and, terms}
      predicate = conjunction([parent.predicate, identity])

      request = %RecordRequest{
        operation: :upsert,
        relation: parent.relation,
        predicate: predicate,
        metadata: parent.metadata,
        fields: [to_string(key)],
        context: Keyword.get(opts, :context, %{})
      }

      branch_result =
        case loader.(request) do
          {:ok,
           %RecordState{complete?: true, exists?: exists, protection: protection, values: values}}
          when protection in [:locked, :serializable] ->
            {:ok, if(exists, do: :update, else: :insert), field_value(values, key)}

          _ ->
            native = %Selecto.Write.UpsertCandidateRequest{
              command: parent,
              field_types: Keyword.get(opts, :collection_parent_field_types, %{}),
              dependencies: [],
              subject: make_ref(),
              context: Keyword.get(opts, :context, %{})
            }

            case loader.(native) do
              {:ok,
               %Selecto.Write.UpsertCandidateState{
                 complete?: true,
                 branch: branch,
                 protection: protection,
                 prior_values: prior,
                 values: values
               }}
              when protection in [:locked, :serializable] ->
                {:ok, if(branch == :conflict, do: :update, else: branch),
                 field_value(prior || values, key)}

              _ ->
                pending()
            end
        end

      case branch_result do
        {:ok, branch, owner} ->
          predicate =
            if branch == :update and not is_nil(owner),
              do: conjunction([predicate, {:eq, {:field, to_string(key)}, {:literal, owner}}]),
              else: predicate

          {:ok, branch, %{parent | operation: :update, predicate: predicate}}

        error ->
          error
      end
    end
  end

  def parent_branch(_, parent, _key, _loader, _opts), do: {:ok, :update, parent}

  defp field_value(map, key) when is_map(map),
    do: Enum.find_value(map, fn {k, v} -> if to_string(k) == to_string(key), do: v end)

  defp field_value(_, _), do: nil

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
    Enum.filter(rows, fn row ->
      Enum.any?(entries, fn e ->
        attrs = Map.new(e.attrs, fn {k, v} -> {to_string(k), v} end)

        fields =
          if e.operation == :upsert, do: Map.get(e, :conflict_target, identity), else: identity

        if Enum.all?(fields, &Map.has_key?(attrs, to_string(&1))) do
          Enum.all?(fields, &(Map.get(row, to_string(&1)) == Map.get(attrs, to_string(&1))))
        else
          # A new row has no identity yet; a stored one of the same values goes.
          not Enum.all?(identity, &(Map.get(row, to_string(&1)) != nil)) and
            Enum.all?(attrs, fn {k, v} -> Map.fetch(row, k) == {:ok, v} end)
        end
      end)
    end)
  end

  defp deletes_missing?(spec) do
    Core.map_value(spec, :delete_missing) == true or
      Core.map_value(Core.map_value(spec, :write) || %{}, :omission) in [
        :delete_missing,
        "delete_missing"
      ]
  end

  @doc "`loader`, whose candidate rows are only those inside the request's scope."
  def scoped_loader(loader, opts) when is_function(loader, 1) do
    fn request ->
      # Too many rows, or none that can be read, is for the caller to refuse.
      with {:ok, %CandidateState{complete?: true, rows: rows} = state}
           when is_list(rows) and length(rows) <= request.max_rows <- loader.(request),
           {:ok, rows} <- scoped_rows(rows, request, state.revision, opts) do
        {:ok, %{state | rows: rows}}
      end
    end
  end

  def scoped_loader(loader, _opts), do: loader

  # Only the database can tell which rows an association takes.
  defp scoped_rows(rows, request, revision, opts) do
    association = Map.get(request, :association)

    if is_nil(association) or
         (is_map(revision) and Map.get(revision, :association) == association),
       do: in_scope(rows, request.scope_predicate, revision, opts),
       else: pending()
  end

  defp in_scope(rows, nil, _revision, _opts), do: {:ok, rows}

  # The loader read only the rows inside this scope, compared as they are stored.
  defp in_scope(rows, scope, %{scope_predicate: scope}, _opts), do: {:ok, rows}

  defp in_scope(rows, scope, _revision, opts) do
    columns = Keyword.get(opts, :collection_scope_columns, %{})

    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, kept} ->
      row = Map.new(row, fn {k, v} -> {to_string(k), v} end)

      case SelectoUpdato.QueryEnforcement.evaluate_candidate(scope, row, columns) do
        {:ok, true} -> {:cont, {:ok, kept ++ [row]}}
        {:ok, _} -> {:cont, {:ok, kept}}
        _ -> {:halt, pending()}
      end
    end)
  end

  defp resolve_owner(owner, _parent, _key, _loader, _opts) when not is_nil(owner),
    do: {:ok, owner}

  defp resolve_owner(nil, parent, key, loader, opts) do
    request = %RecordRequest{
      operation: :update,
      relation: parent.relation,
      predicate: parent.predicate,
      metadata: parent.metadata,
      fields: [to_string(key)],
      context: Keyword.get(opts, :context, %{})
    }

    case loader.(request) do
      {:ok, %RecordState{complete?: true, values: values, protection: protection}}
      when protection in [:locked, :serializable] ->
        case Map.get(values, to_string(key), Map.get(values, key)) do
          nil -> pending()
          value -> {:ok, value}
        end

      _ ->
        pending()
    end
  end

  defp conjunction(terms) do
    case Enum.reject(terms, &is_nil/1) do
      [one] -> one
      terms -> {:and, terms}
    end
  end

  defp bounds(spec, rows) do
    min = option(spec, :min_items) || 0
    min = if required(spec), do: max(1, min), else: min
    max = option(spec, :max_items)

    if length(rows) < min or (not is_nil(max) and length(rows) > max),
      do: invalid("Final collection violates item bounds"),
      else: :ok
  end

  defp unique(spec, rows, types) do
    types = Map.new(types, fn {field, type} -> {to_string(field), type} end)

    Enum.reduce_while(option(spec, :unique_by) || [], :ok, fn fields, :ok ->
      keys =
        Enum.map(rows, fn row ->
          Enum.map(
            fields,
            &typed_unique_value(Map.fetch(row, to_string(&1)), Map.get(types, to_string(&1)))
          )
        end)

      cond do
        Enum.any?(keys, fn tuple ->
          Enum.any?(tuple, fn
            {:ok, v} -> is_tuple(v) or is_map(v) or is_list(v)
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

  # A stored value and a given one that the column holds as the same value are one
  # value here. Text of a number or a time that cannot be read as one is unknown.
  # The key that a new parent will get is not known yet and stands for itself.
  defp typed_unique_value({:ok, :generated_parent} = key, _type), do: key

  defp typed_unique_value({:ok, value}, type)
       when type in [:decimal, :numeric, :integer, :bigint, :float] or
              type in ["decimal", "numeric", "integer", "bigint", "float"] do
    if is_nil(value) do
      {:ok, nil}
    else
      with {:ok, decimal} <- decimal(value), do: unique_value({:ok, decimal})
    end
  rescue
    _ -> :error
  end

  defp typed_unique_value({:ok, value}, type) when type in [:boolean, "boolean"] do
    case value do
      v when v in [true, 1] -> {:ok, true}
      v when v in [false, 0] -> {:ok, false}
      nil -> {:ok, nil}
      _ -> :error
    end
  end

  defp typed_unique_value({:ok, value}, type)
       when is_binary(value) and type not in [:string, :text, "string", "text"] and
              (is_atom(type) or is_binary(type)) do
    case type |> to_string() |> String.replace_suffix("_usec", "") do
      "date" -> with {:ok, date} <- Date.from_iso8601(value), do: unique_value({:ok, date})
      "time" -> with {:ok, time} <- Time.from_iso8601(value), do: unique_value({:ok, time})
      type when type in @moments -> moment(value)
      "uuid" -> uuid(value)
      _other -> {:ok, value}
    end
    |> case do
      {:error, _reason} -> :error
      known -> known
    end
  end

  defp typed_unique_value(value, _type), do: unique_value(value)

  # Text without an offset is UTC, as it is stored without one.
  defp moment(text) do
    with {:error, _} <- DateTime.from_iso8601(text),
         {:error, _} <- NaiveDateTime.from_iso8601(text),
         {:ok, date} <- Date.from_iso8601(text) do
      unique_value({:ok, NaiveDateTime.new!(date, ~T[00:00:00])})
    else
      {:ok, at, _offset} -> unique_value({:ok, at})
      {:ok, naive} -> unique_value({:ok, naive})
      error -> error
    end
  end

  defp uuid(<<raw::binary-size(16)>>), do: {:ok, Base.encode16(raw, case: :lower)}

  defp uuid(text),
    do: {:ok, text |> String.replace(["-", "{", "}"], "") |> String.downcase()}

  defp decimal(value) when is_binary(value),
    do: DecimalText.parse(value, DecimalText.limits())

  defp decimal(value) when is_float(value), do: {:ok, Decimal.from_float(value)}
  defp decimal(value), do: {:ok, Decimal.new(value)}

  defp unique_value({:ok, %Decimal{} = v}), do: DecimalText.key(v)
  defp unique_value({:ok, %Date{} = v}), do: {:ok, Date.to_iso8601(v)}

  defp unique_value({:ok, %Time{} = v}),
    do: {:ok, elem(Time.to_seconds_after_midnight(v), 0) * 1_000_000 + elem(v.microsecond, 0)}

  # The same count as of a DateTime below.
  defp unique_value({:ok, %NaiveDateTime{} = v}),
    do: {:ok, NaiveDateTime.diff(v, ~N[1970-01-01 00:00:00], :microsecond)}

  defp unique_value({:ok, %DateTime{} = v}), do: {:ok, DateTime.to_unix(v, :microsecond)}
  defp unique_value(value), do: value

  defp invalid(message),
    do: {:error, Error.new(:invalid_graph, message, details: %{code: :invalid_graph, path: []})}

  defp pending(path \\ []),
    do:
      {:error,
       Error.new(:validation, "Complete protected collection state is unavailable",
         details: %{
           code: :required_data_rule_pending,
           path: path,
           stage: :candidate,
           disposition: :pending
         }
       )}
end
