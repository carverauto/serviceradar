defmodule ServiceRadar.Repo.Migrations.SharePrivateDashboardsWithGrants do
  @moduledoc """
  Sets every private authored dashboard that has an access grant to shared.

  Grants used to apply to private dashboards. They no longer do, so without this
  the people and groups already granted access would lose it. A shared dashboard
  gives the same grants the same read and edit access. Private dashboards without
  grants are left private.

  Each converted dashboard gets a history row in the shape AshPaperTrail writes
  for an update. `updated_at` is unchanged: nobody edited the dashboard, and the
  library sorts by it.

  `down/0` is a no-op. A converted dashboard cannot be told apart from one its
  owner shared, and making an owner's shared dashboard private would remove
  access. The history rows also stay.
  """

  use Ecto.Migration

  def up do
    # serviceradar:allow-startup-maintenance - one UPDATE of user-authored
    # dashboards, a small configuration table, limited to private rows with a
    # grant, plus one history row for each. It touches no telemetry table, and a
    # second run changes nothing.
    execute(share_sql())
  end

  def down, do: :ok

  @doc false
  def share_sql do
    """
    WITH shared AS (
      UPDATE platform.authored_dashboards AS dashboard
      SET visibility = 'shared'
      WHERE dashboard.visibility = 'private'
        AND EXISTS (
          SELECT 1
          FROM platform.dashboard_access_grants AS access_grant
          WHERE access_grant.dashboard_id = dashboard.id
        )
      RETURNING dashboard.id
    ),
    migration_actor AS (
      SELECT jsonb_build_object(
        'id', 'system:private_dashboard_migration',
        'email', 'private_dashboard_migration@system.serviceradar',
        'role', 'system'
      ) AS actor
    )
    INSERT INTO platform.authored_dashboard_versions (
      version_action_type, version_action_name, version_action_inputs,
      version_source_id, changes, actor, actor_id
    )
    SELECT
      'update',
      'update',
      jsonb_build_object('actor', migration_actor.actor, 'actor_id', migration_actor.actor ->> 'id'),
      shared.id,
      jsonb_build_object('visibility', 'shared'),
      migration_actor.actor,
      migration_actor.actor ->> 'id'
    FROM shared
    CROSS JOIN migration_actor
    """
  end
end
