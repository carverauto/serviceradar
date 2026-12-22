defmodule ServiceRadar.Repo.Migrations.CreateCameraRecordingRules do
  @moduledoc """
  Creates the camera recording rules and the history of their changes.
  """

  use Ecto.Migration

  def up do
    execute("CREATE SCHEMA IF NOT EXISTS platform")

    create table(:camera_recording_rules, primary_key: false, prefix: "platform") do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:name, :text, null: false)
      add(:enabled, :boolean, null: false, default: true)
      add(:priority, :bigint, null: false)
      add(:target_query, :text, null: false)
      add(:action, :text, null: false)
      add(:stream, :text)
      add(:stream_name, :text)
      add(:storage, :text)
      add(:visual_index, :boolean)
      add(:retention_mode, :text)
      add(:retention_days, :bigint)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:camera_recording_rules, [:name],
        name: "camera_recording_rules_name_index",
        prefix: "platform"
      )
    )

    create(
      unique_index(:camera_recording_rules, [:priority],
        name: "camera_recording_rules_priority_index",
        prefix: "platform"
      )
    )

    create(
      constraint(:camera_recording_rules, :camera_recording_rules_priority_check,
        check: """
          priority >= 0
        """,
        prefix: "platform"
      )
    )

    create(
      constraint(:camera_recording_rules, :camera_recording_rules_fields_check,
        check: """
          CASE action
          WHEN 'do_not_record' THEN
            num_nonnulls(stream, stream_name, storage, visual_index, retention_mode, retention_days) = 0
          WHEN 'record' THEN
            num_nulls(stream, storage, visual_index, retention_mode) = 0 AND
            stream IN ('highest', 'lowest', 'named') AND
            (stream = 'named') = (stream_name IS NOT NULL) AND
            storage IN ('installation', 'local_and_archive', 'local_only') AND
            retention_mode IN ('installation', 'limited', 'unlimited') AND
            (retention_mode = 'limited') = (retention_days IS NOT NULL) AND
            COALESCE(retention_days BETWEEN 1 AND 3650, true)
          ELSE false
        END

        """,
        prefix: "platform"
      )
    )

    execute("CREATE SCHEMA IF NOT EXISTS platform")

    create table(:camera_recording_rules_versions, primary_key: false, prefix: "platform") do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:version_action_inputs, :map, null: false)
      add(:version_source_id, :uuid, null: false)
      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:actor, :map)
      add(:actor_id, :text)
      add(:request_id, :text)
    end
  end

  def down do
    drop(table(:camera_recording_rules_versions, prefix: "platform"))

    drop_if_exists(
      constraint(:camera_recording_rules, :camera_recording_rules_fields_check,
        prefix: "platform"
      )
    )

    drop_if_exists(
      constraint(:camera_recording_rules, :camera_recording_rules_priority_check,
        prefix: "platform"
      )
    )

    drop_if_exists(
      unique_index(:camera_recording_rules, [:priority],
        name: "camera_recording_rules_priority_index",
        prefix: "platform"
      )
    )

    drop_if_exists(
      unique_index(:camera_recording_rules, [:name],
        name: "camera_recording_rules_name_index",
        prefix: "platform"
      )
    )

    drop(table(:camera_recording_rules, prefix: "platform"))
  end
end
