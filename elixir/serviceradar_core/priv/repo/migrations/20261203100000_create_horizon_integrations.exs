defmodule ServiceRadar.Repo.Migrations.CreateHorizonIntegrations do
  @moduledoc false
  use Ecto.Migration

  def up do
    create table(:horizon_integrations, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:enabled, :boolean, null: false, default: false)
      add(:api_base_url, :string, null: false, default: "https://api.horizon.serviceradar.cloud")
      add(:encrypted_api_key, :binary)
      add(:encrypted_watchlist_api_key, :binary)

      add(
        :api_key_secret_id,
        references(:network_credential_secrets,
          type: :uuid,
          on_delete: :restrict,
          prefix: "platform"
        )
      )

      add(
        :watchlist_api_key_secret_id,
        references(:network_credential_secrets,
          type: :uuid,
          on_delete: :restrict,
          prefix: "platform"
        )
      )

      add(:feed_mode, :string, null: false, default: "accountability_only")
      add(:last_tested_at, :utc_datetime_usec)
      add(:last_test_status, :string)
      add(:last_test_message, :string)

      timestamps(type: :utc_datetime_usec)
    end

    execute("CREATE UNIQUE INDEX horizon_integrations_singleton ON platform.horizon_integrations ((1))")

    create index(:horizon_integrations, [:api_key_secret_id],
             prefix: "platform",
             name: :horizon_integrations_api_key_secret_idx
           )

    create index(:horizon_integrations, [:watchlist_api_key_secret_id],
             prefix: "platform",
             name: :horizon_integrations_watchlist_api_key_secret_idx
           )

    execute("""
    INSERT INTO platform.horizon_integrations (id, inserted_at, updated_at)
    VALUES (gen_random_uuid(), now(), now())
    ON CONFLICT DO NOTHING
    """)
  end

  def down do
    drop(table(:horizon_integrations, prefix: "platform"))
  end
end
