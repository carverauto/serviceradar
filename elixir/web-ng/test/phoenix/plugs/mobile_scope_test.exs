defmodule ServiceRadarWebNGWeb.Plugs.MobileScopeTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Auth.NarrowScopes
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  # One real request per allowlisted route. Add a line with each new entry.
  @requests [
    {"GET", "/api/mobile/v1/bootstrap"},
    {"GET", "/api/mobile/v1/dashboards"},
    {"GET", "/api/mobile/v1/dashboards/search"},
    {"POST", "/api/mobile/v1/dashboards/favorite"},
    {"GET", "/api/mobile/v1/dashboards/authored/00000000-0000-4000-8000-000000000001"},
    {"POST", "/api/mobile/v1/dashboards/authored/site01/panels/00000000-0000-4000-8000-000000000002/data"},
    {"GET", "/api/mobile/v1/dashboards/package/terminal-map"},
    {"POST", "/api/mobile/v1/dashboards/package/terminal-map/panels/00000000-0000-4000-8000-000000000002/data"},
    {"POST", "/api/mobile/v1/dashboards/package/terminal-map/panels/site01/layers/sites/data"},
    {"POST", "/api/mobile/v1/alerts/00000000-0000-4000-8000-0000000000e1/acknowledge"},
    {"POST", "/api/mobile/v1/alerts/00000000-0000-4000-8000-0000000000e1/snooze"},
    {"POST", "/api/mobile/v1/alerts/00000000-0000-4000-8000-0000000000e1/unsnooze"},
    {"POST", "/api/mobile/v1/alerts/00000000-0000-4000-8000-0000000000e1/resolve"},
    {"POST", "/api/mobile/v1/alerts/bulk/acknowledge"},
    {"POST", "/api/mobile/v1/alerts/bulk/snooze"},
    {"POST", "/api/mobile/v1/alerts/bulk/unsnooze"},
    {"POST", "/api/mobile/v1/diagnostics/mtr"},
    {"POST", "/api/mobile/v1/diagnostics/mtr/bulk"},
    {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/playback"},
    {"GET", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz"},
    {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/move"},
    {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/hold"},
    {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/stop"},
    {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/preset"},
    {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/release"},
    {"POST", "/api/query"},
    {"GET", "/api/srql/catalog"},
    {"GET", "/api/devices/dev-synthetic-01/classification"},
    {"GET", "/api/cameras/search"},
    {"GET", "/api/cameras/00000000-0000-4000-8000-0000000000c1/snapshot"},
    {"GET", "/api/cameras/00000000-0000-4000-8000-0000000000c1/timeline"},
    {"GET", "/api/cameras/00000000-0000-4000-8000-0000000000c1/timeline/clips"},
    {"GET", "/api/cameras/00000000-0000-4000-8000-0000000000c1/timeline/overlays"},
    {"GET",
     "/api/cameras/00000000-0000-4000-8000-0000000000c1/timeline/thumbnails/block/00000000-0000-4000-8000-000000000101"},
    {"POST", "/api/camera-relay-sessions"},
    {"GET", "/api/camera-relay-sessions/00000000-0000-4000-8000-0000000000f1"},
    {"POST", "/api/camera-relay-sessions/00000000-0000-4000-8000-0000000000f1/close"},
    {"POST", "/api/camera-relay-sessions/00000000-0000-4000-8000-0000000000f1/webrtc/session"},
    {"GET", "/api/camera-relay-sessions/00000000-0000-4000-8000-0000000000f1/webrtc/session/viewer-1"},
    {"DELETE", "/api/camera-relay-sessions/00000000-0000-4000-8000-0000000000f1/webrtc/session/viewer-1"},
    {"POST", "/api/camera-relay-sessions/00000000-0000-4000-8000-0000000000f1/webrtc/session/viewer-1/answer"},
    {"POST", "/api/camera-relay-sessions/00000000-0000-4000-8000-0000000000f1/webrtc/session/viewer-1/candidates"}
  ]

  test "every allowlisted route is requested here and exists in the router" do
    for {method, matcher} <- NarrowScopes.routes("mobile") do
      assert Enum.any?(@requests, fn {verb, path} -> verb == method and path =~ matcher end),
             "no sample request for #{method} #{inspect(matcher)}"
    end

    for {method, path} <- @requests do
      assert NarrowScopes.allowed?(["mobile"], method, path)

      assert %{route: route, pipe_through: pipe_through} =
               Phoenix.Router.route_info(Router, method, path, "host01.example.com")

      refute route =~ "*", "#{path} only matches a catch-all"

      cond do
        path =~ ~r{/layers/[^/]+/data$} -> assert pipe_through == [:api_auth_any_format, :rate_limit_api_user]
        String.starts_with?(path, "/api/mobile/v1/") -> assert pipe_through == [:api_auth, :rate_limit_api_user]
        true -> :ok
      end
    end
  end

  test "administration, MCP and other methods stay out of reach" do
    for {method, path} <- [
          {"GET", "/api/admin/users"},
          {"POST", "/api/admin/plugin-packages"},
          {"POST", "/mcp"},
          {"GET", "/api/query"},
          {"POST", "/api/query/extra"},
          {"POST", "/api/mobile/v1/bootstrap"},
          {"GET", "/api/mobile/v1/bootstrap/extra"},
          {"POST", "/api/mobile/v1/dashboards"},
          {"PATCH", "/api/mobile/v1/dashboards/authored/site01"},
          {"GET", "/api/mobile/v1/dashboards/authored/site01/export"},
          {"POST", "/api/mobile/v1/dashboards/authored/site01/panels"},
          {"GET", "/api/mobile/v1/dashboards/package/terminal-map/renderer"},
          {"POST", "/api/mobile/v1/dashboards/package/terminal-map/panels/1/layers/data"},
          {"POST", "/api/mobile/v1/alerts/site01/suppress"},
          {"POST", "/api/mobile/v1/alerts/site01/resolve/extra"},
          {"POST", "/api/mobile/v1/alerts/bulk/resolve"},
          {"GET", "/api/mobile/v1/alerts/bulk/acknowledge"},
          {"GET", "/api/mobile/v1/diagnostics/mtr"},
          {"POST", "/api/mobile/v1/diagnostics/mtr/extra"},
          {"POST", "/api/v1/alerts/bulk/acknowledge"},
          {"POST", "/api/v1/diagnostics/mtr"},
          {"POST", "/api/admin/jobs/abc/trigger"},
          {"POST", "/api/admin/edge/dead-letters/purge"},
          {"GET", "/api/admin/netperf/policies"},
          {"DELETE", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz"},
          {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz"},
          {"GET", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/move"},
          {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/unknown"},
          {"POST", "/api/mobile/v1/cameras/00000000-0000-4000-8000-0000000000c1/ptz/move/extra"},
          {"PATCH", "/api/v2/alerts/site01/acknowledge"},
          {"POST", "/api/srql/catalog"},
          {"GET", "/api/srql/catalog/devices"},
          # Recorded media is fetched with a ticket, never with the app's token.
          {"GET", "/api/mobile/v1/media/cameras/site01/playlist.m3u8"},
          {"GET", "/api/cameras/site01/timeline/playlist.m3u8"},
          {"GET", "/api/cameras/site01/timeline/blocks/1/init"},
          {"GET", "/api/cameras/site01/timeline/blocks/1/fragments/0"},
          {"GET", "/api/cameras/site01/recordings"},
          {"GET", "/v1/camera-relay-sessions/site01/stream"},
          {"GET", "/api/camera-relay-sessions"},
          {"POST", "/api/camera-relay-sessions/site01/reconcile-close"},
          {"GET", "/api/camera-relay-sessions/site01/open-observations/1"},
          {"POST", "/api/v1/dashboard-packages"},
          {"POST", "/api/v2/rules"}
        ] do
      refute NarrowScopes.allowed?(["mobile"], method, path), "expected #{method} #{path} to be refused"
    end
  end
end
