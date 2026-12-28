defmodule ServiceRadarWebNGWeb.Topology.AtlasControlTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import Plug.Conn

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Endpoint
  alias ServiceRadarWebNGWeb.Router
  alias ServiceRadarWebNGWeb.TopologySnapshotController

  @moduletag :db_free

  test "the mounted map shows inferred links and toggles history independently" do
    alias ServiceRadarWebNGWeb.TopologyLive.GodView
    alias ServiceRadarWebNGWeb.TopologyLive.GodViewTemplateComponents

    {:ok, mounted} = GodView.mount(%{}, %{}, %Socket{})
    socket = Phoenix.Component.assign(mounted, controls_collapsed: false, timezone: "Etc/UTC")

    for {key, label, default} <- [{:inferred, "Inferred", true}, {:last_known, "Last known", false}] do
      Enum.reduce([default, !default, default], socket, fn enabled, socket ->
        html = render_component(&GodViewTemplateComponents.surface/1, socket.assigns)
        control = html |> LazyHTML.from_fragment() |> LazyHTML.query("button[phx-value-layer='#{key}']")

        assert control |> LazyHTML.text() |> String.trim() == label
        assert LazyHTML.attribute(control, "aria-pressed") == [to_string(enabled)]
        [event] = LazyHTML.attribute(control, "phx-click")
        [layer] = LazyHTML.attribute(control, "phx-value-layer")
        {:noreply, next} = GodView.handle_event(event, %{"layer" => layer}, socket)
        assert next.assigns.topology_layers == Map.put(socket.assigns.topology_layers, key, !enabled)
        assert next.assigns.topology_layers.endpoints
        next
      end)
    end
  end

  test "renders full screen controls targeting the topology surface root without daisyUI classes" do
    alias ServiceRadarWebNGWeb.TopologyLive.GodView
    alias ServiceRadarWebNGWeb.TopologyLive.GodViewTemplateComponents

    {:ok, mounted} = GodView.mount(%{}, %{}, %Socket{})
    socket = Phoenix.Component.assign(mounted, timezone: "Etc/UTC")
    html = render_component(&GodViewTemplateComponents.surface/1, socket.assigns)
    doc = LazyHTML.from_fragment(html)

    root = LazyHTML.query(doc, "#god-view-surface-root[data-god-view-safe-root='true']")
    assert LazyHTML.attribute(root, "phx-hook") == ["GodViewFullscreen"]
    assert LazyHTML.attribute(root, "data-fullscreen") == ["false"]

    stream = LazyHTML.query(doc, "#god-view-surface-root #god-view-binary-stream")
    assert LazyHTML.attribute(stream, "phx-update") == ["ignore"]

    for selector <- [
          "#god-view-fullscreen-toggle",
          "#god-view-fullscreen-controls-toggle",
          "#god-view-fullscreen-exit"
        ] do
      button = LazyHTML.query(doc, selector)
      assert LazyHTML.attribute(button, "aria-controls") == ["god-view-surface-root"]
      assert LazyHTML.attribute(button, "data-god-view-fullscreen-trigger") == ["true"]
      assert LazyHTML.attribute(button, "aria-pressed") == ["false"]
      [class_attr] = LazyHTML.attribute(button, "class")
      refute "btn" in String.split(class_attr)
    end
  end

  test "rendered Internet Egress / Horizon control defaults off and dispatches its layer toggle" do
    alias ServiceRadarWebNGWeb.TopologyLive.GodView
    alias ServiceRadarWebNGWeb.TopologyLive.GodViewTemplateComponents

    previous_fun = Application.get_env(:serviceradar_web_ng, :horizon_egress_topology_fun)

    Application.put_env(:serviceradar_web_ng, :horizon_egress_topology_fun, fn _opts ->
      {:error, :graph_store_unavailable}
    end)

    on_exit(fn ->
      if is_nil(previous_fun),
        do: Application.delete_env(:serviceradar_web_ng, :horizon_egress_topology_fun),
        else: Application.put_env(:serviceradar_web_ng, :horizon_egress_topology_fun, previous_fun)
    end)

    assigns = %{
      snapshot_url: "/topology/snapshot/latest",
      stream_state: :ok,
      last_node_count: 0,
      last_edge_count: 0,
      pipeline_stats: %{},
      controls_collapsed: false,
      visual_layers: %{mantle: true, atmosphere: true},
      zoom_mode: "auto",
      causal_filters: %{healthy: true, unavailable: true, unknown: true},
      topology_layers: %{backbone: true, inferred: false, endpoints: true, mtr_paths: false, horizon_egress: false},
      horizon_egress_cache: nil,
      timezone: "Etc/UTC"
    }

    socket = Phoenix.Component.assign(%Socket{}, assigns)

    Enum.reduce([false, true, false], socket, fn enabled, socket ->
      html = render_component(&GodViewTemplateComponents.surface/1, socket.assigns)

      control =
        html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-testid='toggle-horizon-egress-layer']")

      assert control |> LazyHTML.text() |> String.trim() == "Internet Egress / Horizon"
      assert LazyHTML.attribute(control, "aria-pressed") == [to_string(enabled)]
      [event] = LazyHTML.attribute(control, "phx-click")
      [layer] = LazyHTML.attribute(control, "phx-value-layer")
      {:noreply, next} = GodView.handle_event(event, %{"layer" => layer}, socket)
      assert next.assigns.topology_layers.horizon_egress == !enabled
      assert next.assigns.topology_layers.backbone
      next
    end)
  end

  setup do
    previous_flag = Application.get_env(:serviceradar_web_ng, :god_view_enabled)
    Application.put_env(:serviceradar_web_ng, :god_view_enabled, true)

    on_exit(fn ->
      if is_nil(previous_flag),
        do: Application.delete_env(:serviceradar_web_ng, :god_view_enabled),
        else: Application.put_env(:serviceradar_web_ng, :god_view_enabled, previous_flag)
    end)

    :ok
  end

  test "topology routes return JSON auth failures while the browser route keeps its redirect" do
    prepare_auth_cache()

    conn = route("/topology/snapshot/latest")
    assert conn.status == 401
    assert Jason.decode!(conn.resp_body) == %{"error" => "unauthorized"}
    assert get_resp_header(conn, "location") == []
    assert get_resp_header(conn, "cache-control") == ["no-store"]

    assert route("/topology").status == 302

    send(
      ConfigCache,
      {:auth_settings_updated, %{is_enabled: true, mode: :passive_proxy, jwt_header_name: "authorization"}}
    )

    :sys.get_state(ConfigCache)
    rejected = route("/topology/snapshot/latest", [{"authorization", "Bearer invalid"}])
    assert rejected.status == 401
    assert Jason.decode!(rejected.resp_body)["error"] == "unauthorized"
    assert get_resp_header(rejected, "location") == []
    assert get_resp_header(rejected, "cache-control") == ["no-store"]
  end

  test "detail HTTP authenticates before validating requests" do
    conn = TopologySnapshotController.show(Plug.Test.conn(:get, "/"), %{})
    assert conn.status == 401
    assert Jason.decode!(conn.resp_body) == %{"error" => "unauthorized"}
  end

  defp prepare_auth_cache do
    if is_nil(Process.whereis(ServiceRadar.PubSub)) do
      start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    end

    if is_nil(Process.whereis(ConfigCache)), do: start_supervised!(ConfigCache)
    original = :ets.lookup(ConfigCache, :auth_settings)
    send(ConfigCache, {:auth_settings_updated, %{is_enabled: false, mode: :local}})
    :sys.get_state(ConfigCache)

    on_exit(fn ->
      if :ets.whereis(ConfigCache) != :undefined do
        :ets.delete(ConfigCache, :auth_settings)
        :ets.insert(ConfigCache, original)
      end
    end)
  end

  defp route(path, headers \\ []) do
    :get
    |> Plug.Test.conn(path)
    |> merge_req_headers(headers)
    |> Plug.Test.init_test_session(%{})
    |> put_private(:phoenix_endpoint, Endpoint)
    |> Router.call(Router.init([]))
  end
end
