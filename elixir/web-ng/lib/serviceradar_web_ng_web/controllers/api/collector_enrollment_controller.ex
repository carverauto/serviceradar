defmodule ServiceRadarWebNGWeb.Api.CollectorEnrollmentController do
  @moduledoc """
  Unauthenticated HTTP/JSON API for workload-attested collector enrollment and
  mTLS certificate renewal.

  Authentication is provided by Kubernetes `TokenReview` JWTs, scoped bootstrap
  tokens, or verified TLS peer client certificates rather than browser cookies.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Edge.CollectorAttestation

  require Logger

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @forbidden_errors [
    :collector_revoked,
    :instance_revoked,
    :unauthorized_service_account,
    :unauthorized_token
  ]

  @unauthorized_errors [
    :unauthenticated,
    :invalid_token,
    :token_expired
  ]

  @unavailable_errors [
    :policy_unavailable,
    :token_review_unavailable,
    :ca_not_available
  ]

  @bad_request_errors [
    :invalid_csr,
    :invalid_csr_signature,
    :private_key,
    :weak_public_key,
    :unsupported_collector_type,
    :missing_required_fields,
    :invalid_instance_id,
    :invalid_workload_name,
    :unsupported_attestation_mode,
    :unsupported_public_key,
    :invalid_fingerprint,
    :invalid_request
  ]

  @renew_forbidden_errors @forbidden_errors ++ [:certificate_revoked, :stale_generation]
  @renew_unauthorized_errors @unauthorized_errors ++ [:unknown_certificate, :certificate_expired]
  @renew_not_found_errors [:unknown_component, :collector_not_found, :instance_not_found]

  @doc """
  POST /api/collectors/enroll/attested

  Enrolls one collector instance using a Kubernetes projected ServiceAccount
  token or a scoped Docker Compose bootstrap token plus a locally generated CSR.
  """
  def enroll_attested(conn, params) do
    case attestation_module().enroll_attested(params, attestation_opts()) do
      {:ok, result} ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> put_status(:created)
        |> json(%{
          collector_id: result.collector_id,
          component_id: result.component_id,
          instance_id: result.instance_id,
          generation: result.generation,
          certificate_pem: result.certificate_pem,
          ca_chain_pem: result.ca_chain_pem,
          expires_at: result.expires_at
        })

      {:error, reason} ->
        handle_enroll_error(conn, reason)
    end
  end

  @doc """
  POST /api/collectors/renew

  Renews an active collector instance certificate authenticated by the verified
  TLS peer client certificate presented on the socket.
  """
  def renew(conn, params) do
    case extract_peer_cert_fingerprint(conn) do
      {:ok, fingerprint} ->
        case attestation_module().renew_instance(params, fingerprint, attestation_opts()) do
          {:ok, result} ->
            conn
            |> put_resp_header("cache-control", "private, no-store")
            |> json(%{
              certificate_pem: result.certificate_pem,
              ca_chain_pem: result.ca_chain_pem,
              expires_at: result.expires_at,
              generation: result.generation
            })

          {:error, reason} ->
            handle_renew_error(conn, reason)
        end

      :missing ->
        conn
        |> put_status(:unauthorized)
        |> json(%{"error" => "client_certificate_required"})
    end
  end

  defp extract_peer_cert_fingerprint(conn) do
    peer_data = Plug.Conn.get_peer_data(conn)

    case Map.get(peer_data, :ssl_cert) do
      der when is_binary(der) and byte_size(der) > 0 ->
        {:ok, sha256_hex(der)}

      _ ->
        extract_private_test_peer_cert(conn)
    end
  end

  # `conn.private` cannot be populated by HTTP headers or external clients; it
  # only supports Plug ConnCase tests where no TLS socket is attached.
  defp extract_private_test_peer_cert(conn) do
    case conn.private[:peer_ssl_cert] do
      der when is_binary(der) and byte_size(der) > 0 ->
        {:ok, sha256_hex(der)}

      _ ->
        case conn.private[:peer_ssl_cert_fingerprint] do
          fp when is_binary(fp) ->
            normalized = fp |> String.trim() |> String.downcase()

            if Regex.match?(~r/\A[0-9a-f]{64}\z/, normalized) do
              {:ok, normalized}
            else
              :missing
            end

          _ ->
            :missing
        end
    end
  end

  defp handle_enroll_error(conn, reason) when reason in @forbidden_errors, do: error_json(conn, :forbidden, reason)

  defp handle_enroll_error(conn, reason) when reason in @unauthorized_errors, do: error_json(conn, :unauthorized, reason)

  defp handle_enroll_error(conn, reason) when reason in @unavailable_errors,
    do: error_json(conn, :service_unavailable, reason)

  defp handle_enroll_error(conn, reason) when reason in @bad_request_errors, do: error_json(conn, :bad_request, reason)

  defp handle_enroll_error(conn, :stale_generation), do: error_json(conn, :conflict, :stale_generation)

  defp handle_enroll_error(conn, reason) do
    Logger.error("Attested collector enrollment failed", reason: safe_reason(reason))
    conn |> put_status(:internal_server_error) |> json(%{"error" => "enrollment_failed"})
  end

  defp handle_renew_error(conn, reason) when reason in @renew_forbidden_errors, do: error_json(conn, :forbidden, reason)

  defp handle_renew_error(conn, reason) when reason in @renew_unauthorized_errors,
    do: error_json(conn, :unauthorized, reason)

  defp handle_renew_error(conn, reason) when reason in @unavailable_errors,
    do: error_json(conn, :service_unavailable, reason)

  defp handle_renew_error(conn, reason) when reason in @bad_request_errors, do: error_json(conn, :bad_request, reason)

  defp handle_renew_error(conn, reason) when reason in @renew_not_found_errors, do: error_json(conn, :not_found, reason)

  defp handle_renew_error(conn, reason) do
    Logger.error("Collector certificate renewal failed", reason: safe_reason(reason))
    conn |> put_status(:internal_server_error) |> json(%{"error" => "renewal_failed"})
  end

  defp error_json(conn, status, reason) when is_atom(reason) do
    conn |> put_status(status) |> json(%{"error" => Atom.to_string(reason)})
  end

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(%{__struct__: mod}), do: inspect(mod)
  defp safe_reason(_), do: "unexpected_error"

  defp sha256_hex(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)

  defp attestation_module do
    Application.get_env(:serviceradar_web_ng, :collector_attestation_module, CollectorAttestation)
  end

  defp attestation_opts do
    Application.get_env(:serviceradar_web_ng, :collector_attestation_opts, [])
  end
end
