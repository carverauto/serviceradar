defmodule ServiceRadar.Identity.PasskeyChallenge do
  @moduledoc """
  A short-lived, single-use WebAuthn ceremony shared by all web replicas.
  The primary key allows only one outstanding challenge per session and
  purpose. Only registration binds an account and label before verification.
  """

  use Ash.Resource,
    domain: ServiceRadar.Identity,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @auth_manage {ActorHasPermission, permission: Constants.auth_manage_permission()}

  postgres do
    table "passkey_challenges"
    schema "platform"
    repo ServiceRadar.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :start do
      accept [:session_digest, :purpose, :user_id, :label, :expected, :expires_at]
      upsert? true
      upsert_fields [:user_id, :label, :expected, :expires_at]
    end

    destroy :clear do
      description "Cancel pending enrollments during credential removal"
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action([:read, :start, :destroy]) do
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action(:clear) do
      authorize_if @auth_manage
    end
  end

  attributes do
    attribute :session_digest, :binary, allow_nil?: false, primary_key?: true, sensitive?: true

    attribute :purpose, :atom do
      primary_key? true
      allow_nil? false
      constraints one_of: [:registration, :authentication]
    end

    attribute :user_id, :uuid
    attribute :label, :string, constraints: [max_length: 80]
    attribute :expected, :binary, allow_nil?: false, sensitive?: true
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false
  end
end
