defmodule ServiceRadarWebNGWeb.KnownBrowser do
  @moduledoc """
  Recognises a browser in which somebody has signed in to an account with its
  password, or set that password from a reset link, so that a lockout caused by
  others does not stop that person.

  `remember/2` gives such a browser an encrypted cookie. As a plug, before the
  limits of the web sign-in forms, this module takes one of the browser's own
  places for wrong passwords (`:auth_known_browser`). A request that holds one
  passes the account's lockout, the limit for account and address and the limit
  its whole address shares. Its wrong password counts for none of them.

  A browser without a cookie, with one that is damaged, too old, for another
  account or from before the last password change, or with no place left is
  unknown and gets no other treatment. Deleting the cookie therefore gains nothing.
  So is one that sends no password: nobody judges it, so its answer must not show
  whether the cookie still holds.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNGWeb.Plugs.RateLimit

  @cookie "_serviceradar_web_ng_known_browser"
  @bucket :auth_known_browser
  @max_age_seconds 90 * 24 * 60 * 60
  @max_accounts 5

  @cookie_options [
    encrypt: true,
    max_age: @max_age_seconds,
    # Both sign-in forms post below this path.
    path: "/auth",
    http_only: true,
    same_site: "Lax",
    secure: Application.compile_env(:serviceradar_web_ng, [:session, :secure], false)
  ]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{params: %{"user" => %{"email" => account, "password" => password}}} = conn, _opts)
      when is_binary(account) and is_binary(password) do
    with id when is_binary(id) <- browser_id(conn, account),
         {:ok, places} <- RateLimiter.take([{@bucket, id}]) do
      RateLimit.hold(conn, places)
    else
      _unknown_or_no_place_left -> conn
    end
  end

  def call(conn, _opts), do: conn

  @doc "Whether this request comes from a known browser of its account that has a place left."
  @spec known?(Plug.Conn.t()) :: boolean()
  def known?(conn), do: RateLimit.holds?(conn, @bucket)

  @doc """
  Whether the request carries a cookie of this name, readable or not.

  `/auth/local` asks this before anybody names an account. It must not look
  inside: its page would then show whether the cookie still holds.
  """
  @spec cookie?(Plug.Conn.t()) :: boolean()
  def cookie?(conn), do: is_map_key(fetch_cookies(conn).cookies, @cookie)

  @doc "Returns the place of a request whose password was right or was not judged."
  @spec give_back(Plug.Conn.t()) :: :ok
  def give_back(conn), do: RateLimit.give_back(conn, @bucket)

  @doc """
  Gives the browser its cookie for `user`, who has just signed in with the password
  on a web form or set it from a reset link.
  """
  @spec remember(Plug.Conn.t(), User.t()) :: Plug.Conn.t()
  def remember(conn, %User{} = user) do
    account = Lockouts.account_digest(to_string(user.email))
    mark = password_mark(user.hashed_password)
    entries = entries(conn)

    # The same browser keeps its id, so signing in does not refill its places.
    id =
      case List.keyfind(entries, account, 0) do
        {_account, id, ^mark, _signed_in_at} -> id
        _new_or_other_password -> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      end

    entry = {account, id, mark, System.system_time(:second)}
    newest = Enum.take([entry | List.keydelete(entries, account, 0)], @max_accounts)

    put_resp_cookie(conn, @cookie, newest, @cookie_options)
  end

  # Reads the account only for a cookie that names it, so neither the answer nor
  # its time shows a stranger which accounts exist.
  defp browser_id(conn, account) do
    with {_account, id, mark, _signed_in_at} <-
           List.keyfind(entries(conn), Lockouts.account_digest(account), 0),
         {:ok, %User{hashed_password: hash}} when is_binary(hash) <-
           User.get_by_email(account, actor: SystemActor.system(:known_browser)),
         true <- Plug.Crypto.secure_compare(mark, password_mark(hash)) do
      id
    else
      _unknown -> nil
    end
  end

  # One entry per account, newest first. Signing in to one account renews the
  # cookie for all, so each entry has its own age.
  defp entries(conn) do
    oldest = System.system_time(:second) - @max_age_seconds

    case fetch_cookies(conn, encrypted: [@cookie]).cookies do
      %{@cookie => entries} when is_list(entries) ->
        for {account, id, mark, signed_in_at} = entry <- entries,
            is_binary(account) and is_binary(id) and is_binary(mark),
            is_integer(signed_in_at) and signed_in_at > oldest,
            do: entry

      _none ->
        []
    end
  end

  # Every stored password has a random salt, so setting any password, even the
  # same one again, changes the mark.
  defp password_mark(hashed_password), do: :crypto.hash(:sha256, hashed_password)
end
