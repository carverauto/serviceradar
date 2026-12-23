defmodule ServiceRadar.Repo.Migrations.AddCameraLiveBudget do
  @moduledoc """
  Per-viewer live camera budget (OpenSpec `add-camera-walls-and-dashboard-catalog`,
  design D6).

    * `camera_live_budget_settings` holds the one deployment-wide limit. No row
      means the default of 16.
    * `camera_live_claims` records which user holds which relay session. Relay
      sessions are shared between viewers and keep only their first requester,
      so they cannot say how many a user is watching. Claims expire on their own
      and go with their relay session.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    create table(:camera_live_budget_settings, primary_key: false, prefix: @prefix) do
      add(:key, :text, null: false, primary_key: true, default: "default")
      add(:per_viewer_live_limit, :bigint, null: false, default: 16)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create(
      constraint(:camera_live_budget_settings, :camera_live_budget_limit_valid,
        check: "per_viewer_live_limit BETWEEN 1 AND 256",
        prefix: @prefix
      )
    )

    create table(:camera_live_claims, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, null: false, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:viewer_id, :text, null: false)

      add(
        :relay_session_id,
        references(:camera_relay_sessions,
          type: :uuid,
          prefix: @prefix,
          on_delete: :delete_all,
          name: :camera_live_claims_relay_session_id_fkey
        ),
        null: false
      )

      add(:holder, :text, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create(
      unique_index(:camera_live_claims, [:relay_session_id, :viewer_id, :holder],
        name: :camera_live_claims_claim_index,
        prefix: @prefix
      )
    )

    create(index(:camera_live_claims, [:viewer_id, :expires_at], prefix: @prefix))
    create(index(:camera_live_claims, [:expires_at], prefix: @prefix))
  end

  def down do
    drop(table(:camera_live_claims, prefix: @prefix))
    drop(table(:camera_live_budget_settings, prefix: @prefix))
  end
end
