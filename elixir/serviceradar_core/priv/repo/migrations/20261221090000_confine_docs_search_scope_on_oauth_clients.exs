defmodule ServiceRadar.Repo.Migrations.ConfineDocsSearchScopeOnOauthClients do
  @moduledoc """
  A client holding `docs.search` must hold no other scope, so its tokens can
  reach only `POST /api/v1/docs/search`. Web-property-bound clients already
  cannot hold it (`oauth_clients_web_property_scope_check`).
  """
  use Ecto.Migration

  def up do
    create constraint(:oauth_clients, :oauth_clients_docs_search_scope_check,
             prefix: "platform",
             check: """
             NOT ('docs.search'::character varying = ANY(scopes))
             OR scopes = ARRAY['docs.search'::character varying]
             """
           )
  end

  def down do
    drop constraint(:oauth_clients, :oauth_clients_docs_search_scope_check, prefix: "platform")
  end
end
