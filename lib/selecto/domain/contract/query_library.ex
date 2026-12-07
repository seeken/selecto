defmodule Selecto.Domain.Contract.QueryLibrary do
  @moduledoc false

  alias Selecto.Domain.Contract.Query.FieldLists
  alias Selecto.Domain.Contract.Query.Filters
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Contract.Shared.FieldReference

  def validate(errors, library, field_index, functions, json_admission \\ false)

  def validate(errors, nil, _field_index, _functions, _json_admission), do: errors

  def validate(errors, library, field_index, functions, json_admission) when is_map(library) do
    normalized = %{
      segments: registry(library, :segments),
      projections: registry(library, :projections),
      orderings: registry(library, :orderings)
    }

    errors =
      Enum.reduce(Selecto.QueryLibrary.structure_errors(library), errors, fn error, acc ->
        [error | acc]
      end)

    errors
    |> validate_segment_fields(normalized.segments, field_index, json_admission)
    |> validate_projection_fields(
      normalized.projections,
      ordering_field_index(field_index),
      functions
    )
    |> validate_ordering_fields(
      normalized.orderings,
      ordering_field_index(field_index),
      functions
    )
  end

  def validate(errors, library, _field_index, _functions, _json_admission) do
    [
      Core.error(
        :invalid_query_library,
        [:query_library],
        "query_library must be a map",
        expected: :map,
        actual: Core.value_type(library)
      )
      | errors
    ]
  end

  defp validate_segment_fields(errors, segments, field_index, json_admission) do
    Enum.reduce(segments, errors, fn
      {segment_id, spec}, acc when is_map(spec) ->
        spec
        |> Core.map_value(:filters)
        |> List.wrap()
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {filter, index}, filter_errors ->
          if (json_admission and is_map(filter)) or
               (is_list(filter) and contains_object?(filter)) do
            [
              Core.error(
                :invalid_query_library,
                [:query_library, :segments, segment_id, :filters],
                "query-library filter values must not contain objects"
              )
              | filter_errors
            ]
          else
            path = [:query_library, :segments, segment_id, :filters, index]

            if is_list(filter) do
              validate_portable_filter_fields(
                filter_errors,
                filter,
                path,
                field_index,
                segment_parameters(segments, [segment_id], %{}, %{})
              )
            else
              Filters.validate_filter_expression(filter_errors, filter, path, field_index)
            end
          end
        end)

      {_segment_id, _spec}, acc ->
        acc
    end)
  end

  defp segment_parameters(_segments, [], _seen, parameters), do: parameters

  defp segment_parameters(segments, [id | rest], seen, parameters) do
    key = Core.field_id(id)

    if Map.has_key?(seen, key) do
      segment_parameters(segments, rest, seen, parameters)
    else
      spec =
        case Core.fetch_key(segments, id) do
          {:ok, spec} when is_map(spec) -> spec
          _ -> %{}
        end

      own = Core.map_value(spec, :parameters)
      parameters = if is_map(own), do: Map.merge(parameters, own), else: parameters
      included = Core.map_value(spec, :segments) |> List.wrap()
      groups = Core.map_value(spec, :segment_groups) |> List.wrap()
      grouped = Enum.flat_map(groups, &(Core.map_value(&1, :segments) |> List.wrap()))

      segment_parameters(
        segments,
        included ++ grouped ++ rest,
        Map.put(seen, key, true),
        parameters
      )
    end
  end

  # Portable filters are JSON arrays; native tuple filters retain their own validator.
  defp validate_portable_filter_fields(errors, filter, path, fields, parameters, prefix \\ "")

  defp validate_portable_filter_fields(errors, [op | _], path, _fields, _parameters, _prefix)
       when op in ["starts_with", "csv_in", :starts_with, :csv_in] do
    [
      Core.error(
        :invalid_query_library,
        Enum.take(path, 4),
        "unsupported segment filter operator #{op}"
      )
      | errors
    ]
  end

  defp validate_portable_filter_fields(errors, [op | children], path, fields, parameters, prefix)
       when op in ["and", "or", :and, :or] do
    children =
      case children do
        [items] when is_list(items) -> items
        items -> items
      end

    Enum.reduce(
      children,
      errors,
      &validate_portable_filter_fields(&2, &1, path, fields, parameters, prefix)
    )
  end

  defp validate_portable_filter_fields(errors, [op, child], path, fields, parameters, prefix)
       when op in ["not", :not],
       do: validate_portable_filter_fields(errors, child, path, fields, parameters, prefix)

  defp validate_portable_filter_fields(
         errors,
         [op, association, child],
         path,
         fields,
         parameters,
         prefix
       )
       when op in ["exists", :exists] and is_binary(association) do
    if known_association?(fields, prefix <> association) do
      validate_portable_filter_fields(
        errors,
        child,
        path,
        fields,
        parameters,
        prefix <> association <> "."
      )
    else
      errors
    end
  end

  defp validate_portable_filter_fields(
         errors,
         [op, _association],
         _path,
         _fields,
         _parameters,
         _prefix
       )
       when op in ["exists", :exists], do: errors

  defp validate_portable_filter_fields(
         errors,
         [_op, field | operands],
         path,
         fields,
         parameters,
         prefix
       ) do
    errors =
      FieldLists.validate_query_field_reference(
        errors,
        :query_library,
        scoped_field(field, prefix),
        path,
        fields
      )

    Enum.reduce(
      operands,
      errors,
      &validate_portable_operand(&2, &1, path, fields, parameters, prefix)
    )
  end

  defp validate_portable_filter_fields(errors, _filter, _path, _fields, _parameters, _prefix),
    do: errors

  defp known_association?(%{source: source, schemas: schemas}, path),
    do: association_path?(source, source, schemas, String.split(path, "."))

  defp association_path?(_relation, _source, _schemas, []), do: true

  defp association_path?(relation, source, schemas, [id | rest]) do
    with {:ok, spec} <- Core.fetch_key(Core.map_value(relation, :associations), id),
         target <- Core.map_value(spec, :queryable),
         {:ok, next} <-
           if(target in [:source, "source"],
             do: {:ok, source},
             else: Core.fetch_key(schemas, target)
           ) do
      association_path?(next, source, schemas, rest)
    else
      _ -> false
    end
  end

  defp validate_portable_operand(errors, [tag, field], path, fields, _parameters, prefix)
       when tag in ["field", :field],
       do:
         FieldLists.validate_query_field_reference(
           errors,
           :query_library,
           scoped_field(field, prefix),
           path,
           fields
         )

  defp validate_portable_operand(errors, [tag, name], path, _fields, parameters, _prefix)
       when tag in ["param", :param] do
    if (is_atom(name) or is_binary(name)) and is_map(parameters) and
         match?({:ok, _}, Core.fetch_key(parameters, name)),
       do: errors,
       else: [
         Core.error(
           :invalid_segment_parameter,
           Enum.take(path, 4),
           "segment operand names an undeclared parameter"
         )
         | errors
       ]
  end

  defp validate_portable_operand(errors, values, path, fields, parameters, prefix)
       when is_list(values),
       do:
         Enum.reduce(
           values,
           errors,
           &validate_portable_operand(&2, &1, path, fields, parameters, prefix)
         )

  defp validate_portable_operand(errors, _value, _path, _fields, _parameters, _prefix), do: errors

  defp scoped_field(field, ""), do: field

  defp scoped_field(field, prefix) when is_atom(field) or is_binary(field),
    do: prefix <> Core.field_id(field)

  defp scoped_field(field, _prefix), do: field

  defp validate_projection_fields(errors, projections, field_index, functions) do
    Enum.reduce(projections, errors, fn
      {projection_id, spec}, acc when is_map(spec) ->
        acc
        |> validate_projection_field_list(
          Core.map_value(spec, :fields),
          [:query_library, :projections, projection_id, :fields],
          field_index,
          functions
        )
        |> validate_associations(
          Core.map_value(spec, :associations),
          projection_id,
          nil,
          field_index
        )

      {_projection_id, _spec}, acc ->
        acc
    end)
  end

  defp validate_projection_field_list(
         errors,
         fields,
         path,
         field_index,
         functions
       )
       when is_list(fields) do
    fields
    |> Enum.with_index()
    |> Enum.reduce(errors, fn {field, index}, acc ->
      if is_map(field) or is_list(field) do
        invalid_portable_field(acc, path)
      else
        FieldLists.validate_query_selection_entry(
          acc,
          :query_library,
          field,
          path ++ [index],
          field_index,
          functions
        )
      end
    end)
  end

  defp validate_projection_field_list(
         errors,
         _fields,
         _path,
         _field_index,
         _functions
       ),
       do: errors

  defp validate_associations(errors, associations, projection_id, parent, field_index)
       when is_list(associations) do
    associations
    |> Enum.with_index()
    |> Enum.reduce(errors, fn
      {association, index}, acc when is_map(association) ->
        name = Core.map_value(association, :name)

        path =
          if is_nil(parent), do: Core.field_id(name), else: "#{parent}.#{Core.field_id(name)}"

        acc =
          association
          |> Core.map_value(:fields)
          |> List.wrap()
          |> Enum.with_index()
          |> Enum.reduce(acc, fn {field, field_index_number}, field_errors ->
            FieldReference.validate_field_reference(
              field_errors,
              "#{path}.#{Core.field_id(field)}",
              [
                :query_library,
                :projections,
                projection_id,
                :associations,
                index,
                :fields,
                field_index_number
              ],
              field_index
            )
          end)

        validate_associations(
          acc,
          Core.map_value(association, :associations),
          projection_id,
          path,
          field_index
        )

      {_association, _index}, acc ->
        acc
    end)
  end

  defp validate_associations(errors, _associations, _projection_id, _parent, _field_index),
    do: errors

  # Association-path admission here concerns projections and filter subjects.
  # Preserve the existing ordering contract independently of that resolver.
  defp ordering_field_index(%{library_fields: fields}), do: fields
  defp ordering_field_index(fields), do: fields

  defp validate_ordering_fields(errors, orderings, field_index, functions) do
    Enum.reduce(orderings, errors, fn
      {ordering_id, spec}, acc when is_map(spec) ->
        spec
        |> Core.map_value(:order_by)
        |> List.wrap()
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {order, index}, order_errors ->
          path = [:query_library, :orderings, ordering_id, :order_by]

          field =
            case order do
              {field, _direction} -> field
              field -> field
            end

          cond do
            is_map(order) or is_list(order) ->
              [
                Core.error(:invalid_query_library, path, "invalid query-library ordering entry")
                | order_errors
              ]

            is_map(field) or is_list(field) ->
              invalid_portable_field(order_errors, path)

            true ->
              FieldLists.validate_query_order_entry(
                order_errors,
                :query_library,
                order,
                path ++ [index],
                field_index,
                functions
              )
          end
        end)

      {_ordering_id, _spec}, acc ->
        acc
    end)
  end

  # Portable library fields are paths. Native tuple/map query expressions in
  # other selection lists still use FieldLists' existing expression contract.
  defp invalid_portable_field(errors, path) do
    [
      Core.error(:query_field_not_found, path, "query-library field must name a declared field")
      | errors
    ]
  end

  defp contains_object?(value) when is_map(value), do: true
  defp contains_object?(value) when is_list(value), do: Enum.any?(value, &contains_object?/1)
  defp contains_object?(_value), do: false

  defp registry(library, key) do
    case Core.map_value(library, key) do
      registry when is_map(registry) -> registry
      _ -> %{}
    end
  end
end
