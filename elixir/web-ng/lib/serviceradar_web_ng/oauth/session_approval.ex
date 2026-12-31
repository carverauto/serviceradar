defmodule ServiceRadarWebNG.OAuth.SessionApproval do
  @moduledoc """
  Lets a browser session approve a sign-in elsewhere: of an app, an MCP client or
  the CLI.

  The approval is stored under the account's row lock, with the account as it is
  then. A new password and a deactivation take the same lock, so either they end
  the approval, or the approval sees them and is refused.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNG.OAuth.SignInRule

  @actor SystemActor.system(:oauth_session_approval)

  @doc """
  Runs `store` in a transaction over `resources` if the session `idp` describes
  (see `ServiceRadarWebNG.OAuth.IdP`) may approve for `user`.

  `store` gets the locked account. Its result is returned in `{:ok, _}`, except
  that `{:refused, reason}` becomes `{:error, reason}` and `{:error, _}` also rolls
  back. The session is refused with `:local_login_denied` when the account may not
  use the local method that opened the session, and with `:session_ended`
  when the user's sign-ins have been ended since. When that or the sign-in
  policy cannot be read, nothing is stored and the error is
  `:revocation_unavailable`.
  """
  @spec run(User.t(), map(), [Ash.Resource.t()], (User.t() -> term())) :: {:ok, term()} | {:error, term()}
  def run(%User{id: id}, idp, resources, store) when is_function(store, 1) do
    read_settings = SignInRule.prepare_settings(idp)

    approve = fn ->
      with {:ok, user} <- lock(id),
           :ok <- check_ended(user, idp),
           :ok <- check_rule(user, idp, read_settings.()) do
        store.(user)
      end
    end

    case NotificationQueue.transact([User | resources], approve) do
      {:ok, {:refused, reason}} -> {:error, reason}
      result -> result
    end
  catch
    {__MODULE__, :revocation_unavailable} -> {:error, :revocation_unavailable}
  end

  # Shared, so that approvals of one user do not wait for each other.
  defp lock(id) do
    User
    |> Ash.Query.for_read(:by_id, %{id: id}, actor: @actor)
    |> Ash.Query.lock("FOR SHARE")
    |> Ash.read_one(actor: @actor)
    |> case do
      {:ok, %User{status: :active} = user} -> {:ok, user}
      {:ok, _missing_or_inactive} -> {:refused, :session_ended}
      {:error, _} = error -> error
    end
  end

  defp check_ended(user, idp) do
    case TokenRevocation.check_user_revoked(user.id, idp[:session_issued_at]) do
      :ok -> :ok
      {:error, :user_revoked} -> {:refused, :session_ended}
      {:error, :revocation_unavailable} -> throw({__MODULE__, :revocation_unavailable})
    end
  end

  defp check_rule(user, idp, settings) do
    case SignInRule.session(idp, user, settings) do
      :allow -> :ok
      :deny -> {:refused, :local_login_denied}
      :undecided -> throw({__MODULE__, :revocation_unavailable})
    end
  end
end
