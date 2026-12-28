defmodule Selecto.Domain.JsonRuntime do
  @moduledoc false

  alias Selecto.Domain.SchemaV2
  alias Selecto.Domain.V3

  # Syntax is finite. Identifier dictionary keys and literal payloads are never
  # recursively converted, even when an identifier happens to be named "type".
  @keys ~w(schema_version name id source schemas joins columns custom_columns filters
    source_table source_schema source_kind primary_key fields associations tenant_field
    redact_fields readonly values fts5_index type cardinality hierarchy_type field queryable
    owner_key related_key source_scope_key target_scope_key through_scope_key target_key_cast
    through table join_strategy conditions where on alias dimension_key display_field display_fallback
    label description synonyms internal redacted filterable selectable sortable groupable hidden
    nullable required default precision scale format icon icon_family filter_type
    detail_selectable query_filterable aggregatable selectable? filterable? sortable? groupable?
    detail_selectable? query_filterable? aggregatable?
    presentation presentation_type datetime_storage epoch_storage storage computed select
    default_grouping default_aggregate option_provider multiple searchable
    tenant_required require_tenant required_filters required_selected required_group_by
    required_order_by default_selected domain_version domain_fingerprint)a
  @key_map Map.new(@keys, &{Atom.to_string(&1), &1})
  @sections ~w(actions capabilities choice_sources co_domains components detail_actions
    domain_data domain_dependencies editors events experiences extensions functions imports
    joins json_schemas jsonb_schemas operations pagination path_aliases published_views query_library
    query_members ratio_measures redact_fields retarget rules source_relationships subfilters
    window_functions writes)a
  @section_map Map.new(@sections, &{Atom.to_string(&1), &1})
  @enums ~w(integer bigint smallint int string text varchar char boolean decimal numeric float
    real double date time utc_datetime naive_datetime datetime timestamp timestamptz binary
    uuid json jsonb array geometry geography point linestring polygon multipoint
    multilinestring multipolygon geometrycollection left inner right full star_dimension
    one many belongs_to has_one has_many adjacency_list materialized_path ltree)a
  @enum_map Map.new(@enums, &{Atom.to_string(&1), &1})
  @directions ~w(asc desc asc_nulls_first asc_nulls_last desc_nulls_first desc_nulls_last)a
  @direction_map Map.new(@directions, &{Atom.to_string(&1), &1})

  @spec from_document(map()) :: map()
  def from_document(document) do
    cond do
      V3.Check.version_3?(document) ->
        V3.Compile.compile!(document)

      SchemaV2.version_2?(document) ->
        document
        |> SchemaV2.to_version_1()
        |> domain()
        |> Map.put(:domain_fingerprint, SchemaV2.fingerprint(document))

      true ->
        domain(document)
    end
  end

  defp domain(document) do
    document
    |> function_declarations()
    |> Map.new(fn
      {"source", value} ->
        {:source, relation(value)}

      {"schemas", value} ->
        {:schemas, identifiers(value, &schema/1)}

      {"joins", value} ->
        {:joins, identifiers(value, &join/1)}

      {key, value} when key in ["columns", "custom_columns", "filters"] ->
        {key(key), identifiers(value, &metadata/1)}

      {"required_filters", value} ->
        {:required_filters, filters(value)}

      {"writes", value} ->
        {:writes, writes(value)}

      {"required_order_by", value} ->
        {:required_order_by, orders(value)}

      {name, value} ->
        {key(name), value}
    end)
    |> Map.put_new(:schemas, %{})
  end

  # Convert only the syntax of a declaration. Names and default values are data.
  @doc false
  def function_declarations(%{"functions" => specs} = document),
    do: %{document | "functions" => identifiers(specs, &function_spec/1)}

  def function_declarations(document), do: document

  defp function_spec(spec) when is_map(spec) do
    Map.new(spec, fn
      {"kind", kind} ->
        {:kind, enum(kind, Selecto.UDF.allowed_kinds())}

      {"allowed_in", sites} when is_list(sites) ->
        {:allowed_in, Enum.map(sites, &enum(&1, Selecto.UDF.allowed_call_sites()))}

      {"args", args} when is_list(args) ->
        {:args, Enum.map(args, &argument/1)}

      {"overloads", entries} when is_list(entries) ->
        {:overloads, Enum.map(entries, &function_spec/1)}

      {"returns", %{"columns" => columns}} ->
        {:returns, %{columns: identifiers(columns, &argument/1)}}

      {"returns", type} ->
        {:returns, function_type(type)}

      {name, value} ->
        {enum(name, [:sql_name, :database, :capability]), value}
    end)
  end

  defp function_spec(spec), do: spec

  defp argument(spec) when is_map(spec) do
    Map.new(spec, fn
      {"source", source} -> {:source, enum(source, Selecto.UDF.allowed_arg_sources())}
      {"type", type} -> {:type, function_type(type)}
      {name, value} -> {enum(name, [:name, :required, :default, :null?, :nullable]), value}
    end)
  end

  defp argument(spec), do: spec

  defp enum(value, choices), do: Enum.find(choices, value, &(Atom.to_string(&1) == value))

  defp function_type(["array", type]), do: {:array, function_type(type)}
  defp function_type(type), do: Selecto.TypeSystem.declared_type(type)

  # The domains of nested rows stay as authored but for their filters, which a
  # write reads as the root's.
  defp writes(%{"relationships" => relationships} = value) when is_map(relationships),
    do: %{value | "relationships" => identifiers(relationships, &relationship/1)}

  defp writes(value), do: value

  defp relationship(%{"domain" => domain} = value) when is_map(domain) do
    domain =
      Map.new(domain, fn
        {"required_filters", filters} -> {"required_filters", filters(filters)}
        {"writes", writes} -> {"writes", writes(writes)}
        entry -> entry
      end)

    %{value | "domain" => domain}
  end

  defp relationship(value), do: value

  @doc false
  # A relation in the spelling of an Elixir domain.
  def relation(value) when is_map(value) do
    Map.new(value, fn
      {"columns", columns} -> {:columns, identifiers(columns, &metadata/1)}
      {"associations", associations} -> {:associations, identifiers(associations, &metadata/1)}
      {name, entry} -> {key(name), entry}
    end)
  end

  def relation(value), do: value

  defp schema(value) when is_map(value),
    do: value |> relation() |> Map.put_new(:redact_fields, [])

  defp schema(value), do: value

  defp join(value) when is_map(value) do
    Map.new(value, fn
      {"joins", nested} -> {:joins, identifiers(nested, &join/1)}
      {name, entry} -> property(name, entry)
    end)
  end

  defp join(value), do: value

  defp metadata(value) when is_map(value),
    do: Map.new(value, fn {name, entry} -> property(name, entry) end)

  defp metadata(value), do: value

  defp property("through", value) when is_map(value), do: {:through, metadata(value)}

  defp property(name, value) when name in ["type", "cardinality", "hierarchy_type"] do
    {key(name), Map.get(@enum_map, value, value)}
  end

  defp property(name, value), do: {key(name), value}

  defp identifiers(value, convert) when is_map(value),
    do: Map.new(value, fn {id, entry} -> {id, convert.(entry)} end)

  defp identifiers(value, _convert), do: value

  defp filters(value) when is_list(value), do: Enum.map(value, &filter/1)
  defp filters(_value), do: unsupported_filters!()

  defp filter([op | _] = ast)
       when op in ~w(exists and or not eq ne neq gt gte lt lte is_null not_null in between) do
    Selecto.Domain.Contract.ComputedPredicates.to_filter(ast)
  rescue
    _ -> unsupported_filters!()
  end

  # The portable validator admits some array forms the native runtime does not.
  # Refuse them rather than reinterpret logical syntax as a business field.
  defp filter([head, values]) when head in ["and", "or", "not"] and is_list(values),
    do: unsupported_filters!()

  defp filter([field, literal]) when is_binary(field), do: {field, literal}
  defp filter(_value), do: unsupported_filters!()

  @spec unsupported_filters!() :: no_return()
  defp unsupported_filters! do
    raise Selecto.Error.new(:configuration_error, "Unsupported JSON required-filter shape",
            code: :invalid_domain,
            details: %{path: [:required_filters], reason: :unsupported_json_filter_shape}
          )
  end

  defp orders(value) when is_list(value) do
    Enum.map(value, fn
      [field, direction] = entry ->
        case Map.fetch(@direction_map, direction) do
          {:ok, known} -> {field, known}
          :error -> entry
        end

      entry ->
        entry
    end)
  end

  defp orders(value), do: value

  defp key(name), do: Map.get(@key_map, name, Map.get(@section_map, name, name))
end
