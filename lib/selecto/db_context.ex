defmodule Selecto.DBContext do
  @moduledoc """
  Trusted database row-policy declarations and per-execution admission.

  `configure/3` wraps an existing adapter connection in a runtime context. Pass
  that context to `Selecto.configure/3`. Declarations are host configuration;
  request options supply only `db_context: [role: name, settings: map]`.
  """
  alias Selecto.Runtime.Context
  @keys [:allowed_roles, :allowed_settings, :db_context, :tenant_binding]
  @reserved ~w(role session_authorization transaction_read_only statement_timeout client_encoding)

  def keys, do: @keys

  @doc "Executes a direct library-owned read through a declared adapter runtime."
  def execute(
        %Context{adapter: adapter, connection: connection} = runtime,
        sql,
        params,
        opts \\ []
      ) do
    with {:ok, opts} <- prepare(%{runtime: runtime}, opts),
         do: adapter.execute(connection, sql, params, Keyword.put(opts, :selecto_read, true))
  end

  @doc "Opens a direct read stream after declaration, backend and tenant admission."
  def stream(
        %Context{adapter: adapter, connection: connection} = runtime,
        sql,
        params,
        opts \\ []
      ) do
    with {:ok, opts} <- prepare(%{runtime: runtime}, opts),
         do: adapter.stream(connection, sql, params, Keyword.put(opts, :selecto_read, true))
  end

  @doc false
  def split_connection_options(options) when is_map(options) and not is_struct(options) do
    if Enum.any?(@keys, &Map.has_key?(options, &1)) do
      {Map.drop(options, @keys), declaration!(options |> Map.take(@keys) |> Map.to_list())}
    else
      {options, nil}
    end
  end

  def split_connection_options(options) when is_list(options) do
    if Keyword.keyword?(options) and Enum.any?(@keys, &Keyword.has_key?(options, &1)) do
      {Keyword.drop(options, @keys), declaration!(Keyword.take(options, @keys))}
    else
      {options, nil}
    end
  end

  def split_connection_options(options), do: {options, nil}

  def configure(adapter, connection, opts) do
    config = declaration!(opts)
    Context.new(adapter, connection, %{db_context_config: config})
  end

  def declaration!(opts) do
    roles = Keyword.get(opts, :allowed_roles, [])
    settings = Keyword.get(opts, :allowed_settings, [])
    mode = Keyword.get(opts, :db_context, :optional)
    binding = Keyword.get(opts, :tenant_binding)

    unless is_list(roles) and Enum.all?(roles, &name?/1) and
             is_list(settings) and Enum.all?(settings, &setting_declaration?/1) and
             mode in [:optional, :required] and binding?(binding) and
             (is_nil(binding) or allowed?(Map.new(binding)[:setting], settings)) do
      raise error(:invalid_db_context)
    end

    %{
      allowed_roles: roles,
      allowed_settings: Enum.map(settings, &String.downcase/1),
      mode: mode,
      tenant_binding:
        if(binding, do: Map.update!(Map.new(binding), :setting, &String.downcase/1)),
      identity: make_ref()
    }
  end

  defp binding?(nil), do: true

  defp binding?(binding) when is_map(binding) or is_list(binding) do
    binding = Map.new(binding)

    Map.keys(binding) -- [:setting, :path] == [] and
      setting_name?(binding[:setting]) and
      (is_nil(binding[:path]) or
         (is_binary(binding[:path]) and Enum.all?(String.split(binding[:path], "."), &name?/1)))
  rescue
    _ -> false
  end

  defp binding?(_), do: false

  defp name?(name),
    do:
      is_binary(name) and String.valid?(name) and String.trim(name) != "" and
        not String.contains?(name, <<0>>)

  defp setting_name?(name),
    do:
      is_binary(name) and
        Regex.match?(~r/\A[a-zA-Z_][a-zA-Z_0-9]*(?:\.[a-zA-Z_][a-zA-Z_0-9]*)*\z/, name) and
        String.downcase(name) not in @reserved

  defp setting_declaration?(name) when is_binary(name),
    do: setting_name?(String.trim_trailing(name, ".")) and not String.ends_with?(name, "..")

  defp setting_declaration?(_), do: false

  defp allowed?(name, allowed),
    do:
      Enum.any?(allowed, fn entry ->
        String.downcase(name) == String.downcase(entry) or
          (String.ends_with?(entry, ".") and
             String.starts_with?(String.downcase(name), String.downcase(entry)))
      end)

  @doc false
  def prepare(selecto, opts) do
    config =
      case Map.get(selecto, :runtime) do
        %Context{metadata: %{db_context_config: config}} -> config
        _ -> nil
      end

    config =
      config || %{allowed_roles: [], allowed_settings: [], mode: :optional, tenant_binding: nil}

    # An execution cannot supply a prevalidated context or trusted declarations.
    opts = Keyword.delete(opts, :selecto_db_context)

    with :ok <- backend_admission(selecto, Keyword.get(opts, :db_context)),
         {:ok, context} <- normalize(Keyword.get(opts, :db_context), config),
         :ok <- supported(selecto, context),
         :ok <- tenant(context, config.tenant_binding, Selecto.Tenant.tenant(selecto)) do
      if context do
        Selecto.Telemetry.Runtime.db_context_role(context.role)

        {:ok,
         opts
         |> Keyword.put(
           :selecto_db_context,
           Map.put(context, :identity, Map.get(config, :identity))
         )
         |> Keyword.put(:cache, false)}
      else
        {:ok, opts}
      end
    end
  end

  defp backend_admission(selecto, context) when is_map(context) or is_list(context) do
    context = Map.new(context)
    empty? = map_size(context) == 0 or context == %{settings: %{}}
    if empty?, do: :ok, else: supported(selecto, context)
  rescue
    _ -> :ok
  end

  defp backend_admission(_, _), do: :ok

  defp normalize(nil, %{mode: :required}), do: {:error, error(:db_context_required)}
  defp normalize(nil, _), do: {:ok, nil}

  defp normalize(context, config) when is_map(context) or is_list(context) do
    context = Map.new(context)
    role = Map.get(context, :role)
    settings = Map.get(context, :settings, %{})

    cond do
      Map.keys(context) -- [:role, :settings] != [] ->
        {:error, error(:invalid_db_context)}

      Map.has_key?(context, :role) and (not name?(role) or role not in config.allowed_roles) ->
        {:error, error(:invalid_db_context)}

      not is_map(settings) or not Enum.all?(settings, &setting?(&1, config.allowed_settings)) ->
        {:error, error(:invalid_db_context)}

      is_nil(role) and map_size(settings) == 0 ->
        normalize(nil, config)

      length(Enum.uniq(Enum.map(Map.keys(settings), &String.downcase/1))) != map_size(settings) ->
        {:error, error(:invalid_db_context)}

      true ->
        {:ok,
         %{
           role: role,
           settings:
             settings
             |> Enum.map(fn {key, value} -> {String.downcase(key), value} end)
             |> Enum.sort()
         }}
    end
  rescue
    _ -> {:error, error(:invalid_db_context)}
  end

  defp normalize(_, _), do: {:error, error(:invalid_db_context)}

  defp setting?({name, value}, allowed) do
    setting_name?(name) and is_binary(value) and String.valid?(value) and
      not String.contains?(value, <<0>>) and
      Enum.any?(allowed, fn entry ->
        String.downcase(name) == String.downcase(entry) or
          (String.ends_with?(entry, ".") and
             String.starts_with?(String.downcase(name), String.downcase(entry)))
      end)
  end

  defp supported(_, nil), do: :ok

  defp supported(selecto, _) do
    adapter = Context.adapter(selecto)

    if Selecto.AdapterSupport.callback_available?(adapter, :supports?, 1) and
         adapter.supports?(:db_context), do: :ok, else: {:error, error(:unsupported_feature)}
  end

  defp tenant(nil, _, _), do: :ok
  defp tenant(_, nil, _), do: :ok

  defp tenant(context, binding, trusted) do
    value = if context, do: context.settings |> Map.new() |> Map.get(binding.setting)

    value =
      case binding[:path] do
        nil -> value
        path -> json_path(value, String.split(path, "."))
      end

    trusted = if is_map(trusted), do: Map.get(trusted, :tenant_id)

    if (is_binary(value) or is_number(value)) and (is_binary(trusted) or is_number(trusted)) and
         to_string(value) == to_string(trusted),
       do: :ok,
       else: {:error, error(:db_context_tenant_mismatch)}
  end

  defp json_path(value, path) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} ->
        Enum.reduce(path, decoded, fn key, object ->
          if is_map(object), do: Map.get(object, key)
        end)

      _ ->
        nil
    end
  end

  defp json_path(_, _), do: nil

  def error(code),
    do:
      Selecto.Error.new(:query_enforcement, "Database context refused",
        code: code,
        details: %{code: code}
      )
end
