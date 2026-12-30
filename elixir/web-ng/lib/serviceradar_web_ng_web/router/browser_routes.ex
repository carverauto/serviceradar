defmodule ServiceRadarWebNGWeb.Router.BrowserRoutes do
  @moduledoc false

  alias ServiceRadarWebNGWeb.Settings.ShellHook
  alias ServiceRadarWebNGWeb.SignInLimits

  defmacro routes do
    quote location: :keep do
      scope "/", ServiceRadarWebNGWeb do
        pipe_through([:browser, :require_authenticated_user])

        get("/users/settings", PageController, :redirect_to_settings_profile)
        get("/flows", PageController, :redirect_to_observability_flows)
        get("/flows/visualize", PageController, :redirect_to_observability_flows)
        get("/observability/flows", PageController, :redirect_to_observability_flows)
        get("/observability/flows/visualize", PageController, :redirect_to_observability_flows)
        get("/dashboard/:dashboard_id/export.json", AuthoredDashboardExportController, :definition_json)
        get("/dashboards/folders/:folder_id/export.json", DashboardCatalogExportController, :folder_json)
        get("/dashboard/:dashboard_id/panels/:panel_id/export.csv", AuthoredDashboardExportController, :panel_csv)
        get("/scans/:id/export.csv", ScanExportController, :csv)
        get("/scans/:id/export.xlsx", ScanExportController, :xlsx)

        get(
          "/settings/networks/integrations/runs/:id/export.csv",
          ArmisNorthboundRunExportController,
          :csv
        )

        live_session :require_authenticated_user,
          on_mount: [
            {ServiceRadarWebNGWeb.UserAuth, :require_authenticated},
            ShellHook
          ] do
          live("/analytics", AuthoredDashboardLive.Index, :index)
          live("/explore", ExploreLive.Index, :index)
          live("/dashboard", DashboardLive.Index, :index)
          live("/dashboard/new-devices", DeviceLive.Index, :new_devices)
          live("/dashboard/:dashboard_id", AuthoredDashboardLive.Show, :show)
          live("/dashboards", DashboardHubLive.Index, :index)
          live("/dashboards/reports/import", ReportImportLive.Index, :index)
          live("/dashboards/:route_slug", DashboardPackageLive.Show, :show)
          live("/catalog", CatalogLive.Index, :index)
          live("/catalog/:slug", CatalogLive.Index, :show)
          live("/settings/catalog", CatalogLive.Index, :index)
          live("/security", SecurityLive.Index, :index)
          live("/security/threat-intel", Security.ThreatIntelLive.Index, :index)
          live("/devices", DeviceLive.Index, :index)
          live("/devices/wifi", DeviceLive.Wifi, :index)
          live("/devices/identity", IdentityAuditLive.Index, :index)
          live("/devices/deduplication", DeduplicationLive.Index, :index)
          live("/devices/deleted-seen", DeletedDevicesLive.Index, :index)
          live("/devices/:uid", DeviceLive.Show, :show)
          live("/devices/:uid/proxmox-console", ProxmoxConsoleLive.Show, :show)
          live("/devices/:uid/remote-access/ssh", RemoteAccessLive.SSH, :show)
          live("/devices/:uid/remote-access/rdp", RemoteAccessLive.RDP, :show)
          live("/remote-access/targets", RemoteAccessLive.Targets, :index)
          live("/remote-access/applications/:target_id", RemoteAccessLive.Application, :show)
          live("/remote-access/tcp-targets/:target_id", RemoteAccessLive.TCP, :show)
          live("/devices/:device_uid/interfaces/:interface_uid", InterfaceLive.Show, :show)
          live("/interfaces", InterfaceLive.Index, :index)

          # Connected agents view (instance-scoped, visible to all authenticated users)
          live("/agents", AgentLive.Index, :index)
          live("/agents/:uid", AgentLive.Show, :show)

          # Gateways
          live("/gateways", GatewayLive.Index, :index)
          live("/gateways/:gateway_id", GatewayLive.Show, :show)

          # Kubernetes public VIP / Gateway ownership inventory
          live("/inventory/public-endpoints", PublicEndpointsLive.Index, :index)
          live("/inventory/virtualization", VirtualizationLive.Index, :index)
          live("/inventory/software", SoftwareInventoryLive.Index, :index)
          live("/websites", WebPropertyLive.Index, :index)
          live("/websites/:id", WebPropertyLive.Show, :show)
          live("/events", EventLive.Index, :index)
          live("/events/:event_id", EventLive.Show, :show)
          live("/alerts", AlertLive.Index, :index)
          live("/alerts/:alert_id", AlertLive.Show, :show)
          # Unified observability list — path encodes tab intent (URL = intent).
          # Detail routes for metrics/traces keep their :id segments below.
          live("/observability", LogLive.Index, :index)
          live("/observability/logs", LogLive.Index, :logs)
          live("/observability/traces", LogLive.Index, :traces)
          live("/observability/metrics", LogLive.Index, :metrics)
          live("/observability/events", LogLive.Index, :events)
          live("/observability/alerts", LogLive.Index, :alerts)
          live("/observability/netflows", LogLive.Index, :netflows)
          live("/observability/flows/attributed", Flows.AttributedLive, :index)
          live("/observability/bmp", BmpLive.Index, :index)
          live("/observability/bgp", BGPLive.Index, :index)
          live("/observability/anomalies", AnomalyLive.Index, :index)
          live("/observability/health", ObservabilityHealthLive.Index, :index)
          live("/observability/horizon", HorizonLive.Index, :index)
          live("/observability/camera-relays", CameraRelayLive.Index, :index)
          live("/observability/camera-relays/workers", CameraAnalysisWorkerLive.Index, :index)
          live("/observability/camera-analysis-workers", CameraAnalysisWorkerLive.Index, :legacy)
          live("/cameras", CameraLive.Index, :index)
          # Declared before /cameras/:camera_source_id, which would otherwise match it.
          live("/cameras/removed", CameraLive.Removed, :index)
          live("/cameras/:camera_source_id", CameraLive.Show, :show)
          live("/cameras/:camera_source_id/recordings", CameraLive.Recordings, :index)
          live("/observability/metrics/:span_id", MetricLive.Show, :show)
          live("/observability/traces/:trace_id", TraceLive.Show, :show)
          # Legacy alias — same LiveView as /observability/logs
          live("/logs", LogLive.Index, :logs)
          live("/logs/:log_id", LogLive.Show, :show)
          live("/services", ServiceLive.Index, :index)
          live("/services/checks", ServiceLive.Checks, :index)
          live("/services/check", ServiceLive.Show, :show)
          live("/topology", TopologyLive.GodView, :index)
          live("/spatial", SpatialLive.Index, :index)
          live("/netflow-map", MapLive.NetflowMap, :index)
          live("/spatial/field-surveys", SpatialLive.FieldSurveyReview, :index)
          live("/spatial/field-surveys/:session_id", SpatialLive.FieldSurveyReview, :show)

          # Ad-hoc network scan
          live("/scans", ScanLive, :index)

          # MTR Diagnostics
          live("/diagnostics/mtr", DiagnosticsLive.Mtr, :index)
          live("/diagnostics/mtr/compare", DiagnosticsLive.MtrCompare, :compare)
          live("/diagnostics/mtr/:trace_id", DiagnosticsLive.MtrTrace, :show)
          live("/diagnostics/mibs", DiagnosticsLive.Mibs, :index)
          live("/settings/profile", UserLive.Settings, :edit)
          live("/settings/api-credentials", UserLive.ApiCredentials, :index)
          live("/settings/mcp-sessions", Settings.McpSessionsLive, :index)
          live("/settings/mobile-devices", Settings.MobileDevicesLive, :index)
          live("/settings/cli-sessions", Settings.CliSessionsLive, :index)
          live("/oauth/consent", OAuthConsentLive)
          live("/settings/cli-auth", Settings.CliAuthPolicyLive, :index)
          live("/settings/user-groups", Settings.UserGroupsLive, :index)

          live("/settings/audit/events", Settings.AuditLive.Events, :index)
          live("/settings/audit/events/:event_id", Settings.AuditLive.EventShow, :show)
          live("/settings/audit/lockouts", Settings.AuditLive.Lockouts, :index)
          live("/settings/audit/history", Settings.AuditLive.History, :index)
          live("/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email)

          # Cluster visibility; each page requires settings.view
          live("/settings/cluster", Settings.ClusterLive.Index, :index)
          live("/settings/cluster/nodes/:node_name", NodeLive.Show, :show)
          live("/settings/rules", Settings.RulesLive.Index, :index)
          live("/settings/anomaly-detection", Settings.AnomalyDetectionLive, :index)

          # Notification platform. The tab is a nested path segment so it is
          # deep-linkable and shareable; both paths resolve to the same LiveView,
          # and `/settings/notifications` patches to the first permitted tab.
          live("/settings/notifications", Settings.NotificationsLive.Index, :index)
          live("/settings/notifications/:tab", Settings.NotificationsLive.Index, :tab)

          # Network sweep configuration
          live("/settings/networks", Settings.NetworksLive.Index, :index)
          live("/settings/networks/groups/new", Settings.NetworksLive.Index, :new_group)
          live("/settings/networks/groups/:id", Settings.NetworksLive.Index, :show_group)
          live("/settings/networks/groups/:id/edit", Settings.NetworksLive.Index, :edit_group)
          live("/settings/networks/profiles/new", Settings.NetworksLive.Index, :new_profile)
          live("/settings/networks/profiles/:id/edit", Settings.NetworksLive.Index, :edit_profile)
          live("/settings/networks/discovery", Settings.NetworksLive.Index, :discovery)
          live("/settings/networks/discovery/new", Settings.NetworksLive.Index, :new_mapper_job)
          live("/settings/networks/discovery/:id/edit", Settings.NetworksLive.Index, :edit_mapper_job)
          live("/settings/networks/device-enrichment", Settings.DeviceEnrichmentRulesLive, :index)
          live("/settings/networks/hostname-rdns", Settings.DeviceHostnameRdnsLive, :index)
          live("/settings/networks/availability-sources", Settings.AvailabilitySourceProfilesLive, :index)
          live("/settings/networks/inventory-cleanup", Settings.InventoryCleanupLive, :index)
          live("/settings/networks/visibility-profiles", Settings.VisibilityProfilesLive.Index, :index)
          live("/settings/networks/visibility-profiles/new", Settings.VisibilityProfilesLive.Index, :new_profile)
          live("/settings/networks/visibility-profiles/:id/edit", Settings.VisibilityProfilesLive.Index, :edit_profile)
          live("/settings/networks/composite-checks", Settings.CompositeChecksLive.Index, :index)
          live("/settings/networks/composite-checks/new", Settings.CompositeChecksLive.Index, :new)

          live(
            "/settings/networks/composite-checks/:id/edit",
            Settings.CompositeChecksLive.Index,
            :edit
          )

          scope "/settings/declarative-checks", Settings.DeclarativeCheckLive do
            live("/", Index, :index)
            live("/new", Edit, :new)
            live("/:slug", Edit, :edit)
          end

          live("/settings/networks/credentials", Settings.NetworkCredentialRulesLive, :index)
          live("/settings/networks/credentials/new", Settings.NetworkCredentialRulesLive, :new)
          live("/settings/networks/credentials/:id/edit", Settings.NetworkCredentialRulesLive, :edit)
          live("/settings/networks/gnmi", Settings.GnmiProfilesLive.Index, :index)
          live("/settings/networks/gnmi/new", Settings.GnmiProfilesLive.Index, :new_profile)
          live("/settings/networks/gnmi/:id/edit", Settings.GnmiProfilesLive.Index, :edit_profile)
          live("/settings/networks/host-keys", Settings.RemoteAccessHostKeysLive, :index)
          live("/settings/networks/desktop-targets", Settings.RemoteAccessDesktopTargetsLive, :index)
          live("/settings/networks/desktop-targets/new", Settings.RemoteAccessDesktopTargetsLive, :new)
          live("/settings/networks/desktop-targets/:id/edit", Settings.RemoteAccessDesktopTargetsLive, :edit)
          live("/settings/networks/recordings", Settings.RemoteAccessRecordingsLive, :index)
          live("/settings/networks/recordings/:id", Settings.RemoteAccessRecordingsLive, :show)
          live("/settings/networks/bmp", Settings.BmpLive.Index, :index)
          live("/settings/networks/field-survey", Settings.FieldSurveyLive.Index, :index)
          live("/settings/networks/mtr", Settings.MtrProfilesLive.Index, :index)
          live("/settings/networks/mtr/new", Settings.MtrProfilesLive.Index, :new_profile)
          live("/settings/networks/mtr/:id/edit", Settings.MtrProfilesLive.Index, :edit_profile)
          live("/settings/networks/netperf", Settings.NetperfLive.Index, :index)
          live("/settings/networks/netperf/policies/new", Settings.NetperfLive.Index, :new_policy)
          live("/settings/networks/netperf/policies/:id/edit", Settings.NetperfLive.Index, :edit_policy)
          live("/settings/networks/netperf/responders/new", Settings.NetperfLive.Index, :new_responder)
          live("/settings/networks/netperf/responders/:id/edit", Settings.NetperfLive.Index, :edit_responder)
          live("/settings/networks/netperf/profiles/new", Settings.NetperfLive.Index, :new_profile)
          live("/settings/networks/netperf/profiles/:id/edit", Settings.NetperfLive.Index, :edit_profile)

          # Flow settings (directionality + enrichment configuration)
          live("/settings/flows", Settings.NetflowLive.Index, :index)
          live("/settings/flows/new", Settings.NetflowLive.Index, :new)
          live("/settings/flows/:id/edit", Settings.NetflowLive.Index, :edit)
          live("/settings/flows/app-rules/new", Settings.NetflowLive.Index, :new_app_rule)
          live("/settings/flows/app-rules/:id/edit", Settings.NetflowLive.Index, :edit_app_rule)
          live("/settings/mail", Settings.MailLive, :index)
          live("/settings/data-retention", Settings.DataRetentionLive, :index)
          live("/settings/recording", Settings.RecordingLive, :index)
          live("/settings/cameras/metadata", Settings.CameraMetadataLive.Index, :index)

          live("/settings/integrations/webhooks", Settings.WebhooksLive, :index)

          # Integration sources configuration
          live("/settings/networks/integrations", Settings.IntegrationsLive.Index, :index)
          live("/settings/networks/integrations/new", Settings.IntegrationsLive.Index, :new)
          live("/settings/networks/integrations/:id", Settings.IntegrationsLive.Index, :show)
          live("/settings/networks/integrations/:id/edit", Settings.IntegrationsLive.Index, :edit)
          live("/settings/networks/prefix-tags", Settings.PrefixTagsLive, :index)
          live("/settings/networks/threat-intel", Settings.ThreatIntelLive.Index, :index)

          # Security settings
          live(
            "/settings/security/vulnerability-service",
            Settings.SecurityLive.VulnerabilityService,
            :index
          )

          # Sysmon profiles configuration
          live("/settings/sysmon", Settings.SysmonProfilesLive.Index, :index)
          live("/settings/sysmon/new", Settings.SysmonProfilesLive.Index, :new_profile)
          live("/settings/sysmon/:id/edit", Settings.SysmonProfilesLive.Index, :edit_profile)

          # Endpoint inventory settings
          live("/settings/agents/endpoint-inventory", Settings.EndpointInventoryLive.Index, :index)

          # "Send your telemetry" onboarding (OTLP endpoints, ingestion keys,
          # exporter snippets, first-data checker)
          live("/settings/agents/telemetry-onboarding", Settings.TelemetryOnboardingLive, :index)

          # SNMP profiles configuration
          live("/settings/snmp", Settings.SNMPProfilesLive.Index, :index)
          live("/settings/snmp/new", Settings.SNMPProfilesLive.Index, :new_profile)
          live("/settings/snmp/:id/edit", Settings.SNMPProfilesLive.Index, :edit_profile)
          live("/settings/snmp/mibs", Settings.SnmpMibsLive, :index)

          # Agent deployment
          live("/settings/agents/releases", Settings.AgentsLive.Releases, :index)
          live("/settings/agents/edge-pipeline", Settings.AgentsLive.EdgePipelineReadiness, :index)
          live("/settings/agents/deploy", Settings.AgentsLive.Deploy, :index)
          live("/settings/agents/plugins", Plugins.InstalledLive, :index)
          live("/settings/agents/plugins/updates", Plugins.UpdatesLive, :index)
          live("/settings/agents/plugins/catalog", Plugins.CatalogLive, :index)
          live("/settings/agents/plugins/new", Plugins.CatalogLive, :new)
          live("/settings/agents/plugins/:id", Plugins.ShowLive, :show)
          live("/settings/agents/addons", Admin.AddonPackageLive.Index, :index)
          live("/settings/agents/addons/fleet", Admin.AddonFleetLive.Index, :index)
          live("/settings/agents/addons/:id", Admin.AddonPackageLive.Index, :show)
          live("/settings/dashboards/packages", Admin.DashboardPackageLive.Index, :index)
          live("/settings/dashboards/packages/new", Admin.DashboardPackageLive.Index, :new)
          live("/settings/dashboards/packages/:id", Admin.DashboardPackageLive.Index, :show)

          scope "/admin" do
            live("/jobs", Admin.JobLive.Index, :index)
            live("/jobs/:id", Admin.JobLive.Show, :show)
            live("/edge-packages", Admin.EdgePackageLive.Index, :index)
            live("/edge-packages/new", Admin.EdgePackageLive.Index, :new)
            live("/edge-packages/:id", Admin.EdgePackageLive.Index, :show)
            live("/plugins", Plugins.InstalledLive, :index)
            live("/plugins/updates", Plugins.UpdatesLive, :index)
            live("/plugins/catalog", Plugins.CatalogLive, :index)
            live("/plugins/new", Plugins.CatalogLive, :new)
            live("/plugins/:id", Plugins.ShowLive, :show)
            live("/addons", Admin.AddonPackageLive.Index, :index)
            live("/addons/:id", Admin.AddonPackageLive.Index, :show)
            live("/cluster", Admin.ClusterLive.Index, :index)
            live("/collectors", Admin.CollectorLive.Index, :index)
            live("/collectors/:id", Admin.CollectorLive.Index, :show)
            live("/service-certificates", Admin.ManagedComponentsLive.Index, :index)
            live("/edge-sites", Admin.EdgeSitesLive.Index, :index)
            live("/edge-sites/new", Admin.EdgeSitesLive.Index, :new)
            live("/edge-sites/:id", Admin.EdgeSitesLive.Show, :show)
          end

          # Zen Rule Editor - visual JDM editor for rule logic
          live("/settings/rules/zen/new", Settings.ZenRuleEditorLive, :new)
          live("/settings/rules/zen/:id", Settings.ZenRuleEditorLive, :edit)
          live("/settings/rules/zen/clone/:clone_id", Settings.ZenRuleEditorLive, :clone)

          get("/infrastructure", PageController, :redirect_to_settings_cluster)
          get("/infrastructure/nodes/:node_name", PageController, :redirect_to_settings_cluster_node)
        end

        live_session :require_authenticated_user_with_permit,
          on_mount: [
            {ServiceRadarWebNGWeb.UserAuth, :require_authenticated},
            Permit.Phoenix.LiveView.AuthorizeHook,
            ShellHook
          ] do
          # Authentication settings (admin only - enforced by Permit policies)
          live("/settings/authentication", Settings.AuthenticationLive, :index)
          live("/settings/auth/users", Settings.AuthUsersLive, :index)
          live("/settings/auth/users/:id", Settings.AuthUserLive.Show, :show)
          live("/settings/auth/rbac", Settings.RbacLive, :index)
          live("/settings/auth/device-groups", Settings.DeviceGroupsLive, :index)
          live("/settings/auth/authorization", Settings.AuthorizationLive, :index)

          # Ansible settings (controllers, repositories, and retention)
          live("/settings/ansible", Settings.AnsibleLive, :index)

          # Ansible operations (read-only browsing of playbook execution history)
          live("/ansible/operations", AnsibleLive.OperationsIndex, :index)
          live("/ansible/operations/:id", AnsibleLive.OperationsShow, :show)

          # Ansible launch (ad-hoc operation dispatch, takes ?devices=uid1,uid2)
          live("/ansible/launch", AnsibleLive.LaunchLive, :new)

          # Ansible playbook catalog browser (read-only)
          live("/ansible/catalog", AnsibleLive.CatalogIndex, :index)
        end

        post("/users/update-password", UserSessionController, :update_password)
      end

      # Public authentication pages
      scope "/", ServiceRadarWebNGWeb do
        pipe_through(:browser)

        live_session :authentication,
          session: {SignInLimits, :live_session, []},
          on_mount: [{ServiceRadarWebNGWeb.UserAuth, :mount_current_scope}] do
          live("/users/log-in", AuthLive.SignIn, :sign_in)
          live("/auth/local", AuthLive.LocalSignIn, :local_sign_in)
          # CLI device-code approval — handles its own redirect-to-log-in so
          # the user_code stays pinned through authentication.
          live("/cli/auth/device", CliDeviceAuthorizeLive)
          # CLI PKCE consent. The path is the one `serviceradar-cli auth login --web`
          # probes. Logged-out visits redirect to log-in and keep the query.
          live("/api/v1/cli/auth/authorize", CliPkceAuthorizeLive)
        end
      end

      scope "/", ServiceRadarWebNGWeb do
        pipe_through([:browser])

        # Legacy session routes (kept for logout handling)
        delete("/users/log-out", UserSessionController, :delete)
      end
    end
  end
end
