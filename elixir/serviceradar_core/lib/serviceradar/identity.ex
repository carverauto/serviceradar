defmodule ServiceRadar.Identity do
  @moduledoc """
  The Identity domain manages users, authentication, and authorization.

  This domain is responsible for:
  - User management and profiles
  - Authentication (password, OIDC, Gateway JWT)
  - API token management via OAuth2 client credentials
  - Session management via Guardian JWT

  ## Resources

  - `ServiceRadar.Identity.User` - User accounts
  - `ServiceRadar.Identity.ApiToken` - API tokens for programmatic access
  - `ServiceRadar.Identity.OAuthClient` - OAuth2 client credentials for self-service API access
  - `ServiceRadar.Identity.AuthSettings` - Instance-level SSO configuration
  - `ServiceRadar.Identity.AuthorizationSettings` - Default role and role mapping configuration
  - `ServiceRadar.Identity.AdminSecretMarker` - Rotation fingerprints for the bootstrap admin secret
  - `ServiceRadar.Identity.DeviceGroupGrant` - Scoped device permissions for a user group on a device group subtree

  ## Authentication

  Authentication is handled by Guardian (JWT tokens) and Ueberauth (OIDC).
  See `ServiceRadarWebNG.Auth.Guardian` for token management.

  ## Authorization

  All resources in this domain enforce authorization via policies.
  """

  use Ash.Domain,
    extensions: [
      # AshJsonApi.Domain,
      AshAdmin.Domain
    ]

  admin do
    show?(true)
  end

  resources do
    resource ServiceRadar.Identity.User
    resource ServiceRadar.Identity.Passkey
    resource ServiceRadar.Identity.PasskeyChallenge
    resource ServiceRadar.Identity.RoleProfile
    resource ServiceRadar.Identity.UserAuthEvent
    resource ServiceRadar.Identity.RevokedToken
    resource ServiceRadar.Identity.ApiToken
    resource ServiceRadar.Identity.DeviceAuthorization
    resource ServiceRadar.Identity.CliAuthorizationCode
    resource ServiceRadar.Identity.CliSession
    resource ServiceRadar.Identity.OAuthClient
    resource ServiceRadar.Identity.McpOAuthGrant
    resource ServiceRadar.Identity.McpOAuthCode
    resource ServiceRadar.Identity.McpOAuthRefreshToken
    resource ServiceRadar.Identity.OAuthIdpTokenClaim
    resource ServiceRadar.Identity.DeviceAliasState
    resource ServiceRadar.Identity.UserGroup
    resource ServiceRadar.Identity.UserGroupMembership
    resource ServiceRadar.Identity.DeviceGroupGrant
    resource ServiceRadar.Identity.AuthSettings
    resource ServiceRadar.Identity.AuthorizationSettings
    resource ServiceRadar.Identity.AdminSecretMarker
  end

  authorization do
    # Don't globally require actor since internal system operations may need
    # to run without an actor. Authorization is still enforced via policies.
    require_actor? false
    authorize :by_default
  end
end
