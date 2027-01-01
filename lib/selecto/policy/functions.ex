defmodule Selecto.Policy.Functions do
  @moduledoc false

  # The database functions a strict query may call by name.
  #
  # `{:func, name, args}` and the generic `{name, selector}` form write `name`
  # into the SQL as a call. A database has functions that read files, run query
  # text or hold a connection (`pg_read_file`, `query_to_xml`, `pg_sleep`), so
  # strict mode admits only this list of value functions and those the domain
  # registers in `functions`. Functions whose result size a caller chooses
  # (`repeat`, `lpad`, `generate_series`) and regular-expression functions are
  # left out: register one to use it.

  @aggregates ~w(
    count count_distinct distinct sum avg min max total
    stddev stddev_pop stddev_samp stdev stdevp std
    variance var var_pop var_samp varp
    corr covar_pop covar_samp regr_avgx regr_avgy regr_count regr_intercept regr_r2
    regr_slope regr_sxx regr_sxy regr_syy
    bool_and bool_or every bit_and bit_or bit_xor any_value
    array_agg string_agg group_concat listagg json_agg jsonb_agg json_object_agg
    jsonb_object_agg json_arrayagg json_objectagg json_group_array json_group_object
    mode median percentile_cont percentile_disc approx_count_distinct grouping
  )

  @window ~w(
    row_number rank dense_rank percent_rank cume_dist ntile lag lead first_value last_value
    nth_value
  )

  @conditional ~w(coalesce nullif ifnull isnull greatest least)

  @text ~w(
    concat concat_ws upper lower ucase lcase initcap trim ltrim rtrim btrim length len
    char_length character_length octet_length bit_length substr substring left right replace
    reverse position strpos instr charindex locate split_part starts_with ends_with translate
    ascii md5
  )

  @math ~w(
    abs ceil ceiling floor round trunc truncate sqrt cbrt power pow mod sign exp ln log log2
    log10 degrees radians pi sin cos tan asin acos atan atan2 random
  )

  @datetime ~w(
    now age date time date_trunc date_part datepart datediff date_diff timestampdiff year
    quarter month week day hour minute second dayofweek dayofmonth dayofyear weekday
    to_char to_date to_timestamp make_date date_format strftime julianday unixepoch
  )

  @structured ~w(
    array_length array_ndims array_dims cardinality array_to_string string_to_array array_cat
    array_append array_prepend array_remove array_replace array_position array_positions unnest
    to_json to_jsonb json_build_object jsonb_build_object json_build_array jsonb_build_array
    json_object json_array json_array_length jsonb_array_length json_length json_typeof
    jsonb_typeof json_type json_valid json_extract json_value json_unquote
    json_extract_path_text jsonb_extract_path_text
  )

  @allowed MapSet.new(
             @aggregates ++
               @window ++
               @conditional ++ @text ++ @math ++ @datetime ++ @structured
           )

  @doc "The built-in names, lower case, sorted."
  @spec built_in() :: [String.t()]
  def built_in, do: Enum.sort(@allowed)

  @doc """
  Refuses `name` on a strict query unless it is built in or registered. A
  selector the domain itself declares (`trusted_domain_select/1`) may call any
  function.
  """
  @spec ensure_allowed!(term(), term()) :: :ok
  def ensure_allowed!(selecto, name) do
    if not Selecto.Policy.strict?(selecto) or trusted?(selecto) or allowed?(selecto, name) do
      :ok
    else
      raise Selecto.PolicyViolation,
        type: :function_forbidden,
        message:
          "strict mode prohibits the database function #{inspect(name, limit: 5)}; " <>
            "register it in the domain's functions to call it",
        path: [:function]
    end
  end

  @doc "`selecto` compiling a selector its domain declares, for ensure_allowed!/2."
  @spec trusted_domain_select(term()) :: term()
  def trusted_domain_select(%Selecto{set: set} = selecto) when is_map(set) do
    if Selecto.Policy.strict?(selecto),
      do: %{selecto | set: Map.put(set, :trusted_domain_select, true)},
      else: selecto
  end

  def trusted_domain_select(selecto), do: selecto

  defp trusted?(%{set: %{trusted_domain_select: true}}), do: true
  defp trusted?(%{set: %{trusted_domain_filter: true}}), do: true
  defp trusted?(_selecto), do: false

  defp allowed?(selecto, name) when is_atom(name) or is_binary(name) do
    name = name |> to_string() |> String.downcase()
    MapSet.member?(@allowed, name) or text_search?(selecto, name) or registered?(selecto, name)
  end

  defp allowed?(_selecto, _name), do: false

  # Full-text SQL names belong to the explicitly selected dialect.
  defp text_search?(%{adapter: adapter}, name) do
    Selecto.AdapterSupport.adapter_name(adapter) == :postgresql and
      Selecto.DialectSupport.text_search_function?(adapter, name)
  end

  defp text_search?(_query, _name), do: false

  # A registration names a database function by its `sql_name`, else by its id.
  defp registered?(selecto, name) do
    case Selecto.UDF.functions(selecto) do
      functions when is_map(functions) ->
        Enum.any?(functions, fn {id, spec} -> String.downcase(sql_name(id, spec)) == name end)

      _none ->
        false
    end
  end

  defp sql_name(id, spec) when is_map(spec),
    do: to_string(Map.get(spec, :sql_name) || Map.get(spec, "sql_name") || id)

  defp sql_name(id, _spec), do: to_string(id)
end
