defmodule Selecto.DBContext do
  @moduledoc """
  Trusted database row-policy declarations and per-execution admission.

  `configure!/3` wraps an existing adapter connection in a runtime context. Pass
  that context to `Selecto.configure/3`. Declarations are host configuration;
  request options supply only `db_context: [role: name, settings: map]`.
  """
  alias Selecto.Runtime.Context
  @keys [:allowed_roles, :allowed_settings, :db_context, :tenant_binding]
  @reserved ~w(role session_authorization transaction_read_only statement_timeout client_encoding)

  @type request ::
          %{
            optional(:role) => String.t() | nil,
            optional(:settings) => %{String.t() => String.t()}
          }
          | keyword()
  @type declaration :: keyword()
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc false
  # Static JSON declaration admission shares declaration!/1 and normalize/2
  # with runtime execution. No adapter module or connection is resolved.
  def check_config(config) do
    allowed = ~w(adapter context allowed_roles allowed_settings db_context tenant_binding)
    adapters = ~w(postgresql sqlite mysql mariadb duckdb)

    cond do
      config["adapter"] not in adapters -> [%{code: :invalid_adapter, path: []}]
      Map.keys(config) -- allowed != [] -> [%{code: :invalid_db_context, path: []}]
      true -> static_context(config)
    end
  end

  defp static_context(config) do
    opts =
      Enum.flat_map(@keys, fn key ->
        case Map.fetch(config, Atom.to_string(key)) do
          :error -> []
          {:ok, value} -> [{key, static_option(key, value)}]
        end
      end)

    declaration = declaration!(opts)
    context = config["context"]

    context =
      if is_map(context),
        do:
          Map.new(context, fn
            {"role", value} -> {:role, value}
            {"settings", value} -> {:settings, value}
            entry -> entry
          end),
        else: context

    nonempty = not is_nil(context) and context != %{} and context != %{settings: %{}}

    result =
      if config["adapter"] != "postgresql" and nonempty,
        do: {:error, error(:unsupported_feature)},
        else: normalize(context, declaration)

    case result do
      {:ok, _} -> []
      {:error, error} -> [%{code: error.code, path: []}]
    end
  rescue
    _error in Selecto.Error -> [%{code: :invalid_db_context, path: []}]
  end

  defp static_option(:db_context, "optional"), do: :optional
  defp static_option(:db_context, "required"), do: :required

  defp static_option(:tenant_binding, value) when is_map(value),
    do:
      Map.new(value, fn
        {"setting", value} -> {:setting, value}
        {"path", value} -> {:path, value}
        entry -> entry
      end)

  defp static_option(_, value), do: value

  @doc "Executes a direct library-owned read through a declared adapter runtime."
  @spec execute(Context.t(), iodata(), list(), keyword()) ::
          {:ok, term()} | {:error, Selecto.Error.t()}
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
  @spec stream(Context.t(), iodata(), list(), keyword()) ::
          {:ok, Enumerable.t()} | {:error, Selecto.Error.t()}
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
  @spec split_connection_options(term()) :: {term(), map() | nil}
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

  @doc "Wraps a connection with trusted declarations, returning an error for invalid input."
  @spec configure(module(), term(), declaration()) ::
          {:ok, Context.t()} | {:error, Selecto.Error.t()}
  def configure(adapter, connection, opts) do
    {:ok, configure!(adapter, connection, opts)}
  rescue
    error in Selecto.Error -> {:error, error}
  end

  @doc "Wraps a connection with trusted declarations, raising on invalid input."
  @spec configure!(module(), term(), declaration()) :: Context.t()
  def configure!(adapter, connection, opts) do
    config = declaration!(opts)
    Context.new(adapter, connection, %{db_context_config: config})
  end

  @spec declaration!(declaration()) :: map()
  def declaration!(opts) do
    unless unique_keyword?(opts) and Keyword.keys(opts) -- @keys == [],
      do: raise(error(:invalid_db_context))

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
    if is_list(binding) and not unique_keyword?(binding), do: raise(error(:invalid_db_context))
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
  # The declarations of a connection that reads nothing without a context.
  @spec required(map()) :: map() | nil
  def required(selecto) do
    case declared(selecto) do
      %{mode: mode, tenant_binding: binding} = config when mode == :required or binding != nil ->
        Map.delete(config, :identity)

      _optional ->
        nil
    end
  end

  defp declared(%{runtime: %Context{metadata: %{db_context_config: config}}}), do: config
  defp declared(_selecto), do: nil

  @doc false
  @spec prepare(map(), keyword()) :: {:ok, keyword()} | {:error, Selecto.Error.t()}
  def prepare(selecto, opts) do
    config = declared(selecto)
    db_context = Keyword.get(opts, :db_context)

    if is_nil(config) and is_nil(db_context) do
      if Keyword.has_key?(opts, :selecto_db_context),
        do: {:ok, Keyword.delete(opts, :selecto_db_context)},
        else: {:ok, opts}
    else
      config =
        config || %{allowed_roles: [], allowed_settings: [], mode: :optional, tenant_binding: nil}

      # An execution cannot supply a prevalidated context or trusted declarations.
      opts = Keyword.delete(opts, :selecto_db_context)

      with :ok <- request_keys(db_context),
           :ok <- backend_admission(selecto, db_context),
           {:ok, context} <- normalize(db_context, config),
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
  end

  @doc false
  @spec preview(Selecto.t(), keyword(), (Selecto.t(), keyword() -> term())) :: term()
  def preview(selecto, opts, fun) do
    with {:ok, opts} <- prepare(selecto, opts) do
      if opts[:selecto_db_context] do
        adapter = Context.adapter(selecto)

        if Selecto.AdapterSupport.callback_available?(adapter, :with_db_context_preview, 3) do
          adapter.with_db_context_preview(Context.connection(selecto), opts, fn connection ->
            fun.(Selecto.with_runtime_connection(selecto, connection), opts)
          end)
        else
          {:error, error(:db_context_refused)}
        end
      else
        fun.(selecto, opts)
      end
    end
  end

  defp request_keys(context) when is_list(context) do
    if unique_keyword?(context), do: :ok, else: {:error, error(:invalid_db_context)}
  end

  defp request_keys(_), do: :ok

  defp backend_admission(selecto, context) when is_map(context) or is_list(context) do
    context = Map.new(context)

    empty? =
      Map.keys(context) -- [:role, :settings] == [] and is_nil(context[:role]) and
        Map.get(context, :settings, %{}) == %{}

    if empty?, do: :ok, else: supported(selecto, context)
  rescue
    _ -> :ok
  end

  defp backend_admission(_, _), do: :ok

  defp normalize(nil, %{mode: :required}), do: {:error, error(:db_context_required)}
  defp normalize(nil, _), do: {:ok, nil}

  defp normalize(context, config) when is_map(context) or is_list(context) do
    if is_list(context) and not unique_keyword?(context), do: raise(error(:invalid_db_context))
    context = Map.new(context)
    role = Map.get(context, :role)
    settings = Map.get(context, :settings, %{})

    cond do
      Map.keys(context) -- [:role, :settings] != [] ->
        {:error, error(:invalid_db_context)}

      not is_nil(role) and (not name?(role) or role not in config.allowed_roles) ->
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

  defp unique_keyword?(value),
    do:
      Keyword.keyword?(value) and
        length(Keyword.keys(value)) == length(Enum.uniq(Keyword.keys(value)))

  @spec error(atom()) :: Selecto.Error.t()
  def error(code),
    do:
      Selecto.Error.new(:query_enforcement, "Database context refused",
        code: code,
        details: %{code: code}
      )
end
