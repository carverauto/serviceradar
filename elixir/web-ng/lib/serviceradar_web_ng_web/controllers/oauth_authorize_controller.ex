defmodule ServiceRadarWebNGWeb.OAuthAuthorizeController do
  @moduledoc """
  GET /oauth/authorize -- authorization-code + PKCE entry point for the
  first-party clients in `ServiceRadarWebNG.OAuth.Client`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.OAuth.AuthorizationRequest
  alias ServiceRadarWebNG.OAuth.Grants
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNG.OAuth.RedirectURI
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.Auth.OIDCStrategy
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.SignInLimits

  def new(conn, params) do
    case RateLimit.take(conn, SignInLimits.authorize(conn)) do
      {:error, retry_after} ->
        conn
        |> put_resp_header("retry-after", to_string(retry_after))
        |> put_status(:too_many_requests)
        |> json(%{error: "slow_down", error_description: "Too many authorize requests"})

      {:ok, conn} ->
        authorize(conn, params)
    end
  end

  defp authorize(conn, params) do
    case AuthorizationRequest.validate(params) do
      {:ok, client, request} ->
        conn =
          conn
          |> put_session("mcp_oauth_request", request)
          |> put_login_hint(AuthorizationRequest.sanitize_login_hint(params["login_hint"]))

        user = conn.assigns[:current_scope] && conn.assigns.current_scope.user

        cond do
          is_nil(user) ->
            log_in_then_consent(conn, ~p"/users/log-in")

          not Server.permitted?(user, client) ->
            deny(conn, request)

          true ->
            conn |> IdP.hand_over() |> continue(user, client, request)
        end

      {:error, :client_disabled} ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "not_found"})

      {:error, :redirect, uri, error, description} ->
        redirect(conn, external: error_redirect(uri, params["state"], error, description))

      {:error, :invalid_request, description} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", error_description: description})
    end
  end

  defp continue(conn, user, client, request) do
    cond do
      not has_idp_token?(conn) and IdP.token_taken?(conn) and OIDCStrategy.enabled?() ->
        log_in_then_consent(conn, ~p"/auth/oidc")

      Grants.may_skip_consent?(user, client, request) ->
        skip_consent(conn, user, request)

      true ->
        redirect(conn, to: ~p"/oauth/consent")
    end
  end

  # An earlier authorization from this SSO login took its IdP refresh token. A new
  # IdP login, silent while the IdP session lives, supplies one of its own. It
  # returns to consent and not here, so an IdP that issues none cannot loop.
  defp has_idp_token?(conn), do: is_binary(IdP.from_conn(conn).idp_refresh_token)

  defp log_in_then_consent(conn, path) do
    conn
    |> put_session(:user_return_to, "/oauth/consent")
    |> redirect(to: path)
  end

  defp deny(conn, request) do
    redirect(conn,
      external:
        error_redirect(
          request["redirect_uri"],
          request["state"],
          "access_denied",
          "This client is not permitted for this account"
        )
    )
  end

  defp skip_consent(conn, user, request) do
    case Server.complete_authorization(user, request, IdP.from_conn(conn), consent: :remembered) do
      {:ok, _grant, url} ->
        conn |> IdP.close_request() |> redirect(external: url)

      _ ->
        redirect(conn, to: ~p"/oauth/consent")
    end
  end

  defp put_login_hint(conn, hint) when is_binary(hint), do: put_session(conn, "oauth_login_hint", hint)
  defp put_login_hint(conn, _hint), do: delete_session(conn, "oauth_login_hint")

  defp error_redirect(uri, state, error, description) do
    RedirectURI.append_query(uri, %{
      "error" => error,
      "error_description" => description,
      "state" => if(is_binary(state), do: state)
    })
  end
end
