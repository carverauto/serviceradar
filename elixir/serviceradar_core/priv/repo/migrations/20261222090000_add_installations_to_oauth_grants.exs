defmodule ServiceRadar.Repo.Migrations.AddInstallationsToOauthGrants do
  @moduledoc """
  Lets a client hold one active grant per app installation.

  Grants without an installation keep their one-per-user rule.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    alter table(:mcp_oauth_grants, prefix: @prefix) do
      add(:installation_id, :uuid)
      add(:device_name, :text)
      add(:last_used_at, :utc_datetime_usec)
      add(:idp_check_until, :utc_datetime_usec)
    end

    drop(
      index(:mcp_oauth_grants, [:user_id, :client_id],
        name: :mcp_oauth_grants_active_user_client_idx,
        prefix: @prefix
      )
    )

    create(
      unique_index(:mcp_oauth_grants, [:user_id, :client_id],
        name: :mcp_oauth_grants_active_user_client_idx,
        where: "revoked_at IS NULL AND installation_id IS NULL",
        prefix: @prefix
      )
    )

    create(
      unique_index(:mcp_oauth_grants, [:user_id, :client_id, :installation_id],
        name: :mcp_oauth_grants_active_installation_idx,
        where: "revoked_at IS NULL AND installation_id IS NOT NULL",
        prefix: @prefix
      )
    )

    # Revoking a grant reads all of its refresh tokens.
    create(
      index(:mcp_oauth_refresh_tokens, [:grant_id],
        name: :mcp_oauth_refresh_tokens_grant_idx,
        prefix: @prefix
      )
    )
  end

  def down do
    # The old code allows one active grant per user and client, so installation
    # grants cannot remain. Their codes and refresh tokens cascade.
    execute("DELETE FROM #{@prefix}.mcp_oauth_grants WHERE installation_id IS NOT NULL")

    drop(
      index(:mcp_oauth_refresh_tokens, [:grant_id],
        name: :mcp_oauth_refresh_tokens_grant_idx,
        prefix: @prefix
      )
    )

    drop(
      index(:mcp_oauth_grants, [:user_id, :client_id, :installation_id],
        name: :mcp_oauth_grants_active_installation_idx,
        prefix: @prefix
      )
    )

    drop(
      index(:mcp_oauth_grants, [:user_id, :client_id],
        name: :mcp_oauth_grants_active_user_client_idx,
        prefix: @prefix
      )
    )

    alter table(:mcp_oauth_grants, prefix: @prefix) do
      remove(:installation_id)
      remove(:device_name)
      remove(:last_used_at)
      remove(:idp_check_until)
    end

    create(
      unique_index(:mcp_oauth_grants, [:user_id, :client_id],
        name: :mcp_oauth_grants_active_user_client_idx,
        where: "revoked_at IS NULL",
        prefix: @prefix
      )
    )
  end
end
