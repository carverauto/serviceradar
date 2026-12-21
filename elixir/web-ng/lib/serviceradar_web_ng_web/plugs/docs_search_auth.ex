defmodule ServiceRadarWebNGWeb.Plugs.DocsSearchAuth do
  @moduledoc """
  Authenticates bearer tokens issued exclusively for `POST /api/v1/docs/search`.

  Accepts only Guardian tokens with `typ: "docs_search"` and scope `docs.search`
  whose `OAuthClient` is enabled, unrevoked, unexpired, still holds only
  `docs.search`, and whose `secret_version` matches the token.

  Browser sessions, API keys, user access tokens, RUM session-summary tokens and
  coarse OAuth tokens (`read`, `write`, `admin`, `mcp`) are rejected with 401.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.Plugs.RumSessionSummaryAuth

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- RumSessionSummaryAuth.extract_bearer_token(conn),
         {:ok, claims} <- Guardian.verify_docs_search_token(token),
         {:ok, client_id, secret_version} <- extract_claims(claims),
         {:ok, client} <- load_active_client(client_id, secret_version) do
      conn
      |> assign(:oauth_client_id, to_string(client.id))
      |> assign(:oauth_token_scope, OAuthClient.docs_search_scope())
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(
          401,
          Jason.encode!(%{error: "unauthorized", message: "Invalid or revoked docs search credential"})
        )
        |> halt()
    end
  end

  defp extract_claims(claims) when is_map(claims) do
    scope = OAuthClient.docs_search_scope()

    with true <- claims["scope"] == scope,
         true <- claims["scopes"] == [scope],
         {:ok, client_id} <- cast_uuid(claims["client_id"]),
         secret_version when is_integer(secret_version) and secret_version >= 1 <- claims["secret_version"] do
      {:ok, client_id, secret_version}
    else
      _ -> :error
    end
  end

  defp extract_claims(_), do: :error

  defp load_active_client(client_id, secret_version) do
    actor = SystemActor.system(:docs_search_auth)

    with {:ok, %OAuthClient{} = client} <- OAuthClient.get_by_id(client_id, actor: actor),
         true <- client.enabled == true,
         true <- is_nil(client.revoked_at),
         true <- is_nil(client.web_property_id),
         true <- not_expired?(client.expires_at),
         true <- client.scopes == [OAuthClient.docs_search_scope()],
         true <- client.secret_version == secret_version do
      {:ok, client}
    else
      _ -> :error
    end
  end

  defp not_expired?(nil), do: true
  defp not_expired?(%DateTime{} = expires_at), do: DateTime.after?(expires_at, DateTime.utc_now())
  defp not_expired?(_), do: false

  defp cast_uuid(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp cast_uuid(_), do: :error
end
