defmodule ServiceRadar.Repo.Migrations.AddDeviceGroupMemberships do
  @moduledoc """
  Replaces the single-valued `ocsf_devices.group_id` with a many-to-many
  membership join, so a device can belong to any number of device groups
  (location, function and team at once).

  Every non-null `group_id` becomes exactly one membership before the column is
  dropped. `device_groups.device_count` goes too: it was a counter maintained by
  hand that nothing kept current, and membership counts are now an aggregate
  over the join.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    create table(:device_group_memberships, primary_key: false, prefix: @prefix) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true

      add :device_uid,
          references(:ocsf_devices,
            column: :uid,
            type: :text,
            prefix: @prefix,
            name: "device_group_memberships_device_uid_fkey",
            on_delete: :delete_all
          ),
          null: false

      add :device_group_id,
          references(:device_groups,
            column: :id,
            type: :uuid,
            prefix: @prefix,
            name: "device_group_memberships_device_group_id_fkey",
            on_delete: :delete_all
          ),
          null: false

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    create unique_index(:device_group_memberships, [:device_uid, :device_group_id],
             prefix: @prefix,
             name: "device_group_memberships_unique_device_group_index"
           )

    create index(:device_group_memberships, [:device_group_id],
             prefix: @prefix,
             name: "device_group_memberships_device_group_id_index"
           )

    execute("""
    INSERT INTO #{@prefix}.device_group_memberships (device_uid, device_group_id)
    SELECT uid, group_id
    FROM #{@prefix}.ocsf_devices
    WHERE group_id IS NOT NULL
    ON CONFLICT (device_uid, device_group_id) DO NOTHING
    """)

    execute("ALTER TABLE #{@prefix}.ocsf_devices DROP CONSTRAINT IF EXISTS ocsf_devices_group_id_fkey")

    alter table(:ocsf_devices, prefix: @prefix) do
      remove :group_id
    end

    alter table(:device_groups, prefix: @prefix) do
      remove :device_count
    end
  end

  def down do
    alter table(:device_groups, prefix: @prefix) do
      add :device_count, :bigint, default: 0
    end

    alter table(:ocsf_devices, prefix: @prefix) do
      add :group_id,
          references(:device_groups,
            column: :id,
            type: :uuid,
            prefix: @prefix,
            name: "ocsf_devices_group_id_fkey"
          )
    end

    # A device in several groups keeps one of them; the rest cannot be expressed
    # by a single column.
    execute("""
    UPDATE #{@prefix}.ocsf_devices d
    SET group_id = m.device_group_id
    FROM (
      SELECT DISTINCT ON (device_uid) device_uid, device_group_id
      FROM #{@prefix}.device_group_memberships
      ORDER BY device_uid, inserted_at, device_group_id
    ) m
    WHERE d.uid = m.device_uid
    """)

    execute("""
    UPDATE #{@prefix}.device_groups g
    SET device_count = c.device_count
    FROM (
      SELECT group_id, count(*) AS device_count
      FROM #{@prefix}.ocsf_devices
      WHERE group_id IS NOT NULL
      GROUP BY group_id
    ) c
    WHERE g.id = c.group_id
    """)

    drop table(:device_group_memberships, prefix: @prefix)
  end
end
