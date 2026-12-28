defmodule Selecto.Domain.JsonRuntime do
  @moduledoc false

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

  @doc """
  Compiles a Domain v3 document into a Selecto runtime domain map.
  Only Domain v3 (`schema_version: 3`) is supported.
  """
  @spec from_document(map()) :: map()
  def from_document(document) when is_map(document) do
    if V3.Check.version_3?(document) do
      V3.Compile.compile!(document)
    else
      raise Selecto.Error.new(
              :configuration_error,
              "Only Domain v3 (schema_version: 3) documents are supported",
              code: :invalid_schema_version,
              details: %{path: ["schema_version"], pointer: "/schema_version"}
            )
    end
  end

  def from_document(_document) do
    raise Selecto.Error.new(
            :configuration_error,
            "Domain document must be a map",
            code: :invalid_domain
          )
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

  defp key(name), do: Map.get(@key_map, name, Map.get(@section_map, name, name))
end
