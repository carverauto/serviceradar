defmodule ServiceRadar.Identity.McpOAuthGrant do
  @moduledoc """
  Persistent consent grant for the first-party authorization-code clients.

  Binds a public client to a user and, when the user signed in via OIDC, to the
  IdP session (`sid` plus an encrypted IdP refresh token when issued).
  `auth_method` is `:password` only when the user typed one here. A session that
  a gateway proxy established is `:gateway`, or `:oidc` for the mobile client.

  `serviceradar-mcp` holds one active grant per user. `serviceradar-mobile`
  holds one per user and app installation, and sets `installation_id` and
  `device_name`. The table keeps its original name so old and new pods can run
  side by side during an upgrade.
  """

  use Ash.Resource,
    domain: ServiceRadar.Identity,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshCloak]

  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @auth_methods [:oidc, :password, :passkey, :gateway]
  @mcp_manage_check {ActorHasPermission, permission: Constants.mcp_manage_permission()}
  @auth_manage_check {ActorHasPermission, permission: Constants.auth_manage_permission()}
  @mobile_client "serviceradar-mobile"

  postgres do
    table "mcp_oauth_grants"
    repo ServiceRadar.Repo
    schema "platform"
  end

  cloak do
    vault(ServiceRadar.Vault)
    attributes([:idp_refresh_token])
    decrypt_by_default([:idp_refresh_token])
  end

  code_interface do
    define :create
    define :get_by_id, action: :by_id, args: [:id]
    define :list_by_user, action: :by_user, args: [:user_id]
    define :active_for, action: :active_for, args: [:user_id, :client_id]

    define :active_installation,
      action: :active_installation,
      args: [:user_id, :client_id, :installation_id]

    define :touch
    define :by_idp_sid, action: :by_idp_sid, args: [:idp_iss, :idp_sid]
    define :revoke
    define :bind_idp_token
    define :lease_idp_check, args: [:idp_check_until]
    define :release_idp_check
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_user do
      argument :user_id, :uuid, allow_nil?: false
      pagination offset?: true, required?: false
      filter expr(user_id == ^arg(:user_id))
    end

    read :mobile_devices do
      description "Every user's mobile sign-ins, for administrators"
      pagination offset?: true, default_limit: 25
      filter expr(client_id == ^@mobile_client)
    end

    read :active_for do
      argument :user_id, :uuid, allow_nil?: false
      argument :client_id, :string, allow_nil?: false
      get? true

      filter expr(
               user_id == ^arg(:user_id) and client_id == ^arg(:client_id) and
                 is_nil(installation_id) and is_nil(revoked_at)
             )
    end

    read :active_installation do
      argument :user_id, :uuid, allow_nil?: false
      argument :client_id, :string, allow_nil?: false
      argument :installation_id, :uuid, allow_nil?: false
      get? true

      filter expr(
               user_id == ^arg(:user_id) and client_id == ^arg(:client_id) and
                 installation_id == ^arg(:installation_id) and is_nil(revoked_at)
             )
    end

    read :by_idp_sid do
      argument :idp_iss, :string, allow_nil?: false
      argument :idp_sid, :string, allow_nil?: false
      filter expr(idp_iss == ^arg(:idp_iss) and idp_sid == ^arg(:idp_sid) and is_nil(revoked_at))
    end

    create :create do
      accept [
        :user_id,
        :client_id,
        :scope,
        :auth_method,
        :idp_iss,
        :idp_sid,
        :idp_refresh_token,
        :installation_id,
        :device_name
      ]
    end

    update :touch do
      change atomic_update(:last_used_at, expr(now()))
    end

    update :revoke do
      change atomic_update(:revoked_at, expr(now()))
    end

    # A check that is still running asked about the token this one replaces, so
    # it loses its lease and its answer no longer counts.
    update :bind_idp_token do
      accept [:auth_method, :idp_iss, :idp_sid, :idp_refresh_token]
      change set_attribute(:idp_check_until, nil)
    end

    update :lease_idp_check do
      accept [:idp_check_until]
    end

    update :release_idp_check do
      change set_attribute(:idp_check_until, nil)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action([
             :create,
             :touch,
             :by_id,
             :active_installation,
             :by_idp_sid,
             :read,
             :lease_idp_check,
             :release_idp_check
           ]) do
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action(:by_user) do
      authorize_if expr(^arg(:user_id) == ^actor(:id))
      authorize_if is_admin()
      authorize_if actor_attribute_equals(:role, :system)
    end

    # MCP grants also need the MCP permission. Every user may list and end their
    # own mobile sign-ins.
    policy action([:by_user, :revoke]) do
      authorize_if expr(client_id == ^@mobile_client)
      authorize_if @mcp_manage_check
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action(:mobile_devices) do
      authorize_if @auth_manage_check
    end

    policy action(:active_for) do
      authorize_if expr(^arg(:user_id) == ^actor(:id))
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action(:bind_idp_token) do
      authorize_if expr(user_id == ^actor(:id))
      authorize_if is_admin()
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action(:revoke) do
      authorize_if expr(user_id == ^actor(:id))
      authorize_if is_admin()
      authorize_if actor_attribute_equals(:role, :system)
      forbid_unless expr(client_id == ^@mobile_client)
      authorize_if @auth_manage_check
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :user_id, :uuid, allow_nil?: false, public?: true
    attribute :client_id, :string, allow_nil?: false, public?: true
    attribute :scope, :string, allow_nil?: false, public?: true

    attribute :auth_method, :atom do
      allow_nil? false
      constraints one_of: @auth_methods
      public? true
    end

    attribute :idp_iss, :string, public?: true
    attribute :idp_sid, :string, public?: true

    attribute :idp_refresh_token, :string do
      sensitive? true
      public? false
    end

    # Set while one refresh asks the IdP about this session. IdP refresh tokens
    # are often single use, so two refreshes must not send the same one.
    attribute :idp_check_until, :utc_datetime_usec, public?: false

    attribute :revoked_at, :utc_datetime_usec, public?: true

    # Random ID the app creates at first launch. Null for clients that share one
    # grant per user.
    attribute :installation_id, :uuid, public?: true
    attribute :device_name, :string, public?: true

    # Last code exchange or refresh, so at most one access-token lifetime old for
    # a client in use.
    attribute :last_used_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :user, ServiceRadar.Identity.User do
      source_attribute :user_id
      destination_attribute :id
      define_attribute? false
      allow_nil? false
    end
  end
end
