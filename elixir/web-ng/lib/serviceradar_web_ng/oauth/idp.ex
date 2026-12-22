defmodule ServiceRadarWebNG.OAuth.IdP do
  @moduledoc """
  The identity-provider side of the browser session a user authorizes from.

  The IdP refresh token of a web login may be single use, so it goes to one
  authorization only: `hand_over/1` moves it from the login to the pending
  request. A later authorization finds none and needs a new IdP login. Two
  requests that read the cookie at the same time both find it, so
  `ServiceRadarWebNG.OAuth.Grants.open/4` also claims it on the server, and only
  one grant gets it.
  """

  import Plug.Conn, only: [delete_session: 2, get_session: 2, put_session: 3]

  alias ServiceRadarWebNG.Accounts.Scope

  @login_key "oauth_login_idp_refresh"
  @request_key "oauth_request_idp_refresh"
  # Earlier releases left the login's token here after giving it to a grant.
  @legacy_key "mcp_idp_refresh"

  @doc "Stores the IdP refresh token of a new login, or forgets the last one."
  @spec put_login_token(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def put_login_token(conn, token) do
    conn = forget_tokens(conn)

    cond do
      not is_binary(token) or token == "" -> conn
      # This login was started by an authorization request that is waiting for it.
      get_session(conn, "mcp_oauth_request") -> put_session(conn, @request_key, token)
      true -> put_session(conn, @login_key, token)
    end
  end

  @doc "Gives the login's IdP refresh token, if it is still there, to the pending request."
  @spec hand_over(Plug.Conn.t()) :: Plug.Conn.t()
  def hand_over(conn) do
    token = get_session(conn, @login_key)
    conn = forget_tokens(conn)
    if token, do: put_session(conn, @request_key, token), else: conn
  end

  @doc "Forgets the pending request once its code has been issued."
  @spec close_request(Plug.Conn.t()) :: Plug.Conn.t()
  def close_request(conn), do: conn |> delete_session("mcp_oauth_request") |> delete_session(@request_key)

  defp forget_tokens(conn), do: Enum.reduce([@login_key, @request_key, @legacy_key], conn, &delete_session(&2, &1))

  @spec from_conn(Plug.Conn.t()) :: map()
  def from_conn(%Plug.Conn{} = conn) do
    from_claims(claims(conn.assigns[:current_scope]), get_session(conn, @request_key))
  end

  @spec from_session(map(), Scope.t() | nil) :: map()
  def from_session(session, scope) when is_map(session) do
    from_claims(claims(scope), session[@request_key])
  end

  defp claims(%Scope{identity_claims: claims}) when is_map(claims), do: claims
  defp claims(_scope), do: %{}

  defp from_claims(claims, refresh) do
    method = claims["service_radar_auth_method"] || claims[:service_radar_auth_method] || "password"

    %{
      auth_method: auth_method(method),
      idp_iss: blank_to_nil(claims["iss"] || claims[:iss]),
      idp_sid: blank_to_nil(claims["sid"] || claims[:sid]),
      idp_refresh_token: blank_to_nil(refresh)
    }
  end

  defp auth_method("oidc"), do: :oidc
  defp auth_method(:oidc), do: :oidc
  defp auth_method("password"), do: :password
  defp auth_method(:password), do: :password
  defp auth_method(_), do: nil

  defp blank_to_nil(value) when is_binary(value) and value != "", do: value
  defp blank_to_nil(_), do: nil
end
