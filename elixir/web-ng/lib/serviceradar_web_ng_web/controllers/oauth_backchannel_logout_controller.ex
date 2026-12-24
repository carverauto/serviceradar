defmodule ServiceRadarWebNGWeb.OAuthBackchannelLogoutController do
  @moduledoc """
  OIDC back-channel logout for authorization grants.

  POST /oauth/backchannel-logout with `logout_token`. Grants bound to the same
  IdP session (`iss` + `sid`) are revoked immediately, for every client. The
  endpoint does not depend on the MCP feature flag: mobile sign-in does not, and
  a grant made while MCP was enabled must still end with its IdP session.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.Auth.OIDCClient
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.SignInLimits

  def create(conn, params), do: handle_logout(conn, params["logout_token"])

  defp handle_logout(conn, token) when is_binary(token) and token != "" do
    case verify_logout_token(token) do
      {:ok, %{"iss" => iss, "sid" => sid}} when is_binary(iss) and is_binary(sid) and sid != "" ->
        case Server.revoke_by_idp_sid(iss, sid) do
          :ok ->
            send_resp(conn, 200, "")

          # Not a 200: the provider must not record a logout that did not happen.
          {:error, reason} ->
            conn
            |> put_status(:service_unavailable)
            |> json(%{error: to_string(reason)})
        end

      {:ok, _} ->
        send_resp(conn, 200, "")

      {:error, _} ->
        bad_request(conn, "Invalid logout_token")
    end
  end

  defp handle_logout(conn, _), do: bad_request(conn, "Missing logout_token")

  # All logouts come from the identity provider's address, so only bad tokens
  # count for it and a valid one is never refused.
  defp bad_request(conn, description) do
    case RateLimit.take(conn, SignInLimits.bad_oauth_request(conn)) do
      {:ok, conn} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", error_description: description})

      {:error, retry_after} ->
        conn
        |> put_resp_header("retry-after", to_string(retry_after))
        |> put_status(:too_many_requests)
        |> json(%{error: "slow_down"})
    end
  end

  defp verify_logout_token(token) do
    case Application.get_env(:serviceradar_web_ng, :mcp_logout_token_verifier) do
      fun when is_function(fun, 1) -> fun.(token)
      _ -> OIDCClient.verify_logout_token(token)
    end
  end
end
