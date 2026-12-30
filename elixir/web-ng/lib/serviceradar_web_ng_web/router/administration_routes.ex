defmodule ServiceRadarWebNGWeb.Router.AdministrationRoutes do
  @moduledoc false

  defmacro routes do
    quote location: :keep do
      # The iOS and Android apps. A new route also needs an entry in the `mobile`
      # allowlist of `Auth.NarrowScopes`, or the apps' tokens cannot reach it.
      scope "/api/mobile/v1", ServiceRadarWebNGWeb.Api do
        pipe_through([:api_auth, :rate_limit_api_user])

        get("/bootstrap", MobileController, :bootstrap)
        get("/dashboards", MobileDashboardController, :index)
        get("/dashboards/search", MobileDashboardController, :search)
        post("/dashboards/favorite", MobileDashboardController, :favorite)
        get("/dashboards/authored/:id", MobileDashboardController, :show)
        post("/dashboards/authored/:id/panels/:panel_id/data", MobileDashboardController, :panel_data)
        get("/dashboards/package/:slug", MobileDashboardController, :show_package)
        post("/dashboards/package/:slug/panels/:panel_id/data", MobileDashboardController, :package_panel_data)
        post("/alerts/bulk/acknowledge", AlertBulkController, :acknowledge)
        post("/alerts/bulk/snooze", AlertBulkController, :snooze)
        post("/alerts/bulk/unsnooze", AlertBulkController, :unsnooze)
        post("/alerts/:id/acknowledge", MobileAlertController, :acknowledge)
        post("/alerts/:id/snooze", MobileAlertController, :snooze)
        post("/alerts/:id/unsnooze", MobileAlertController, :unsnooze)
        post("/alerts/:id/resolve", MobileAlertController, :resolve)
        post("/diagnostics/mtr", MtrController, :create)
        post("/diagnostics/mtr/bulk", MtrController, :bulk)
        post("/cameras/:camera_source_id/playback", MobileCameraPlaybackController, :create)
        get("/cameras/:camera_source_id/ptz", MobileCameraPtzController, :show)
        post("/cameras/:camera_source_id/ptz/move", MobileCameraPtzController, :move)
        post("/cameras/:camera_source_id/ptz/hold", MobileCameraPtzController, :hold)
        post("/cameras/:camera_source_id/ptz/stop", MobileCameraPtzController, :stop)
        post("/cameras/:camera_source_id/ptz/preset", MobileCameraPtzController, :preset)
        post("/cameras/:camera_source_id/ptz/release", MobileCameraPtzController, :release)
      end

      # Fetched by a phone's video player, which has only the ticket in the address.
      scope "/api/mobile/v1/media", ServiceRadarWebNGWeb.Api do
        pipe_through([:camera_media_ticket, :rate_limit_api_user])

        get("/cameras/:camera_source_id/playlist.m3u8", MobileCameraPlaybackController, :playlist)
        get("/cameras/:camera_source_id/blocks/:entry_id/init", MobileCameraPlaybackController, :init_object)
        get("/cameras/:camera_source_id/blocks/:entry_id/fragments/:index", MobileCameraPlaybackController, :fragment)
      end

      scope "/api/mobile/v1", ServiceRadarWebNGWeb.Api do
        pipe_through([:api_auth_any_format, :rate_limit_api_user])

        post("/dashboards/package/:slug/panels/:panel_id/layers/:layer_id/data", MobileDashboardController, :layer_data)
      end

      scope "/api", ServiceRadarWebNGWeb.Api do
        pipe_through([:api_auth_any_format, :rate_limit_api_user])

        get("/horizon/:version/*path", HorizonProxyController, :proxy)
        post("/horizon/:version/*path", HorizonProxyController, :proxy)
        patch("/horizon/:version/*path", HorizonProxyController, :proxy)
        delete("/horizon/:version/*path", HorizonProxyController, :proxy)

        get("/dashboards/:slug/proxy/*path", DashboardProxyController, :proxy)
        post("/dashboards/:slug/proxy/*path", DashboardProxyController, :proxy)
        patch("/dashboards/:slug/proxy/*path", DashboardProxyController, :proxy)
        delete("/dashboards/:slug/proxy/*path", DashboardProxyController, :proxy)
      end

      # Admin API (session/JWT auth)
      scope "/.well-known/serviceradar", ServiceRadarWebNGWeb do
        get("/certificate-policy", CertificatePolicyController, :show)
      end

      scope "/api/admin", ServiceRadarWebNGWeb.Api do
        pipe_through(:api_auth)

        get("/openapi", OpenapiController, :admin)

        get("/users", UserController, :index)
        get("/users/:id", UserController, :show)
        post("/users", UserController, :create)
        patch("/users/:id", UserController, :update)
        post("/users/:id/deactivate", UserController, :deactivate)
        post("/users/:id/reactivate", UserController, :reactivate)
        post("/users/:id/local-login", UserController, :set_local_login)

        # The provider applications whose signatures authorise an inbound
        # notification callback (task 4.3.1a). Authorisation is the resource's own
        # `notifications.providers.manage` policy, reached through the request scope.
        get("/notification-callback-apps", NotificationCallbackAppController, :index)
        post("/notification-callback-apps", NotificationCallbackAppController, :create)

        post(
          "/notification-callback-apps/:id/rotate-secret",
          NotificationCallbackAppController,
          :rotate_secret
        )

        delete("/notification-callback-apps/:id", NotificationCallbackAppController, :delete)

        get("/authorization-settings", AuthorizationSettingsController, :show)
        put("/authorization-settings", AuthorizationSettingsController, :update)
        get("/bmp-settings", BmpSettingsController, :show)
        put("/bmp-settings", BmpSettingsController, :update)

        get("/role-profiles/catalog", RoleProfileController, :catalog)
        get("/role-profiles", RoleProfileController, :index)
        get("/role-profiles/:id", RoleProfileController, :show)
        post("/role-profiles", RoleProfileController, :create)
        patch("/role-profiles/:id", RoleProfileController, :update)
        delete("/role-profiles/:id", RoleProfileController, :delete)
        get("/device-group-grants", DeviceGroupGrantController, :index)
        get("/device-group-grants/:id", DeviceGroupGrantController, :show)
        post("/device-group-grants", DeviceGroupGrantController, :create)
        patch("/device-group-grants/:id", DeviceGroupGrantController, :update)
        delete("/device-group-grants/:id", DeviceGroupGrantController, :delete)
        get("/camera-analysis-workers", CameraAnalysisWorkerController, :index)
        get("/camera-analysis-workers/:id", CameraAnalysisWorkerController, :show)
        post("/camera-analysis-workers", CameraAnalysisWorkerController, :create)
        patch("/camera-analysis-workers/:id", CameraAnalysisWorkerController, :update)
        post("/camera-analysis-workers/:id/enable", CameraAnalysisWorkerController, :enable)
        post("/camera-analysis-workers/:id/disable", CameraAnalysisWorkerController, :disable)
        get("/remote-access/desktop-targets", RemoteAccessDesktopTargetController, :admin_index)
        post("/remote-access/desktop-targets", RemoteAccessDesktopTargetController, :admin_create)
        get("/remote-access/desktop-targets/:id", RemoteAccessDesktopTargetController, :admin_show)
        patch("/remote-access/desktop-targets/:id", RemoteAccessDesktopTargetController, :admin_update)
        post("/remote-access/desktop-targets/:id/enable", RemoteAccessDesktopTargetController, :admin_enable)
        post("/remote-access/desktop-targets/:id/disable", RemoteAccessDesktopTargetController, :admin_disable)

        post("/topology/route-analysis", TopologyController, :route_analysis)
      end

      scope "/api/v1/rum", ServiceRadarWebNGWeb.Api do
        pipe_through(:rum_session_summary_api)

        post("/session-summary", RumSessionSummaryController, :show)
      end

      scope "/api/v1/docs", ServiceRadarWebNGWeb.Api do
        pipe_through(:docs_search_api)

        post("/search", DocsSearchController, :search)
      end

      # Ad-hoc scan API for external tools (API key or bearer token auth)
      scope "/api/v1", ServiceRadarWebNGWeb.Api do
        pipe_through([:api_key_auth, :large_json_body])

        post("/scans", ScanController, :create)
        get("/scans/:id", ScanController, :show)
        get("/scans/:id/results", ScanController, :results)

        post("/validation-runs", ValidationRunController, :create)
        get("/validation-runs/:id", ValidationRunController, :show)
        get("/validation-runs/:id/results", ValidationRunController, :results)

        # Address -> device uid, without the probe. A validation run also resolves identity,
        # but only as a step before scanning; a caller that wants the id and not the scan
        # had no way to ask for it.
        get("/identity/resolve", IdentityController, :resolve)
        post("/identity/resolve", IdentityController, :resolve_batch)

        # Northbound action catalog read
        get("/northbound-actions", NorthboundActionController, :index)

        # SNMP MIB catalog browser (read-only, snmp.mibs.view)
        get("/snmp/mibs/status", SnmpMibController, :status)
        get("/snmp/mibs/tree", SnmpMibController, :tree)
        get("/snmp/mibs/search", SnmpMibController, :search)
        get("/snmp/mibs/objects/:oid", SnmpMibController, :show_object)

        # On-demand SNMP walk result read (snmp.walk.run)
        get("/snmp/walk/:id", SnmpWalkController, :show)
      end

      # User-bound operator actions (P0 Batch 1: reject static API keys and read-only scopes)
      scope "/api/v1", ServiceRadarWebNGWeb.Api do
        pipe_through([:api_key_auth, :configuration_api])

        post("/devices/:uid/endpoint-inventory/query", EndpointInventoryCommandController, :query)
        post("/endpoint-inventory/cohort-query", EndpointInventoryCommandController, :cohort_query)
        post("/devices/:uid/endpoint-inventory/scan", EndpointInventoryCommandController, :scan)
        post("/northbound-actions/launch", NorthboundActionController, :launch)
        post("/diagnostics/mtr", MtrController, :create)
        post("/diagnostics/mtr/bulk", MtrController, :bulk)
        post("/snmp/walk", SnmpWalkController, :create)
        post("/gnmi/capabilities/probe", GnmiCapabilitiesController, :probe)
        post("/alerts/bulk/acknowledge", AlertBulkController, :acknowledge)
        post("/alerts/bulk/snooze", AlertBulkController, :snooze)
        post("/alerts/bulk/unsnooze", AlertBulkController, :unsnooze)

        # SNMP MIB operator uploads and severity overrides (settings.snmp_mibs.manage)
        get("/snmp/mibs/uploads", SnmpMibController, :list_uploads)
        post("/snmp/mibs/uploads", SnmpMibController, :create_upload)
        post("/snmp/mibs/uploads/rollback", SnmpMibController, :rollback_upload)
        post("/snmp/mibs/uploads/:id/activate", SnmpMibController, :activate_upload)
        delete("/snmp/mibs/uploads/:id", SnmpMibController, :delete_upload)
        put("/snmp/mibs/severities/:oid", SnmpMibController, :put_severity)
        delete("/snmp/mibs/severities/:oid", SnmpMibController, :delete_severity)
      end

      # Edge onboarding admin API (API key or bearer token auth)
      scope "/api/admin", ServiceRadarWebNGWeb.Api do
        pipe_through([:api_key_auth, :large_json_body])

        # Package defaults and templates
        get("/edge-packages/defaults", EdgeController, :defaults)
        get("/component-templates", EdgeController, :templates)

        # Package CRUD
        get("/edge-packages", EdgeController, :index)
        post("/edge-packages", EdgeController, :create)
        get("/edge-packages/:id", EdgeController, :show)
        delete("/edge-packages/:id", EdgeController, :delete)

        # Package events
        get("/edge-packages/:id/events", EdgeController, :events)

        # Package actions
        post("/edge-packages/:id/revoke", EdgeController, :revoke)
        post("/gateways/:gateway_id/agent-certs/:component_id/revoke", EdgeController, :revoke_agent_certificate)

        # Plugin registry
        get("/plugins", PluginController, :index)
        post("/plugins", PluginController, :create)
        get("/plugins/:id", PluginController, :show)
        patch("/plugins/:id", PluginController, :update)

        # Plugin packages
        get("/plugin-packages", PluginPackageController, :index)
        get("/plugin-packages/:id", PluginPackageController, :show)
        post("/plugin-packages/:id/download-url", PluginPackageController, :download_url)
        post("/plugin-packages/:id/approve", PluginPackageController, :approve)
        post("/plugin-packages/:id/deny", PluginPackageController, :deny)
        post("/plugin-packages/:id/revoke", PluginPackageController, :revoke)
        post("/plugin-packages/:id/restage", PluginPackageController, :restage)

        # Plugin assignments
        get("/plugin-assignments", PluginAssignmentController, :index)
        post("/plugin-assignments", PluginAssignmentController, :create)
        get("/plugin-assignments/:id", PluginAssignmentController, :show)
        patch("/plugin-assignments/:id", PluginAssignmentController, :update)
        delete("/plugin-assignments/:id", PluginAssignmentController, :delete)
      end

      # Declarative clients require both token capability and per-resource RBAC.
      scope "/api/admin", ServiceRadarWebNGWeb.Api do
        pipe_through([:api_key_auth, :configuration_api, :large_json_body])

        # Bulk device/camera onboarding (JSON batches; integrates with SRQL credential rules).
        post("/devices/import", DeviceImportController, :create)

        # Unified credentials and Ansible configuration.
        get("/network-credential-secrets", NetworkCredentialSecretController, :index)
        post("/network-credential-secrets", NetworkCredentialSecretController, :create)
        get("/network-credential-secrets/:id", NetworkCredentialSecretController, :show)
        patch("/network-credential-secrets/:id", NetworkCredentialSecretController, :update)
        delete("/network-credential-secrets/:id", NetworkCredentialSecretController, :delete)
        post("/network-credential-secrets/:id/rotate", NetworkCredentialSecretController, :rotate)

        get("/webhook-endpoints", WebhookEndpointController, :index)
        post("/webhook-endpoints", WebhookEndpointController, :create)
        get("/webhook-endpoints/:id", WebhookEndpointController, :show)
        patch("/webhook-endpoints/:id", WebhookEndpointController, :update)
        delete("/webhook-endpoints/:id", WebhookEndpointController, :delete)
        post("/webhook-endpoints/:id/rotate", WebhookEndpointController, :rotate)
        post("/webhook-endpoints/:id/finish-rotation", WebhookEndpointController, :finish_rotation)
        get("/webhook-endpoints/:id/deliveries", WebhookEndpointController, :deliveries)

        get("/network-credential-rules", NetworkCredentialRuleController, :index)
        post("/network-credential-rules", NetworkCredentialRuleController, :create)
        get("/network-credential-rules/:id", NetworkCredentialRuleController, :show)
        patch("/network-credential-rules/:id", NetworkCredentialRuleController, :update)
        delete("/network-credential-rules/:id", NetworkCredentialRuleController, :delete)
        post("/network-credential-rules/:id/enable", NetworkCredentialRuleController, :enable)
        post("/network-credential-rules/:id/disable", NetworkCredentialRuleController, :disable)

        get("/sysmon-profiles", SysmonProfileController, :index)
        post("/sysmon-profiles", SysmonProfileController, :create)
        post("/sysmon-profiles/preview", SysmonProfileController, :preview)
        get("/sysmon-profiles/:id", SysmonProfileController, :show)
        patch("/sysmon-profiles/:id", SysmonProfileController, :update)
        delete("/sysmon-profiles/:id", SysmonProfileController, :delete)

        get("/gnmi-profiles", GnmiProfileController, :index)
        post("/gnmi-profiles", GnmiProfileController, :create)
        post("/gnmi-profiles/sync", GnmiProfileController, :sync)
        post("/gnmi-profiles/preview", GnmiProfileController, :preview)
        get("/gnmi-profiles/:id", GnmiProfileController, :show)
        patch("/gnmi-profiles/:id", GnmiProfileController, :update)
        delete("/gnmi-profiles/:id", GnmiProfileController, :delete)

        get("/gnmi-assignments", GnmiAssignmentController, :index)
        get("/gnmi-assignments/:id", GnmiAssignmentController, :show)

        get("/ansible-controllers", AnsibleControllerController, :index)
        post("/ansible-controllers", AnsibleControllerController, :create)
        get("/ansible-controllers/:id", AnsibleControllerController, :show)
        patch("/ansible-controllers/:id", AnsibleControllerController, :update)
        delete("/ansible-controllers/:id", AnsibleControllerController, :delete)
        get("/ansible-controllers/:id/readiness", AnsibleControllerController, :readiness)
        post("/ansible-controllers/:id/enable", AnsibleControllerController, :enable)
        post("/ansible-controllers/:id/disable", AnsibleControllerController, :disable)

        get("/ansible-repositories", AnsibleRepositoryController, :index)
        post("/ansible-repositories", AnsibleRepositoryController, :create)
        get("/ansible-repositories/:id", AnsibleRepositoryController, :show)
        patch("/ansible-repositories/:id", AnsibleRepositoryController, :update)
        delete("/ansible-repositories/:id", AnsibleRepositoryController, :delete)
        post("/ansible-repositories/:id/sync", AnsibleRepositoryController, :sync)
        get("/ansible-repositories/:id/sync", AnsibleRepositoryController, :sync_status)

        post("/ansible-agent-targets", AnsibleAutomationController, :agent_targets)
        get("/ansible-groups/:id", AnsibleAutomationController, :group)
        get("/ansible-weekly", AnsibleAutomationController, :weekly_list)
        post("/ansible-weekly/prepare", AnsibleAutomationController, :weekly_prepare)
        post("/ansible-weekly", AnsibleAutomationController, :weekly_create)
        delete("/ansible-weekly/:id", AnsibleAutomationController, :weekly_revoke)
        get("/ansible-operations", AnsibleAutomationController, :index)
        post("/ansible-operations/prepare", AnsibleAutomationController, :prepare)
        post("/ansible-operations", AnsibleAutomationController, :create)
        get("/ansible-operations/:id", AnsibleAutomationController, :show)
        post("/ansible-operations/:id/cancel", AnsibleAutomationController, :cancel)
        get("/ansible-memberships", AnsibleAutomationController, :memberships)
        post("/ansible-memberships/:id/approve", AnsibleAutomationController, :approve_membership)
        post("/ansible-memberships/:id/release", AnsibleAutomationController, :release_membership)
        get("/ansible-template-bindings", AnsibleAutomationController, :bindings)
        post("/ansible-template-bindings/prepare", AnsibleAutomationController, :prepare_binding)
        post("/ansible-template-bindings/maintenance/prepare", AnsibleAutomationController, :prepare_maintenance)
        post("/ansible-template-bindings/maintenance", AnsibleAutomationController, :approve_maintenance)
        post("/ansible-template-bindings", AnsibleAutomationController, :create_binding)
        post("/ansible-template-bindings/:id/revoke", AnsibleAutomationController, :revoke_binding)

        # P0 Operator Actions: Oban job triggers, Edge dead-letter replay/purge, Netperf
        post("/jobs/:id/trigger", AdminJobController, :trigger)
        post("/edge/dead-letters/replay", DeadLetterController, :replay)
        post("/edge/dead-letters/purge", DeadLetterController, :purge)

        get("/netperf/policies", NetperfController, :list_policies)
        post("/netperf/policies", NetperfController, :create_policy)
        get("/netperf/policies/:id", NetperfController, :show_policy)
        patch("/netperf/policies/:id", NetperfController, :update_policy)
        delete("/netperf/policies/:id", NetperfController, :delete_policy)
        post("/netperf/policies/:id/enable", NetperfController, :enable_policy)
        post("/netperf/policies/:id/disable", NetperfController, :disable_policy)

        get("/netperf/responders", NetperfController, :list_responders)
        post("/netperf/responders", NetperfController, :create_responder)
        get("/netperf/responders/:id", NetperfController, :show_responder)
        patch("/netperf/responders/:id", NetperfController, :update_responder)
        delete("/netperf/responders/:id", NetperfController, :delete_responder)
        post("/netperf/responders/:id/enable", NetperfController, :enable_responder)
        post("/netperf/responders/:id/disable", NetperfController, :disable_responder)
        post("/netperf/responders/:id/bump-authority-epoch", NetperfController, :bump_authority_epoch)

        get("/netperf/profiles", NetperfController, :list_profiles)
        post("/netperf/profiles", NetperfController, :create_profile)
        get("/netperf/profiles/:id", NetperfController, :show_profile)
        patch("/netperf/profiles/:id", NetperfController, :update_profile)
        delete("/netperf/profiles/:id", NetperfController, :delete_profile)

        post("/netperf/runs", NetperfController, :create_run)

        # Sessions & Identity Security admin/RBAC/audit-attributed routes (M3.3).
        post("/users/:id/password", UserController, :set_password)
        get("/cli-auth-policy", CliAuthPolicyController, :show)
        put("/cli-auth-policy", CliAuthPolicyController, :update)
        get("/auth/lockouts", AuthLockoutController, :index)
        post("/auth/lockouts/:id/unlock", AuthLockoutController, :unlock)
        get("/user-groups", UserGroupController, :index)
        post("/user-groups", UserGroupController, :create)
        patch("/user-groups/:id", UserGroupController, :update)
        delete("/user-groups/:id", UserGroupController, :delete)
        post("/user-groups/:id/members", UserGroupController, :add_member)
        delete("/user-groups/:id/members/:user_id", UserGroupController, :remove_member)
        put("/user-groups/:id/homepage", UserGroupController, :update_homepage)
        put("/user-groups/:id/role-profile", RbacGrantController, :assign_role_profile)
        delete("/user-groups/:id/role-profile", RbacGrantController, :clear_role_profile)
        get("/user-groups/:id/dashboard-grants", RbacGrantController, :list_dashboard_grants)
        post("/user-groups/:id/dashboard-grants", RbacGrantController, :grant_dashboard)
        delete("/user-groups/:id/dashboard-grants/:target_id", RbacGrantController, :revoke_dashboard)
      end
    end
  end
end
