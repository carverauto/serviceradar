defmodule ServiceRadar.Repo.Migrations.CreateAnalyticsInventoryFences do
  @moduledoc """
  Tracks the highest committed `version_fence` per inventory finding key for
  `ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner`.

  Storing the fence in a dedicated primary-key-indexed control-plane table
  avoids scanning the multi-chunk `platform.ocsf_events` telemetry hypertable
  and keeps telemetry writes strictly on the JetStream -> telemetry-writer path.
  """

  use Ecto.Migration

  def up do
    create_if_not_exists table(:analytics_inventory_fences,
                           primary_key: false,
                           prefix: "platform"
                         ) do
      add :finding_id, :text, null: false, primary_key: true
      add :version_fence, :bigint, null: false
      add :last_event_id, :uuid, null: false
      add :last_status, :text
      add :last_log_name, :text
      add :last_observed_at, :utc_datetime_usec, null: false

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end
  end

  def down do
    drop_if_exists table(:analytics_inventory_fences, prefix: "platform")
  end
end
