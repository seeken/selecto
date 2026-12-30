defmodule Selecto.OptionsValidator do
  @moduledoc false

  @configure_option_keys [
    :validate,
    :pool,
    :pool_options,
    :adapter,
    :rollup_sort_fix,
    :mode,
    :domain_sql,
    :public_read_timeout,
    :capabilities
  ]
  @configure_schema [
    validate: [type: :boolean],
    pool: [type: :boolean],
    pool_options: [type: :keyword_list],
    adapter: [type: :atom],
    rollup_sort_fix: [type: {:in, [true, false, :auto]}],
    mode: [type: {:in, [:permissive, :strict]}],
    domain_sql: [type: {:in, [:declared, :forbid]}],
    public_read_timeout: [type: :non_neg_integer],
    capabilities: [type: {:list, :string}]
  ]

  @execute_option_keys [
    :clock,
    :default_timezone,
    :timezones,
    :db_context,
    :timeout,
    :log,
    :max_rows,
    :receive_timeout,
    :queue_timeout,
    :stream_timeout,
    :analyze_complexity,
    :format,
    :format_options,
    :cache,
    :cache_ttl,
    :cache_namespace,
    :stream_producer
  ]

  @execute_schema [
    default_timezone: [type: :string],
    timezones: [type: {:in, ["utc", "iana"]}],
    clock: [type: {:or, [{:struct, DateTime}, {:fun, 0}, :string]}],
    db_context: [type: :any],
    timeout: [type: {:or, [:non_neg_integer, {:in, [nil]}]}],
    log: [type: :boolean],
    max_rows: [type: :pos_integer],
    receive_timeout: [type: {:or, [:non_neg_integer, {:in, [:infinity]}]}],
    queue_timeout: [type: {:or, [:non_neg_integer, {:in, [:infinity]}]}],
    stream_timeout: [type: {:or, [:non_neg_integer, {:in, [:infinity]}]}],
    analyze_complexity: [type: :boolean],
    format: [type: :any],
    format_options: [type: :any],
    cache: [type: :boolean],
    cache_ttl: [type: {:or, [:pos_integer, {:in, [nil]}]}],
    cache_namespace: [type: {:or, [:string, {:in, [nil]}]}],
    stream_producer: [type: {:fun, 1}]
  ]

  @to_sql_option_keys [
    :pretty,
    :highlight,
    :indent,
    :validate_tenant
  ]
  @to_sql_schema [
    pretty: [type: :boolean],
    highlight: [type: {:in, [nil, false, :ansi, :markdown]}],
    indent: [type: :string],
    validate_tenant: [type: :boolean]
  ]

  @diagnostic_option_keys [
    :db_context,
    :analyze,
    :verbose,
    :buffers,
    :settings,
    :wal,
    :timing,
    :costs,
    :summary,
    :format,
    :to_sql_opts
  ]

  @diagnostic_schema [
    db_context: [type: :any],
    analyze: [type: :boolean],
    verbose: [type: :boolean],
    buffers: [type: :boolean],
    settings: [type: :boolean],
    wal: [type: :boolean],
    timing: [type: :boolean],
    costs: [type: :boolean],
    summary: [type: :boolean],
    format: [type: {:in, [nil, :text, :json, :yaml, :xml]}],
    to_sql_opts: [type: :keyword_list]
  ]

  # Compiled once here: NimbleOptions.validate!/2 with a keyword schema
  # revalidates the schema itself on every call.
  @compiled_configure_schema NimbleOptions.new!(@configure_schema)
  @compiled_execute_schema NimbleOptions.new!(@execute_schema)
  @compiled_to_sql_schema NimbleOptions.new!(@to_sql_schema)
  @compiled_diagnostic_schema NimbleOptions.new!(@diagnostic_schema)

  @spec validate_configure_opts!(keyword()) :: :ok
  def validate_configure_opts!(opts) when is_list(opts) do
    # A zone is the host's per read; configure would keep it nowhere.
    if Keyword.has_key?(opts, :default_timezone) do
      raise Selecto.Error.new(
              :configuration_error,
              "default_timezone: is an option of execute, not of configure; " <>
                "pass it to Selecto.execute/2 or SelectoUpdato.execute/3",
              code: :invalid_option,
              details: %{option: :default_timezone}
            )
    end

    validate_builtin_options!(opts, @configure_option_keys, @compiled_configure_schema)
  end

  @spec validate_execute_opts!(keyword()) :: :ok
  def validate_execute_opts!(opts) when is_list(opts) do
    validate_builtin_options!(opts, @execute_option_keys, @compiled_execute_schema)
  end

  @spec validate_to_sql_opts!(keyword()) :: :ok
  def validate_to_sql_opts!(opts) when is_list(opts) do
    # They never changed the SQL; `pretty: true` formats it.
    for option <- [:pretty_print, :include_comments], Keyword.has_key?(opts, option) do
      raise Selecto.Error.new(
              :configuration_error,
              "#{option}: is not an option of to_sql; pretty: true formats the SQL",
              code: :invalid_option,
              details: %{option: option}
            )
    end

    validate_builtin_options!(opts, @to_sql_option_keys, @compiled_to_sql_schema)
  end

  @spec validate_diagnostic_opts!(keyword()) :: :ok
  def validate_diagnostic_opts!(opts) when is_list(opts) do
    validate_builtin_options!(opts, @diagnostic_option_keys, @compiled_diagnostic_schema)
  end

  @spec validate_known_options!(keyword(), [atom()], keyword() | NimbleOptions.t()) :: :ok
  def validate_known_options!(opts, keys, schema)
      when is_list(opts) and is_list(keys) and
             (is_list(schema) or is_struct(schema, NimbleOptions)) do
    opts
    |> Keyword.take(keys)
    |> NimbleOptions.validate!(schema)

    :ok
  end

  # None of the built-in schemas has a required option, so no options at all
  # is always valid.
  defp validate_builtin_options!([], _keys, _schema), do: :ok

  defp validate_builtin_options!(opts, keys, schema),
    do: validate_known_options!(opts, keys, schema)
end
