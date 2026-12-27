defmodule ServiceRadarWebNGWeb.Plugs.RequireInteractiveUserSession do
  @moduledoc """
  Requires an interactive user session (`typ: "access"` browser session or
  interactive access token) and explicitly rejects OAuth client-credential /
  machine API tokens (`typ: "api"`), Ash API tokens, and static API keys.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    cond do
      api_credential_present?(conn) ->
        reject(
          conn,
          403,
          "forbidden",
          "Interactive user session required; API tokens and static API keys are not permitted"
        )

      active_user?(conn) ->
        conn

      true ->
        reject(conn, 401, "authentication_required", "Interactive user session required")
    end
  end

  defp api_credential_present?(conn) do
    Map.has_key?(conn.assigns, :oauth_token_scope) or
      not is_nil(conn.assigns[:oauth_grant_id]) or
      not is_nil(conn.assigns[:oauth_client_id]) or
      conn.assigns[:api_key_auth] == true or
      not is_nil(conn.assigns[:api_token]) or
      not is_nil(conn.assigns[:api_token_scope]) or
      get_req_header(conn, "x-api-key") != []
  end

  defp active_user?(%{assigns: %{current_scope: %Scope{user: %{id: id} = user}}}) when is_binary(id) and id != "" do
    Map.get(user, :status, :active) == :active
  end

  defp active_user?(_conn), do: false

  defp reject(conn, status, error, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: error, message: message}))
    |> halt()
  end
end
