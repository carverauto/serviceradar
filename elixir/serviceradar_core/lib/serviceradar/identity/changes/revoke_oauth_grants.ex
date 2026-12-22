defmodule ServiceRadar.Identity.Changes.RevokeOAuthGrants do
  @moduledoc """
  Ends every app and MCP sign-in of a user, in the transaction that changes the
  account.

  A refresh token outlives the web session by weeks, so a password change or a
  deactivation must end the grant behind it. A revoked grant also rejects its
  unexpired access tokens.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant

  require Ash.Query

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, user ->
      with :ok <- revoke_all(user.id), do: {:ok, user}
    end)
  end

  defp revoke_all(user_id) do
    McpOAuthGrant
    |> Ash.Query.filter(user_id == ^user_id and is_nil(revoked_at))
    |> Ash.bulk_update(:revoke, %{},
      actor: SystemActor.system(:revoke_oauth_grants),
      strategy: :atomic,
      return_errors?: true
    )
    |> case do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end
end
