defmodule ServiceRadar.Repo.Migrations.AddCameraPtzControl do
  @moduledoc """
  Who may move a camera, and who did (OpenSpec `add-camera-ptz-control`, designs
  D7 and D9).

    * Device group grants may carry `devices.cameras.ptz.control`.
    * `camera_ptz_audits` is append-only: a trigger refuses every UPDATE, and
      every DELETE of a row younger than the 90-day retention.
  """

  use Ecto.Migration

  @prefix "platform"
  @key "devices.cameras.ptz.control"
  @scopable ["devices.update", "devices.cameras.view", "devices.cameras.recordings.view"]

  def up do
    replace_scopable_constraint(@scopable ++ [@key])

    create table(:camera_ptz_audits, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)

      add(
        :camera_source_id,
        references(:camera_sources,
          column: :id,
          name: "camera_ptz_audits_camera_source_fkey",
          type: :uuid,
          prefix: @prefix,
          on_delete: :restrict
        ),
        null: false
      )

      add(:session_id, :uuid)
      add(:event_kind, :text, null: false)
      add(:actor_id, :text, null: false)
      add(:started_at, :utc_datetime_usec)
      add(:ended_at, :utc_datetime_usec)
      add(:pan, :integer)
      add(:tilt, :integer)
      add(:zoom, :integer)
      add(:preset_id, :text)
      add(:preset_name, :text)
      add(:reason, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      constraint(:camera_ptz_audits, :camera_ptz_audits_valid,
        check: """
        event_kind IN ('control_taken', 'movement', 'preset', 'control_released', 'refused') AND
        btrim(actor_id) <> '' AND
        (event_kind = 'refused' OR session_id IS NOT NULL) AND
        (event_kind <> 'preset' OR preset_id IS NOT NULL) AND
        (event_kind NOT IN ('movement', 'control_released', 'refused') OR reason IS NOT NULL) AND
        (event_kind <> 'movement' OR
          (started_at IS NOT NULL AND ended_at IS NOT NULL AND ended_at >= started_at AND
           pan IS NOT NULL AND tilt IS NOT NULL AND zoom IS NOT NULL)) AND
        coalesce(pan, 0) BETWEEN -100 AND 100 AND
        coalesce(tilt, 0) BETWEEN -100 AND 100 AND
        coalesce(zoom, 0) BETWEEN -100 AND 100
        """,
        prefix: @prefix
      )
    )

    create(
      index(:camera_ptz_audits, [:camera_source_id, :inserted_at],
        name: "camera_ptz_audits_camera_source_index",
        prefix: @prefix
      )
    )

    create(
      index(:camera_ptz_audits, [:inserted_at],
        name: "camera_ptz_audits_inserted_at_index",
        prefix: @prefix
      )
    )

    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.camera_ptz_audits_enforce_append_only()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      IF TG_OP = 'DELETE' AND
         OLD.inserted_at < (now() AT TIME ZONE 'utc') - interval '90 days' THEN
        RETURN OLD;
      END IF;

      RAISE EXCEPTION 'camera_ptz_audits is append-only and cannot be modified, or deleted within 90 days'
        USING ERRCODE = 'check_violation',
              CONSTRAINT = 'camera_ptz_audits_append_only';
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER camera_ptz_audits_append_only_trigger
    BEFORE UPDATE OR DELETE ON #{@prefix}.camera_ptz_audits
    FOR EACH ROW
    EXECUTE FUNCTION #{@prefix}.camera_ptz_audits_enforce_append_only();
    """)
  end

  def down do
    drop(table(:camera_ptz_audits, prefix: @prefix))
    execute("DROP FUNCTION IF EXISTS #{@prefix}.camera_ptz_audits_enforce_append_only();")

    execute("DELETE FROM #{@prefix}.device_group_grants WHERE permissions = ARRAY['#{@key}']")

    execute("""
    UPDATE #{@prefix}.device_group_grants
    SET permissions = array_remove(permissions, '#{@key}')
    WHERE '#{@key}' = ANY(permissions)
    """)

    replace_scopable_constraint(@scopable)
  end

  defp replace_scopable_constraint(keys) do
    list = Enum.map_join(keys, ", ", &"'#{&1}'")

    drop(
      constraint(:device_group_grants, :device_group_grants_scopable_permissions, prefix: @prefix)
    )

    create(
      constraint(:device_group_grants, :device_group_grants_scopable_permissions,
        prefix: @prefix,
        check: "cardinality(permissions) > 0 AND permissions <@ ARRAY[#{list}]::text[]"
      )
    )
  end
end
