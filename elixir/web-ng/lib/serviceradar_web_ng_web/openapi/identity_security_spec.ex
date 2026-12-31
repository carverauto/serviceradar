defmodule ServiceRadarWebNGWeb.OpenAPI.IdentitySecuritySpec do
  @moduledoc false

  import ServiceRadarWebNGWeb.OpenAPI.IdentitySecuritySchemas, only: [dashboard_source: 0, ref: 1, uuid: 0]

  alias ServiceRadarWebNGWeb.ListLimit
  alias ServiceRadarWebNGWeb.OpenAPI.PasskeySpec

  def paths, do: Map.merge(identity_paths(), PasskeySpec.paths())

  defp identity_paths do
    %{
      "/api/v1/cli-sessions" => %{
        "get" =>
          op("List CLI sessions", "CLI Sessions",
            security: user_bound_security(),
            errors: %{"503" => "Revocation state unavailable; retry"},
            parameters: [
              query_param("user_id", uuid()),
              query_param("limit", ListLimit.schema())
            ],
            response: "CliSessionList",
            description:
              "Lists CLI device-code sessions. Requires cli.session.read_own (own active sessions) or cli.session.read_any (all sessions). Rejects static API keys."
          )
      },
      "/api/v1/cli-sessions/{jti}" => %{
        "delete" =>
          op("Revoke a CLI session", "CLI Sessions",
            security: user_bound_security(),
            errors: %{"503" => "Token revocation unavailable; retry"},
            parameters: [path_param("jti", %{"type" => "string"})],
            response: "CliSession",
            description:
              "Revokes a CLI session and writes its jti to TokenRevocation. Requires cli.session.revoke_own (own) or cli.session.revoke_any (any). Rejects static API keys."
          )
      },
      "/api/v1/mcp-sessions" => %{
        "get" =>
          op("List own MCP sessions", "MCP Sessions",
            security: interactive_security(),
            response: "McpSessionList",
            description:
              "Lists the interactive user's MCP OAuth grants. Requires settings.mcp.manage and an interactive user session (rejects typ: api tokens and static API keys)."
          )
      },
      "/api/v1/mcp-sessions/{id}" => %{
        "delete" =>
          op("Revoke own MCP session", "MCP Sessions",
            security: interactive_mutation_security(),
            errors: %{"503" => "Grant revocation unavailable; retry"},
            parameters: [id_param()],
            response: "RevokeStatus",
            description:
              "Revokes the interactive user's own MCP OAuth grant. Requires settings.mcp.manage and an interactive user session."
          )
      },
      "/api/v1/mobile-devices" => %{
        "get" =>
          op("List mobile devices", "Mobile Devices",
            security: interactive_security(),
            errors: %{"503" => "Devices temporarily unavailable; retry"},
            parameters: [
              query_param("view", %{"type" => "string", "enum" => ["mine", "all"], "default" => "mine"}),
              query_param("page", %{"type" => "integer", "minimum" => 1, "maximum" => 10_000, "default" => 1})
            ],
            response: "MobileDeviceList",
            description:
              "Lists signed-in mobile devices for the current user, or all users when view=all with settings.auth.manage. Requires an interactive user session."
          )
      },
      "/api/v1/mobile-devices/setup" => %{
        "get" =>
          op("Get mobile server address", "Mobile Devices",
            security: interactive_security(),
            errors: %{"503" => "Installation address or settings unavailable"},
            response: "MobileDeviceSetup",
            description:
              "Returns the configured public HTTPS base URL for interactive phone setup. Does not create a sign-in. " <>
                "Unavailable behind an authenticating gateway."
          )
      },
      "/api/v1/mobile-devices/{id}" => %{
        "delete" =>
          op("Revoke mobile device session", "Mobile Devices",
            security: interactive_mutation_security(),
            errors: %{"503" => "Device sign-out unavailable; retry"},
            parameters: [id_param()],
            response: "RevokeStatus",
            description:
              "Revokes a mobile device OAuth grant. Users may revoke their own devices; revoking another user's device requires settings.auth.manage. Requires an interactive user session."
          )
      },
      "/api/admin/cli-auth-policy" => %{
        "get" =>
          op("Get CLI authentication policy", "CLI Auth Policy",
            security: user_bound_security(),
            response: "CliAuthPolicy",
            description: "Requires cli.policy.manage and an active user-bound credential."
          ),
        "put" =>
          op("Update CLI authentication policy", "CLI Auth Policy",
            security: user_bound_security(),
            body: "CliAuthPolicyUpdate",
            response: "CliAuthPolicy",
            description: "Requires cli.policy.manage and an active user-bound credential."
          )
      },
      "/api/admin/auth/lockouts" => %{
        "get" =>
          op("List account auth lockouts", "Auth Lockouts",
            security: user_bound_security(),
            parameters: [
              query_param("status", %{
                "type" => "string",
                "enum" => ["all", "active", "cleared", "expired"],
                "default" => "all"
              }),
              query_param("limit", ListLimit.schema())
            ],
            response: "AuthLockoutList",
            description: "Requires settings.audit.view and an active user-bound credential."
          )
      },
      "/api/admin/auth/lockouts/{id}/unlock" => %{
        "post" =>
          op("Unlock an account lockout", "Auth Lockouts",
            security: user_bound_security(),
            errors: %{"409" => "Lockout is already cleared or expired"},
            parameters: [id_param()],
            body: "AuthLockoutUnlockRequest",
            required_body: false,
            response: "AuthLockout",
            description:
              "Clears an active AuthLockout and emits a :lockout_cleared SecurityEvent. Requires settings.audit.manage and an active user-bound credential."
          )
      },
      "/api/admin/user-groups" => %{
        "get" =>
          op("List user groups", "User Groups",
            security: user_bound_security(),
            response: "UserGroupList",
            description: "Requires identity.user_groups.view and an active user-bound credential."
          ),
        "post" =>
          op("Create a user group", "User Groups",
            security: user_bound_security(),
            body: "UserGroupCreate",
            status: "201",
            response: "UserGroup",
            description: "Requires identity.user_groups.manage and an active user-bound credential."
          )
      },
      "/api/admin/user-groups/{id}" => %{
        "patch" =>
          op("Update a user group", "User Groups",
            security: user_bound_security(),
            parameters: [id_param()],
            body: "UserGroupUpdate",
            response: "UserGroup",
            description: "Updates the group name and/or description. Requires identity.user_groups.manage."
          ),
        "delete" =>
          op("Delete a user group", "User Groups",
            security: user_bound_security(),
            parameters: [id_param()],
            response: "DeleteStatus",
            description:
              "Deletes the group and its memberships. Requires identity.user_groups.manage and settings.rbac.manage."
          )
      },
      "/api/admin/user-groups/{id}/members" => %{
        "post" =>
          op("Add a member to a user group", "User Groups",
            security: user_bound_security(),
            parameters: [id_param()],
            body: "UserGroupMemberAdd",
            response: "UserGroupMembership",
            description: "Requires identity.user_groups.manage and an active user-bound credential."
          )
      },
      "/api/admin/user-groups/{id}/members/{user_id}" => %{
        "delete" =>
          op("Remove a user from a user group", "User Groups",
            security: user_bound_security(),
            parameters: [id_param(), path_param("user_id", uuid())],
            response: "DeleteStatus",
            description: "Requires identity.user_groups.manage and an active user-bound credential."
          )
      },
      "/api/admin/user-groups/{id}/homepage" => %{
        "put" =>
          op("Set user group homepage", "User Groups",
            security: user_bound_security(),
            parameters: [id_param()],
            body: "UserGroupHomepageUpdate",
            response: "UserGroup",
            description: "Requires identity.user_groups.manage and an active user-bound credential."
          )
      },
      "/api/admin/user-groups/{id}/role-profile" => %{
        "put" =>
          op("Assign role profile to a user group", "RBAC Grants",
            security: user_bound_security(),
            parameters: [id_param()],
            body: "GroupRoleProfileAssign",
            response: "UserGroupRoleProfile",
            description:
              "Requires settings.rbac.manage and identity.user_groups.manage with an active user-bound credential."
          ),
        "delete" =>
          op("Clear role profile from a user group", "RBAC Grants",
            security: user_bound_security(),
            parameters: [id_param()],
            response: "UserGroupRoleProfile",
            description:
              "Requires settings.rbac.manage and identity.user_groups.manage with an active user-bound credential."
          )
      },
      "/api/admin/user-groups/{id}/dashboard-grants" => %{
        "get" =>
          op("List dashboard audience grants for a user group", "RBAC Grants",
            security: user_bound_security(),
            parameters: [
              id_param(),
              query_param("source", dashboard_source(), true),
              query_param("after", %{"type" => "string"}),
              query_param("before", %{"type" => "string"})
            ],
            response: "DashboardGrantPage",
            description:
              "Lists one page of dashboards for one source. Requires settings.rbac.manage plus the source's dashboard share permission and an active user-bound credential."
          ),
        "post" =>
          op("Grant a user group dashboard access", "RBAC Grants",
            security: user_bound_security(),
            parameters: [id_param()],
            body: "DashboardGrantRequest",
            response: "DashboardGrantResult",
            description:
              "Grants the group view access. Requires settings.rbac.manage plus analytics.dashboards.share or dashboards.packages.share."
          )
      },
      "/api/admin/user-groups/{id}/dashboard-grants/{target_id}" => %{
        "delete" =>
          op("Revoke a user group's dashboard view grant", "RBAC Grants",
            security: user_bound_security(),
            errors: %{"409" => "The grant is an edit grant or the dashboard is public"},
            parameters: [
              id_param(),
              path_param("target_id", uuid()),
              query_param("source", dashboard_source(), true)
            ],
            response: "DashboardGrantRevokeResult",
            description: "Requires settings.rbac.manage plus analytics.dashboards.share or dashboards.packages.share."
          )
      },
      "/api/v1/user/preferences" => %{
        "get" =>
          op("Get current user preferences", "User Self-Service",
            security: interactive_security(),
            response: "UserPreferences",
            description: "Self-only. Requires an interactive user session."
          ),
        "patch" =>
          op("Update current user preferences", "User Self-Service",
            security: interactive_mutation_security(),
            body: "UserPreferencesUpdate",
            response: "UserPreferences",
            description: "Updates own timezone and/or default homepage. Requires an interactive user session."
          )
      },
      "/api/v1/user/email" => %{
        "put" =>
          op("Update current user email", "User Self-Service",
            security: sudo_security(),
            body: "UserEmailUpdate",
            response: "UserPreferences",
            description:
              "Updates own email when not IdP-managed. Requires interactive user session, sudo mode, and current_password."
          )
      },
      "/api/v1/user/password" => %{
        "put" =>
          op("Update current user password", "User Self-Service",
            security: sudo_security(),
            body: "UserPasswordUpdate",
            response: "PasswordUpdateResult",
            description:
              "Rotates own password when not IdP-managed, holds settings.password.manage, and is in sudo mode. Ends all user sessions."
          )
      },
      "/api/v1/user/api-credentials" => %{
        "get" =>
          op("List own personal OAuth API credentials", "User API Credentials",
            security: interactive_security(),
            response: "OAuthClientList",
            description: "Requires settings.api_credentials.manage and an interactive user session."
          ),
        "post" =>
          op("Create a personal OAuth API credential", "User API Credentials",
            security: sudo_security(),
            body: "OAuthClientCreate",
            status: "201",
            response: "OAuthClientWithSecret",
            description: "Requires settings.api_credentials.manage, interactive user session, and sudo mode."
          )
      },
      "/api/v1/user/api-credentials/{id}/revoke" => %{
        "post" =>
          op("Revoke a personal OAuth API credential", "User API Credentials",
            security: sudo_security(),
            parameters: [id_param()],
            response: "OAuthClient",
            description:
              "Revokes (disables) own OAuth client without deleting its record. Requires sudo mode and interactive user session."
          )
      },
      "/api/v1/user/api-credentials/{id}" => %{
        "delete" =>
          op("Delete a personal OAuth API credential", "User API Credentials",
            security: sudo_security(),
            parameters: [id_param()],
            response: "DeleteStatus",
            description: "Permanently deletes own OAuth client record. Requires sudo mode and interactive user session."
          )
      },
      "/api/v1/user/docs-search-credentials" => %{
        "get" =>
          op("List own docs-search OAuth credentials", "User API Credentials",
            security: interactive_security(),
            response: "OAuthClientList",
            description: "Requires settings.api_credentials.manage and an interactive user session."
          ),
        "post" =>
          op("Create a docs-search OAuth credential", "User API Credentials",
            security: sudo_security(),
            body: "DocsSearchClientCreate",
            status: "201",
            response: "OAuthClientWithSecret",
            description: "Requires settings.api_credentials.manage, interactive user session, and sudo mode."
          )
      },
      "/api/v1/user/docs-search-credentials/{id}/rotate" => %{
        "post" =>
          op("Rotate a docs-search OAuth credential secret", "User API Credentials",
            security: sudo_security(),
            parameters: [id_param()],
            response: "OAuthClientWithSecret",
            description:
              "Atomically rotates secret_version and returns the new client_secret once. Requires sudo mode and interactive user session."
          )
      },
      "/api/v1/user/docs-search-credentials/{id}/revoke" => %{
        "post" =>
          op("Revoke a docs-search OAuth credential", "User API Credentials",
            security: sudo_security(),
            parameters: [id_param()],
            response: "OAuthClient",
            description: "Requires sudo mode and interactive user session."
          )
      },
      "/api/v1/user/docs-search-credentials/{id}" => %{
        "delete" =>
          op("Delete a docs-search OAuth credential", "User API Credentials",
            security: sudo_security(),
            parameters: [id_param()],
            response: "DeleteStatus",
            description: "Requires sudo mode and interactive user session."
          )
      },
      "/api/admin/users/{id}/password" => %{
        "post" =>
          op("Set a temporary password for a user account", "Users",
            security: user_bound_security(),
            parameters: [id_param()],
            body: "AdminUserSetPassword",
            response: "AdminSetPasswordResult",
            description:
              "Requires settings.auth.manage and an active user-bound credential. Enforces minimum 12-character password and ends all sessions for the target user."
          )
      }
    }
  end

  def schemas do
    Map.merge(ServiceRadarWebNGWeb.OpenAPI.IdentitySecuritySchemas.schemas(), PasskeySpec.schemas())
  end

  defp op(summary, tag, opts) do
    status = Keyword.get(opts, :status, "200")
    response = Keyword.fetch!(opts, :response)
    errors = Map.new(Keyword.get(opts, :errors, %{}), fn {code, desc} -> {code, %{"description" => desc}} end)

    base = %{
      "summary" => summary,
      "tags" => [tag],
      "security" => Keyword.fetch!(opts, :security),
      "description" => Keyword.fetch!(opts, :description),
      "responses" =>
        Map.merge(
          %{
            status => %{"description" => "Success", "content" => %{"application/json" => %{"schema" => ref(response)}}},
            "400" => %{"description" => "Bad request"},
            "401" => %{"description" => "Unauthorized"},
            "403" => %{"description" => "Forbidden"},
            "404" => %{"description" => "Not found"},
            "422" => %{"description" => "Validation error"}
          },
          errors
        )
    }

    base =
      case Keyword.get(opts, :parameters) do
        nil -> base
        params -> Map.put(base, "parameters", params)
      end

    case Keyword.get(opts, :body) do
      nil ->
        base

      schema ->
        Map.put(base, "requestBody", %{
          "required" => Keyword.get(opts, :required_body, true),
          "content" => %{"application/json" => %{"schema" => ref(schema)}}
        })
    end
  end

  defp user_bound_security, do: [%{"bearerAuth" => []}, %{"apiKeyAuth" => []}]
  defp interactive_security, do: [%{"sessionAuth" => []}, %{"bearerAuth" => []}]
  defp interactive_mutation_security, do: [session_mutation_requirement(), %{"bearerAuth" => []}]
  defp sudo_security, do: [session_mutation_requirement()]
  defp session_mutation_requirement, do: %{"sessionAuth" => [], "csrfToken" => []}

  defp id_param, do: %{"$ref" => "#/components/parameters/IdPathParam"}

  defp path_param(name, schema) do
    %{"name" => name, "in" => "path", "required" => true, "schema" => schema}
  end

  defp query_param(name, schema, required \\ false) do
    %{"name" => name, "in" => "query", "required" => required, "schema" => schema}
  end
end
