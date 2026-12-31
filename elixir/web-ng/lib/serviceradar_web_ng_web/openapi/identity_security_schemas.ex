defmodule ServiceRadarWebNGWeb.OpenAPI.IdentitySecuritySchemas do
  @moduledoc false

  alias ServiceRadarWebNG.Api.OauthScopes
  alias ServiceRadarWebNGWeb.Auth.NarrowScopes

  def schemas do
    %{
      "MobileDeviceSetup" =>
        object(
          %{"server_url" => %{"type" => "string", "format" => "uri", "maxLength" => 1024}},
          ["server_url"]
        ),
      "CliSession" =>
        object(
          %{
            "jti" => %{"type" => "string"},
            "user_id" => uuid(),
            "client_id" => %{"type" => "string"},
            "scope" => %{"type" => "string"},
            "status" => %{"type" => "string", "enum" => ["active", "revoked", "expired"]},
            "issued_at" => datetime(false),
            "expires_at" => datetime(false),
            "last_used_at" => datetime(true),
            "use_count" => %{"type" => "integer"},
            "revoked_at" => datetime(true),
            "revoked_by" => %{"type" => "string", "nullable" => true}
          },
          ["jti", "client_id", "scope", "status", "issued_at", "expires_at"]
        ),
      "CliSessionList" =>
        object(
          %{
            "scope" => %{"type" => "string", "enum" => ["own", "any"]},
            "sessions" => %{"type" => "array", "items" => ref("CliSession")}
          },
          ["scope", "sessions"]
        ),
      "McpSession" =>
        object(
          %{
            "id" => uuid(),
            "client_id" => %{"type" => "string"},
            "scope" => %{"type" => "string"},
            "auth_method" => %{"type" => "string", "enum" => ["oidc", "password", "passkey", "gateway"]},
            "status" => %{"type" => "string", "enum" => ["active", "revoked"]},
            "inserted_at" => datetime(false),
            "last_used_at" => datetime(true),
            "revoked_at" => datetime(true)
          },
          ["id", "client_id", "scope", "auth_method", "status"]
        ),
      "McpSessionList" =>
        object(
          %{
            "mcp_enabled" => %{"type" => "boolean"},
            "sessions" => %{"type" => "array", "items" => ref("McpSession")}
          },
          ["mcp_enabled", "sessions"]
        ),
      "MobileDevice" =>
        object(
          %{
            "id" => uuid(),
            "name" => %{"type" => "string", "nullable" => true},
            "user_email" => %{"type" => "string", "nullable" => true},
            "auth_method" => %{"type" => "string", "enum" => ["oidc", "password", "passkey"]},
            "signed_in_at" => datetime(false),
            "last_used_at" => datetime(true),
            "status" => %{"type" => "string", "enum" => ["active", "expired", "revoked"]}
          },
          ["id", "auth_method", "signed_in_at", "status"]
        ),
      "MobileDeviceList" =>
        object(
          %{
            "view" => %{"type" => "string", "enum" => ["mine", "all"]},
            "page" => %{"type" => "integer", "minimum" => 1},
            "more" => %{"type" => "boolean"},
            "devices" => %{"type" => "array", "items" => ref("MobileDevice")}
          },
          ["view", "page", "more", "devices"]
        ),
      "CliAuthPolicy" =>
        object(
          %{
            "cli_auth_enabled" => %{"type" => "boolean"},
            "cli_session_ttl_days" => %{"type" => "integer", "minimum" => 1, "maximum" => 365},
            "cli_allowed_scopes" => %{"type" => "array", "items" => %{"type" => "string"}}
          },
          ["cli_auth_enabled", "cli_session_ttl_days", "cli_allowed_scopes"]
        ),
      "CliAuthPolicyUpdate" =>
        object(
          %{
            "cli_auth_enabled" => %{"type" => "boolean"},
            "cli_session_ttl_days" => %{"type" => "integer", "minimum" => 1, "maximum" => 365},
            "cli_allowed_scopes" => %{
              "type" => "array",
              "minItems" => 1,
              "items" => %{"type" => "string", "enum" => Enum.sort(NarrowScopes.cli())}
            }
          },
          []
        ),
      "AuthLockout" =>
        object(
          %{
            "id" => uuid(),
            "actor_id" => %{"type" => "string"},
            "status" => %{"type" => "string", "enum" => ["active", "cleared", "expired"]},
            "reason" => %{"type" => "string", "nullable" => true},
            "locked_by" => %{"type" => "string", "nullable" => true},
            "locked_at" => datetime(false),
            "expires_at" => datetime(true),
            "cleared_at" => datetime(true),
            "cleared_by" => %{"type" => "string", "nullable" => true},
            "clear_reason" => %{"type" => "string", "nullable" => true}
          },
          ["id", "actor_id", "status", "locked_at"]
        ),
      "AuthLockoutList" =>
        object(
          %{"lockouts" => %{"type" => "array", "items" => ref("AuthLockout")}},
          ["lockouts"]
        ),
      "AuthLockoutUnlockRequest" =>
        object(
          %{"reason" => %{"type" => "string", "maxLength" => 256}},
          []
        ),
      "UserGroupMembership" =>
        object(
          %{
            "id" => uuid(),
            "group_id" => uuid(),
            "user_id" => uuid(),
            "role" => %{"type" => "string", "enum" => ["member", "manager"]},
            "source" => %{"type" => "string", "enum" => ["manual", "idp"]},
            "inserted_at" => datetime(false)
          },
          ["id", "group_id", "user_id", "role", "source"]
        ),
      "UserGroup" =>
        object(
          %{
            "id" => uuid(),
            "name" => %{"type" => "string"},
            "description" => %{"type" => "string", "nullable" => true},
            "owner_id" => Map.put(uuid(), "nullable", true),
            "role_profile_id" => Map.put(uuid(), "nullable", true),
            "homepage" => %{"type" => "object", "nullable" => true, "additionalProperties" => true},
            "homepage_choice" => %{"type" => "string"},
            "homepage_priority" => %{"type" => "integer"},
            "audience_gap" => %{"type" => "boolean"},
            "members" => %{"type" => "array", "items" => ref("UserGroupMembership")},
            "inserted_at" => datetime(false),
            "updated_at" => datetime(false)
          },
          ["id", "name", "homepage_priority"]
        ),
      "UserGroupList" => object(%{"groups" => %{"type" => "array", "items" => ref("UserGroup")}}, ["groups"]),
      "UserGroupCreate" =>
        object(
          %{
            "name" => %{"type" => "string", "minLength" => 1},
            "description" => %{"type" => "string", "nullable" => true}
          },
          ["name"]
        ),
      "UserGroupUpdate" =>
        object(
          %{
            "name" => %{"type" => "string", "minLength" => 1},
            "description" => %{"type" => "string", "nullable" => true}
          },
          []
        ),
      "UserGroupMemberAdd" =>
        object(
          %{
            "user_id" => uuid(),
            "role" => %{"type" => "string", "enum" => ["member", "manager"], "default" => "member"}
          },
          ["user_id"]
        ),
      "UserGroupHomepageUpdate" =>
        object(
          %{
            "choice" => %{"type" => "string", "nullable" => true},
            "priority" => %{"type" => "integer", "minimum" => 0, "maximum" => 10_000, "nullable" => true}
          },
          ["choice"]
        ),
      "GroupRoleProfileAssign" => object(%{"role_profile_id" => uuid()}, ["role_profile_id"]),
      "UserGroupRoleProfile" =>
        object(
          %{
            "id" => uuid(),
            "name" => %{"type" => "string"},
            "role_profile_id" => Map.put(uuid(), "nullable", true),
            "updated_at" => datetime(true)
          },
          ["id", "name"]
        ),
      "DashboardGrantRequest" =>
        object(
          %{
            "source" => dashboard_source(),
            "target_id" => uuid()
          },
          ["source", "target_id"]
        ),
      "DashboardAudienceRow" =>
        object(
          %{
            "source" => dashboard_source(),
            "target_id" => uuid(),
            "name" => %{"type" => "string", "nullable" => true},
            "visibility" => %{"type" => "string"},
            "grant_id" => Map.put(uuid(), "nullable", true),
            "access" => %{"type" => "string", "enum" => ["view", "edit"], "nullable" => true}
          },
          ["source", "target_id", "visibility"]
        ),
      "DashboardGrantPage" =>
        object(
          %{
            "group_id" => uuid(),
            "source" => dashboard_source(),
            "before" => %{"type" => "string", "nullable" => true},
            "after" => %{"type" => "string", "nullable" => true},
            "more" => %{"type" => "boolean"},
            "dashboards" => %{"type" => "array", "items" => ref("DashboardAudienceRow")}
          },
          ["group_id", "source", "more", "dashboards"]
        ),
      "DashboardGrantResult" =>
        object(
          %{
            "source" => dashboard_source(),
            "group_id" => uuid(),
            "target_id" => uuid(),
            "visibility" => %{"type" => "string"},
            "grant_id" => Map.put(uuid(), "nullable", true),
            "access" => %{"type" => "string", "nullable" => true},
            "changed" => %{"type" => "boolean"},
            "visibility_changed" => %{"type" => "boolean"}
          },
          ["source", "group_id", "target_id", "changed"]
        ),
      "DashboardGrantRevokeResult" =>
        object(
          %{
            "status" => %{"type" => "string", "enum" => ["revoked", "unchanged"]},
            "source" => dashboard_source(),
            "group_id" => uuid(),
            "target_id" => uuid(),
            "changed" => %{"type" => "boolean"}
          },
          ["status", "source", "group_id", "target_id", "changed"]
        ),
      "UserPreferences" =>
        object(
          %{
            "id" => uuid(),
            "email" => %{"type" => "string", "format" => "email"},
            "display_name" => %{"type" => "string", "nullable" => true},
            "timezone" => %{"type" => "string"},
            "homepage" => %{"type" => "object", "nullable" => true, "additionalProperties" => true},
            "homepage_choice" => %{"type" => "string"},
            "resolved_homepage_path" => %{"type" => "string"},
            "idp_managed_identity" => %{"type" => "boolean"},
            "has_password" => %{"type" => "boolean"},
            "can_change_password" => %{"type" => "boolean"}
          },
          ["id", "email", "timezone", "resolved_homepage_path", "idp_managed_identity"]
        ),
      "UserPreferencesUpdate" =>
        %{
          "timezone" => %{"type" => "string"},
          "homepage_choice" => %{"type" => "string", "nullable" => true}
        }
        |> object([])
        |> Map.put("minProperties", 1),
      "UserEmailUpdate" =>
        object(
          %{
            "email" => %{"type" => "string", "format" => "email"},
            "current_password" => %{"type" => "string"}
          },
          ["email", "current_password"]
        ),
      "UserPasswordUpdate" =>
        object(
          %{
            "current_password" => %{"type" => "string"},
            "password" => %{"type" => "string", "minLength" => 12, "maxLength" => 72},
            "password_confirmation" => %{"type" => "string", "minLength" => 12, "maxLength" => 72}
          },
          ["current_password", "password", "password_confirmation"]
        ),
      "PasswordUpdateResult" =>
        object(
          %{
            "status" => %{"type" => "string", "enum" => ["password_updated"]},
            "sessions_revoked" => %{"type" => "boolean"}
          },
          ["status", "sessions_revoked"]
        ),
      "OAuthClient" =>
        object(
          %{
            "id" => uuid(),
            "name" => %{"type" => "string"},
            "description" => %{"type" => "string", "nullable" => true},
            "secret_prefix" => %{"type" => "string"},
            "secret_version" => %{"type" => "integer"},
            "scopes" => %{"type" => "array", "items" => %{"type" => "string"}},
            "enabled" => %{"type" => "boolean"},
            "revoked_at" => datetime(true),
            "expires_at" => datetime(true),
            "last_used_at" => datetime(true),
            "use_count" => %{"type" => "integer"},
            "status" => %{"type" => "string", "enum" => ["active", "revoked", "expired", "disabled"]},
            "inserted_at" => datetime(false)
          },
          ["id", "name", "secret_prefix", "scopes", "status"]
        ),
      "OAuthClientList" => object(%{"clients" => %{"type" => "array", "items" => ref("OAuthClient")}}, ["clients"]),
      "OAuthClientCreate" =>
        object(
          %{
            "name" => %{"type" => "string", "minLength" => 1},
            "description" => %{"type" => "string", "nullable" => true},
            "scopes" => %{
              "type" => "array",
              "minItems" => 1,
              "items" => %{"type" => "string", "enum" => OauthScopes.names()}
            }
          },
          ["name"]
        ),
      "DocsSearchClientCreate" =>
        object(
          %{
            "name" => %{"type" => "string", "minLength" => 1},
            "description" => %{"type" => "string", "nullable" => true}
          },
          ["name"]
        ),
      "OAuthClientWithSecret" =>
        object(
          %{
            "client" => ref("OAuthClient"),
            "client_secret" => %{"type" => "string"}
          },
          ["client", "client_secret"]
        ),
      "AdminUserSetPassword" =>
        object(
          %{"password" => %{"type" => "string", "minLength" => 12}},
          ["password"]
        ),
      "AdminSetPasswordResult" =>
        object(
          %{
            "status" => %{"type" => "string", "enum" => ["password_updated"]},
            "user_id" => uuid(),
            "sessions_revoked" => %{"type" => "boolean"}
          },
          ["status", "user_id", "sessions_revoked"]
        ),
      "RevokeStatus" =>
        object(
          %{
            "status" => %{"type" => "string", "enum" => ["revoked"]},
            "id" => uuid()
          },
          ["status", "id"]
        ),
      "DeleteStatus" =>
        object(
          %{
            "status" => %{"type" => "string", "enum" => ["deleted"]},
            "id" => uuid()
          },
          ["status", "id"]
        )
    }
  end

  defp object(properties, []) do
    %{"type" => "object", "additionalProperties" => false, "properties" => properties}
  end

  defp object(properties, required) do
    properties
    |> object([])
    |> Map.put("required", required)
  end

  def dashboard_source, do: %{"type" => "string", "enum" => ["authored", "package"]}

  def uuid, do: %{"type" => "string", "format" => "uuid"}
  defp datetime(nullable), do: %{"type" => "string", "format" => "date-time", "nullable" => nullable}
  def ref(name), do: %{"$ref" => "#/components/schemas/#{name}"}
end
