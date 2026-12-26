defmodule ServiceRadarWebNGWeb.Plugs.SecurityHeaders do
  @moduledoc """
  Adds defense-in-depth response headers on top of Phoenix's defaults.

  Phoenix's `put_secure_browser_headers/2` already sets
  `x-content-type-options`, `referrer-policy` and
  `x-permitted-cross-domain-policies`. This plug fills the gaps:

    * `strict-transport-security` (HSTS) on HTTPS responses.
    * `permissions-policy` denying camera / microphone / geolocation /
      payment / USB / serial / fullscreen-without-gesture by default.
    * `x-frame-options: SAMEORIGIN`.
    * CSP report-only toggle and `report-uri` injection so the existing
      CSP can roll out enforcement gradually without redeploys.
    * `frame-ancestors`, `base-uri` and `object-src`, which are enforced in
      both CSP modes on every response that carries a CSP.

  ## Options

    * `:hsts_max_age` — `max-age` value for HSTS in seconds.
      Default 63_072_000 (two years).
    * `:hsts_include_subdomains` — append `; includeSubDomains`.
      Default `true`.
    * `:hsts_preload` — append `; preload`. Default `false`. Only set
      once the domain is actually enrolled in the HSTS preload list.
    * `:permissions_policy` — full Permissions-Policy header value.
      Default denies `camera`, `microphone`, `geolocation`, `payment`,
      `usb`, `serial`, `fullscreen`.
    * `:csp_mode` — `:enforce` (plug fallback) or `:report_only` (web-ng default). When
      `:report_only`, any `content-security-policy` header already set
      on the response is moved to `content-security-policy-report-only`, and
      the enforced header holds only the three always-enforced directives.
    * `:csp_report_uri` — when set, appended to the CSP body as
      `; report-uri <uri>`. Default `nil`.
    * `:map_tile_origins` — when `true`, appends cached validated map tile
      origins from `ServiceRadarWebNG.Dashboards.MapTileOriginCache` to the
      CSP `img-src` directive for signed-in users. Default `false`.

  Runtime configuration overrides every option:

      config :serviceradar_web_ng, ServiceRadarWebNGWeb.Plugs.SecurityHeaders,
        csp_mode: :report_only,
        csp_report_uri: "/api/security/csp-report",
        hsts_preload: true

  Place this plug in any pipeline that needs the extra headers — it is
  safe to run on both HTML and JSON responses.
  """

  @behaviour Plug

  import Plug.Conn

  alias Palisade.Plug.SecurityHeaders, as: PalisadeHeaders
  alias ServiceRadarWebNG.Dashboards.MapTileOriginCache

  @default_permissions_policy "camera=(), microphone=(), geolocation=(), payment=(), usb=(), serial=(), fullscreen=(self), display-capture=()"
  @default_hsts_max_age 63_072_000

  # Enforced in both CSP modes. `'self'` rather than `'none'`: the mailbox
  # preview (`/dev/mailbox`, dev routes only) shows a message in a same-origin
  # frame. A policy that already sets one of these keeps its own value in
  # enforce mode.
  @always_enforced_directives [
    {"frame-ancestors", "'self'"},
    {"base-uri", "'self'"},
    {"object-src", "'none'"}
  ]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    runtime = Application.get_env(:serviceradar_web_ng, __MODULE__, [])
    opts = Keyword.merge(opts, runtime)
    headers = palisade_headers(opts)

    register_before_send(conn, &apply_headers(&1, opts, headers))
  end

  # Websocket upgrades (`WebSockAdapter.upgrade/4`, e.g. the camera relay
  # browser stream) run before_send callbacks with the conn already handed to
  # the transport (`state: :upgraded`). Response headers can no longer be
  # written at that point — `put_resp_header/3` raises
  # `Plug.Conn.AlreadySentError`, turning every websocket upgrade in a
  # pipeline with this plug into a 500. Skip: an upgraded (or already-sent)
  # response has no browser document left to protect.
  defp apply_headers(%Plug.Conn{state: state} = conn, _opts, _headers) when state in [:sent, :upgraded] do
    conn
  end

  defp apply_headers(conn, opts, headers) do
    conn
    |> PalisadeHeaders.call(headers)
    |> apply_csp_mode(opts)
  end

  # HSTS and Permissions-Policy come from palisade. CSP stays here: the router
  # already set a product policy (map tiles, and so on) and this plug appends
  # configured map tile origins (when `:map_tile_origins` is enabled for
  # signed-in users), appends `report-uri`, or moves that policy to report-only.
  # Palisade's own referrer and content-type headers are left off so Phoenix's
  # `put_secure_browser_headers/2` remains the source for those. Phoenix sets no
  # frame header, so that one is set here, matching `frame-ancestors` above for
  # browsers that do not support the directive.
  defp palisade_headers(opts) do
    PalisadeHeaders.init(
      content_security_policy: false,
      referrer_policy: false,
      content_type_options: false,
      frame_options: "SAMEORIGIN",
      hsts: :https,
      hsts_max_age: Keyword.get(opts, :hsts_max_age, @default_hsts_max_age),
      hsts_include_subdomains: Keyword.get(opts, :hsts_include_subdomains, true),
      hsts_preload: Keyword.get(opts, :hsts_preload, false),
      permissions_policy: Keyword.get(opts, :permissions_policy, @default_permissions_policy)
    )
  end

  defp apply_csp_mode(conn, opts) do
    mode = Keyword.get(opts, :csp_mode, :enforce)
    report_uri = Keyword.get(opts, :csp_report_uri)

    map_tile_origins =
      if Keyword.get(opts, :map_tile_origins, false) and match?(%{user: %{}}, conn.assigns[:current_scope]),
        do: MapTileOriginCache.origins(),
        else: []

    case get_resp_header(conn, "content-security-policy") do
      [csp | _] ->
        csp = append_img_src_origins(csp, map_tile_origins)

        case mode do
          :enforce ->
            csp = csp |> append_always_enforced() |> append_report_uri(report_uri)
            put_resp_header(conn, "content-security-policy", csp)

          :report_only ->
            conn
            |> put_resp_header("content-security-policy", always_enforced_policy())
            |> put_resp_header("content-security-policy-report-only", append_report_uri(csp, report_uri))
        end

      [] ->
        conn
    end
  end

  defp always_enforced_policy, do: join_directives(@always_enforced_directives)

  # Browsers use the first occurrence of a directive and ignore later ones, so
  # only directives the policy does not set are added.
  defp append_always_enforced(csp) do
    present = csp |> String.split(";") |> Enum.map(&directive_name/1)

    case Enum.reject(@always_enforced_directives, fn {name, _value} -> name in present end) do
      [] -> csp
      missing -> String.trim_trailing(csp, ";") <> "; " <> join_directives(missing)
    end
  end

  defp join_directives(directives) do
    Enum.map_join(directives, "; ", fn {name, value} -> name <> " " <> value end)
  end

  # Directive names are case-insensitive.
  defp directive_name(directive) do
    directive |> String.split() |> List.first("") |> String.downcase()
  end

  @doc false
  @spec append_img_src_origins(String.t(), [String.t()]) :: String.t()
  def append_img_src_origins(csp, []), do: csp

  def append_img_src_origins(csp, origins) when is_binary(csp) and is_list(origins) do
    origins = Enum.reject(origins, &(&1 == ""))

    if origins == [] do
      csp
    else
      csp
      |> String.split(";")
      |> Enum.map_join(";", &append_origins_to_img_src(&1, origins))
    end
  end

  defp append_origins_to_img_src(directive, origins) do
    case String.trim(directive) do
      "img-src " <> rest ->
        existing = MapSet.new(String.split(rest))
        additions = Enum.reject(origins, &MapSet.member?(existing, &1))

        case additions do
          [] -> directive
          list -> String.trim_trailing(directive) <> " " <> Enum.join(list, " ")
        end

      _other ->
        directive
    end
  end

  defp append_report_uri(csp, nil), do: csp

  defp append_report_uri(csp, uri) when is_binary(uri) do
    if String.contains?(csp, "report-uri") do
      csp
    else
      String.trim_trailing(csp, ";") <> "; report-uri " <> uri
    end
  end
end
