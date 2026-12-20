defmodule ServiceRadar.Repo.Migrations.AddWebPropertyBindingToOauthClients do
  @moduledoc """
  Adds web-property binding and secret versioning to `platform.oauth_clients`
  for scoped, read-only RUM session-summary credentials.

  Database constraints enforce two invariants:
  - A web-property-bound client can ONLY hold the `rum.session_summary` scope.
  - An unbound (user/API) client can NEVER hold the `rum.session_summary` scope.
  """
  use Ecto.Migration

  def up do
    alter table(:oauth_clients, prefix: "platform") do
      add :web_property_id,
          references(:web_properties, type: :uuid, prefix: "platform", on_delete: :delete_all),
          null: true

      add :secret_version, :integer, null: false, default: 1
    end

    create index(:oauth_clients, [:web_property_id],
             prefix: "platform",
             where: "web_property_id IS NOT NULL"
           )

    create constraint(:oauth_clients, :oauth_clients_web_property_scope_check,
             prefix: "platform",
             check: """
             (web_property_id IS NULL AND NOT ('rum.session_summary'::character varying = ANY(scopes)))
             OR
             (web_property_id IS NOT NULL AND scopes = ARRAY['rum.session_summary'::character varying])
             """
           )

    create constraint(:oauth_clients, :oauth_clients_secret_version_positive,
             prefix: "platform",
             check: "secret_version >= 1"
           )
  end

  def down do
    drop constraint(:oauth_clients, :oauth_clients_secret_version_positive, prefix: "platform")
    drop constraint(:oauth_clients, :oauth_clients_web_property_scope_check, prefix: "platform")

    drop index(:oauth_clients, [:web_property_id],
           prefix: "platform",
           where: "web_property_id IS NOT NULL"
         )

    alter table(:oauth_clients, prefix: "platform") do
      remove :secret_version
      remove :web_property_id
    end
  end
end
