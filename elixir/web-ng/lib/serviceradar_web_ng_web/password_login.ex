defmodule ServiceRadarWebNGWeb.PasswordLogin do
  @moduledoc """
  Checks a password for the sign-in forms and the OAuth password grant.

  The caller has taken the places of the attempt (see `SignInLimits`) and refused
  a locked account. A right password returns the places, and so does a check that
  failed before it could judge the password. A wrong password keeps them.

  The lockout does not apply to a known browser (see `KnownBrowser`), and its
  wrong passwords do not count towards it.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadarWebNGWeb.ClientIP
  alias ServiceRadarWebNGWeb.KnownBrowser
  alias ServiceRadarWebNGWeb.SignInLimits

  @spec verify(Plug.Conn.t(), String.t(), String.t(), String.t()) ::
          {:ok, User.t()} | {:error, :invalid_credentials | {:unavailable, term()}}
  def verify(conn, account, password, method) when is_binary(account) and is_binary(password) do
    case authenticate(conn, account, password) do
      {:ok, user} ->
        accept(conn, account, user)

      {:error, %Ash.Error.Invalid{}} ->
        record_failure(conn, account, %{ip: ClientIP.get(conn), route: conn.request_path, method: method})
        {:error, :invalid_credentials}

      {:error, reason} ->
        SignInLimits.return_password(conn)
        {:error, {:unavailable, reason}}
    end
  end

  defp authenticate(conn, account, password) do
    # The database refuses a NUL with an error, which would use up nothing.
    account = String.replace(account, <<0>>, "\uFFFD")
    User.authenticate(account, password, actor: SystemActor.system(:password_login))
  catch
    kind, reason ->
      SignInLimits.return_password(conn)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp record_failure(conn, account, metadata) do
    if KnownBrowser.known?(conn),
      do: Lockouts.record_known_browser_failure(account, metadata),
      else: Lockouts.record_failed_login(account, metadata)
  end

  # Failures at other addresses can lock the account while the password is checked.
  # The answer is that of a wrong password: any other would show it was right.
  defp accept(conn, account, user) do
    if KnownBrowser.known?(conn) or is_nil(Lockouts.active_lockout(account)) do
      SignInLimits.accept_password(conn)
      {:ok, user}
    else
      {:error, :invalid_credentials}
    end
  end
end
