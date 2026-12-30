defmodule ServiceRadarWebNGWeb.Router do
  use ServiceRadarWebNGWeb, :router

  import AshAdmin.Router
  import Oban.Web.Router
  import Phoenix.LiveDashboard.Router
  import ServiceRadarWebNGWeb.UserAuth

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Mcp
  alias ServiceRadarWebNGWeb.KnownBrowser
  alias ServiceRadarWebNGWeb.Plugs.ApiAuth
  alias ServiceRadarWebNGWeb.Plugs.ApiSourceContext
  alias ServiceRadarWebNGWeb.Plugs.ConfineNarrowScope
  alias ServiceRadarWebNGWeb.Plugs.DocsSearchAuth
  alias ServiceRadarWebNGWeb.Plugs.GatewayAuth
  alias ServiceRadarWebNGWeb.Plugs.LargeJsonBody
  alias ServiceRadarWebNGWeb.Plugs.LockoutCheck
  alias ServiceRadarWebNGWeb.Plugs.McpAshContext
  alias ServiceRadarWebNGWeb.Plugs.McpEnabled
  alias ServiceRadarWebNGWeb.Plugs.McpRequirePermission
  alias ServiceRadarWebNGWeb.Plugs.McpRequireUser
  alias ServiceRadarWebNGWeb.Plugs.McpSessionAudit
  alias ServiceRadarWebNGWeb.Plugs.McpWwwAuthenticate
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.Plugs.RateLimit.Bodies
  alias ServiceRadarWebNGWeb.Plugs.RejectDocsSearchToken
  alias ServiceRadarWebNGWeb.Plugs.RejectRumSessionSummaryToken
  alias ServiceRadarWebNGWeb.Plugs.RequireCameraMediaTicket
  alias ServiceRadarWebNGWeb.Plugs.RequireConfigurationScope
  alias ServiceRadarWebNGWeb.Plugs.RequireInteractiveUserSession
  alias ServiceRadarWebNGWeb.Plugs.RequireOauthScope
  alias ServiceRadarWebNGWeb.Plugs.RumSessionSummaryAuth
  alias ServiceRadarWebNGWeb.Plugs.SecurityHeaders
  alias ServiceRadarWebNGWeb.Settings.ShellHook
  alias ServiceRadarWebNGWeb.SignInLimits

  @frame_src if Mix.env() == :dev, do: "'self'", else: "'none'"
  @csp "default-src 'self'; " <>
         "script-src 'self' blob: 'wasm-unsafe-eval'; " <>
         "style-src 'self' 'unsafe-inline'; " <>
         "img-src 'self' data: https://api.mapbox.com https://*.tiles.mapbox.com https://*.tile.openstreetmap.org; " <>
         "font-src 'self' data:; " <>
         "media-src blob: mediastream:; " <>
         "connect-src 'self' https: wss:; " <>
         "worker-src 'self' blob:; " <>
         "child-src blob:; " <>
         "frame-src #{@frame_src}; " <>
         "frame-ancestors 'none'; " <>
         "object-src 'none'; " <>
         "base-uri 'self'; " <>
         "form-action 'self'"

  @api_docs_csp "default-src 'self'; " <>
                  "script-src 'self' blob: 'wasm-unsafe-eval' https://cdnjs.cloudflare.com https://cdn.jsdelivr.net; " <>
                  "style-src 'self' 'unsafe-inline' https://cdnjs.cloudflare.com https://fonts.googleapis.com; " <>
                  "img-src 'self' data: https:; " <>
                  "font-src 'self' data: https://fonts.gstatic.com; " <>
                  "media-src 'none'; " <>
                  "connect-src 'self' https: wss:; " <>
                  "worker-src 'self' blob:; " <>
                  "child-src blob:; " <>
                  "frame-src #{@frame_src}; " <>
                  "frame-ancestors 'none'; " <>
                  "object-src 'none'; " <>
                  "base-uri 'self'; " <>
                  "form-action 'self'"

  # The policy is the @csp attribute, which the scanner cannot evaluate.
  # sobelow_skip ["Config.CSP"]
  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {ServiceRadarWebNGWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers, %{"content-security-policy" => @csp})
    plug(SecurityHeaders, map_tile_origins: true)
    # Passive proxy mode: allow an upstream gateway to authenticate users by
    # injecting a JWT on each request. This plug is a no-op unless
    # auth_settings.mode == passive_proxy.
    plug(GatewayAuth)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
  end

  # Authenticated browser pipeline without content negotiation.
  # Used for binary endpoints where clients may send non-HTML Accept headers.
  # The policy is the @csp attribute, which the scanner cannot evaluate. Every
  # route on this pipeline is a GET, and cross-origin websocket upgrades are
  # refused by `require_same_origin_websocket`.
  # sobelow_skip ["Config.CSP", "Config.CSRF"]
  pipeline :browser_raw_auth do
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_secure_browser_headers, %{"content-security-policy" => @csp})
    plug(SecurityHeaders)
    plug(:require_same_origin_websocket)
    plug(GatewayAuth)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    plug(:require_authenticated_user)
    # Every route on this pipeline is a binary/stream endpoint that upgrades to a
    # websocket. `fetch_current_scope_for_user` performs a sliding-session
    # refresh that dirties the session; without this, the session-cookie
    # `before_send` fires during `Plug.Conn.upgrade_adapter/3` and raises
    # `Plug.Conn.AlreadySentError` (plug 1.20 rejects cookie writes at state
    # `:upgraded`), 500-ing the upgrade so the stream never connects.
    plug(ServiceRadarWebNGWeb.Plugs.IgnoreSessionWrites)
  end

  # Topology HTTP clients need JSON auth failures for both binary snapshots and
  # revision metadata. The controller checks scope and permission after these
  # session plugs; ordinary browser routes retain their login redirects.
  # The policy is the @csp attribute, which the scanner cannot evaluate.
  # sobelow_skip ["Config.CSP"]
  pipeline :topology_api do
    plug(:fetch_session)
    # Session-authenticated, so every state-changing request needs a CSRF token.
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers, %{"content-security-policy" => @csp, "cache-control" => "no-store"})
    plug(SecurityHeaders)
    plug(GatewayAuth)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
  end

  pipeline :api do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(RejectDocsSearchToken)
  end

  pipeline :oauth_token do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
  end

  # Interactive API docs UIs (SwaggerUI / ReDoc). These are internal developer
  # tools, not public pages, so they require an authenticated user session.
  # `require_authenticated_user` redirects unauthenticated browsers to log in.
  # The SwaggerUI mounted on this pipeline is configured as an RBAC-backed API
  # console — see the `/api/v2/swaggerui` route below.
  # The policy is built from @api_docs_csp by `put_api_docs_csp/2` with a
  # per-request script nonce, which the scanner cannot evaluate statically.
  # sobelow_skip ["Config.CSP"]
  pipeline :api_docs_ui do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {ServiceRadarWebNGWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_api_docs_csp)
    plug(SecurityHeaders)
    plug(GatewayAuth)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    plug(:require_authenticated_user)
  end

  # OpenAPI spec (JSON) for the `/api/v2` JSON:API. Authenticated: the spec is an
  # internal developer artifact, not a public document. `fetch_current_scope_for_user`
  # accepts either a browser session cookie (used by the in-app SwaggerUI console)
  # or an `Authorization: Bearer` token, and `require_authenticated_user_api`
  # returns a 401 JSON body (rather than an HTML redirect) for anonymous callers.
  # Its only route is the read-only GET of the OpenAPI document.
  # sobelow_skip ["Config.CSRF"]
  pipeline :api_docs_spec do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(:fetch_session)
    plug(GatewayAuth)
    plug(:fetch_current_scope_for_user)
    plug(:require_authenticated_user_api)
  end

  pipeline :api_auth do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(:fetch_session)
    plug(:skip_csrf_protection_for_bearer_auth)
    plug(:protect_from_forgery)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    plug(:require_authenticated_user_api)
  end

  # Rejects `typ: "api"` OAuth/CLI/mobile bearer tokens and static/Ash API keys,
  # requiring an interactive user session (`typ: "access"`).
  pipeline :interactive_user_only do
    plug(RequireInteractiveUserSession)
  end

  # Signed-in API routes that answer in a format other than JSON: the Horizon
  # and dashboard proxies forward client Accept headers (JSON, Arrow IPC, CSV,
  # gzip), mobile map layers answer an Arrow file, and Solution Pack exports
  # answer `.srpack` (`application/octet-stream`) as well as JSON. Rejecting a
  # non-JSON Accept header with 406 would break them.
  pipeline :api_auth_any_format do
    plug(SecurityHeaders)
    plug(:fetch_session)
    plug(:skip_csrf_protection_for_bearer_auth)
    plug(:protect_from_forgery)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    plug(:require_authenticated_user_api)
  end

  # Browser session keepalive (cookie + CSRF authenticated, JSON error on expiry).
  pipeline :session_keepalive do
    plug(SecurityHeaders)
    plug(:fetch_session)
    plug(:protect_from_forgery)
    plug(GatewayAuth)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    plug(:require_authenticated_user_api)
  end

  pipeline :archive_media_api do
    plug(:accepts, ["mp4", "jpg", "jpeg", "json"])
    plug(SecurityHeaders)
    plug(:fetch_session)
    plug(:skip_csrf_protection_for_bearer_auth)
    plug(:protect_from_forgery)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    plug(:require_authenticated_user_api)
  end

  # Reads no session, API key or bearer token.
  pipeline :camera_media_ticket do
    plug(SecurityHeaders)
    plug(RequireCameraMediaTicket)
  end

  # This download has a fixed HLS representation; it does not use MIME's
  # compile-time extension table to negotiate a Phoenix rendering format.
  pipeline :archive_playlist_api do
    plug(SecurityHeaders)
    plug(:fetch_session)
    plug(:skip_csrf_protection_for_bearer_auth)
    plug(:protect_from_forgery)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    plug(:require_authenticated_user_api)
  end

  # API authentication for CLI/external tools (API key or bearer token)
  pipeline :api_key_auth do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(RejectDocsSearchToken)
    plug(ApiAuth)
    # Confines CLI device-flow tokens to the routes their narrow scope was
    # granted for. Coarse client-credential scopes pass through to the
    # method-aware gate below. See `Auth.NarrowScopes`.
    plug(ConfineNarrowScope)
    # A coarse `read` grant permits reads and the audited read-only POST
    # exception only; `write`/`admin` reach mutations subject to resource RBAC.
    # Narrow grants retain their exact allowlists. User access tokens and
    # legacy static keys retain their existing reach on this pipeline.
    plug(RequireConfigurationScope,
      read_only_post_paths: [["api", "v1", "identity", "resolve"]],
      allow_api_key_auth: true
    )
  end

  pipeline :configuration_api do
    plug(RequireConfigurationScope)
  end

  # Reads the larger JSON documents and file uploads that `SafeParsers` leaves
  # unread. Pipe it last, after authentication, scope checks and rate limits.
  pipeline :large_json_body do
    plug(LargeJsonBody)
  end

  # MCP streamable HTTP. Default-off (`McpEnabled`), user-bound API
  # credentials with the `mcp` OAuth scope, never legacy static keys.
  pipeline :mcp do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(McpEnabled)
    plug(McpWwwAuthenticate)
    # Register before_send before auth plugs so 401/403 still emit mcp_auth_failed.
    plug(McpSessionAudit)
    plug(RejectDocsSearchToken)
    plug(ApiAuth)
    plug(McpRequireUser)
    plug(RequireOauthScope, scope: "mcp")
    plug(McpRequirePermission)
    plug(RateLimit, bucket: :mcp, subject: :ip_and_actor, response_mode: :json)
    plug(McpAshContext)
  end

  # Scoped read-only RUM session summary endpoint for web-property-bound
  # `rum.session_summary` OAuth clients. Deliberately excludes session auth,
  # API keys, user access tokens, and coarse OAuth scopes; rate-limited per
  # bound OAuth client after authentication.
  pipeline :rum_session_summary_api do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(RejectDocsSearchToken)
    plug(RumSessionSummaryAuth)

    plug(RateLimit,
      bucket: :rum_session_summary,
      subject: :oauth_client,
      response_mode: :json
    )
  end

  # Scoped read-only docs search endpoint for dedicated `docs.search` OAuth
  # clients. Deliberately excludes session auth, API keys, user access tokens,
  # `rum.session_summary` tokens, and coarse OAuth scopes; rate-limited per
  # OAuth client after authentication.
  pipeline :docs_search_api do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(DocsSearchAuth)

    plug(RateLimit,
      bucket: :docs_search,
      subject: :oauth_client,
      response_mode: :json
    )
  end

  pipeline :dev_routes do
    plug(:require_dev_tools_access)
  end

  pipeline :admin_basic_auth do
    plug(ServiceRadarWebNGWeb.Plugs.BasicAuth)
  end

  pipeline :oban_access do
    plug(:require_oban_access)
  end

  # API pipeline for token-gated endpoints (no session auth required)
  pipeline :api_token_auth do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(RejectDocsSearchToken)
  end

  # Deliberately excludes fetch_session, current-user/JWT authentication, and
  # API-key authentication. The controller accepts only its one-time callback
  # bearer and rebuilds current authority from immutable persisted identity.
  pipeline :automation_callback do
    plug(ServiceRadarWebNGWeb.Plugs.AutomationCallbackResponseHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(RejectDocsSearchToken)
    plug(ServiceRadarWebNGWeb.Plugs.AutomationCallbackRequestGuard)
    plug(SecurityHeaders)
  end

  # Notification action links (design D7 Phase 1, task 1.6.3). Deliberately
  # excludes fetch_session, every auth plug, and `protect_from_forgery`: the
  # per-delivery capability token in the URL IS the authorisation, and a CSRF
  # token would add a cookie dependency to a page routinely opened straight from
  # a mail client while buying nothing (an attacker who could forge the
  # submission would need the token to address it, and holding it could POST
  # directly). HTML rather than JSON, because a human clicked a link.
  # The policy is the @csp attribute, which the scanner cannot evaluate.
  # sobelow_skip ["Config.CSP"]
  pipeline :notification_action do
    plug(:accepts, ["html"])
    plug(:put_root_layout, html: {ServiceRadarWebNGWeb.Layouts, :root})
    plug(:put_secure_browser_headers, %{"content-security-policy" => @csp})
    plug(SecurityHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(RejectDocsSearchToken)
  end

  # Token-scope gate for the CLI dashboard-publish endpoints. Layered on top of
  # `:api_key_auth` so the bearer token is validated first, then this plug
  # rejects any request whose `scopes` claim does not include
  # `dashboard.publish`. Browser LiveViews use the dashboard package context
  # directly and do not call these CLI routes.
  pipeline :require_dashboard_publish_scope do
    plug(RequireOauthScope, scope: "dashboard.publish")
  end

  pipeline :require_plugin_publish_scope do
    plug(RequireOauthScope, scope: "plugin.publish")
  end

  # Named rate-limit pipelines backed by ServiceRadar.Security.RateLimiter
  # (cluster-aware ETS with :pg broadcast). Scopes opt in by piping through
  # the appropriate pipeline; limits and windows come from
  # `config :serviceradar_core, ServiceRadar.Security.RateLimiter`.
  # Wiring onto specific routes happens alongside the per-controller
  # migration that removes inline RateLimiter checks (rollout step).
  pipeline :rate_limit_auth_local do
    # First: the limits and the lockout below depend on what it finds.
    plug(KnownBrowser)

    plug(RateLimit,
      limits: &SignInLimits.password_form/1,
      response_mode: :auto,
      html_redirect_to: "/users/log-in",
      html_flash_template: "Too many login attempts. Please try again in {retry_after} seconds."
    )

    plug(LockoutCheck,
      actor_id_param: ["user", "email"],
      unless: &KnownBrowser.known?/1,
      response_mode: :auto,
      html_redirect_to: "/users/log-in"
    )
  end

  pipeline :rate_limit_password_reset do
    plug(RateLimit,
      bucket: :auth_password_reset,
      subject: :ip,
      response_mode: :auto,
      html_redirect_to: "/auth/password-reset",
      html_flash_template: "Too many password reset requests. Please try again in {retry_after} seconds."
    )
  end

  pipeline :rate_limit_auth_oidc do
    plug(RateLimit,
      limits: &SignInLimits.oidc_callback/1,
      response_mode: :auto,
      html_redirect_to: "/users/log-in"
    )
  end

  pipeline :rate_limit_cli_device_auth do
    plug(RateLimit,
      bucket: :cli_device_auth,
      subject: :ip,
      response_mode: :json,
      json_body_builder: &Bodies.cli_device_auth/1
    )
  end

  pipeline :rate_limit_dashboard_publish do
    plug(RateLimit,
      bucket: :dashboard_publish,
      subject: :ip_and_actor,
      response_mode: :json
    )
  end

  pipeline :rate_limit_plugin_upload do
    plug(RateLimit, bucket: :plugin_upload, subject: :ip_and_actor)
  end

  pipeline :rate_limit_oauth_client_credentials do
    plug(RateLimit,
      bucket: :oauth_client_credentials,
      subject: :ip,
      response_mode: :json
    )
  end

  # Per address: only for routes that take no signed-in user.
  pipeline :rate_limit_api_default do
    plug(RateLimit, bucket: :api_default, subject: :ip, response_mode: :json)
  end

  # Per user as well as per address: everyone in one office shares an address.
  # Pipe it after a pipeline that requires a signed-in user.
  pipeline :rate_limit_api_user do
    plug(RateLimit, bucket: :api_user, subject: :ip_and_actor, response_mode: :json)
  end

  # Per user as well as per address: walls behind one office address must not
  # starve each other. The per-camera limit on edge requests is separate.
  pipeline :rate_limit_camera_snapshot do
    plug(RateLimit, bucket: :camera_snapshot, subject: :ip_and_actor, response_mode: :json)
  end

  pipeline :rate_limit_automation_callback do
    plug(RateLimit,
      bucket: :automation_callback_grant,
      subject: :ip,
      response_mode: :json,
      json_body_builder: &Bodies.automation_callback/1
    )
  end

  # The action-link endpoint is unauthenticated, so a per-IP limit is the only
  # thing that makes guessing a 43-character secret cost anything (task 1.6.5).
  # `:json` rather than `:auto`: the HTML denial path redirects to the login
  # page, which for a link clicked out of an email would read as "your
  # acknowledgement needs an account" - the opposite of what happened.
  # Inbound provider interactions (design D7 phase 2, task 4.3.0b). Accepts the
  # content types providers actually send - Slack posts urlencoded, others post
  # JSON - which is why this cannot reuse `:notification_action`, whose
  # `accepts ["html"]` would answer a provider POST with 406.
  #
  # Deliberately excludes fetch_session, every auth plug, and
  # `protect_from_forgery`: the request arrives from a provider with no cookie
  # and no CSRF token, and the provider's signature over the raw body IS the
  # authorisation. The routes below sit under `/api/notifications/callbacks/`,
  # which `ServiceRadarWebNGWeb.Api.RawBodyReader` buffers - without that the
  # signature would be checked against a re-encoded body and never match.
  pipeline :notification_callback do
    plug(:accepts, ["json", "urlencoded"])
    plug(SecurityHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(RejectDocsSearchToken)
  end

  # Its own bucket, not the action-link one. A provider retrying a delivery must
  # not exhaust the budget an on-call engineer needs to click Acknowledge.
  pipeline :rate_limit_notification_callback do
    plug(RateLimit,
      bucket: :notification_callback,
      subject: :ip,
      response_mode: :json
    )
  end

  pipeline :inbound_webhook do
    plug(SecurityHeaders)
    plug(RateLimit, bucket: :inbound_webhook, limit: 600, window_seconds: 60, subject: :ip, response_mode: :json)
  end

  pipeline :stream_metadata_webhook do
    plug(:accepts, ["json"])
    plug(SecurityHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(RejectDocsSearchToken)
  end

  pipeline :rate_limit_stream_metadata_webhook do
    plug(RateLimit,
      bucket: :stream_metadata_webhook,
      limit: 300,
      window_seconds: 60,
      subject: :ip,
      response_mode: :json
    )
  end

  pipeline :rate_limit_notification_action do
    plug(RateLimit,
      bucket: :notification_action,
      subject: :ip,
      response_mode: :json
    )
  end

  # CSP violation reports are sent by the browser as
  # `application/csp-report` (or `application/reports+json`). The standard
  # `:api` pipeline calls `:accepts ["json"]`, which would reject those
  # content types, so we give the report endpoint its own minimal
  # pipeline. The endpoint itself is intentionally unauthenticated.
  pipeline :csp_report do
    plug(:accepts, ["json", "csp-report", "reports+json"])
    plug(SecurityHeaders)
    plug(RejectRumSessionSummaryToken)
    plug(RejectDocsSearchToken)
  end

  scope "/", ServiceRadarWebNGWeb do
    get("/health", HealthController, :ready)
    get("/health/live", HealthController, :live)
    get("/health/ready", HealthController, :ready)
    get("/metrics", MetricsController, :index)
  end

  scope "/api/security", ServiceRadarWebNGWeb do
    pipe_through([:csp_report, :rate_limit_api_default])

    post("/csp-report", CspReportController, :create)
  end

  scope "/api/northbound", ServiceRadarWebNGWeb.Api do
    pipe_through([:api, :rate_limit_api_default])

    post("/action-callbacks/:job_id", NorthboundActionCallbackController, :create)
  end

  # Acknowledge / Snooze / Resolve from inside a notification (design D7 Phase 1,
  # task 1.6.3). `ServiceRadar.Notifications.ActionLinks` builds these URLs; the
  # path names neither the alert nor the action, both of which are bound into the
  # token and read back off the persisted row.
  #
  # The GET renders a confirmation interstitial and changes NOTHING. Mail
  # scanners and link previewers fetch every URL in a message before a human sees
  # it, so an acting GET would let a spam filter acknowledge the fleet. Only the
  # POST redeems.
  scope "/api/notifications", ServiceRadarWebNGWeb.Api do
    pipe_through([:notification_action, :rate_limit_notification_action])

    get("/actions/:token", NotificationActionController, :show)
    post("/actions/:token", NotificationActionController, :create)
  end

  # The provider segment is part of the path so each provider gets a distinct URL
  # to register with. RawBodyReader buffers notification callbacks two ways:
  # `buffered?/1` matches the `/api/notifications/callbacks/` prefix on the raw
  # `request_path`, and `NotificationCallbackBody.callback?/1` matches the
  # URI-decoded `path_info` segments (so percent-encoded spellings of the
  # callback path get the same 1 MiB envelope and exact raw-byte retention for
  # signature verification, including the bare callbacks path).
  scope "/api/notifications/callbacks", ServiceRadarWebNGWeb.Api do
    pipe_through([:notification_callback, :rate_limit_notification_callback])

    post("/:provider", NotificationCallbackController, :create)
  end

  scope "/api/webhooks/v1", ServiceRadarWebNGWeb.Api do
    pipe_through(:inbound_webhook)
    post("/:id", InboundWebhookController, :create)
  end

  # Public webhook ingress for external camera stream-metadata integrations.
  # RawBodyReader buffers exact request bytes under `/api/cameras/metadata/webhooks/`
  # and StreamMetadataWebhookBody bounds the envelope to 256 KiB before forwarding
  # over NATS RPC to the configured stream-metadata service for signature verification.
  scope "/api/cameras/metadata/webhooks", ServiceRadarWebNGWeb.Api do
    pipe_through([:stream_metadata_webhook, :rate_limit_stream_metadata_webhook])

    post("/:integration_id", StreamMetadataWebhookController, :create)
  end

  scope "/api/v1/automation", ServiceRadarWebNGWeb.Api do
    pipe_through([:automation_callback, :rate_limit_automation_callback])

    post(
      "/callback-grants/:grant_id/actions/remote_access.ssh_ca.bundle.read",
      AutomationCallbackGrantController,
      :consume_ssh_ca_bundle
    )
  end

  scope "/api/docs", ServiceRadarWebNGWeb.Api do
    pipe_through(:api)

    get("/v1/admin/openapi.json", OpenapiController, :published_admin_v1)
  end

  # JSON:API pipeline for Ash resources (v2 API)
  pipeline :ash_json_api do
    # `application/vnd.api+json` is the JSON:API media type, and MIME maps it to the
    # "json-api" format rather than "json". Accepting only "json" turned away, with 406,
    # every client that asks for the media type the JSON:API spec tells it to use.
    plug(:accepts, ["json", "json-api"])
    plug(SecurityHeaders)
    plug(:fetch_session)
    plug(:skip_csrf_protection_for_bearer_auth)
    plug(:protect_from_forgery)
    plug(:fetch_current_scope_for_user)
    plug(:set_ash_actor)
    # Marks every action reachable through this pipeline as API-originated so
    # AshEvents (`ServiceRadar.Observability.Changes.StampEventSource`) can
    # stamp `metadata["source"] == "api"` -- see that module's moduledoc.
    plug(ApiSourceContext)
    plug(ServiceRadarWebNGWeb.Plugs.ApiErrorHandler)
  end

  scope "/", ServiceRadarWebNGWeb do
    pipe_through(:browser)

    get("/", PageController, :home)
  end

  # FieldSurvey mobile clients authenticate with OAuth/API bearer tokens and
  # stream Arrow IPC frames over WebSockets.
  scope "/v1", ServiceRadarWebNGWeb.Api do
    pipe_through(:api_key_auth)

    get("/field-survey/auth-check", FieldSurveyStreamController, :auth_check)
    get("/field-survey/:session_id/rf-observations", FieldSurveyStreamController, :rf_observations)
    get("/field-survey/:session_id/pose-samples", FieldSurveyStreamController, :pose_samples)
    get("/field-survey/:session_id/spectrum-observations", FieldSurveyStreamController, :spectrum_observations)
    post("/field-survey/:session_id/room-artifacts", FieldSurveyStreamController, :room_artifacts)
  end

  scope "/v1", ServiceRadarWebNGWeb.Api do
    pipe_through(:browser_raw_auth)

    get("/camera-relay-sessions/:id/stream", CameraRelayStreamController, :connect)
    get("/proxmox/console-sessions/:id/stream", ProxmoxConsoleStreamController, :connect)
    get("/remote-access/sessions/:id/stream", RemoteAccessStreamController, :connect)
  end

  scope "/.well-known", ServiceRadarWebNGWeb do
    pipe_through(:api)

    get("/oauth-protected-resource", OAuthMetadataController, :protected_resource)
    get("/oauth-protected-resource/mcp", OAuthMetadataController, :protected_resource)
    get("/oauth-authorization-server", OAuthMetadataController, :authorization_server)
    get("/serviceradar/mobile", Api.MobileController, :discovery)
  end

  scope "/mcp" do
    pipe_through(:mcp)

    forward("/", AshAi.Mcp.Router,
      otp_app: :serviceradar_web_ng,
      tools: Mcp.v1_tools(),
      mcp_resources: Mcp.v1_resources(),
      protocol_version_statement: "2025-03-26",
      mcp_name: "serviceradar",
      tool_argument_transformer: &Mcp.wrap_tool_arguments/3,
      instructions: Mcp.instructions()
    )
  end

  scope "/api", ServiceRadarWebNGWeb.Api do
    pipe_through([:archive_media_api, :rate_limit_api_user])

    get("/cameras/:camera_source_id/recordings/:id/init", CameraRecordingController, :init_object)
    get("/cameras/:camera_source_id/recordings/:id/fragments/:index", CameraRecordingController, :fragment)
    get("/cameras/:camera_source_id/timeline/blocks/:entry_id/init", CameraTimelineController, :init_object)
    get("/cameras/:camera_source_id/timeline/blocks/:entry_id/fragments/:index", CameraTimelineController, :fragment)
    get("/cameras/:camera_source_id/timeline/thumbnails/:kind/:id", CameraTimelineController, :thumbnail)
  end

  scope "/api", ServiceRadarWebNGWeb.Api do
    pipe_through([:archive_media_api, :rate_limit_camera_snapshot])

    get("/cameras/:camera_source_id/snapshot", CameraSnapshotController, :show)
  end

  scope "/api", ServiceRadarWebNGWeb.Api do
    pipe_through([:archive_playlist_api, :rate_limit_api_user])

    get("/cameras/:camera_source_id/recordings/:id/playlist.m3u8", CameraRecordingController, :playlist)
    get("/cameras/:camera_source_id/timeline/playlist.m3u8", CameraTimelineController, :playlist)
  end

  # Other scopes may use custom stacks.
  scope "/api", ServiceRadarWebNGWeb.Api do
    pipe_through([:api_key_auth, :rate_limit_api_user])

    get("/devices/:uid/snmp", DeviceSNMPController, :index)
  end

  scope "/api", ServiceRadarWebNGWeb.Api do
    pipe_through([:api_key_auth, :configuration_api, :rate_limit_api_user, :large_json_body])

    get("/devices/:uid/gnmi/collection", DeviceGnmiController, :show)
    put("/devices/:uid/gnmi/collection", DeviceGnmiController, :update)
    delete("/devices/:uid/gnmi/collection", DeviceGnmiController, :delete)
    put("/devices/:uid/interfaces/:interface_uid/gnmi", DeviceGnmiController, :update_interface)
    post("/devices/:uid/interfaces/gnmi/bulk", DeviceGnmiController, :bulk_update_interfaces)
  end

  scope "/api", ServiceRadarWebNGWeb.Api do
    pipe_through([:api_auth, :rate_limit_api_user, :large_json_body])

    post("/query", QueryController, :execute)
    get("/srql/catalog", SrqlCatalogController, :show)
    get("/addon-fleet", AddonFleetController, :index)
    get("/devices", DeviceController, :index)
    get("/devices/ocsf/export", DeviceController, :ocsf_export)
    get("/devices/deleted-seen", DeletedDeviceController, :index)
    get("/devices/deleted-seen/summary", DeletedDeviceController, :summary)
    get("/devices/:uid", DeviceController, :show)
    get("/devices/:uid/workloads", DeviceWorkloadsController, :index)
    get("/devices/:uid/classification", DeviceClassificationController, :show)
    put("/devices/:uid/classification", DeviceClassificationController, :update)
    post("/devices/:uid/deleted-seen/keep", DeletedDeviceController, :keep)
    post("/devices/:uid/deleted-seen/add-as-new", DeletedDeviceController, :add_as_new)
    post("/devices/:uid/deleted-seen/restore", DeletedDeviceController, :restore)
    patch("/devices/metadata/batch", DeviceController, :batch_update_metadata)
    patch("/devices/:uid/metadata", DeviceController, :update_metadata)
    delete("/devices/:uid/metadata/facts/:key", DeviceController, :delete_metadata)
    put("/devices/:uid/source-facts/:fact_key", DeviceSourceFactController, :update)
    delete("/devices/:uid/source-facts/:fact_key", DeviceSourceFactController, :delete)
    post("/camera-relay-sessions", CameraRelaySessionController, :create)
    get("/camera-relay-sessions/:id", CameraRelaySessionController, :show)
    post("/camera-relay-sessions/:id/close", CameraRelaySessionController, :close)
    post("/camera-relay-sessions/:id/reconcile-close", CameraRelaySessionController, :reconcile_close)

    get(
      "/camera-relay-sessions/:id/close-observations/:command_id",
      CameraRelaySessionController,
      :close_observation
    )

    post("/camera-relay-sessions/:id/reconcile-open", CameraRelaySessionController, :reconcile_open)

    get(
      "/camera-relay-sessions/:id/open-observations/:command_id",
      CameraRelaySessionController,
      :open_observation
    )

    get("/cameras/search", CameraSemanticSearchController, :index)
    get("/cameras/:camera_source_id/recordings", CameraRecordingController, :index)
    get("/cameras/:camera_source_id/recordings/:id", CameraRecordingController, :show)
    get("/cameras/:camera_source_id/timeline", CameraTimelineController, :coverage)
    get("/cameras/:camera_source_id/timeline/clips", CameraTimelineController, :clips)
    get("/cameras/:camera_source_id/timeline/overlays", CameraTimelineController, :overlays)
    post("/proxmox/console-sessions", ProxmoxConsoleSessionController, :create)
    get("/proxmox/console-sessions/:id", ProxmoxConsoleSessionController, :show)
    post("/proxmox/console-sessions/:id/close", ProxmoxConsoleSessionController, :close)
    get("/remote-access/host-keys", RemoteAccessHostKeyController, :index)
    post("/remote-access/host-keys/observations", RemoteAccessHostKeyController, :observe)
    post("/remote-access/host-keys/:id/trust", RemoteAccessHostKeyController, :trust)
    post("/remote-access/host-keys/:id/reject", RemoteAccessHostKeyController, :reject)
    post("/remote-access/host-keys/:id/revoke", RemoteAccessHostKeyController, :revoke)
    post("/remote-access/host-keys/:id/rotate", RemoteAccessHostKeyController, :rotate)
    get("/remote-access/desktop-targets", RemoteAccessDesktopTargetController, :index)
    post("/remote-access/app-sessions", RemoteAccessTargetIntentController, :create_app)
    post("/remote-access/tcp-sessions", RemoteAccessTargetIntentController, :create_tcp)
    post("/remote-access/sessions", RemoteAccessSessionController, :create)
    get("/remote-access/devices/:device_uid/ssh-options", RemoteAccessSessionController, :ssh_options)
    get("/remote-access/sessions/:id", RemoteAccessSessionController, :show)
    post("/remote-access/sessions/:id/close", RemoteAccessSessionController, :close)
    post("/remote-access/sessions/:id/webrtc/session", RemoteDesktopWebRTCController, :create_session)

    post(
      "/remote-access/sessions/:id/webrtc/session/:viewer_session_id/answer",
      RemoteDesktopWebRTCController,
      :submit_answer
    )

    post(
      "/remote-access/sessions/:id/webrtc/session/:viewer_session_id/candidates",
      RemoteDesktopWebRTCController,
      :add_candidate
    )

    get(
      "/remote-access/sessions/:id/webrtc/session/:viewer_session_id",
      RemoteDesktopWebRTCController,
      :show_session
    )

    delete(
      "/remote-access/sessions/:id/webrtc/session/:viewer_session_id",
      RemoteDesktopWebRTCController,
      :close_session
    )

    get("/remote-access/file-transfers", RemoteAccessFileTransferController, :index)
    post("/remote-access/file-transfers", RemoteAccessFileTransferController, :create)
    get("/remote-access/recordings/:id", RemoteAccessRecordingController, :show)
    get("/remote-access/recordings/:id/events", RemoteAccessRecordingController, :events)
    get("/remote-access/recordings/:id/export", RemoteAccessRecordingController, :export)
    delete("/remote-access/recordings/:id", RemoteAccessRecordingController, :delete)
    post("/camera-relay-sessions/:id/webrtc/session", CameraRelayWebRTCController, :create_session)

    post(
      "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id/answer",
      CameraRelayWebRTCController,
      :submit_answer
    )

    post(
      "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id/candidates",
      CameraRelayWebRTCController,
      :add_candidate
    )

    get(
      "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id",
      CameraRelayWebRTCController,
      :show_session
    )

    delete(
      "/camera-relay-sessions/:id/webrtc/session/:viewer_session_id",
      CameraRelayWebRTCController,
      :close_session
    )

    get("/spatial/samples", SpatialController, :index)
    get("/spatial/scene", SpatialController, :scene)
    get("/spatial/room-artifacts", SpatialController, :room_artifacts)
    get("/spatial/room-artifacts/:id/download", SpatialController, :download_room_artifact)
    get("/spatial/field-surveys/:session_id/export", SpatialController, :field_survey_export)
  end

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

  # CLI sessions management requires active user-bound credentials (rejects static API keys).
  scope "/api/v1", ServiceRadarWebNGWeb.Api do
    pipe_through([:api_key_auth, :configuration_api])

    get("/cli-sessions", CliSessionController, :index)
    delete("/cli-sessions/:jti", CliSessionController, :delete)
  end

  # Interactive-user-only self-service, MCP session, and mobile device APIs (M3.3).
  # Explicitly rejects `typ: "api"` OAuth tokens and static API keys.
  scope "/api/v1", ServiceRadarWebNGWeb.Api do
    pipe_through([:api_auth, :rate_limit_api_user, :interactive_user_only])

    get("/mcp-sessions", McpSessionController, :index)
    delete("/mcp-sessions/:id", McpSessionController, :delete)

    get("/mobile-devices", MobileDeviceController, :index)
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

    # Read-only edge views for the CLI
    get("/agents", AdminAgentController, :index)
    get("/agents/edge-pipeline-readiness", AdminAgentController, :edge_pipeline_readiness)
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

  # The pipeline covers HTTP requests. The LiveViews repeat its checks in
  # `on_mount`, because a websocket mount does not run router pipelines.
  scope "/dev" do
    pipe_through([:browser, :dev_routes])

    live_dashboard("/dashboard",
      on_mount: [{ServiceRadarWebNGWeb.UserAuth, :require_dev_tools_access}],
      metrics: ServiceRadarWebNGWeb.Telemetry
    )

    forward("/mailbox", Plug.Swoosh.MailboxPreview)

    # AshAdmin shows every domain in `:ash_domains` that uses `AshAdmin.Domain`.
    # Its actor comes from ServiceRadarWebNGWeb.AshAdminActorPlug (config/config.exs).
    ash_admin("/ash", on_mount: [{ServiceRadarWebNGWeb.UserAuth, :require_dev_tools_access}])
  end

  scope "/admin", ServiceRadarWebNGWeb do
    pipe_through([:browser, :require_authenticated_user])

    scope "/" do
      pipe_through([:oban_access])

      oban_dashboard("/oban",
        oban_name: Oban,
        as: :admin_oban_dashboard,
        resolver: ServiceRadarWebNGWeb.ObanResolver
      )
    end
  end

  ## OAuth2 Token Endpoint
  # Client credentials grant for API access

  scope "/oauth", ServiceRadarWebNGWeb do
    pipe_through(:oauth_token)

    post("/token", OAuthController, :token)
    post("/revoke", OAuthRevocationController, :create)
  end

  scope "/oauth", ServiceRadarWebNGWeb do
    pipe_through(:api)

    post("/backchannel-logout", OAuthBackchannelLogoutController, :create)
  end

  scope "/oauth", ServiceRadarWebNGWeb do
    pipe_through(:browser)

    get("/authorize", OAuthAuthorizeController, :new)
  end

  ## CLI device-code auth (RFC 8628)
  # No session auth — these are called directly from @carverauto/serviceradar-cli.
  # The /cli/auth/device LiveView (browser-side approval) lives in the
  # browser scope below.

  scope "/api/v1/cli/auth", ServiceRadarWebNGWeb do
    pipe_through([:api_token_auth, :rate_limit_cli_device_auth])

    post("/device", CliAuthController, :device)
    post("/token", CliAuthController, :token)
  end

  ## CLI dashboard publish (multipart upload + lifecycle).
  # Bearer-token gated on `dashboard.publish` scope; per-action RBAC enforced
  # inside the controller (`cli.dashboard.publish` for create,
  # `cli.dashboard.enable` / `cli.dashboard.disable` for the lifecycle calls).
  scope "/api/v1", ServiceRadarWebNGWeb do
    pipe_through([:api_key_auth, :require_dashboard_publish_scope, :large_json_body])

    post("/dashboard-packages", DashboardPackagePublishController, :create)
    post("/dashboard-packages/:id/enable", DashboardPackagePublishController, :enable)
    post("/dashboard-packages/:id/disable", DashboardPackagePublishController, :disable)
  end

  ## Dashboard package read API (version visibility).
  # Gated on `dashboards.packages.view_all`; does NOT require the
  # `dashboard.publish` bearer scope so operators and UI users can read
  # installed package state without a publish-scoped token.
  scope "/api/v1", ServiceRadarWebNGWeb do
    pipe_through(:api_key_auth)

    get("/dashboard-packages", DashboardPackageReadController, :index)
    get("/dashboard-packages/:id", DashboardPackageReadController, :show)
  end

  scope "/api/v1", ServiceRadarWebNGWeb.Api do
    pipe_through(:api_key_auth)

    get("/source-inventory", SourceInventoryController, :index)
  end

  ## Authentication routes
  # Password login, logout, and password reset. Credential-bearing
  # POSTs are split into their own sub-scopes so they get the
  # appropriate rate-limit + lockout pipelines layered on top of
  # `:browser`. The form-render GETs and sign-out / registration
  # routes stay in the unmetered `:browser` scope.

  scope "/auth", ServiceRadarWebNGWeb do
    pipe_through([:session_keepalive, :rate_limit_api_user])

    post("/session/keepalive", UserSessionController, :keepalive)
  end

  scope "/auth", ServiceRadarWebNGWeb do
    pipe_through(:browser)

    # Sign out
    delete("/sign-out", AuthController, :delete)

    # Password reset (form renders, no credential check)
    get("/password-reset", AuthController, :new_reset_request)
    get("/password-reset/:token", AuthController, :show_reset_form)

    # SSO initiation
    get("/oidc", OIDCController, :request)
  end

  # Local password sign-in — rate limited + lockout-gated.
  scope "/auth", ServiceRadarWebNGWeb do
    pipe_through([:browser, :rate_limit_auth_local])

    post("/sign-in", AuthController, :create)
    post("/local/sign-in", AuthController, :local_sign_in)
  end

  # Password reset submissions — rate limited, no lockout check.
  scope "/auth", ServiceRadarWebNGWeb do
    pipe_through([:browser, :rate_limit_password_reset])

    post("/password-reset", AuthController, :request_reset)
    put("/password-reset/:token", AuthController, :reset_password)
  end

  # OIDC callback — rate limited.
  scope "/auth", ServiceRadarWebNGWeb do
    pipe_through([:browser, :rate_limit_auth_oidc])

    get("/oidc/callback", OIDCController, :callback)
  end

  ## Authenticated routes

  # The snapshot, details and search reads also accept POST, for filters too
  # large for a query string. Those actions change nothing; `relayout` is the
  # only mutation here. Every POST is CSRF-checked by `:topology_api`.
  scope "/topology/snapshot", ServiceRadarWebNGWeb do
    pipe_through([:topology_api])

    get("/latest", TopologySnapshotController, :show)
    post("/latest", TopologySnapshotController, :show)
  end

  scope "/topology", ServiceRadarWebNGWeb do
    pipe_through([:topology_api])

    get("/details", TopologyTileController, :details)
    post("/details", TopologyTileController, :details)
    get("/query/prefix-tags", TopologyQueryController, :prefix_tags)
    get("/query/values", TopologyQueryController, :values)
    post("/query", TopologyQueryController, :create)
    get("/overlays/:layout_version/:z/:x/:y", TopologyTileController, :overlay)
  end

  scope "/topology/tiles", ServiceRadarWebNGWeb do
    pipe_through([:topology_api])

    get("/manifest", TopologyTileController, :manifest)
    get("/search", TopologyTileController, :search)
    post("/search", TopologyTileController, :search)
    post("/relayout", TopologyTileController, :relayout)
    get("/:layout_version/:z/:x/:y", TopologyTileController, :show)
  end

  scope "/", ServiceRadarWebNGWeb do
    pipe_through([:browser_raw_auth])

    get("/god_view_exec.wasm", WasmAssetController, :plain)
    get("/god_view_exec-:digest", WasmAssetController, :hashed)
    get("/dashboard-packages/:id/renderer", DashboardPackageAssetController, :show)
    get("/dashboard-packages/:id/renderer.wasm", DashboardPackageAssetController, :show)
  end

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

  # Generate a per-request CSP nonce for the interactive API docs UIs so
  # `OpenApiSpex.Plug.SwaggerUI`'s inline bootstrap script can execute without
  # enabling `'unsafe-inline'` in `script-src`.
  # sobelow_skip ["Config.CSP"]
  defp put_api_docs_csp(conn, _opts) do
    nonce = 16 |> :crypto.strong_rand_bytes() |> Base.encode64()

    csp =
      String.replace(
        @api_docs_csp,
        "script-src ",
        "script-src 'nonce-#{nonce}' ",
        global: false
      )

    conn
    |> assign(:csp_nonce, nonce)
    |> put_secure_browser_headers(%{"content-security-policy" => csp})
  end

  defp skip_csrf_protection_for_bearer_auth(conn, _opts) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> _] -> Plug.Conn.put_private(conn, :plug_skip_csrf_protection, true)
      ["bearer " <> _] -> Plug.Conn.put_private(conn, :plug_skip_csrf_protection, true)
      _ -> conn
    end
  end

  defp require_same_origin_websocket(conn, _opts) do
    if websocket_upgrade?(conn) and cross_origin_websocket?(conn) do
      conn
      |> Plug.Conn.send_resp(:forbidden, "Forbidden")
      |> Plug.Conn.halt()
    else
      conn
    end
  end

  defp websocket_upgrade?(conn) do
    upgrade =
      conn
      |> Plug.Conn.get_req_header("upgrade")
      |> List.first()
      |> to_string()
      |> String.downcase()

    connection =
      conn
      |> Plug.Conn.get_req_header("connection")
      |> Enum.join(",")
      |> String.downcase()

    upgrade == "websocket" and String.contains?(connection, "upgrade")
  end

  defp cross_origin_websocket?(conn) do
    case Plug.Conn.get_req_header(conn, "origin") do
      # Non-browser API clients often omit Origin; authentication still gates
      # the websocket route, so only browser cross-origin attempts are rejected.
      [] -> false
      [origin | _] -> not same_request_origin?(conn, origin)
    end
  end

  defp same_request_origin?(conn, origin) do
    case URI.parse(origin) do
      %URI{scheme: scheme, host: host} = uri when scheme in ["http", "https"] and is_binary(host) ->
        String.downcase(host) == String.downcase(conn.host) and effective_origin_port(uri) == conn.port

      _other ->
        false
    end
  end

  defp effective_origin_port(%URI{port: nil, scheme: "https"}), do: 443
  defp effective_origin_port(%URI{port: nil, scheme: "http"}), do: 80
  defp effective_origin_port(%URI{port: port}), do: port

  # Set the Ash actor from the current user for policy enforcement
  # Includes partition context from request header or session
  defp set_ash_actor(conn, _opts) do
    case conn.assigns[:current_scope] do
      %Scope{user: user, permissions: scope_permissions} when not is_nil(user) ->
        partition_id = get_partition_id_from_request(conn)

        permissions =
          case scope_permissions do
            %MapSet{} -> scope_permissions
            _ -> ServiceRadar.Identity.RBAC.permissions_for_user(user)
          end

        actor = %{
          id: user.id,
          role: user.role,
          email: user.email,
          role_profile_id: user.role_profile_id,
          permissions: permissions
        }

        actor = if partition_id, do: Map.put(actor, :partition_id, partition_id), else: actor

        conn
        |> assign(:ash_actor, actor)
        |> assign(:current_partition_id, partition_id)
        |> Ash.PlugHelpers.set_actor(actor)

      _ ->
        conn
    end
  end

  # Extract partition ID from X-Partition-Id header or session
  defp get_partition_id_from_request(conn) do
    case Plug.Conn.get_req_header(conn, "x-partition-id") do
      [partition_id | _] when byte_size(partition_id) > 0 ->
        cast_uuid(partition_id)

      _ ->
        conn
        |> Plug.Conn.get_session(:current_partition_id)
        |> cast_uuid()
    end
  end

  defp cast_uuid(nil), do: nil

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end
end
