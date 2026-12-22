defmodule ServiceRadarWebNGWeb.Plugs.RumSessionSummaryAuth do
  @moduledoc """
  Authenticates bearer tokens issued exclusively for `POST /api/v1/rum/session-summary`.

  Accepts only Guardian tokens with `typ: "rum_session_summary"` and scope
  `rum.session_summary` bound to an active, unrevoked, unexpired `OAuthClient`
  whose `secret_version` and `web_property_id` match the token claims and whose
  bound `WebProperty` still exists.

  Browser sessions, API keys, user access tokens, and coarse OAuth tokens
  (`read`, `write`, `admin`, `mcp`) are rejected with 401.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Inventory.WebProperty
  alias ServiceRadarWebNG.Auth.Guardian

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- extract_bearer_token(conn),
         {:ok, claims} <- Guardian.verify_rum_session_summary_token(token),
         {:ok, client_id, web_property_id, secret_version} <- extract_bound_claims(claims),
         {:ok, client, web_property} <- load_active_binding(client_id, web_property_id, secret_version) do
      conn
      |> assign(:oauth_client_id, to_string(client.id))
      |> assign(:oauth_token_scope, OAuthClient.rum_session_summary_scope())
      |> assign(:rum_session_summary_client, client)
      |> assign(:rum_session_summary_web_property, web_property)
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(
          401,
          Jason.encode!(%{
            error: "unauthorized",
            message: "Invalid or revoked RUM session-summary credential"
          })
        )
        |> halt()
    end
  end

  @doc "Returns the non-empty bearer token from the `authorization` header."
  @spec extract_bearer_token(Plug.Conn.t()) :: {:ok, String.t()} | :error
  def extract_bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> non_empty_token(token)
      ["bearer " <> token] -> non_empty_token(token)
      _ -> :error
    end
  end

  defp non_empty_token(token) when is_binary(token) do
    case String.trim(token) do
      "" -> :error
      trimmed -> {:ok, trimmed}
    end
  end

  defp extract_bound_claims(claims) when is_map(claims) do
    rum_scope = OAuthClient.rum_session_summary_scope()

    with true <- claims["scope"] == rum_scope,
         true <- claims["scopes"] == [rum_scope],
         {:ok, client_id} <- cast_uuid(claims["client_id"]),
         {:ok, web_property_id} <- cast_uuid(claims["web_property_id"]),
         secret_version when is_integer(secret_version) and secret_version >= 1 <- claims["secret_version"] do
      {:ok, client_id, web_property_id, secret_version}
    else
      _ -> :error
    end
  end

  defp extract_bound_claims(_), do: :error

  defp load_active_binding(client_id, web_property_id, secret_version) do
    actor = SystemActor.system(:rum_session_summary_auth)
    rum_scope = OAuthClient.rum_session_summary_scope()

    with {:ok, %OAuthClient{} = client} <- OAuthClient.get_by_id(client_id, actor: actor),
         true <- client.enabled == true,
         true <- is_nil(client.revoked_at),
         true <- not_expired?(client.expires_at),
         true <- to_string(client.web_property_id) == web_property_id,
         true <- client.scopes == [rum_scope],
         true <- client.secret_version == secret_version,
         {:ok, %WebProperty{} = web_property} <- WebProperty.get_by_id(web_property_id, actor: actor) do
      {:ok, client, web_property}
    else
      _ -> :error
    end
  end

  defp not_expired?(nil), do: true

  defp not_expired?(%DateTime{} = expires_at) do
    DateTime.after?(expires_at, DateTime.utc_now())
  end

  defp not_expired?(_), do: false

  defp cast_uuid(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp cast_uuid(_), do: :error
end
