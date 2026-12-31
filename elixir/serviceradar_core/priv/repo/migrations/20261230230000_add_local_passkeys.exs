defmodule ServiceRadar.Repo.Migrations.AddLocalPasskeys do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:auth_settings, prefix: "platform") do
      add(:passkeys_enabled, :boolean, null: false, default: false)
    end

    create table(:passkeys, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true)

      add(
        :user_id,
        references(:ng_users, prefix: "platform", type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:label, :text, null: false)
      add(:rp_id, :text, null: false)
      add(:credential_id, :binary, null: false)
      add(:user_handle, :binary, null: false)
      add(:credential_public_key_cbor, :binary, null: false)
      add(:algorithm, :integer, null: false)
      add(:sign_count, :bigint, null: false)
      add(:backup_eligible, :boolean, null: false)
      add(:backup_state, :boolean, null: false)
      add(:uv_initialized, :boolean, null: false)
      add(:last_used_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:passkeys, [:credential_id], prefix: "platform"))
    create(index(:passkeys, [:user_id], prefix: "platform"))

    create table(:passkey_challenges, primary_key: false, prefix: "platform") do
      add(:session_digest, :binary, primary_key: true)
      add(:purpose, :text, primary_key: true)

      add(
        :user_id,
        references(:ng_users, prefix: "platform", type: :uuid, on_delete: :delete_all)
      )

      add(:label, :text)
      add(:expected, :binary, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
    end

    create(index(:passkey_challenges, [:expires_at], prefix: "platform"))
    create(index(:passkey_challenges, [:user_id], prefix: "platform"))
  end
end
