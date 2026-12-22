defmodule ServiceRadarWebNGWeb.Plugs.DocsSearchAuth do
  @moduledoc """
  Authenticates bearer tokens issued exclusively for `POST /api/v1/docs/search`.

  Accepts only Guardian tokens with `typ: "docs_search"` and scope
  `docs.search` bound to an active, unrevoked, unexpired, unbound
  `OAuthClient` whose `secret_version` matches the token claims.

  Browser sessions, API keys, user access tokens, `rum.session_summary` tokens,
  and coarse OAuth tokens (`read`, `write`, `admin`, `mcp`) are rejected.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadarWebNG.Auth.Guardian

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- extract_bearer_token(conn),
         {:ok, claims} <- verify_token(token),
         {:ok, client_id, secret_version} <- extract_claims(claims),
         {:ok, client} <- load_active_client(client_id, secret_version) do
      conn
      |> assign(:oauth_client_id, to_string(client.id))
      |> assign(:oauth_token_scope, OAuthClient.docs_search_scope())
      |> assign(:docs_search_client, client)
    else
      {:error, :insufficient_scope} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(
          403,
          Jason.encode!(%{
            error: "insufficient_scope",
            message: "Token scope does not permit this API action"
          })
        )
        |> halt()

      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(
          401,
          Jason.encode!(%{
            error: "unauthorized",
            message: "Invalid or revoked docs-search credential"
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

  defp verify_token(token) do
    case Guardian.verify_docs_search_token(token) do
      {:ok, claims} -> {:ok, claims}
      _ -> {:error, :unauthorized}
    end
  end

  defp extract_claims(claims) when is_map(claims) do
    docs_scope = OAuthClient.docs_search_scope()

    if claims["scope"] != docs_scope or claims["scopes"] != [docs_scope] do
      {:error, :insufficient_scope}
    else
      with {:ok, client_id} <- cast_uuid(claims["client_id"]),
           secret_version when is_integer(secret_version) and secret_version >= 1 <-
             claims["secret_version"] do
        {:ok, client_id, secret_version}
      else
        _ -> {:error, :unauthorized}
      end
    end
  end

  defp extract_claims(_), do: {:error, :unauthorized}

  defp load_active_client(client_id, secret_version) do
    actor = SystemActor.system(:docs_search_auth)
    docs_scope = OAuthClient.docs_search_scope()

    with {:ok, %OAuthClient{} = client} <- OAuthClient.get_by_id(client_id, actor: actor),
         true <- client.enabled == true,
         true <- is_nil(client.revoked_at),
         true <- not_expired?(client.expires_at),
         true <- client.secret_version == secret_version do
      if is_nil(client.web_property_id) and client.scopes == [docs_scope] do
        {:ok, client}
      else
        {:error, :insufficient_scope}
      end
    else
      _ -> {:error, :unauthorized}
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
