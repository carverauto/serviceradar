defmodule ServiceRadarWebNGWeb.Admin.EdgeSitesLiveRenderTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.NatsLeafServer
  alias ServiceRadarWebNGWeb.Admin.EdgeSitesLive.Index
  alias ServiceRadarWebNGWeb.Admin.EdgeSitesLive.Show

  @moduletag :db_free

  setup_all do
    case ServiceRadarWebNGWeb.Endpoint.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  test "site rows render their optional single leaf server" do
    for {leaf, label, managed?} <- [
          {nil, "-", false},
          {%NatsLeafServer{status: :pending}, "Provisioning", false},
          {%NatsLeafServer{status: :provisioned}, "Ready", false},
          {%NatsLeafServer{status: :connected}, "Connected", false},
          {%NatsLeafServer{status: :disconnected}, "Disconnected", false},
          {%NatsLeafServer{status: :provisioned}, "installed", true}
        ] do
      site = %EdgeSite{
        id: "00000000-0000-4000-8000-000000000021",
        name: "Example edge site",
        slug: "example-edge",
        status: :pending,
        deployment_status: if(managed?, do: "installed", else: "pending"),
        managed_component: if(managed?, do: %ManagedComponent{}),
        inserted_at: ~U[2026-01-01 00:00:00Z],
        nats_leaf_server: leaf
      }

      html =
        render_component(&Index.render/1,
          flash: %{},
          current_scope: %{
            user: %{email: "operator@example.com", role: :admin, timezone: "Etc/UTC"}
          },
          settings_active_view: nil,
          settings_active_category: nil,
          settings_breadcrumbs: [],
          settings_nav_tree: %{categories: [], groups: []},
          settings_palette: [],
          settings_stats: [],
          sites: [site],
          filter_status: nil,
          show_create_modal: false
        )

      assert html =~ "Example edge site"

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("tbody tr td:nth-child(2)")
             |> LazyHTML.text()
             |> String.trim() == site.deployment_status

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("tbody tr td:nth-child(3)")
             |> LazyHTML.text()
             |> String.trim() == label
    end
  end

  test "site details render site and leaf timestamps in the user timezone" do
    for timezone <- ["Pacific/Auckland", nil], leaf? <- [false, true] do
      leaf =
        if leaf? do
          %NatsLeafServer{
            status: :connected,
            upstream_url: "tls://hub.example.com:7422",
            provisioned_at: ~U[2026-01-02 03:04:05Z],
            connected_at: ~U[2026-01-02 03:05:06Z]
          }
        end

      site = %EdgeSite{
        id: "00000000-0000-4000-8000-000000000022",
        name: "Example detail site",
        slug: "example-detail",
        status: :active,
        deployment_status: "active",
        managed_component: nil,
        inserted_at: ~U[2026-01-01 00:00:00Z],
        nats_leaf_server: leaf
      }

      document =
        (&Show.render/1)
        |> render_component(
          flash: %{},
          current_scope: %{
            user: %{email: "operator@example.com", role: :admin, timezone: timezone}
          },
          settings_active_view: nil,
          settings_active_category: nil,
          settings_breadcrumbs: [],
          settings_nav_tree: %{categories: [], groups: []},
          settings_palette: [],
          settings_stats: [],
          site: site,
          leaf_server: leaf,
          collectors: [],
          collectors_enabled: true
        )
        |> LazyHTML.from_fragment()

      timestamps =
        if leaf? do
          [
            {"inserted-at", "2026-01-01T00:00:00Z"},
            {"leaf-provisioned-at", "2026-01-02T03:04:05Z"},
            {"leaf-connected-at", "2026-01-02T03:05:06Z"}
          ]
        else
          [{"inserted-at", "2026-01-01T00:00:00Z"}]
        end

      for {suffix, iso} <- timestamps do
        time = LazyHTML.query(document, "#admin-edge-site-#{site.id}-#{suffix}")
        assert LazyHTML.attribute(time, "datetime") == [iso]
        assert LazyHTML.attribute(time, "data-user-time-zone") == [timezone || "Etc/UTC"]
      end
    end
  end

  test "renders nats-leaf add-on health and storage states without raw JSON dumps" do
    site = %EdgeSite{
      id: "00000000-0000-4000-8000-000000000023",
      name: "Edge Site Alpha",
      slug: "edge-site-alpha",
      status: :active,
      deployment_status: "installed",
      managed_component: %ManagedComponent{},
      inserted_at: ~U[2026-01-01 00:00:00Z],
      nats_leaf_server: %NatsLeafServer{
        status: :connected,
        upstream_url: "tls://nats-hub.example.test:7422",
        provisioned_at: ~U[2026-01-02 03:04:05Z],
        connected_at: ~U[2026-01-02 03:05:06Z]
      }
    }

    wan_outage_addon = %{
      agent_uid: "agent-edge-alpha",
      status: "running",
      active: true,
      jetstream_ready: true,
      upstream_connected: false,
      store_dir: "/var/lib/serviceradar/addons/nats-leaf/jetstream",
      file_store_bytes: 5_242_880,
      memory_store_bytes: 262_144,
      store_dir_bytes: 5_242_880,
      leaf_remotes: 1,
      version: "0.1.0",
      arch: "amd64",
      restart_count: 0,
      degradation_reason: nil,
      last_health_at: ~U[2026-01-02 03:06:00Z],
      reported_at: ~U[2026-01-02 03:06:00Z]
    }

    index_html =
      render_component(&Index.render/1,
        flash: %{},
        current_scope: %{
          user: %{email: "operator@example.com", role: :admin, timezone: "Etc/UTC"}
        },
        settings_active_view: nil,
        settings_active_category: nil,
        settings_breadcrumbs: [],
        settings_nav_tree: %{categories: [], groups: []},
        settings_palette: [],
        settings_stats: [],
        sites: [site],
        nats_leaf_addon_statuses: %{site.id => wan_outage_addon},
        filter_status: nil,
        show_create_modal: false
      )

    assert index_html =~ "Running (Upstream Disconnected)"
    assert index_html =~ "JS: ready"
    assert index_html =~ "5.0 MiB"
    refute index_html =~ "\"jetstream_ready\""

    stopped_addon = %{
      wan_outage_addon
      | status: "stopped",
        active: false,
        jetstream_ready: false,
        upstream_connected: false,
        degradation_reason: "port 4222 already in use by legacy serviceradar-nats"
    }

    show_html =
      render_component(&Show.render/1,
        flash: %{},
        current_scope: %{
          user: %{email: "operator@example.com", role: :admin, timezone: "Etc/UTC"}
        },
        settings_active_view: nil,
        settings_active_category: nil,
        settings_breadcrumbs: [],
        settings_nav_tree: %{categories: [], groups: []},
        settings_palette: [],
        settings_stats: [],
        site: site,
        leaf_server: site.nats_leaf_server,
        nats_leaf_addon: stopped_addon,
        collectors: [],
        collectors_enabled: true
      )

    doc = LazyHTML.from_fragment(show_html)
    assert LazyHTML.query(doc, "#nats-leaf-addon-status-card") != []
    assert show_html =~ "Stopped"
    assert show_html =~ "Not ready"
    assert show_html =~ "Disconnected"
    assert show_html =~ "/var/lib/serviceradar/addons/nats-leaf/jetstream"
    assert show_html =~ "port 4222 already in use by legacy serviceradar-nats"
    refute show_html =~ "\"file_store_bytes\""
  end
end
