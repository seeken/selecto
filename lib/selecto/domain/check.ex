defmodule Selecto.Domain.Check do
  @moduledoc false

  require Logger

  alias Selecto.Domain.JsonInput
  alias Selecto.Domain.V3

  @catalog Path.expand("../../../priv/domain_check_diagnostics.v1.json", __DIR__)
  @external_resource @catalog
  @diagnostics @catalog |> File.read!() |> Jason.decode!()

  @doc """
  Checks a Domain v3 document (JSON text or string-keyed map) offline.

  Only Domain v3 (`schema_version: 3`) is supported. Non-v3 inputs are refused
  with `invalid_schema_version` at `/schema_version`.
  `adapter_config: config` adds static adapter diagnostics separately.
  """
  @spec check(term(), keyword()) :: map()
  def check(input, opts \\ []) do
    result = V3.Check.check_json(input)

    if Keyword.has_key?(opts, :adapter_config) do
      adapter = adapter_errors(opts[:adapter_config])
      valid = result["valid"] and adapter == []

      result
      |> Map.put("valid", valid)
      |> Map.put("adapter_errors", findings(adapter, "error"))
    else
      result
    end
  end

  @doc false
  def adapter_errors(input) do
    case JsonInput.read(input) do
      {:ok, config} -> Selecto.DBContext.check_config(config)
      {:error, errors} -> errors
    end
  end

  @doc false
  def findings(errors, severity) do
    {rows, _cache} =
      Enum.map_reduce(errors, %{}, fn error, cache ->
        path =
          Enum.map(Map.get(error, :path, []), &if(is_integer(&1), do: &1, else: to_string(&1)))

        {tokens, cache} = Enum.map_reduce(path, cache, &finding_token/2)
        code = to_string(error.code)
        row = {Enum.map(tokens, &elem(&1, 0)), code, path, Enum.map(tokens, &elem(&1, 1)), error}
        {row, cache}
      end)

    rows
    |> Enum.uniq_by(fn {_, code, path, _, _} -> {path, code} end)
    |> Enum.sort_by(fn {key, code, _, _, _} -> {key, code} end)
    |> Enum.map(fn {_, code, path, pointer, error} ->
      pointer = IO.iodata_to_binary(pointer)

      %{
        "code" => code,
        "severity" => severity,
        "path" => path,
        "pointer" => pointer,
        "message" =>
          case error do
            %{advice: advice} -> advice
            %{message: msg} when is_binary(msg) -> msg
            _ when severity == "error" -> "Domain validation failed: #{code}."
            _ -> "Domain authoring advice: #{code}."
          end,
        "suggestion" =>
          Map.get_lazy(error, :suggestion, fn ->
            Map.get(@diagnostics["suggestions"], code, @diagnostics["default_suggestion"])
          end)
      }
    end)
  end

  @doc false
  def unexpected_errors(exception, stacktrace) do
    site =
      case Enum.find(stacktrace, fn {module, _, _, _} ->
             String.starts_with?(Atom.to_string(module), "Elixir.Selecto")
           end) do
        {module, function, arity, _} ->
          {module, function, if(is_list(arity), do: length(arity), else: arity)}

        _ ->
          :unknown
      end

    Logger.error(
      "domain document validation rescue: #{inspect(exception.__struct__)} at #{inspect(site)}"
    )

    if System.get_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE") == "1",
      do: reraise(exception, stacktrace)

    [%{code: :invalid_domain, path: []}]
  end

  defp finding_token(token, cache) do
    case Map.fetch(cache, token) do
      {:ok, value} ->
        {value, cache}

      :error ->
        str = to_string(token)
        utf16 = :unicode.characters_to_binary(str, :utf8, {:utf16, :big})
        escaped = "/" <> V3.Decode.escape_pointer(str)
        value = {utf16, escaped}
        {value, Map.put(cache, token, value)}
    end
  end
end
