defmodule Selecto.Domain.Contract.ComputedPredicates do
  @moduledoc false

  alias Selecto.Domain.Contract.ComputedValues
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Shorthand.Computed

  @comparison ~w(eq ne neq gt gte lt lte)

  def validate(errors, source, schemas \\ %{})

  def validate(errors, source, schemas) when is_map(source) do
    columns = Core.map_value(source, :columns) || %{}
    # Relations reports the registry shape error; do not enumerate malformed
    # columns while collecting additional computed-predicate diagnostics.
    columns = if is_map(columns), do: columns, else: %{}
    fields = MapSet.new(Core.relation_fields(source))

    {errors, graph} =
      Enum.reduce(columns, {errors, %{}}, fn {field, column}, {acc, graph} ->
        case Core.map_value(column, :computed) do
          nil ->
            {acc, graph}

          computed ->
            validate_column(
              acc,
              graph,
              Core.field_id(field),
              column,
              computed,
              fields,
              {source, schemas}
            )
        end
      end)

    validate_cycles(errors, graph)
  end

  def validate(errors, _source, _schemas), do: errors

  def to_filter([op, path]) when op in [:exists, "exists"],
    do: {:related_exists, Enum.join(Selecto.RelatedRowFilter.path!(path), ".")}

  def to_filter([op, path, condition]) when op in [:exists, "exists"] and not is_nil(condition),
    do:
      {:related_exists, Enum.join(Selecto.RelatedRowFilter.path!(path), "."),
       to_filter(condition)}

  def to_filter([op | _]) when op in [:exists, "exists"],
    do:
      Selecto.RelatedRowFilter.invalid!(
        "exists requires a path and an optional non-null condition"
      )

  def to_filter(expression) when is_tuple(expression), do: expression

  def to_filter([op, operands]) when op in [:and, :or, "and", "or"] and is_list(operands),
    do: {op_atom(op), Enum.map(operands, &to_filter/1)}

  # The variadic spelling, ["and", filter, filter, ...], as computed-column
  # shorthand (bucket ranges) writes it.
  def to_filter([op | [_, _ | _] = operands]) when op in [:and, :or, "and", "or"],
    do: {op_atom(op), Enum.map(operands, &to_filter/1)}

  def to_filter([op, operand]) when op in [:not, "not"], do: {:not, to_filter(operand)}
  def to_filter([op, field]) when op in [:is_null, "is_null"], do: {field, nil}
  def to_filter([op, field]) when op in [:not_null, "not_null"], do: {field, :not_null}

  def to_filter([op, field, values]) when op in [:in, "in"] and is_list(values),
    do: {field, {:in, Enum.map(values, &value_operand/1)}}

  def to_filter([op, field, left, right]) when op in [:between, "between"],
    do: {field, {:between, value_operand(left), value_operand(right)}}

  def to_filter([op, field, value]) when op in [:eq, "eq"], do: {field, value_operand(value)}

  def to_filter([op, field, value]) when is_atom(op) or is_binary(op) do
    if to_string(op) in @comparison do
      {field, {comparison_operator(op), value_operand(value)}}
    else
      Selecto.RelatedRowFilter.invalid!("unsupported computed predicate operator #{inspect(op)}")
    end
  end

  def to_filter(other),
    do: Selecto.RelatedRowFilter.invalid!("invalid portable filter #{inspect(other)}")

  defp validate_column(errors, graph, field, column, computed, fields, relations)
       when is_map(computed) do
    kind = Core.map_value(computed, :kind)

    cond do
      kind in [:expression, "expression"] ->
        validate_value_column(errors, graph, field, column, computed, fields, relations)

      kind in [:association_aggregate, "association_aggregate"] ->
        {source, schemas} = relations

        {errors ++ Selecto.AssociationAggregate.errors(source, schemas, field, column, computed),
         graph}

      # A shorthand left unexpanded was refused by Selecto.Domain.Shorthand.Computed.
      Computed.shorthand?(computed) ->
        {errors, graph}

      true ->
        validate_predicate_column(errors, graph, field, column, computed, fields, kind, relations)
    end
  end

  defp validate_column(errors, graph, field, _column, _computed, _fields, _columns),
    do:
      {[
         error(:invalid_computed_predicate, field, "computed column metadata must be a map")
         | errors
       ], graph}

  # Governed computed values (kind: :expression). Root fields and fields one
  # association away are type-checked here; deeper paths are typed when the
  # query builder resolves them.
  defp validate_value_column(errors, graph, field, column, computed, fields, relations) do
    errors =
      if Enum.all?(Map.keys(computed), &(to_string(&1) in ["kind", "expression"])),
        do: errors,
        else: [error(:invalid_computed_value, field, "unknown computed value key") | errors]

    resolve = &resolve_type(&1, fields, relations)

    with {:ok, normalized, dependencies} <-
           ComputedValues.validate(Core.map_value(computed, :expression)),
         :ok <- root_dependencies_known(dependencies, fields),
         :ok <- association_dependencies_known(dependencies, relations),
         {:ok, category} <- ComputedValues.infer(normalized, resolve),
         :ok <- declared_type(Core.map_value(column, :type), category) do
      {errors, Map.put(graph, field, Enum.reject(dependencies, &String.contains?(&1, ".")))}
    else
      {:error, message} -> {[error(:invalid_computed_value, field, message) | errors], graph}
    end
  end

  defp resolve_type(path, fields, {source, schemas}) do
    case String.split(path, ".") do
      [name] ->
        if MapSet.member?(fields, name), do: column_type(source, name), else: :unknown

      [association, name] ->
        case association_relation(source, schemas, association) do
          nil -> :unknown
          relation -> column_type(relation, name)
        end

      _deeper ->
        :unknown
    end
  end

  defp column_type(relation, name) do
    with columns when is_map(columns) <- Core.map_value(relation, :columns),
         {:ok, spec} when is_map(spec) <- Core.fetch_key(columns, name) do
      Core.map_value(spec, :type) || :unknown
    else
      _ -> :unknown
    end
  end

  # The schema a direct association of the root reads, when the domain names it.
  defp association_relation(source, schemas, association) do
    with associations when is_map(associations) <- Core.map_value(source, :associations),
         {:ok, spec} when is_map(spec) <- Core.fetch_key(associations, association),
         queryable when not is_nil(queryable) <- Core.map_value(spec, :queryable),
         true <- is_map(schemas),
         {:ok, relation} when is_map(relation) <- Core.fetch_key(schemas, queryable) do
      relation
    else
      _ -> nil
    end
  end

  # A path one association away must name a field of the schema it reads.
  defp association_dependencies_known(dependencies, {source, schemas}) do
    unknown =
      Enum.find(dependencies, &unknown_association_dependency?(&1, source, schemas))

    if unknown,
      do: {:error, "computed value references unknown field #{inspect(unknown)}"},
      else: :ok
  end

  defp unknown_association_dependency?(path, source, schemas) do
    case String.split(path, ".") do
      [association, name] ->
        case association_relation(source, schemas, association) do
          nil -> false
          relation -> name not in Enum.map(Core.relation_fields(relation), &Core.field_id/1)
        end

      _ ->
        false
    end
  end

  defp root_dependencies_known(dependencies, fields) do
    case Enum.find(
           dependencies,
           &(not String.contains?(&1, ".") and not MapSet.member?(fields, &1))
         ) do
      nil -> :ok
      unknown -> {:error, "computed value references unknown field #{inspect(unknown)}"}
    end
  end

  defp declared_type(declared, category) do
    if ComputedValues.compatible?(declared, category),
      do: :ok,
      else: {:error, "computed value type does not match declared type"}
  end

  defp validate_predicate_column(errors, graph, field, column, computed, fields, kind, relations) do
    if kind in [:predicate, "predicate"] do
      type = Core.map_value(column, :type)

      errors =
        if Enum.all?(Map.keys(computed), &(to_string(&1) in ["kind", "expression"])),
          do: errors,
          else: [
            error(:invalid_computed_predicate, field, "unknown computed predicate key") | errors
          ]

      errors =
        if type in [:boolean, "boolean"],
          do: errors,
          else: [
            error(
              :computed_predicate_not_boolean,
              field,
              "predicate computed columns must be boolean"
            )
            | errors
          ]

      expression = Core.map_value(computed, :expression)

      case validate_with_relations(expression, fields, field, relations) do
        {:ok, dependencies} ->
          {errors, Map.put(graph, field, dependencies)}

        {:error, message} ->
          {[error(:invalid_computed_predicate, field, message) | errors], graph}
      end
    else
      {[error(:unsupported_computed_column, field, "unsupported computed column kind") | errors],
       graph}
    end
  end

  defp validate_with_relations(expression, fields, owner, {source, schemas}) do
    filter = to_filter(expression)

    if Selecto.RelatedRowFilter.association_references(filter) != [] do
      Selecto.RelatedRowFilter.validate_condition!(%{source: source, schemas: schemas}, filter)

      {:ok,
       Enum.reject(Selecto.RelatedRowFilter.field_references(filter), &String.contains?(&1, "."))}
    else
      validate_expression(expression, fields, owner)
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp validate_expression([op, operands], fields, owner)
       when op in [:and, :or, "and", "or"] and is_list(operands) and operands != [] do
    collect(operands, fields, owner)
  end

  defp validate_expression([op | [_, _ | _] = operands], fields, owner)
       when op in [:and, :or, "and", "or"],
       do: collect(operands, fields, owner)

  defp validate_expression([op, operand], fields, owner) when op in [:not, "not"],
    do: validate_expression(operand, fields, owner)

  defp validate_expression([op, field], fields, _owner)
       when op in [:is_null, :not_null, "is_null", "not_null"],
       do: field_dependency(field, fields)

  defp validate_expression([op, field, values], fields, _owner)
       when op in [:in, "in"] and is_list(values) and values != [] do
    if Enum.any?(values, &(not literal?(&1))),
      do: {:error, "in values must be literals"},
      else: field_dependency(field, fields)
  end

  defp validate_expression([op, field, left, right], fields, _owner)
       when op in [:between, "between"] do
    with {:ok, dependency} <- field_dependency(field, fields),
         true <- literal?(left) and literal?(right),
         do: {:ok, dependency},
         else: (_ -> {:error, "between bounds must be literals"})
  end

  defp validate_expression([op, field, value], fields, _owner)
       when is_atom(op) or is_binary(op) do
    if to_string(op) in @comparison do
      with {:ok, dependency} <- field_dependency(field, fields),
           :ok <- validate_value(value, fields),
           do: {:ok, dependency ++ value_dependencies([value])}
    else
      {:error, "unsupported predicate operator #{inspect(op)}"}
    end
  end

  defp validate_expression(_, _fields, _owner),
    do: {:error, "predicate expression has an invalid shape"}

  defp collect(expressions, fields, owner) do
    Enum.reduce_while(expressions, {:ok, []}, fn expression, {:ok, acc} ->
      case validate_expression(expression, fields, owner) do
        {:ok, dependencies} -> {:cont, {:ok, Enum.uniq(acc ++ dependencies)}}
        error -> {:halt, error}
      end
    end)
  end

  defp field_dependency(field, fields) when is_atom(field) or is_binary(field) do
    name = to_string(field)

    cond do
      String.contains?(name, ".") ->
        {:error, "computed predicates may reference only root fields"}

      MapSet.member?(fields, name) ->
        {:ok, [name]}

      true ->
        {:error, "computed predicate references unknown field #{inspect(field)}"}
    end
  end

  defp field_dependency(_, _), do: {:error, "predicate field must be a governed root field"}

  defp validate_value([tag, field], fields) when tag in [:field, "field"] do
    case field_dependency(field, fields) do
      {:ok, _} -> :ok
      {:error, message} -> {:error, message}
    end
  end

  defp validate_value(value, _fields)
       when is_map(value) or is_tuple(value) or is_function(value) or is_list(value),
       do: {:error, "predicate values must be portable literals or field references"}

  defp validate_value(_value, _fields), do: :ok

  defp literal?(value),
    do: is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value)

  defp value_dependencies(values),
    do: for([tag, field] <- values, tag in [:field, "field"], do: to_string(field))

  defp value_operand([tag, name]) when tag in [:param, "param"], do: {:param, name}
  defp value_operand([tag, field]) when tag in [:field, "field"], do: {:ref, field}
  defp value_operand(value), do: value
  defp op_atom(op), do: op |> to_string() |> String.to_existing_atom()

  defp comparison_operator(op),
    do:
      %{"ne" => :!=, "neq" => :!=, "gt" => :>, "gte" => :>=, "lt" => :<, "lte" => :<=}[
        to_string(op)
      ]

  defp validate_cycles(errors, graph) do
    empty = MapSet.new([], &to_string/1)

    case Enum.find(Map.keys(graph), &cycle_from?(&1, graph, empty, empty)) do
      nil ->
        errors

      field ->
        [
          error(:computed_predicate_cycle, field, "computed predicate dependency cycle detected")
          | errors
        ]
    end
  end

  @spec cycle_from?(
          String.t(),
          %{String.t() => [String.t()]},
          MapSet.t(String.t()),
          MapSet.t(String.t())
        ) :: boolean()
  defp cycle_from?(field, graph, visiting, visited) do
    cond do
      MapSet.member?(visiting, field) ->
        true

      MapSet.member?(visited, field) ->
        false

      true ->
        visiting = MapSet.put(visiting, field)
        visited = MapSet.put(visited, field)

        Enum.any?(Map.get(graph, field, []), fn dependency ->
          Map.has_key?(graph, dependency) and cycle_from?(dependency, graph, visiting, visited)
        end)
    end
  end

  defp error(code, field, message),
    do: Core.error(code, [:source, :columns, field, :computed], message, field: field)
end
