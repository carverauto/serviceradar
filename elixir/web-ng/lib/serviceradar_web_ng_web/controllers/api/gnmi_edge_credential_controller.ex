defmodule ServiceRadarWebNGWeb.Api.GnmiEdgeCredentialController do
  @moduledoc """
  mTLS / component-authenticated HTTP fallback endpoint for `gnmi-collector`
  runtime credential grant redemption (`POST /api/edge/gnmi/credentials/redeem`).

  Requires an enrolled `gnmi-collector` client certificate verified against
  `ComponentCertificateAuthority` and delegates grant validation and audit
  logging to `ServiceRadar.Gnmi.CredentialRedeemer`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Edge.ComponentCertificateAuthority
  alias ServiceRadar.Gnmi.CredentialRedeemer

  def redeem(conn, params) do
    conn = put_private_headers(conn)

    with {:ok, component_id} <- required_param(params, "component_id"),
         :ok <- verify_component_mtls(conn, component_id),
         {:ok, response} <- redeemer_module().redeem(params) do
      json(conn, response)
    else
      {:error, reason}
      when reason in [
             :missing_mtls_certificate,
             :unauthorized_component,
             :component_blocked,
             :unknown_component,
             :unknown_certificate,
             :component_revoked,
             :certificate_revoked,
             :stale_generation,
             :certificate_not_valid
           ] ->
        conn
        |> put_status(:unauthorized)
        |> json(%{"ok" => false, "error" => format_error(reason)})

      {:error, reason}
      when reason in [:missing_required_fields, :invalid_endpoint] ->
        conn
        |> put_status(:bad_request)
        |> json(%{"ok" => false, "error" => format_error(reason)})

      {:error, reason} ->
        conn
        |> put_status(:forbidden)
        |> json(%{"ok" => false, "error" => format_error(reason)})
    end
  end

  defp verify_component_mtls(conn, component_id) do
    case peer_verifier() do
      fun when is_function(fun, 2) ->
        fun.(conn, component_id)

      _ ->
        default_verify_peer(conn, component_id)
    end
  end

  defp default_verify_peer(conn, component_id) do
    with %{ssl_cert: cert_der} when is_binary(cert_der) <- Plug.Conn.get_peer_data(conn),
         fingerprint = cert_der |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower),
         {:ok, snapshot} <- ComponentCertificateAuthority.snapshot(),
         :ok <- ComponentCertificateAuthority.authorize(snapshot, component_id, fingerprint) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :missing_mtls_certificate}
    end
  end

  defp put_private_headers(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
  end

  defp required_param(params, key) when is_map(params) do
    case Map.get(params, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: {:error, :missing_required_fields}, else: {:ok, trimmed}

      _ ->
        {:error, :missing_required_fields}
    end
  end

  defp required_param(_, _), do: {:error, :missing_required_fields}

  defp format_error({reason, detail}) when is_atom(reason), do: "#{reason}:#{detail}"
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(_), do: "redemption_failed"

  defp redeemer_module do
    Application.get_env(:serviceradar_web_ng, :gnmi_credential_redeemer, CredentialRedeemer)
  end

  defp peer_verifier do
    Application.get_env(:serviceradar_web_ng, :gnmi_edge_peer_verifier)
  end
end
