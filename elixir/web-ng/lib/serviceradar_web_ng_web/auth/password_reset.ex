defmodule ServiceRadarWebNGWeb.Auth.PasswordReset do
  @moduledoc """
  Sets a new password from the link in a reset e-mail.

  Setting it ends every session, app sign-in and token of the account, and with
  them every reset link sent before, so a link works once. The link is checked
  under the account's row lock: of two requests with the same link, the second
  finds it used.

  A reset signs nobody in. The person signs in with the new password on the
  normal form, which decides whether the account may.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy

  require Logger

  @actor SystemActor.system(:password_reset)

  @doc "Whether `user` may recover the password now. Settings that cannot be read permit nothing extra."
  @spec permitted?(User.t()) :: boolean()
  def permitted?(user), do: LoginPolicy.password_recovery_allowed?(user, settings())

  @doc """
  Sets `password` for the account the reset link's `token` names.

  An `Ash.Error.Invalid` means the password was not accepted and the link still
  works. Any other error means the link cannot be used.
  """
  @spec complete(String.t(), String.t()) :: {:ok, User.t()} | {:error, term()}
  def complete(token, password) do
    # Read before the transaction: a cache miss reads the database.
    settings = settings()

    with {:ok, %User{id: id}, _claims} <- Guardian.verify_token(token, token_type: "reset"),
         {:ok, user} <- NotificationQueue.transact(User, fn -> set_locked(id, token, password, settings) end) do
      # Also ends what was signed in while the transaction was committing.
      TokenRevocation.end_user_sessions(user.id, :password_reset)
      Logger.info("Password reset by e-mail link", user_id: user.id)
      {:ok, user}
    end
  end

  defp set_locked(id, token, password, settings) do
    with {:ok, %User{}} <- lock(id),
         {:ok, user, _claims} <- Guardian.verify_token(token, token_type: "reset"),
         true <- LoginPolicy.password_recovery_allowed?(user, settings),
         {:ok, user} <- User.admin_set_password(user, %{password: password}, actor: @actor) do
      user
    else
      {:error, _reason} = error -> error
      _missing_or_not_permitted -> {:error, :password_recovery_denied}
    end
  end

  defp lock(id) do
    User
    |> Ash.Query.for_read(:by_id, %{id: id}, actor: @actor)
    # Not the strongest lock: a token refresh holds its grant and only references the
    # account, and this transaction then waits for that grant.
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(actor: @actor)
  end

  defp settings do
    case LoginPolicy.read_settings() do
      {:ok, settings} -> settings
      {:error, _reason} -> nil
    end
  end
end
