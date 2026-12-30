defmodule SelectoTest.ElixirDomain do
  @moduledoc """
  A domain as Elixir code writes it, from the shared cases that hold one as JSON.

  Selecto reads JSON of format 3 only. Hosts still write domains in Elixir, which say some
  limits in their own way, and these cases are about those. They name no version.
  """

  @keys ~w(name id source schemas joins columns custom_columns filters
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

  @doc "The domain, or the errors for which Selecto refuses it."
  @spec load(map()) :: {:ok, map()} | {:error, term()}
  def load(document) do
    domain = unchecked(document)

    case Selecto.Domain.validate_runtime(domain) do
      {:ok, _normalized, _diagnostics} ->
        # What `Selecto.configure!/3` refuses beside that.
        case Selecto.Domain.path_errors(domain) do
          [] ->
            {:ok, domain}

          errors ->
            {:error,
             Selecto.Error.new(:configuration_error, "the domain is refused",
               code: Selecto.Domain.Check.TenantPaths.code(errors),
               details: %{errors: errors}
             )}
        end

      {:error, diagnostics} ->
        {:error, diagnostics}
    end
  rescue
    error -> {:error, error}
  end

  @doc "The domain as it is written, also one that Selecto refuses."
  @spec unchecked(map()) :: map()
  def unchecked(document), do: document |> without_version() |> domain()

  defp without_version(%{} = map) do
    map
    |> Map.delete("schema_version")
    |> Map.new(fn {key, value} -> {key, without_version(value)} end)
  end

  defp without_version(list) when is_list(list), do: Enum.map(list, &without_version/1)
  defp without_version(value), do: value

  defp domain(document) do
    document
    |> Selecto.Domain.JsonRuntime.function_declarations()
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

  defp relation(value) when is_map(value) do
    Map.new(value, fn
      {"columns", columns} -> {:columns, identifiers(columns, &metadata/1)}
      {"associations", associations} -> {:associations, identifiers(associations, &metadata/1)}
      {name, entry} -> {key(name), entry}
    end)
  end

  defp relation(value), do: value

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
