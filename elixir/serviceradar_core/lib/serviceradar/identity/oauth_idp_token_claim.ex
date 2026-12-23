defmodule ServiceRadar.Identity.OAuthIdpTokenClaim do
  @moduledoc """
  Records that an identity provider refresh token from a web login was given to
  an authorization grant.

  Many providers accept a refresh token once, so one login token may reach one
  grant only. The browser keeps the token in its cookie session, which two
  requests can read at the same time, so the claim is kept here. Only a SHA-256
  digest of the token is stored.

  A claim expires once no browser session can still hold the token, and
  `ServiceRadar.Identity.CliAuthCleanupWorker` deletes it after that.
  """

  use Ash.Resource,
    domain: ServiceRadar.Identity,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "oauth_idp_token_claims"
    repo ServiceRadar.Repo
    schema "platform"
  end

  code_interface do
    define :claim, args: [:token_digest, :expires_at]
  end

  actions do
    defaults [:read, :destroy]

    create :claim do
      description "Takes the token for one grant. A live claim makes this a skipped upsert."
      accept [:token_digest, :expires_at]
      upsert? true
      upsert_fields [:expires_at]
      upsert_condition expr(expires_at <= now())
      return_skipped_upsert? true
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type([:create, :read, :destroy]) do
      authorize_if actor_attribute_equals(:role, :system)
    end
  end

  attributes do
    attribute :token_digest, :string do
      primary_key? true
      allow_nil? false
      sensitive? true
      public? false
    end

    attribute :expires_at, :utc_datetime_usec, allow_nil?: false, public?: true

    create_timestamp :inserted_at
  end
end
