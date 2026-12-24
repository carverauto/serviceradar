defmodule ServiceRadarWebNGWeb.PasswordLogin do
  @moduledoc """
  Checks a password for the sign-in forms and the OAuth password grant.

  The caller has taken the places of the attempt (see `SignInLimits`) and refused
  a locked account. A sign-in returns the places, and so does a check that failed
  before it could judge the password. A wrong password keeps them.

  A right password signs in only an account that `LoginPolicy` lets sign in with
  one. That refusal is a wrong password in every way a client can observe: the
  answer, the places and the count towards the lockout. Only the recorded failure
  and the log name the reason.

  The lockout does not apply to a known browser (see `KnownBrowser`), and its
  wrong passwords do not count towards it.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy
  alias ServiceRadarWebNGWeb.ClientIP
  alias ServiceRadarWebNGWeb.KnownBrowser
  alias ServiceRadarWebNGWeb.SignInLimits

  require Logger

  @actor SystemActor.system(:password_login)

  @spec verify(Plug.Conn.t(), String.t(), String.t(), String.t()) ::
          {:ok, User.t()} | {:error, :invalid_credentials | {:unavailable, term()}}
  def verify(conn, account, password, method) when is_binary(account) and is_binary(password) do
    failure = %{ip: ClientIP.get(conn), route: conn.request_path, method: method}

    case authenticate(conn, account, password) do
      {:ok, user} ->
        accept(conn, account, user, failure)

      {:error, %Ash.Error.Invalid{}} ->
        record_failure(conn, account, failure)
        {:error, :invalid_credentials}

      {:error, reason} ->
        SignInLimits.return_password(conn)
        {:error, {:unavailable, reason}}
    end
  end

  @doc """
  Whether the password that `verify/4` accepted for `verified` is still the account's.

  Ask it once the session or token exists: whatever a later password change ends
  then includes it.
  """
  @spec confirm(User.t()) :: :ok | {:error, :password_changed}
  def confirm(%User{id: id, hashed_password: verified}) do
    case User.get_by_id(id, actor: @actor) do
      {:ok, %User{hashed_password: ^verified, status: :active}} -> :ok
      _changed -> {:error, :password_changed}
    end
  end

  defp authenticate(conn, account, password) do
    # The database refuses a NUL with an error, which would use up nothing.
    account = String.replace(account, <<0>>, "\uFFFD")
    User.authenticate(account, password, actor: @actor)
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

  defp accept(conn, account, user, failure) do
    cond do
      # Failures at other addresses can lock the account while the password is checked.
      # The answer is that of a wrong password: any other would show it was right.
      not KnownBrowser.known?(conn) and not is_nil(Lockouts.active_lockout(account)) ->
        {:error, :invalid_credentials}

      LoginPolicy.decide(user) == :allow ->
        SignInLimits.accept_password(conn)
        {:ok, user}

      true ->
        Logger.info("Local login denied by policy (SSO-enforced) for #{user.email}")
        record_failure(conn, account, Map.put(failure, :reason, "local_login_denied"))
        {:error, :invalid_credentials}
    end
  end
end
