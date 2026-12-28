defmodule Selecto.Domain.Compose do
  @moduledoc false

  alias Selecto.Domain.Diagnostics
  alias Selecto.Domain.Redaction
  alias Selecto.Domain.Shared.Map, as: MapHelpers
  alias Selecto.Domain.Shorthand
  alias Selecto.Domain.V3

  @map_sections [
    :source,
    :schemas,
    :joins,
    :filters,
    :functions,
    :query_members,
    :query_library,
    :ratio_measures,
    :path_aliases,
    :rules,
    :published_views,
    :detail_actions,
    :editors,
    :imports,
    :columns,
    :custom_columns,
    :json_schemas,
    :subfilters,
    :window_functions,
    :pagination,
    :retarget,
    :writes,
    :actions,
    :capabilities,
    :source_relationships,
    :choice_sources,
    :co_domains
  ]
  @known_sections [
    :schema_version,
    :domain_version,
    :domain_fingerprint,
    :name
    | @map_sections ++
        [
          :default_selected,
          :required_selected,
          :required_filters,
          :required_order_by,
          :required_group_by,
          :redact_fields,
          :extensions
        ]
  ]
  @collision_warning_sections [
    :actions,
    :capabilities,
    :source_relationships,
    :choice_sources,
    :co_domains
  ]

  @spec compose(map(), list(), (map() -> {:ok, map(), map()} | {:error, map()})) ::
          {:ok, map(), map()} | {:error, map()}
  def compose(domain, overlays, normalize_fun) do
    if V3.Check.version_3?(domain) do
      compose_v3(domain, overlays)
    else
      compose_v1_v2(domain, overlays, normalize_fun)
    end
  end

  defp compose_v3(domain, overlays) do
    overlay_list =
      cond do
        is_nil(overlays) -> []
        is_map(overlays) and not is_struct(overlays) -> [overlays]
        is_list(overlays) -> overlays
        true -> :invalid
      end

    cond do
      overlay_list == :invalid or not Enum.all?(overlay_list, &(is_map(&1) and not is_struct(&1))) ->
        {:error, invalid_domain_overlay_diagnostics(overlays, nil)}

      true ->
        case V3.Overlay.compose(domain, overlay_list) do
          {:ok, composed} ->
            diagnostics =
              Diagnostics.new(
                warnings: V3.Check.warnings(composed),
                schema_version: 3,
                schema_version_inferred: false
              )

            {:ok,
             %{
               schema_version: 3,
               domain: composed,
               authored_domain: composed,
               domain_fingerprint: V3.Decode.fingerprint(composed)
             }, diagnostics}

          {:error, findings} ->
            {:error,
             Diagnostics.new(
               errors: findings,
               schema_version: 3,
               schema_version_inferred: false
             )}
        end
    end
  end

  defp compose_v1_v2(domain, overlays, normalize_fun) do
    with {:ok, normalized, diagnostics} <- normalize_fun.(domain),
         :ok <- ensure_no_authoring_errors(diagnostics),
         {:ok, overlays} <- domain_overlays(overlays) do
      {composed_domain, composition_warnings} =
        overlays
        |> Enum.with_index()
        |> Enum.reduce({normalized.domain, []}, fn {overlay, index}, {acc, warnings} ->
          overlay = Shorthand.normalize_authoring_shorthand(overlay)

          {
            merge_domain_maps(acc, overlay),
            warnings ++ composition_collision_warnings(acc, overlay, index)
          }
        end)

      composed_domain = apply_composed_extensions(composed_domain)

      with {:ok, normalized, diagnostics} <- normalize_fun.(composed_domain),
           :ok <- ensure_no_authoring_errors(diagnostics) do
        {:ok, normalized, %{diagnostics | warnings: composition_warnings ++ diagnostics.warnings}}
      end
    end
  end

  defp ensure_no_authoring_errors(%{errors: []}), do: :ok
  defp ensure_no_authoring_errors(diagnostics), do: {:error, diagnostics}

  def domain_overlays(nil), do: {:ok, []}
  def domain_overlays([]), do: {:ok, []}
  def domain_overlays(%{} = overlay), do: domain_overlays([overlay])

  def domain_overlays(overlays) when is_list(overlays) do
    overlays
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {overlay, index}, {:ok, acc} ->
      errors =
        if is_map(overlay),
          do: Shorthand.authoring_errors(overlay) ++ filter_errors(overlay),
          else: []

      cond do
        not is_map(overlay) ->
          {:halt, {:error, invalid_domain_overlay_diagnostics(overlay, index)}}

        errors != [] ->
          {:halt,
           {:error,
            Diagnostics.new(errors: Enum.map(errors, &Map.put(&1, :overlay_index, index)))}}

        true ->
          {:cont, {:ok, [overlay | acc]}}
      end
    end)
    |> case do
      {:ok, overlays} -> {:ok, Enum.reverse(overlays)}
      error -> error
    end
  end

  def domain_overlays(overlay), do: {:error, invalid_domain_overlay_diagnostics(overlay, nil)}

  # Anything but a list in the place of `required_filters` would take filters away.
  defp filter_errors(overlay, path \\ []) do
    Enum.flat_map(overlay, fn {key, value} ->
      path = path ++ [key]

      cond do
        filters?(own_path(path)) and not is_list(value) ->
          [
            %{
              code: :invalid_domain_overlay,
              message: "required_filters of an overlay must be a list",
              path: path,
              actual: MapHelpers.value_type(value)
            }
          ]

        is_map(value) and not is_struct(value) ->
          filter_errors(value, path)

        true ->
          []
      end
    end)
  end

  def invalid_domain_overlay_diagnostics(overlay, index) do
    Diagnostics.new(
      errors: [
        %{
          code: :invalid_domain_overlay,
          message: "Selecto domain overlays must be maps",
          overlay_index: index,
          actual: MapHelpers.value_type(overlay)
        }
      ]
    )
  end

  def apply_composed_extensions(domain) do
    extension_specs =
      domain
      |> MapHelpers.section(:extensions, [])
      |> Selecto.Extensions.normalize_specs()

    domain
    |> Selecto.Extensions.merge_domain_extensions(extension_specs)
    |> Shorthand.normalize_authoring_shorthand()
  end

  def merge_domain_maps(base, overlay) when is_map(base) and is_map(overlay) do
    Enum.reduce(overlay, base, fn {key, overlay_value}, acc ->
      section_key = canonical_section_key(key)
      base_value = fetch_merge_value(acc, section_key)

      merged_value =
        merge_section_value(section_key, base_value, overlay_value, [section_key])

      put_merge_value(acc, section_key, merged_value)
    end)
  end

  def merge_section_value(:extensions, base, overlay, _path)
      when is_list(base) and is_list(overlay),
      do: unique_list(base ++ overlay)

  def merge_section_value(:extensions, base, overlay, path)
      when is_map(base) and is_map(overlay),
      do: deep_merge_domain_maps(base, overlay, path)

  def merge_section_value(:source, base, overlay, path) when is_map(base) and is_map(overlay) do
    deep_merge_domain_maps(base, overlay, path)
  end

  def merge_section_value(section, base, overlay, path)
      when section in @collision_warning_sections and is_map(base) and is_map(overlay) do
    merge_registry_maps(base, overlay, path)
  end

  def merge_section_value(section, base, overlay, path)
      when section in @map_sections and is_map(base) and is_map(overlay) do
    deep_merge_domain_maps(base, overlay, path)
  end

  def merge_section_value(_section, base, overlay, path), do: merge_leaf(path, base, overlay)

  def deep_merge_domain_maps(base, overlay, path) do
    Enum.reduce(overlay, base, fn {key, value}, acc ->
      base_key = equivalent_map_key(acc, key) || key

      if is_nil(value) do
        Map.delete(acc, base_key)
      else
        Map.put(
          acc,
          base_key,
          merge_nested_value(path ++ [canonical_section_key(key)], Map.get(acc, base_key), value)
        )
      end
    end)
  end

  def merge_nested_value(path, base, overlay) when is_map(base) and is_map(overlay) do
    deep_merge_domain_maps(base, overlay, path)
  end

  def merge_nested_value(path, base, overlay), do: merge_leaf(path, base, overlay)

  # A list that withholds fields keeps the names it has, so that an overlay
  # which names one more field reveals none that was withheld before. Nor does an
  # overlay take a required filter away. The same holds in the domain of a nested write.
  defp merge_leaf(path, base, overlay) do
    path = own_path(path)

    if not is_nil(overlay) and (Redaction.list?(path) or filters?(path)),
      do: Redaction.union(base, overlay),
      else: overlay
  end

  defp own_path(path) do
    case Enum.find_index(path, &(&1 in [:domain, "domain"])) do
      nil -> path
      index -> Enum.drop(path, index + 1)
    end
  end

  defp filters?([key]), do: key in [:required_filters, "required_filters"]
  defp filters?([source, key]) when source in [:source, "source"], do: filters?([key])
  defp filters?([schemas, _name, key]) when schemas in [:schemas, "schemas"], do: filters?([key])
  defp filters?(_path), do: false

  def merge_registry_maps(base, overlay, path) do
    Enum.reduce(overlay, base, fn {overlay_key, overlay_value}, acc ->
      case {overlay_value, equivalent_map_key(acc, overlay_key)} do
        {nil, nil} ->
          acc

        {nil, base_key} ->
          Map.delete(acc, base_key)

        {_, nil} ->
          Map.put(acc, overlay_key, overlay_value)

        {_, base_key} ->
          merged_value =
            merge_nested_value(path ++ [base_key], Map.fetch!(acc, base_key), overlay_value)

          Map.put(acc, base_key, merged_value)
      end
    end)
  end

  def equivalent_map_key(map, key) do
    Enum.find(Map.keys(map), &(merge_key_id(&1) == merge_key_id(key)))
  end

  def composition_collision_warnings(base, overlay, overlay_index) do
    Enum.flat_map(@collision_warning_sections, fn section ->
      base_section = MapHelpers.section(base, section, %{})
      overlay_section = MapHelpers.section(overlay, section, %{})

      if is_map(base_section) and is_map(overlay_section) do
        base_keys = Map.keys(base_section)

        overlay_section
        |> Map.keys()
        |> Enum.filter(&merge_key_member?(base_keys, &1))
        |> Enum.map(&composition_collision_warning(section, &1, overlay_index))
      else
        []
      end
    end)
  end

  def composition_collision_warning(section, key, overlay_index) do
    %{
      code: :domain_composition_collision,
      message:
        "domain overlay #{overlay_index} updates existing #{inspect(section)} entry #{inspect(key)}",
      section: section,
      key: key,
      overlay_index: overlay_index
    }
  end

  def merge_key_member?(keys, key) do
    Enum.any?(keys, &(merge_key_id(&1) == merge_key_id(key)))
  end

  def merge_key_id(key) when is_atom(key), do: Atom.to_string(key)
  def merge_key_id(key) when is_binary(key), do: key
  def merge_key_id(key), do: inspect(key)
  def fetch_merge_value(map, key) when is_atom(key), do: MapHelpers.section(map, key)
  def fetch_merge_value(map, key), do: Map.get(map, key)

  def put_merge_value(map, key, value) when is_atom(key),
    do: MapHelpers.put_section(map, key, value)

  def put_merge_value(map, key, value), do: Map.put(map, key, value)
  def canonical_section_key(key) when is_atom(key), do: key

  def canonical_section_key(key) when is_binary(key) do
    Enum.find(@known_sections, &(Atom.to_string(&1) == key)) || key
  end

  def canonical_section_key(key), do: key
  def unique_list(values), do: Enum.uniq(values)
end
