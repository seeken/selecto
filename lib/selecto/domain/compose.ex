defmodule Selecto.Domain.Compose do
  @moduledoc false

  alias Selecto.Domain.Diagnostics
  alias Selecto.Domain.Shared.Map, as: MapHelpers
  alias Selecto.Domain.V3

  @doc """
  Composes a Domain v3 base document with one or more overlays using Domain v3
  overlay semantics (`Selecto.Domain.V3.Overlay.compose/2`).

  Only Domain v3 (`schema_version: 3`) is supported.
  """
  @spec compose(term(), term(), (term() -> term()) | nil) ::
          {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def compose(domain, overlays, _normalize_fun \\ nil) do
    cond do
      not is_map(domain) or is_struct(domain) ->
        {:error,
         Diagnostics.new(
           errors: [
             %{
               code: :invalid_domain,
               pointer: "",
               path: [],
               message: "Selecto domains must be maps"
             }
           ]
         )}

      not v3_target?(raw_v3(domain), overlays) ->
        {:error,
         Diagnostics.new(
           errors: [
             %{
               code: :invalid_schema_version,
               pointer: "/schema_version",
               path: ["schema_version"],
               message: "schema_version must be 3"
             }
           ]
         )}

      true ->
        compose_v3(raw_v3(domain), overlays)
    end
  end

  defp raw_v3(%{v3_document: doc}) when is_map(doc), do: doc
  defp raw_v3(doc), do: doc

  defp v3_target?(doc, overlays) when is_map(doc) do
    cond do
      V3.Check.version_3?(doc) ->
        true

      Map.has_key?(doc, "schema_version") or Map.has_key?(doc, :schema_version) ->
        false

      is_map(overlays) and not is_struct(overlays) ->
        V3.Check.version_3?(overlays)

      is_list(overlays) ->
        Enum.any?(overlays, &(is_map(&1) and not is_struct(&1) and V3.Check.version_3?(&1)))

      true ->
        false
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

    if overlay_list == :invalid or
         not Enum.all?(overlay_list, &(is_map(&1) and not is_struct(&1))) do
      {:error, invalid_domain_overlay_diagnostics(overlays, nil)}
    else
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

  @doc false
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
end
