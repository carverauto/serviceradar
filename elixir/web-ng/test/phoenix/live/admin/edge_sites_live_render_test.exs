defmodule ServiceRadarWebNGWeb.Admin.EdgeSitesLiveRenderTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.NatsLeafServer
  alias ServiceRadar.Plugins.AddonStatus
  alias ServiceRadarWebNG.Edge.NatsLeafAddonStatus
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
    assert index_html =~ "Add-on v0.1.0"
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

  test "index uses fresh add-on heartbeat for Last Update and renders string-encoded details" do
    now = DateTime.utc_now()
    stale = DateTime.shift(now, day: -40)
    fresh = DateTime.shift(now, second: -5)

    site = %EdgeSite{
      id: "00000000-0000-4000-8000-000000000024",
      name: "Edge Site Beta",
      slug: "edge-site-beta",
      status: :active,
      deployment_status: "installed",
      managed_component: nil,
      inserted_at: stale,
      last_seen_at: stale,
      nats_leaf_server: %NatsLeafServer{
        status: :connected,
        upstream_url: "tls://nats-hub.example.test:7422"
      }
    }

    projected =
      NatsLeafAddonStatus.project(%AddonStatus{
        agent_uid: "agent-edge-beta",
        addon_id: "nats-leaf",
        state: "running",
        active: true,
        version: "0.1.1",
        arch: "amd64",
        restart_count: 0,
        details: %{
          "jetstream_ready" => "true",
          "upstream_connected" => "true",
          "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream",
          "file_store_bytes" => "10485760",
          "store_dir_bytes" => "12582912",
          "memory_store_bytes" => "0",
          "leaf_remotes" => "1"
        },
        last_health_at: fresh,
        reported_at: fresh
      })

    index_doc =
      (&Index.render/1)
      |> render_component(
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
        nats_leaf_addon_statuses: %{site.id => projected},
        filter_status: nil,
        show_create_modal: false
      )
      |> LazyHTML.from_fragment()

    last_update_text =
      index_doc
      |> LazyHTML.query("#edge-site-#{site.id}-last-update")
      |> LazyHTML.text()
      |> String.trim()

    assert last_update_text =~ ~r/\A\d+s ago\z/
    refute last_update_text == "40d ago"

    addon_text =
      index_doc
      |> LazyHTML.query("#edge-site-#{site.id}-addon-status")
      |> LazyHTML.text()

    assert addon_text =~ "Running"
    assert addon_text =~ "Add-on v0.1.1"
    assert addon_text =~ "JS: ready"
    assert addon_text =~ "12.0 MiB"

    show_doc =
      (&Show.render/1)
      |> render_component(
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
        nats_leaf_addon: projected,
        collectors: [],
        collectors_enabled: true
      )
      |> LazyHTML.from_fragment()

    card_text =
      show_doc
      |> LazyHTML.query("#nats-leaf-addon-status-card")
      |> LazyHTML.text()

    assert card_text =~ "Running"
    assert card_text =~ "Ready"
    assert card_text =~ "Connected"
    assert card_text =~ "12.0 MiB"
    assert card_text =~ "0 B"
    assert card_text =~ "0.1.1"
  end

  test "show renders 1-click nats-leaf add-on deployment controls and package states" do
    site = %EdgeSite{
      id: "00000000-0000-4000-8000-000000000025",
      name: "Edge Site Gamma",
      slug: "edge-site-gamma",
      status: :active,
      deployment_status: "installed",
      managed_component: %ManagedComponent{
        component_type: "nats-leaf",
        host_agent_id: "agent-gamma-02"
      },
      inserted_at: ~U[2026-01-01 00:00:00Z],
      nats_leaf_server: %NatsLeafServer{
        status: :provisioned,
        upstream_url: "tls://nats-hub.example.test:7422"
      }
    }

    package = %{id: "00000000-0000-4000-8000-000000000555", version: "0.3.0"}

    agents = [
      %{uid: "agent-gamma-01", name: "Gamma Node 1"},
      %{uid: "agent-gamma-02", name: "Gamma Node 2"}
    ]

    base_assigns = [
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
      nats_leaf_addon: nil,
      collectors: [],
      collectors_enabled: true
    ]

    # Authorized with approved package and available agents (even when no status reported yet)
    ready_doc =
      (&Show.render/1)
      |> render_component(
        Keyword.merge(base_assigns,
          can_deploy_addon: true,
          nats_leaf_package: package,
          available_agents: agents,
          deploy_agent_uid: "agent-gamma-02"
        )
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(ready_doc, "#nats-leaf-addon-status-card") != []
    assert LazyHTML.query(ready_doc, "#nats-leaf-addon-deploy-form") != []
    assert LazyHTML.text(LazyHTML.query(ready_doc, "#nats-leaf-addon-approved-package")) =~ "v0.3.0"

    selected_option = LazyHTML.query(ready_doc, "#nats-leaf-addon-agent-select option[selected]")
    assert LazyHTML.attribute(selected_option, "value") == ["agent-gamma-02"]
    assert LazyHTML.attribute(LazyHTML.query(ready_doc, "#deploy-nats-leaf-addon-btn"), "disabled") == []

    # No agents falls back to manual text input
    no_agents_doc =
      (&Show.render/1)
      |> render_component(
        Keyword.merge(base_assigns,
          can_deploy_addon: true,
          nats_leaf_package: package,
          available_agents: [],
          deploy_agent_uid: "agent-gamma-02"
        )
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(no_agents_doc, "#nats-leaf-addon-agent-input") != []

    # No approved package shows clear guidance and omits the deploy form
    no_pkg_doc =
      (&Show.render/1)
      |> render_component(
        Keyword.merge(base_assigns,
          can_deploy_addon: true,
          nats_leaf_package: nil,
          available_agents: agents,
          deploy_agent_uid: "agent-gamma-02"
        )
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(no_pkg_doc, "#nats-leaf-addon-no-package") != []
    assert Enum.to_list(LazyHTML.query(no_pkg_doc, "#nats-leaf-addon-deploy-form")) == []
    assert LazyHTML.text(LazyHTML.query(no_pkg_doc, "#nats-leaf-addon-deploy-section")) =~ "Add-on Packages"

    # Leaf server not provisioned disables the deploy button
    pending_doc =
      (&Show.render/1)
      |> render_component(
        Keyword.merge(base_assigns,
          leaf_server: nil,
          can_deploy_addon: true,
          nats_leaf_package: package,
          available_agents: agents,
          deploy_agent_uid: "agent-gamma-02"
        )
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.attribute(LazyHTML.query(pending_doc, "#deploy-nats-leaf-addon-btn"), "disabled") != []

    # Missing required RBAC hides the deploy form
    denied_doc =
      (&Show.render/1)
      |> render_component(
        Keyword.merge(base_assigns,
          can_deploy_addon: false,
          nats_leaf_package: package,
          available_agents: agents,
          deploy_agent_uid: "agent-gamma-02"
        )
      )
      |> LazyHTML.from_fragment()

    assert Enum.to_list(LazyHTML.query(denied_doc, "#nats-leaf-addon-deploy-form")) == []

    assert LazyHTML.text(LazyHTML.query(denied_doc, "#nats-leaf-addon-deploy-section")) =~
             "settings.plugins.manage"
  end
end
