defmodule ServiceRadar.Repo.Migrations.AddAnsibleWeeklyDelegations do
  @moduledoc false
  use Ecto.Migration

  def change do
    create table(:ansible_weekly_delegations, prefix: "platform", primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:owner_id, :uuid, null: false)
      add(:group_id, :uuid, null: false)
      add(:playbook_id, :uuid, null: false)
      add(:weekly, :string, null: false)
      add(:confirmation, :string, null: false)
      add(:state, :string, null: false)
      add(:next_at, :utc_datetime_usec, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:operation_id, :uuid)
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    create(
      unique_index(:ansible_weekly_delegations, [:owner_id, :group_id, :playbook_id, :weekly],
        name: :ansible_weekly_active_schedule_uidx,
        prefix: "platform",
        where: "state IN ('armed','claimed')"
      )
    )
  end
end
