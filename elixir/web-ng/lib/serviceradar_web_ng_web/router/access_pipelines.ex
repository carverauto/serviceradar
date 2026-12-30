defmodule ServiceRadarWebNGWeb.Router.AccessPipelines do
  @moduledoc false

  alias ServiceRadarWebNGWeb.KnownBrowser
  alias ServiceRadarWebNGWeb.Plugs.LockoutCheck
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.Plugs.RateLimit.Bodies
  alias ServiceRadarWebNGWeb.Plugs.RejectDocsSearchToken
  alias ServiceRadarWebNGWeb.Plugs.RejectRumSessionSummaryToken
  alias ServiceRadarWebNGWeb.Plugs.RequireOauthScope
  alias ServiceRadarWebNGWeb.Plugs.SecurityHeaders
  alias ServiceRadarWebNGWeb.SignInLimits

  defmacro routes do
    quote location: :keep do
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
    end
  end
end
