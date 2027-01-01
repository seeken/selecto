defmodule Selecto.DialectSupport do
  @moduledoc false

  alias Selecto.{AdapterSupport, Error}

  def text_search_function?(adapter, name) do
    with {:ok, module} <- dialect(adapter),
         true <- AdapterSupport.callback_available?(module, :text_search_function?, 1) do
      module.text_search_function?(name) == true
    else
      _other -> false
    end
  end

  def render_text_search_predicate(adapter, fragment, selecto) do
    render(adapter, :render_text_search_predicate, fragment, selecto, :text_search)
  end

  def render_text_search_rank(adapter, fragment, selecto) do
    render(adapter, :render_text_search_rank, fragment, selecto, :text_search_rank)
  end

  def render_interval(adapter, fragment, selecto) do
    render(adapter, :render_interval, fragment, selecto, :interval)
  end

  def render_computed_value(adapter, fragment, selecto) do
    render(adapter, :render_computed_value, fragment, selecto, :computed_value)
  end

  @doc "Whether the adapter's dialect casts a string literal from text."
  def literal_casts_from_text?(adapter) do
    case dialect(adapter) do
      {:ok, dialect} -> AdapterSupport.callback_available?(dialect, :casts_literals_from_text?, 0)
      {:error, _reason} -> false
    end
  end

  def render_json(adapter, callback, fragment, selecto)
      when callback in [
             :render_json_extraction,
             :render_json_contains,
             :render_json_key_exists,
             :render_json_array_contains,
             :render_json_array_contains_all,
             :render_json_operation
           ] do
    render(adapter, callback, fragment, selecto, :json)
  end

  def render_collection_operation(adapter, fragment, selecto) do
    render(adapter, :render_collection_operation, fragment, selecto, :collection_operation)
  end

  def render_datetime_operation(adapter, fragment, selecto) do
    render(adapter, :render_datetime_operation, fragment, selecto, :datetime_operation)
  end

  def render_text_normalization(adapter, fragment, selecto) do
    render(adapter, :render_text_normalization, fragment, selecto, :text_normalization)
  end

  def render_comparison(adapter, fragment, selecto) do
    render(adapter, :render_comparison, fragment, selecto, :case_insensitive_comparison)
  end

  def render_instant_comparison(adapter, fragment, selecto) do
    render(adapter, :render_instant_comparison, fragment, selecto, :exact_instant_comparisons)
  end

  @doc "Whether the dialect compares timestamps that it keeps as text."
  def time_text?(adapter) do
    case dialect(adapter) do
      {:ok, dialect} -> AdapterSupport.callback_available?(dialect, :render_time_text, 2)
      {:error, _reason} -> false
    end
  end

  def render_time_text(adapter, fragment, selecto) do
    render(adapter, :render_time_text, fragment, selecto, :time_text)
  end

  def render_bucket(adapter, fragment, selecto) do
    render(adapter, :render_bucket, fragment, selecto, :bucket_expression)
  end

  def render_hierarchy_adjacency(adapter, fragment, selecto) do
    render(adapter, :render_hierarchy_adjacency, fragment, selecto, :hierarchy_adjacency)
  end

  def render_table_function_join(adapter, fragment, selecto) do
    render(adapter, :render_table_function_join, fragment, selecto, :table_function_join)
  end

  # Equivalent lowerings receive the child AST before native LATERAL syntax or
  # root alias rewriting. Dialects without this optional hook keep that syntax.
  def render_lateral_subquery(adapter, fragment, selecto) do
    with {:ok, dialect} <- dialect(adapter),
         true <- AdapterSupport.callback_available?(dialect, :render_lateral_subquery, 2) do
      dialect.render_lateral_subquery(fragment, selecto)
    else
      _ -> :not_implemented
    end
  end

  def render_window_frame_boundary(adapter, fragment, selecto) do
    render(adapter, :render_window_frame_boundary, fragment, selecto, :window_frame_boundary)
  end

  def render_view(adapter, callback, fragment, context)
      when callback in [:render_view_definition, :render_view_refresh, :render_view_index] do
    render(adapter, callback, fragment, context, :view_publication)
  end

  @doc false
  def query_hook?(adapter, callback)
      when callback in [:render_collection_query] do
    case dialect(adapter) do
      {:ok, dialect} -> AdapterSupport.callback_available?(dialect, callback, 2)
      _ -> false
    end
  end

  @doc "Invokes a finite optional compiler strategy through the public dialect."
  def query_strategy(adapter, strategy, selecto)
      when strategy in [:recursive_cte, :values_cte, :group_by_position, :json_root_alias] do
    optional_query_hook(adapter, :query_strategy, strategy, selecto)
  end

  def aggregate_function_name(adapter, function, selecto) when function in [:stddev, :variance],
    do: optional_query_hook(adapter, :aggregate_function_name, function, selecto)

  def validate_window_function(adapter, function, selecto),
    do: optional_query_hook(adapter, :validate_window_function, function, selecto)

  def render_filtered_aggregate(adapter, %Selecto.Dialect.Query.Aggregate{} = fragment, selecto),
    do: optional_query_hook(adapter, :render_filtered_aggregate, fragment, selecto)

  def render_scalar_predicate(adapter, %Selecto.Dialect.Query.Predicate{} = fragment, selecto),
    do: optional_query_hook(adapter, :render_scalar_predicate, fragment, selecto)

  def render_collection_query(adapter, %Selecto.Dialect.Query.Collection{} = fragment, selecto),
    do: optional_query_hook(adapter, :render_collection_query, fragment, selecto)

  defp optional_query_hook(adapter, callback, fragment, selecto) do
    with {:ok, dialect} <- dialect(adapter),
         true <- AdapterSupport.callback_available?(dialect, callback, 2) do
      apply(dialect, callback, [fragment, selecto])
    else
      _ -> :not_implemented
    end
  end

  defp render(adapter, callback, fragment, selecto, feature) do
    with {:ok, dialect} <- dialect(adapter),
         true <- AdapterSupport.callback_available?(dialect, callback, 2) do
      apply(dialect, callback, [fragment, selecto])
    else
      false -> unsupported(adapter, feature)
      {:error, _reason} = error -> error
    end
  end

  defp dialect(adapter) do
    if AdapterSupport.callback_available?(adapter, :dialect, 0) do
      case adapter.dialect() do
        dialect when is_atom(dialect) -> {:ok, dialect}
        invalid -> {:error, {:invalid_dialect, invalid}}
      end
    else
      {:error, :dialect_not_configured}
    end
  end

  defp unsupported(adapter, feature) do
    {:error,
     Error.validation_error("Adapter does not support the requested SQL fragment", %{
       adapter: AdapterSupport.adapter_name(adapter),
       unsupported_feature: feature
     })}
  end
end
