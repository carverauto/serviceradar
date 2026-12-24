defmodule ServiceRadarWebNGWeb.SignInLimits do
  @moduledoc """
  Names the limits each sign-in request counts against.

  Several hundred people can share one address, so a limit is kept for the
  account, the login attempt or the device, and only failures count for the
  address. The numbers are the buckets of `ServiceRadar.Security.RateLimiter`.
  Account names, login states and codes are kept as digests. An IPv6 address
  counts as its /64 network, because one subscriber holds all of it.
  """

  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNGWeb.ClientIP
  alias ServiceRadarWebNGWeb.KnownBrowser
  alias ServiceRadarWebNGWeb.Plugs.RateLimit

  @type limits :: [{RateLimiter.bucket(), RateLimiter.subject_key()}]

  @doc """
  The limits of a password sign-in form.

  A known browser already holds one of its own places (see `KnownBrowser`) and
  counts nowhere else, so nobody else at its address can stop it.
  """
  @spec password_form(Plug.Conn.t()) :: limits()
  def password_form(conn) do
    if KnownBrowser.known?(conn), do: [], else: password(conn, form_account(conn))
  end

  @doc "The limits of a password sign-in as `account`, whether or not it exists."
  @spec password(Plug.Conn.t(), String.t()) :: limits()
  def password(conn, account) do
    address = address(conn)
    [auth_password_account: {address, Lockouts.account_digest(account)}, auth_password_address: address]
  end

  @doc "Counts nothing for a password that was right, and forgets the account's failures at this address."
  @spec accept_password(Plug.Conn.t()) :: :ok
  def accept_password(conn) do
    RateLimit.clear(conn, :auth_password_account)
    KnownBrowser.give_back(conn)
    RateLimit.give_back(conn, :auth_password_address)
  end

  @doc "Counts nothing for a password that nobody judged, because the check itself failed."
  @spec return_password(Plug.Conn.t()) :: :ok
  def return_password(conn) do
    RateLimit.give_back(conn, :auth_password_account)
    KnownBrowser.give_back(conn)
    RateLimit.give_back(conn, :auth_password_address)
  end

  @doc """
  The limits of a single sign-on callback.

  Each holds a place for a failure of its address before the identity provider is
  asked, because anybody can start login attempts without end. `accept_oidc/1`
  returns the place when somebody is signed in.
  """
  @spec oidc_callback(Plug.Conn.t()) :: limits()
  def oidc_callback(conn) do
    failure = {:auth_oidc_failure, address(conn)}
    state = Plug.Conn.get_session(conn, :oidc_state)

    if valid_state?(conn.params["state"], state),
      do: [{:auth_oidc_attempt, OAuth.sha256_hex(state)}, failure],
      else: [failure]
  end

  @doc "Whether a callback answers the login attempt this session started."
  @spec valid_state?(term(), term()) :: boolean()
  def valid_state?(state, expected) when is_binary(state) and is_binary(expected),
    do: Plug.Crypto.secure_compare(state, expected)

  def valid_state?(_state, _expected), do: false

  @spec accept_oidc(Plug.Conn.t()) :: :ok
  def accept_oidc(conn), do: RateLimit.give_back(conn, :auth_oidc_failure)

  @doc "The limits of `/oauth/authorize`."
  @spec authorize(Plug.Conn.t()) :: limits()
  def authorize(%{assigns: %{current_scope: %{user: %{id: id}}}} = conn), do: [oauth_authorize: {address(conn), id}]
  def authorize(conn), do: [oauth_authorize_anonymous: address(conn)]

  @doc """
  The limits of an OAuth request, from what its token or code was found to be.

  Only a request that names nothing known counts for the address, so a full
  address limit never refuses a device that is signed in. A failed read is not
  the caller's fault and counts nowhere.
  """
  @spec oauth(Plug.Conn.t(), RateLimiter.bucket(), {:ok, term()} | {:error, atom()}) :: limits()
  def oauth(_conn, bucket, {:ok, key}) when not is_nil(key), do: [{bucket, key}]
  def oauth(_conn, _bucket, {:error, :temporarily_unavailable}), do: []
  def oauth(conn, _bucket, _unknown), do: bad_oauth_request(conn)

  @doc "The limit of a request that names no token, code or logout this server knows."
  @spec bad_oauth_request(Plug.Conn.t()) :: limits()
  def bad_oauth_request(conn), do: [oauth_bad_request: address(conn)]

  @doc """
  The LiveView session of the sign-in pages: the socket carries neither the client
  address nor the cookie of a known browser.
  """
  @spec live_session(Plug.Conn.t()) :: map()
  def live_session(conn), do: %{"client_ip" => ClientIP.get(conn), "may_be_known" => KnownBrowser.cookie?(conn)}

  @doc "The key a client address counts under."
  @spec address_key(String.t()) :: String.t()
  def address_key(client_ip) do
    case :inet.parse_address(String.to_charlist(client_ip)) do
      {:ok, {a, b, c, d, _, _, _, _}} -> "#{:inet.ntoa({a, b, c, d, 0, 0, 0, 0})}/64"
      _ipv4_or_unknown -> client_ip
    end
  end

  defp form_account(%{params: %{"user" => %{"email" => email}}}) when is_binary(email), do: email
  defp form_account(_conn), do: ""

  defp address(conn), do: conn |> ClientIP.get() |> address_key()
end
