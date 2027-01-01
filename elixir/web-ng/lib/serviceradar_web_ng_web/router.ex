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
  alias ServiceRadarWebNGWeb.Router.AccessPipelines
  alias ServiceRadarWebNGWeb.Router.AdministrationRoutes
  alias ServiceRadarWebNGWeb.Router.BrowserRoutes
  alias ServiceRadarWebNGWeb.Router.ManagementRoutes
  alias ServiceRadarWebNGWeb.Router.ServiceRoutes
  alias ServiceRadarWebNGWeb.Router.SessionRoutes
  alias ServiceRadarWebNGWeb.Settings.ShellHook
  alias ServiceRadarWebNGWeb.SignInLimits

  require AccessPipelines
  require AdministrationRoutes
  require BrowserRoutes
  require ManagementRoutes
  require ServiceRoutes
  require SessionRoutes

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
      read_only_post_paths: [
        ["api", "v1", "identity", "resolve"],
        ["api", "v1", "ncm", "search"]
      ],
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

  AccessPipelines.routes()

  ServiceRoutes.routes()

  AdministrationRoutes.routes()

  ManagementRoutes.routes()

  SessionRoutes.routes()

  BrowserRoutes.routes()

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
