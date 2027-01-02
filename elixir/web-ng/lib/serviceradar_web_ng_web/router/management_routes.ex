defmodule ServiceRadarWebNGWeb.Router.ManagementRoutes do
  @moduledoc false

  import ServiceRadarWebNGWeb.Router.RouteGroup

  defroutes do
    # CLI sessions management requires active user-bound credentials (rejects static API keys).
    scope "/api/v1", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :configuration_api])

      get("/cli-sessions", CliSessionController, :index)
      delete("/cli-sessions/:jti", CliSessionController, :delete)

      get("/settings/runtime-features", RuntimeFeatureSettingsController, :index)
      get("/settings/runtime-features/:group", RuntimeFeatureSettingsController, :show)
      patch("/settings/runtime-features/:group", RuntimeFeatureSettingsController, :update)
    end

    scope "/api/v1", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :configuration_api, :rate_limit_api_user])

      get("/devices/:uid/location", DeviceLocationController, :show)
      patch("/devices/:uid/location", DeviceLocationController, :update)
      delete("/devices/:uid/location", DeviceLocationController, :delete)
    end

    scope "/api/v1", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_auth, :rate_limit_api_user])

      get("/topology/replay", TopologyController, :replay)
    end

    scope "/api/v1", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :rate_limit_api_user])

      get("/visibility/summary", PassiveVisibilityController, :summary)
      get("/visibility/protocols", PassiveVisibilityController, :protocols)
      get("/visibility/classification", PassiveVisibilityController, :classification)
      get("/visibility/fingerprints", PassiveVisibilityController, :fingerprints)
      get("/visibility/sensors", PassiveVisibilityController, :sensors)
      get("/visibility/changes", PassiveVisibilityController, :changes)
      get("/devices/:uid/visibility", PassiveVisibilityController, :device_visibility)

      get("/transceivers", OpticalHealthController, :index)
      get("/optical-health", OpticalHealthController, :index)
      get("/devices/:uid/optical-health", OpticalHealthController, :device)
      get("/devices/:uid/hardware-health", DeviceHardwareController, :hardware_health)
      get("/devices/:uid/sensors", DeviceHardwareController, :sensors)
      get("/devices/:uid/hardware-entities", DeviceHardwareController, :hardware_entities)
      get("/devices/:uid/hardware-resources", DeviceHardwareController, :hardware_resources)
      get("/devices/:uid/availability-heatmap", DeviceHardwareController, :availability_heatmap)

      # Routing control-plane observability (observability.events.view)
      get("/routing/bgp", RoutingController, :bgp)
      get("/routing/igp", RoutingController, :igp)
      get("/routing/bfd", RoutingController, :bfd)
      get("/routing/l2vpn", RoutingController, :l2vpn)

      # Persisted L2 switching inventory and Subnet Explorer (devices.view)
      get("/l2/vlans", L2InventoryController, :vlans)
      get("/l2/stp", L2InventoryController, :stp)
      get("/l2/arp", L2InventoryController, :arp)
      get("/l2/fdb", L2InventoryController, :fdb)
      get("/l2/lags", L2InventoryController, :lags)
      get("/ipam/subnets", SubnetExplorerController, :explore)
      get("/subnets/explore", SubnetExplorerController, :explore)

      # Traffic Accounting & 95th-Percentile Billing + Datacenter Power JSON APIs
      get("/billing/accounts", AccountingController, :index_accounts)
      post("/billing/accounts", AccountingController, :create_account)
      get("/billing/accounts/:id", AccountingController, :show_account)
      patch("/billing/accounts/:id", AccountingController, :update_account)
      delete("/billing/accounts/:id", AccountingController, :delete_account)
      post("/billing/accounts/:id/ports", AccountingController, :add_port)
      delete("/billing/accounts/:id/ports/:port_id", AccountingController, :remove_port)
      get("/billing/accounts/:id/periods", AccountingController, :list_periods)
      post("/billing/accounts/:id/periods/finalize", AccountingController, :finalize_period)
      post("/billing/periods/:id/send", AccountingController, :send_statement)

      get("/accounting/backbone-groups", AccountingController, :list_backbone_groups)
      post("/accounting/backbone-groups", AccountingController, :create_backbone_group)
      get("/accounting/backbone-groups/:id/series", AccountingController, :backbone_group_series)
      get("/accounting/interfaces/:uid/dual-axis", AccountingController, :interface_dual_axis)
      post("/accounting/billing-periods/:id/email-statement", AccountingController, :send_statement)

      get("/devices/:uid/power", PowerController, :device_power)
      get("/power/topology", PowerController, :topology)
      get("/power/topology/edges", PowerController, :list_edges)
      post("/power/topology/edges", PowerController, :create_edge)
      patch("/power/topology/edges/:id", PowerController, :update_edge)
      delete("/power/topology/edges/:id", PowerController, :delete_edge)
      get("/power/accounts", PowerController, :list_accounts)
      post("/power/accounts", PowerController, :create_account)
      patch("/power/accounts/:id", PowerController, :update_account)
      get("/power/billing-accounts", PowerController, :list_accounts)
      post("/power/billing-accounts", PowerController, :create_account)
      patch("/power/billing-accounts/:id", PowerController, :update_account)
      get("/power/billing-accounts/:id/periods", PowerController, :list_periods)
      post("/power/billing-accounts/:id/periods/finalize", PowerController, :finalize_period)
      post("/power/billing-periods/:id/send", PowerController, :send_statement)
    end

    # Binary PDF statement downloads accept `application/pdf` without JSON-only negotiation.
    scope "/api/v1", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_auth_any_format, :rate_limit_api_user])

      get("/billing/periods/:id/statement.pdf", AccountingController, :download_statement_pdf)
      get("/power/billing-periods/:id/statement.pdf", PowerController, :download_statement_pdf)
    end

    scope "/api/v1", ServiceRadarWebNGWeb do
      pipe_through([:api_auth, :rate_limit_api_user, :interactive_user_only])

      get("/user/passkeys", PasskeyController, :index)
      patch("/user/passkeys/:id", PasskeyController, :rename)
      delete("/user/passkeys/:id", PasskeyController, :delete)
      post("/user/passkeys/registration/options", PasskeyController, :registration_options)
      post("/user/passkeys/registration/finish", PasskeyController, :registration_finish)
      get("/auth/passkey-policy", PasskeyController, :policy)
      put("/auth/passkey-policy", PasskeyController, :update_policy)
      delete("/users/:id/passkeys", PasskeyController, :clear)
    end

    # Interactive-user-only self-service, MCP session, and mobile device APIs (M3.3).
    # Explicitly rejects `typ: "api"` OAuth tokens and static API keys.
    scope "/api/v1", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_auth, :rate_limit_api_user, :interactive_user_only])

      get("/mcp-sessions", McpSessionController, :index)
      delete("/mcp-sessions/:id", McpSessionController, :delete)

      get("/mobile-devices", MobileDeviceController, :index)
      get("/mobile-devices/setup", MobileDeviceController, :setup)
      delete("/mobile-devices/:id", MobileDeviceController, :delete)

      get("/user/preferences", UserPreferencesController, :show)
      patch("/user/preferences", UserPreferencesController, :update)
      put("/user/email", UserPreferencesController, :update_email)
      put("/user/password", UserPreferencesController, :update_password)

      get("/user/api-credentials", UserApiCredentialController, :index)
      post("/user/api-credentials", UserApiCredentialController, :create)
      post("/user/api-credentials/:id/revoke", UserApiCredentialController, :revoke)
      delete("/user/api-credentials/:id", UserApiCredentialController, :delete)

      get("/user/docs-search-credentials", UserApiCredentialController, :index_docs_search)
      post("/user/docs-search-credentials", UserApiCredentialController, :create_docs_search)
      post("/user/docs-search-credentials/:id/rotate", UserApiCredentialController, :rotate_docs_search)
      post("/user/docs-search-credentials/:id/revoke", UserApiCredentialController, :revoke_docs_search)
      delete("/user/docs-search-credentials/:id", UserApiCredentialController, :delete_docs_search)
    end

    scope "/api/admin/notifications", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :configuration_api])

      get("/channels", NotificationChannelController, :index)
      post("/channels/test-send", NotificationChannelController, :test_send_unsaved)
      get("/channels/:id", NotificationChannelController, :show)
      post("/channels", NotificationChannelController, :create)
      patch("/channels/:id", NotificationChannelController, :update)
      post("/channels/:id/enable", NotificationChannelController, :enable)
      post("/channels/:id/disable", NotificationChannelController, :disable)
      post("/channels/:id/test-send", NotificationChannelController, :test_send)
      delete("/channels/:id", NotificationChannelController, :delete)

      get("/silences", NotificationSilenceController, :index)
      get("/silences/:id", NotificationSilenceController, :show)
      post("/silences", NotificationSilenceController, :create)
      patch("/silences/:id", NotificationSilenceController, :update)
      post("/silences/:id/cancel", NotificationSilenceController, :cancel)
      delete("/silences/:id", NotificationSilenceController, :delete)

      get("/providers", NotificationProviderController, :index)
      post("/providers/upload", NotificationProviderController, :upload)
      get("/providers/:id", NotificationProviderController, :show)
      post("/providers/:id/enable", NotificationProviderController, :enable)
      post("/providers/:id/disable", NotificationProviderController, :disable)
      get("/providers/:id/versions", NotificationProviderController, :versions)
      post("/providers/:id/rollback", NotificationProviderController, :rollback)

      get("/routes", NotificationRouteController, :index)
      post("/routes/reorder", NotificationRouteController, :reorder)
      post("/routes/preview", NotificationRouteController, :preview)
      get("/routes/:id", NotificationRouteController, :show)
      post("/routes", NotificationRouteController, :create)
      patch("/routes/:id", NotificationRouteController, :update)
      post("/routes/:id/enable", NotificationRouteController, :enable)
      post("/routes/:id/disable", NotificationRouteController, :disable)
      delete("/routes/:id", NotificationRouteController, :delete)

      get("/escalation-policies", NotificationEscalationController, :index_policies)
      get("/escalation-policies/:id", NotificationEscalationController, :show_policy)
      post("/escalation-policies", NotificationEscalationController, :create_policy)
      patch("/escalation-policies/:id", NotificationEscalationController, :update_policy)
      post("/escalation-policies/:id/enable", NotificationEscalationController, :enable_policy)
      post("/escalation-policies/:id/disable", NotificationEscalationController, :disable_policy)
      delete("/escalation-policies/:id", NotificationEscalationController, :delete_policy)

      post(
        "/escalation-policies/:policy_id/steps/reorder",
        NotificationEscalationController,
        :reorder_steps
      )

      post(
        "/escalation-policies/:policy_id/steps",
        NotificationEscalationController,
        :create_step
      )

      patch(
        "/escalation-policies/:policy_id/steps/:id",
        NotificationEscalationController,
        :update_step
      )

      delete(
        "/escalation-policies/:policy_id/steps/:id",
        NotificationEscalationController,
        :delete_step
      )

      get(
        "/escalation-policies/:policy_id/steps/:step_id/channels",
        NotificationEscalationController,
        :index_step_channels
      )

      post(
        "/escalation-policies/:policy_id/steps/:step_id/channels",
        NotificationEscalationController,
        :attach_channel
      )

      delete(
        "/escalation-policies/:policy_id/steps/:step_id/channels/:channel_id",
        NotificationEscalationController,
        :detach_channel
      )

      get("/deliveries", NotificationDeliveryController, :index)
      get("/deliveries/:id", NotificationDeliveryController, :show)
    end

    scope "/api/admin", ServiceRadarWebNGWeb.Api do
      pipe_through(:api_key_auth)

      get("/managed-components/bootstrap", ManagedComponentController, :bootstrap)
      post("/managed-components", ManagedComponentController, :create)
      post("/managed-components/adopt", ManagedComponentController, :adopt)
      get("/managed-components/:id", ManagedComponentController, :show)
      post("/managed-components/:id/rotate", ManagedComponentController, :rotate)
      post("/managed-components/:id/revoke", ManagedComponentController, :revoke)
      post("/managed-components/:id/reenroll", ManagedComponentController, :reenroll)
      post("/managed-components/:id/certificates", ManagedComponentController, :record_successor)
      post("/managed-components/:id/certificates/:fingerprint/revoke", ManagedComponentController, :revoke_certificate)
      post("/nats/certificate-authorization/bootstrap", ManagedComponentController, :bootstrap_nats)

      # Collector package management & unified fleet API
      get("/collectors", CollectorController, :index)
      post("/collectors", CollectorController, :create)
      get("/collectors/grants", CollectorController, :grants)
      get("/collectors/:id", CollectorController, :show)
      get("/collectors/:id/instances", CollectorController, :instances)
      post("/collectors/:id/revoke", CollectorController, :revoke)
      post("/collectors/:id/reenroll", CollectorController, :reenroll)
      post("/collectors/:id/instances/:instance_id/revoke", CollectorController, :revoke_instance)

      # NATS account & credentials
      get("/nats/account", CollectorController, :account_status)
      get("/nats/credentials", CollectorController, :credentials)

      # Edge sites (NATS leaf servers)
      get("/edge-sites", EdgeSiteController, :index)
      post("/edge-sites", EdgeSiteController, :create)
      get("/edge-sites/:id", EdgeSiteController, :show)
      delete("/edge-sites/:id", EdgeSiteController, :delete)
      post("/edge-sites/:id/bundle", EdgeSiteController, :bundle)
      post("/edge-sites/:id/nats-leaf-addon", EdgeSiteController, :deploy_nats_leaf_addon)

      # Agent views and operator lifecycle actions for the CLI
      get("/agents", AdminAgentController, :index)
      get("/agents/edge-pipeline-readiness", AdminAgentController, :edge_pipeline_readiness)
      post("/agents/:uid/retire", AdminAgentController, :retire)
      delete("/agents/:uid", AdminAgentController, :delete)
      get("/version", ProductVersionController, :show)

      # Operator job catalog and edge dead-letter inventory reads
      get("/jobs", AdminJobController, :index)
      get("/edge/dead-letters", DeadLetterController, :index)
    end

    ## CLI plugin publish (stage + bundle upload token).
    # A sibling of the /api/admin block above so the publish-scope pipeline gates
    # only these two write calls. `GET /plugin-packages/:id` deliberately stays in
    # the general block: it is read-only, a session viewer holds `plugins.view`
    # rather than `plugins.stage`. Narrow-scoped CLI tokens still reach it only
    # via `Auth.NarrowScopes`.
    scope "/api/admin", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_key_auth, :require_plugin_publish_scope, :large_json_body])

      post("/plugin-packages", PluginPackageController, :create)
      post("/plugin-packages/:id/upload-url", PluginPackageController, :upload_url)
    end

    # Edge package download - token-gated (no session auth required)
    # This allows CLI tools to download packages using only the download token
    scope "/api/admin", ServiceRadarWebNGWeb.Api do
      pipe_through(:api_token_auth)

      post("/edge-packages/:id/download", EdgeController, :download)
      post("/collectors/:id/download", CollectorController, :download)
    end

    # Edge package bundle download - public endpoint with token in header/body
    # Allows one-liner curl commands for zero-touch provisioning without URL token leakage
    scope "/api", ServiceRadarWebNGWeb.Api do
      pipe_through(:api)

      post("/edge/gnmi/credentials/redeem", GnmiEdgeCredentialController, :redeem)
      post("/edge-packages/:id/bundle", EdgeController, :bundle)
      post("/collectors/enroll/attested", CollectorEnrollmentController, :enroll_attested)
      post("/collectors/renew", CollectorEnrollmentController, :renew)
      post("/collectors/:id/bundle", CollectorController, :bundle)
      put("/plugin-packages/:id/blob", PluginPackageController, :upload_blob)
      post("/plugin-packages/:id/blob/download", PluginPackageController, :download_blob)
      post("/addon-packages/:id/blob/download", AddonPackageController, :download_blob)
    end

    # OpenAPI spec — authenticated (session cookie OR bearer). Defined before the
    # JSON:API data forward below so `/api/v2/open_api` resolves here.
    scope "/api/v2", ServiceRadarWebNGWeb.Api do
      pipe_through(:api_docs_spec)

      get("/open_api", OpenApiV2Controller, :show)
    end

    # Declarative service and posture checks REST/JSON API (`/api/v2/declarative-checks*`).
    # Defined before the JSON:API data forward below so `/api/v2/declarative-checks`
    # resolves here, authenticated via session cookie or bearer token with per-user API
    # rate limiting and per-action RBAC (`declarative_checks.view|manage|evaluate`).
    scope "/api/v2", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_auth, :rate_limit_api_user, :large_json_body])

      get("/geocode/suggest", GeocodeController, :suggest)

      get("/declarative-checks", DeclarativeCheckController, :index)
      post("/declarative-checks", DeclarativeCheckController, :create)
      post("/declarative-checks/import", DeclarativeCheckController, :import_check)
      post("/declarative-checks/test-run", DeclarativeCheckController, :test_run_inline)
      get("/declarative-checks/:slug", DeclarativeCheckController, :show)
      put("/declarative-checks/:slug", DeclarativeCheckController, :update)
      delete("/declarative-checks/:slug", DeclarativeCheckController, :delete)
      get("/declarative-checks/:slug/export", DeclarativeCheckController, :export)
      post("/declarative-checks/:slug/test-run", DeclarativeCheckController, :test_run)

      # Solution Packs Catalog, Signed Release Catalogs, and HTTPS GitOps REST API (`/api/v2/catalog/*`)
      get("/catalog/packs", SolutionPackController, :index)
      post("/catalog/packs/import", SolutionPackController, :import_pack)
      get("/catalog/packs/:slug", SolutionPackController, :show)
      post("/catalog/packs/:slug/install", SolutionPackController, :install)
      post("/catalog/packs/:slug/stage-dashboard-packages", SolutionPackController, :stage_dashboard_packages)
      get("/catalog/repositories", SolutionPackController, :list_repositories)
      post("/catalog/repositories", SolutionPackController, :create_repository)
      put("/catalog/repositories/:id", SolutionPackController, :update_repository)
      delete("/catalog/repositories/:id", SolutionPackController, :delete_repository)
      post("/catalog/repositories/:id/sync", SolutionPackController, :sync_repository)
      post("/catalog/repositories/:id/gitops/push", SolutionPackController, :gitops_push)
      post("/catalog/repositories/:id/gitops/pull", SolutionPackController, :gitops_pull)
    end

    # Solution Pack exports return `.srpack` (`application/octet-stream`) by default
    # as well as JSON; `:api_auth`'s `accepts(["json"])` rejects
    # `Accept: application/octet-stream` with 406.
    scope "/api/v2", ServiceRadarWebNGWeb.Api do
      pipe_through([:api_auth_any_format, :rate_limit_api_user, :large_json_body])

      post("/catalog/packs/export", SolutionPackController, :export_custom)
      get("/catalog/packs/:slug/export", SolutionPackController, :export)
    end

    # Interactive docs UIs — authenticated internal tools.
    #
    # SwaggerUI is an RBAC-backed API console: because the user is already logged
    # in to web-ng, "Try it out" runs AS THE LOGGED-IN USER with zero token
    # wrangling. `with_credentials: true` makes SwaggerUI send the request with
    # same-origin credentials (the session cookie), and the plug's built-in
    # request interceptor attaches the `x-csrf-token` header for same-origin
    # requests. So calls to `/api/*` and `/api/v2/*` authenticate via the user's
    # session and are authorized by each resource's Ash policies (RBAC). The spec
    # served at `/api/v2/open_api` drops the global bearer-auth requirement, so the
    # "Authorize / paste JWT" step is not required (it remains an optional fallback
    # via `persist_authorization`).
    scope "/api/v2" do
      pipe_through(:api_docs_ui)

      forward("/swaggerui", OpenApiSpex.Plug.SwaggerUI,
        path: "/api/v2/open_api",
        default_model_expand_depth: 4,
        with_credentials: true,
        persist_authorization: true,
        csp_nonce_assign_key: %{script: :csp_nonce}
      )

      forward("/redoc", Redoc.Plug.RedocUI, spec_url: "/api/v2/open_api")
    end

    # Ash JSON:API v2 DATA endpoints (`/api/v2/<resource>`).
    #
    # The pipeline sets the Ash actor (from a session cookie or bearer token) but
    # does NOT require authentication at the router layer: access is gated by each
    # resource's Ash policies. Every JSON:API-exposed resource uses
    # `authorizers: [Ash.Policy.Authorizer]` with read policies that require a
    # viewer role or an explicit permission, and Ash forbids by default, so a nil
    # (unauthenticated) actor reads nothing. The OpenAPI spec is NOT served here —
    # it is gated separately above (`/api/v2/open_api`).
    scope "/api/v2" do
      pipe_through(:ash_json_api)

      forward("/", ServiceRadarWebNGWeb.AshJsonApiRouter)
    end
  end
end
