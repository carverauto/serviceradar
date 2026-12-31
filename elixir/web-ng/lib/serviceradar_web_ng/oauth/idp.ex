defmodule ServiceRadarWebNG.OAuth.IdP do
  @moduledoc """
  The identity-provider side of the browser session a user authorizes from.

  The IdP refresh token of a web login may be single use, so it goes to one
  authorization only: `hand_over/1` moves it from the login to the pending
  request. A later authorization from that login finds it taken and needs a new
  IdP login; a login whose provider issued none goes straight on. Two
  requests that read the cookie at the same time both find it, so
  `ServiceRadarWebNG.OAuth.Grants.open/4` also claims it on the server, and only
  one grant gets it.
  """

  import Plug.Conn, only: [delete_session: 2, get_session: 2, put_session: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian

  @login_key "oauth_login_idp_refresh"
  @request_key "oauth_request_idp_refresh"
  # Set once the login's token has gone to a request, until the next login.
  @taken_key "oauth_login_idp_refresh_taken"
  # Earlier releases left the login's token here, and may have given it to a grant.
  @legacy_key "mcp_idp_refresh"

  @doc "Stores the IdP refresh token of a new login, or forgets the last one."
  @spec put_login_token(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def put_login_token(conn, token) do
    conn = conn |> forget_tokens() |> delete_session(@taken_key)

    cond do
      not is_binary(token) or token == "" -> conn
      # This login was started by an authorization request that is waiting for it.
      get_session(conn, "mcp_oauth_request") -> give(conn, token)
      true -> put_session(conn, @login_key, token)
    end
  end

  @doc "Gives the login's IdP refresh token, if it is still there, to the pending request."
  @spec hand_over(Plug.Conn.t()) :: Plug.Conn.t()
  def hand_over(conn) do
    token = get_session(conn, @login_key)
    conn = if get_session(conn, @legacy_key), do: put_session(conn, @taken_key, true), else: conn
    conn = forget_tokens(conn)
    if token, do: give(conn, token), else: conn
  end

  @doc """
  Whether this login had an IdP refresh token that an authorization has taken.

  A request that was abandoned keeps it taken: its grant may hold the token.
  """
  @spec token_taken?(Plug.Conn.t()) :: boolean()
  def token_taken?(conn), do: get_session(conn, @taken_key) == true

  defp give(conn, token), do: conn |> put_session(@request_key, token) |> put_session(@taken_key, true)

  @doc "Forgets the pending request once its code has been issued."
  @spec close_request(Plug.Conn.t()) :: Plug.Conn.t()
  def close_request(conn) do
    conn
    |> delete_session("mcp_oauth_request")
    |> delete_session(@request_key)
    |> delete_session("oauth_login_hint")
  end

  defp forget_tokens(conn), do: Enum.reduce([@login_key, @request_key, @legacy_key], conn, &delete_session(&2, &1))

  @doc """
  How the browser session was signed in, by whom, and when its token was issued.

  `:session_issued_at` lets an approval be refused once the user's sign-ins have
  been ended (see `ServiceRadarWebNG.OAuth.SessionApproval`).
  """
  @spec from_conn(Plug.Conn.t()) :: map()
  def from_conn(%Plug.Conn{} = conn) do
    from_claims(claims(conn.assigns[:current_scope]), get_session(conn, @request_key), get_session(conn, "user_token"))
  end

  @spec from_session(map(), Scope.t() | nil) :: map()
  def from_session(session, scope) when is_map(session) do
    from_claims(claims(scope), session[@request_key], session["user_token"])
  end

  @doc "How the session that holds these identity claims was signed in."
  @spec auth_method(map()) :: :password | :passkey | :oidc | :gateway | nil
  def auth_method(claims) when is_map(claims) do
    case claims["service_radar_auth_method"] || claims[:service_radar_auth_method] do
      # GatewayAuth marks the sessions it establishes. One it established before it
      # did has identity claims but no marker; a password session stores no claims.
      nil when map_size(claims) > 0 -> :gateway
      nil -> :password
      method when method in ["oidc", :oidc] -> :oidc
      method when method in ["passkey", :passkey] -> :passkey
      method when method in ["password", :password] -> :password
      method when method in ["gateway", :gateway] -> :gateway
      _unknown -> nil
    end
  end

  defp claims(%Scope{identity_claims: claims}) when is_map(claims), do: claims
  defp claims(_scope), do: %{}

  defp from_claims(claims, refresh, token) do
    %{
      auth_method: auth_method(claims),
      idp_iss: blank_to_nil(claims["iss"] || claims[:iss]),
      idp_sid: blank_to_nil(claims["sid"] || claims[:sid]),
      idp_refresh_token: blank_to_nil(refresh),
      session_issued_at: issued_at(token)
    }
  end

  defp issued_at(token) when is_binary(token) and token != "" do
    case Guardian.peek(token) do
      %{claims: %{"iat" => issued_at}} -> issued_at
      _no_claims -> nil
    end
  end

  defp issued_at(_token), do: nil

  defp blank_to_nil(value) when is_binary(value) and value != "", do: value
  defp blank_to_nil(_), do: nil
end
