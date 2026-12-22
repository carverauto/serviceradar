defmodule ServiceRadar.Repo.Migrations.AddDocsSearchScopeToOauthClients do
  @moduledoc """
  Updates `oauth_clients_web_property_scope_check` on `platform.oauth_clients`
  to admit dedicated `docs.search` credentials alongside web-property-bound
  `rum.session_summary` credentials and personal clients.

  Database constraints enforce three mutually exclusive arms:
  - Web-property-bound clients can ONLY hold `rum.session_summary`.
  - `docs.search` clients MUST be unbound (`web_property_id IS NULL`) and hold
    ONLY `docs.search`.
  - All other unbound clients can hold neither `rum.session_summary` nor
    `docs.search`.
  """
  use Ecto.Migration

  def up do
    drop constraint(:oauth_clients, :oauth_clients_web_property_scope_check, prefix: "platform")

    create constraint(:oauth_clients, :oauth_clients_web_property_scope_check,
             prefix: "platform",
             check: """
             (web_property_id IS NOT NULL AND scopes = ARRAY['rum.session_summary'::character varying])
             OR
             (web_property_id IS NULL AND scopes = ARRAY['docs.search'::character varying])
             OR
             (web_property_id IS NULL AND NOT ('rum.session_summary'::character varying = ANY(scopes)) AND NOT ('docs.search'::character varying = ANY(scopes)))
             """
           )
  end

  def down do
    drop constraint(:oauth_clients, :oauth_clients_web_property_scope_check, prefix: "platform")

    create constraint(:oauth_clients, :oauth_clients_web_property_scope_check,
             prefix: "platform",
             check: """
             (web_property_id IS NULL AND NOT ('rum.session_summary'::character varying = ANY(scopes)))
             OR
             (web_property_id IS NOT NULL AND scopes = ARRAY['rum.session_summary'::character varying])
             """
           )
  end
end
