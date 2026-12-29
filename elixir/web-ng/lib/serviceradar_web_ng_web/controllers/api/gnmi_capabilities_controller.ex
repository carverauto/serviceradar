defmodule ServiceRadarWebNGWeb.Api.GnmiCapabilitiesController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for one-click / targeted gNMI
  `Capabilities` probing.

  Raw passwords or secret material are rejected; probes use scoped runtime
  grants via `ServiceRadarWebNG.Gnmi.probe_capabilities/2`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Gnmi

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @forbidden_raw_fields ~w(username password secret private_key client_key)

  def probe(conn, params) do
    if has_raw_credentials?(params) do
      conn
      |> put_status(:bad_request)
      |> json(%{
        "error" => "raw_credentials_not_allowed",
        "message" => "Raw gNMI credentials are not accepted; configure credentials in Settings -> Networks -> Credentials"
      })
    else
      case gnmi_module().probe_capabilities(conn.assigns[:current_scope], params) do
        {:ok, report} ->
          json(conn, %{"data" => report})

        {:error, reason} when reason in [:missing_pool_id, :missing_endpoint] ->
          conn
          |> put_status(:bad_request)
          |> json(%{"error" => Atom.to_string(reason), "message" => error_message(reason)})

        {:error, :timeout} ->
          conn
          |> put_status(:gateway_timeout)
          |> json(%{"error" => "probe_timeout", "message" => "gNMI Capabilities probe timed out"})

        {:error, reason} when reason in [:unauthorized, :forbidden] ->
          {:error, reason}

        {:error, reason} ->
          conn
          |> put_status(:bad_gateway)
          |> json(%{"error" => "probe_failed", "message" => format_error(reason)})
      end
    end
  end

  defp has_raw_credentials?(params) when is_map(params) do
    Enum.any?(@forbidden_raw_fields, fn key ->
      case Map.get(params, key) do
        val when is_binary(val) -> String.trim(val) != ""
        nil -> false
        _ -> true
      end
    end)
  end

  defp has_raw_credentials?(_), do: false

  defp error_message(:missing_pool_id), do: "pool_id is required"
  defp error_message(:missing_endpoint), do: "endpoint is required (or pass a device_uid with an IP/assignment)"

  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp gnmi_module do
    Application.get_env(:serviceradar_web_ng, :gnmi_service, Gnmi)
  end
end
