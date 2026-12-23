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
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Security.Events

  require Ash.Query

  @impl Ash.Resource.Change
  def change(changeset, _opts, context) do
    actor_id = actor_id(context.actor)

    Ash.Changeset.after_action(changeset, fn changeset, user ->
      with {:ok, grants} <- revoke_all(user.id) do
        NotificationQueue.after_commit(fn ->
          Enum.each(grants, &record(&1, changeset.action.name, actor_id || user.id))
        end)

        {:ok, user}
      end
    end)
  end

  defp revoke_all(user_id) do
    McpOAuthGrant
    |> Ash.Query.filter(user_id == ^user_id and is_nil(revoked_at))
    |> Ash.bulk_update(:revoke, %{},
      actor: SystemActor.system(:revoke_oauth_grants),
      strategy: :atomic,
      return_records?: true,
      return_errors?: true
    )
    |> case do
      %Ash.BulkResult{status: :success, records: grants} -> {:ok, grants}
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  defp actor_id(%{id: id}) when not is_nil(id), do: to_string(id)
  defp actor_id(_actor), do: nil

  defp record(grant, action, actor_id) do
    Events.record(%{
      kind:
        if(grant.client_id == "serviceradar-mcp",
          do: :mcp_oauth_grant_revoked,
          else: :oauth_grant_revoked
        ),
      actor_id: to_string(actor_id),
      details: %{
        "user_id" => grant.user_id,
        "client_id" => grant.client_id,
        "grant_id" => grant.id,
        "reason" => to_string(action)
      }
    })
  end
end
