defmodule ServiceRadar.Repo.Migrations.CreateDeviceGroupGrants do
  @moduledoc """
  A device group grant links one user group to one device group and lists the
  scopable permission keys it confers on the device group and every descendant.

  The check constraint keeps a grant from ever carrying a key outside the
  scopable set, whichever path writes the row.
  """

  use Ecto.Migration

  @prefix "platform"
  @scopable "ARRAY['devices.update', 'devices.cameras.view', 'devices.cameras.recordings.view']::text[]"

  def up do
    create table(:device_group_grants, primary_key: false, prefix: @prefix) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true

      add :user_group_id,
          references(:user_groups,
            column: :id,
            type: :uuid,
            prefix: @prefix,
            name: "device_group_grants_user_group_id_fkey",
            on_delete: :delete_all
          ),
          null: false

      add :device_group_id,
          references(:device_groups,
            column: :id,
            type: :uuid,
            prefix: @prefix,
            name: "device_group_grants_device_group_id_fkey",
            on_delete: :delete_all
          ),
          null: false

      add :permissions, {:array, :text}, null: false, default: []
      add :metadata, :map, null: false, default: %{}

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    create unique_index(:device_group_grants, [:user_group_id, :device_group_id],
             prefix: @prefix,
             name: "device_group_grants_unique_pair_index"
           )

    create index(:device_group_grants, [:device_group_id],
             prefix: @prefix,
             name: "device_group_grants_device_group_id_index"
           )

    create constraint(:device_group_grants, :device_group_grants_scopable_permissions,
             prefix: @prefix,
             check: "cardinality(permissions) > 0 AND permissions <@ #{@scopable}"
           )
  end

  def down do
    drop table(:device_group_grants, prefix: @prefix)
  end
end
