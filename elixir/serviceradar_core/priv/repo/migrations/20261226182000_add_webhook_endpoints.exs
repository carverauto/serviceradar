defmodule ServiceRadar.Repo.Migrations.AddWebhookEndpoints do
  use Ecto.Migration

  def change do
    create table(:webhook_endpoints, prefix: "platform", primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:assignment_id, references(:addon_assignments, type: :uuid, prefix: "platform", on_delete: :restrict))
      add(:applied_revision, :text)
      add(:applied_at, :utc_datetime_usec)
      add(:pinged_at, :utc_datetime_usec)
      add(:external_base, :text)
      add(:name, :text, null: false)
      add(:enabled, :boolean, null: false, default: false)

      add(
        :credential_id,
        references(:network_credential_secrets, type: :uuid, prefix: "platform", on_delete: :restrict), null: false)

      add(:retiring_id, references(:network_credential_secrets, type: :uuid, prefix: "platform", on_delete: :restrict))
      add(:retire_at, :utc_datetime_usec)
      add(:organizations, {:array, :text}, null: false, default: [])
      add(:repositories, {:array, :text}, null: false, default: [])
      add(:cidrs, {:array, :text}, null: false, default: [])
      add(:subscriptions, {:array, :text}, null: false)
      add(:rate_limit, :integer, null: false)
      add(:max_bytes, :integer, null: false)
      timestamps(type: :utc_datetime_usec)
    end

    create table(:webhook_group_times, prefix: "platform", primary_key: false) do
      add :endpoint_id, references(:webhook_endpoints, type: :uuid, prefix: "platform", on_delete: :delete_all), primary_key: true
      add :group_id, :uuid, primary_key: true
      add :occurred_at, :utc_datetime_usec, null: false
    end

    create table(:webhook_receipts, prefix: "platform", primary_key: false) do
      add(:endpoint_id, references(:webhook_endpoints, type: :uuid, prefix: "platform", on_delete: :delete_all),
        primary_key: true
      )

      add(:delivery_id, :uuid, primary_key: true)
      add(:event_type, :text, null: false)
      add(:result, :text, null: false)
      add(:received_at, :utc_datetime_usec, null: false)
    end

    create(index(:webhook_receipts, [:endpoint_id, :received_at], prefix: "platform"))
  end
end
