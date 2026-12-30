defmodule ServiceRadarWebNGWeb.Router.SessionRoutes do
  @moduledoc false

  defmacro routes do
    quote location: :keep do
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
    end
  end
end
