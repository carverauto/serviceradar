defmodule ServiceRadar.Identity.UserFields do
  @moduledoc false
  use Spark.Dsl.Fragment, of: Ash.Resource

  @auth_methods [:password, :passkey, :oidc, :gateway, :api_token, :oauth_client]
  def auth_methods, do: @auth_methods

  attributes do
    uuid_primary_key :id

    attribute :email, :ci_string do
      allow_nil? false
      public? true
      description "User email address (unique within the instance)"
      constraints match: ~r/^[^\s]+@[^\s]+$/
    end

    attribute :hashed_password, :string do
      allow_nil? true
      sensitive? true
      description "Bcrypt-hashed password"
    end

    attribute :local_login_enabled, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether this account may authenticate with a local password when SSO is the
      primary mode. SSO/JIT-provisioned accounts are SSO-only (false); locally
      created/registered accounts are true. Governs server-side local-login policy
      (see ServiceRadarWebNGWeb.Auth.LoginPolicy). Has no effect in password_only mode.
      """
    end

    attribute :display_name, :string do
      public? true
      description "User's display name"
    end

    attribute :timezone, :string do
      allow_nil? false
      default "Etc/UTC"
      public? true
      description "IANA timezone used to display this user's local times"
    end

    attribute :homepage, :map do
      allow_nil? true
      public? true

      description """
      This user's own default homepage (ServiceRadar.Identity.Homepage), or nil
      to inherit a group or deployment default. Written only by
      `update_homepage_preference`.
      """
    end

    attribute :role, :atom do
      allow_nil? false
      default :viewer
      public? true
      constraints one_of: ServiceRadar.Identity.Constants.allowed_roles()
      description "User's role for authorization"
    end

    attribute :role_profile_id, :uuid do
      allow_nil? true
      public? true
      description "Role profile assignment for RBAC"
    end

    attribute :role_profile_source, :atom do
      allow_nil? false
      public? true
      default :manual
      constraints one_of: [:manual, :idp]

      description """
      Who assigned `role_profile_id`. Removing a user from an identity-provider
      group must revoke what that group granted, and that is only safe to do if
      an IdP-granted profile can be told apart from one an operator assigned by
      hand -- otherwise revocation would also wipe manual assignments from users
      who have no mapping at all.
      """
    end

    attribute :status, :atom do
      allow_nil? false
      default :active
      public? true
      constraints one_of: [:active, :inactive]
      description "User account status"
    end

    attribute :external_id, :string do
      public? false
      description "External IdP subject identifier (for SSO users)"
    end

    attribute :confirmed_at, :utc_datetime do
      public? true
      description "When the user confirmed their email"
    end

    attribute :authenticated_at, :utc_datetime do
      public? true
      description "When the user last authenticated (for sudo mode)"
    end

    attribute :last_login_at, :utc_datetime do
      public? true
      description "When the user last logged in"
    end

    attribute :last_auth_method, :atom do
      public? true
      constraints one_of: @auth_methods
      description "Last authentication method used by the user"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :role_profile, ServiceRadar.Identity.RoleProfile do
      allow_nil? true
      attribute_writable? true
    end
  end

  calculations do
    calculate :confirmed?, :boolean, expr(not is_nil(confirmed_at))

    calculate :initials,
              :string,
              expr(
                if is_nil(display_name) do
                  fragment("UPPER(LEFT(?, 2))", email)
                else
                  fragment(
                    "UPPER(LEFT(?, 1)) || UPPER(LEFT(SPLIT_PART(?, ' ', 2), 1))",
                    display_name,
                    display_name
                  )
                end
              )
  end

  identities do
    # Email uniqueness is enforced per instance schema
    identity :email, [:email]
  end
end
