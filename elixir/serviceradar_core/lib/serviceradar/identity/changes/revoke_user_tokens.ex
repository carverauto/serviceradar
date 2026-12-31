defmodule ServiceRadar.Identity.Changes.RevokeUserTokens do
  @moduledoc """
  Ends every web session and bearer token of a user, in the transaction that
  changes the account.

  Whoever sets a password gets this with it. Open LiveViews keep their socket
  until the caller also broadcasts the disconnect, which only the web
  application can.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Passkeys
  alias ServiceRadar.Identity.RevokedToken

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, user ->
      actor = SystemActor.system(:revoke_user_tokens)

      with :ok <- Passkeys.clear(user.id, actor: actor),
           {:ok, _marker} <-
             RevokedToken.revoke_user(user.id, to_string(changeset.action.name), actor: actor) do
        {:ok, user}
      end
    end)
  end
end
