defmodule ServiceRadarWebNGWeb.Api.EdgeSiteNatsLeafAddonTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.NatsLeafServer
  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.AddonStatus
  alias ServiceRadar.Plugins.AddonStatusIngestor
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Edge.NatsLeafAddonDeployment
  alias ServiceRadarWebNG.Edge.NatsLeafAddonStatus
  alias ServiceRadarWebNGWeb.Api.EdgeSiteController
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  @site %EdgeSite{
    id: "00000000-0000-4000-8000-000000000401",
    name: "Edge Site Alpha",
    slug: "edge-site-alpha",
    status: :active,
    deployment_status: "installed",
    managed_component: %ManagedComponent{
      component_id: "leaf-edge-site-alpha",
      component_type: "nats-leaf",
      host_agent_id: "agent-edge-alpha"
    },
    nats_leaf_server: %NatsLeafServer{
      status: :connected,
      upstream_url: "tls://nats-hub.example.test:7422",
      local_listen: "0.0.0.0:4222"
    },
    inserted_at: ~U[2026-01-01 00:00:00Z]
  }

  test "site_to_json/2 projects healthy local leaf during WAN disconnect without dropping readiness" do
    status = %AddonStatus{
      agent_uid: "agent-edge-alpha",
      addon_id: "nats-leaf",
      state: "running",
      active: true,
      version: "0.1.0",
      arch: "amd64",
      restart_count: 1,
      details: %{
        "jetstream_ready" => true,
        "upstream_connected" => false,
        "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream",
        "file_store_bytes" => 10_485_760,
        "memory_store_bytes" => 524_288,
        "leaf_remotes" => 1
      },
      last_health_at: ~U[2026-01-02 03:04:05Z],
      reported_at: ~U[2026-01-02 03:04:05Z]
    }

    payload = EdgeSiteController.site_to_json(@site, status)

    assert payload.managed == true
    assert payload.nats_leaf_addon.status == "running"
    assert payload.nats_leaf_addon.active == true
    assert payload.nats_leaf_addon.jetstream_ready == true
    assert payload.nats_leaf_addon.upstream_connected == false
    assert payload.nats_leaf_addon.store_dir == "/var/lib/serviceradar/addons/nats-leaf/jetstream"
    assert payload.nats_leaf_addon.file_store_bytes == 10_485_760
    assert payload.nats_leaf_addon.memory_store_bytes == 524_288
    assert payload.nats_leaf_addon.store_dir_bytes == 10_485_760

    assert NatsLeafAddonStatus.display_state(payload.nats_leaf_addon) ==
             {"Running (Upstream Disconnected)", "warning"}
  end

  test "site_to_json/2 surfaces stopped/degraded local NATS independently of control plane" do
    stopped = %AddonStatus{
      agent_uid: "agent-edge-alpha",
      addon_id: "nats-leaf",
      state: "stopped",
      active: false,
      degradation_reason: "port 4222 already bound",
      restart_count: 3,
      details: %{
        "jetstream_ready" => false,
        "upstream_connected" => false,
        "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream"
      },
      reported_at: ~U[2026-01-02 03:05:00Z]
    }

    payload = EdgeSiteController.site_to_json(@site, stopped)

    assert payload.nats_leaf_addon.status == "stopped"
    assert payload.nats_leaf_addon.active == false
    assert payload.nats_leaf_addon.jetstream_ready == false
    assert payload.nats_leaf_addon.upstream_connected == false
    assert payload.nats_leaf_addon.degradation_reason == "port 4222 already bound"
    assert NatsLeafAddonStatus.display_state(payload.nats_leaf_addon) == {"Stopped", "error"}
    assert EdgeSiteController.site_to_json(@site).nats_leaf_addon == nil
  end

  test "AddonStatusIngestor.sanitize_details/1 strips secret keys, PEM markers, and nested maps" do
    sanitized =
      AddonStatusIngestor.sanitize_details(%{
        "jetstream_ready" => true,
        "upstream_connected" => true,
        "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream",
        "file_store_bytes" => 2_048,
        "creds_content" => "SYNTH-CREDS",
        "private_key_pem" => "SYNTH-KEY",
        "ca_pem" => "-----BEGIN CERTIFICATE-----synth",
        "note" => "-----BEGIN PRIVATE KEY-----synth",
        "nested" => %{"a" => 1},
        "oversized" => String.duplicate("a", 300)
      })

    assert sanitized == %{
             "jetstream_ready" => true,
             "upstream_connected" => true,
             "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream",
             "file_store_bytes" => 2_048
           }
  end

  test "site_to_json/2 projects string-encoded protobuf details and drives display_state/1" do
    for {raw_js, raw_upstream, expected_js, expected_upstream, expected_state} <- [
          {"true", "true", true, true, {"Running", "success"}},
          {" TRUE ", " False ", true, false, {"Running (Upstream Disconnected)", "warning"}},
          {"false", "true", false, true, {"Degraded", "warning"}}
        ] do
      status = %AddonStatus{
        agent_uid: "agent-edge-alpha",
        addon_id: "nats-leaf",
        state: "running",
        active: true,
        version: "0.1.1",
        arch: "amd64",
        restart_count: 0,
        details: %{
          "jetstream_ready" => raw_js,
          "upstream_connected" => raw_upstream,
          "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream",
          "file_store_bytes" => " 10485760 ",
          "store_dir_bytes" => "12582912",
          "memory_store_bytes" => "0",
          "leaf_remotes" => "1"
        },
        last_health_at: ~U[2026-01-02 03:04:05Z],
        reported_at: ~U[2026-01-02 03:04:05Z]
      }

      payload = EdgeSiteController.site_to_json(@site, status)

      assert payload.nats_leaf_addon.jetstream_ready === expected_js
      assert payload.nats_leaf_addon.upstream_connected === expected_upstream
      assert payload.nats_leaf_addon.file_store_bytes === 10_485_760
      assert payload.nats_leaf_addon.store_dir_bytes === 12_582_912
      assert payload.nats_leaf_addon.memory_store_bytes === 0
      assert payload.nats_leaf_addon.leaf_remotes === 1
      assert NatsLeafAddonStatus.display_state(payload.nats_leaf_addon) == expected_state
    end
  end

  test "project/1 returns nil for invalid or oversized string-encoded details" do
    oversized = String.duplicate("9", 21)

    for {bad_bool, bad_int} <- [
          {"yes", "-1"},
          {"1", "12.5"},
          {"", "100abc"},
          {"enabled", oversized}
        ] do
      projected =
        NatsLeafAddonStatus.project(%AddonStatus{
          agent_uid: "agent-edge-alpha",
          addon_id: "nats-leaf",
          state: "running",
          active: true,
          details: %{
            "jetstream_ready" => bad_bool,
            "upstream_connected" => bad_bool,
            "file_store_bytes" => bad_int,
            "store_dir_bytes" => bad_int,
            "memory_store_bytes" => bad_int,
            "leaf_remotes" => bad_int
          }
        })

      assert projected.jetstream_ready == nil
      assert projected.upstream_connected == nil
      assert projected.file_store_bytes == nil
      assert projected.store_dir_bytes == nil
      assert projected.memory_store_bytes == nil
      assert projected.leaf_remotes == nil
      assert NatsLeafAddonStatus.display_state(projected) == {"Running", "success"}
    end
  end

  test "NatsLeafAddonStatus.format_bytes/1 formats storage usage compactly" do
    assert NatsLeafAddonStatus.format_bytes(nil) == "—"
    assert NatsLeafAddonStatus.format_bytes(0) == "0 B"
    assert NatsLeafAddonStatus.format_bytes(2_048) == "2.0 KiB"
    assert NatsLeafAddonStatus.format_bytes(5_242_880) == "5.0 MiB"
    assert NatsLeafAddonStatus.format_bytes(2_147_483_648) == "2.0 GiB"
  end

  describe "POST /api/admin/edge-sites/:id/nats-leaf-addon" do
    defmodule FakeNatsLeafAddonDeployment do
      @moduledoc false

      def authorize(scope), do: NatsLeafAddonDeployment.authorize(scope)

      def deploy_for_site(_id, %{"agent_uid" => ""}, _opts), do: {:error, :agent_uid_required}
      def deploy_for_site(_id, %{"scenario" => "missing_agent"}, _opts), do: {:error, :agent_uid_required}

      def deploy_for_site(_id, %{"addon_package_id" => "not-a-uuid"}, _opts), do: {:error, :invalid_addon_package_id}

      def deploy_for_site(_id, %{"scenario" => "no_approved_package"}, _opts), do: {:error, :no_approved_package}

      def deploy_for_site(_id, %{"scenario" => "package_not_approved"}, _opts), do: {:error, :package_not_approved}

      def deploy_for_site(_id, %{"scenario" => "invalid_addon_package"}, _opts), do: {:error, :invalid_addon_package}

      def deploy_for_site(_id, %{"scenario" => "leaf_not_ready"}, _opts), do: {:error, :leaf_not_ready}

      def deploy_for_site(_id, %{"scenario" => "not_found"}, _opts), do: {:error, :not_found}

      def deploy_for_site(_id, %{"scenario" => "invalid_config"}, _opts),
        do: {:error, {:invalid_store_dir, "store_dir must be an absolute path without '..'"}}

      def deploy_for_site(site_id, %{"agent_uid" => agent_uid} = params, _opts) do
        site = %EdgeSite{id: site_id, name: "Edge Site Alpha", slug: "edge-site-alpha"}

        pkg = %AddonPackage{
          id: "00000000-0000-4000-8000-000000000501",
          addon_id: "nats-leaf",
          name: "NATS Leaf",
          version: "0.2.0",
          status: :approved
        }

        assignment = %{
          id: "00000000-0000-4000-8000-000000000601",
          agent_uid: agent_uid,
          addon_id: "nats-leaf",
          addon_package_id: pkg.id,
          edge_site_id: site_id,
          enabled: true,
          inserted_at: ~U[2026-01-02 03:04:05Z],
          updated_at: ~U[2026-01-02 03:04:05Z]
        }

        compiled = %{
          "server_name" => "nats-edge-site-alpha",
          "jetstream_domain" => "edge_00000000000040008000000000000401",
          "upstream_url" => Map.get(params, "upstream_url", "tls://nats-hub.example.test:7422"),
          "creds_content" => "SYNTH-CREDS-MUST-BE-REDACTED",
          "local_tls" => %{
            "ca_pem" => "SYNTH-CA-PEM",
            "cert_pem" => "SYNTH-CERT-PEM",
            "key_pem" => "SYNTH-KEY-PEM"
          }
        }

        {:ok, NatsLeafAddonDeployment.build_response(site, pkg, assignment, compiled)}
      end
    end

    setup do
      previous = Application.get_env(:serviceradar_web_ng, :nats_leaf_addon_deployment)
      Application.put_env(:serviceradar_web_ng, :nats_leaf_addon_deployment, FakeNatsLeafAddonDeployment)

      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:serviceradar_web_ng, :nats_leaf_addon_deployment)
        else
          Application.put_env(:serviceradar_web_ng, :nats_leaf_addon_deployment, previous)
        end
      end)

      :ok
    end

    test "router binds POST /api/admin/edge-sites/:id/nats-leaf-addon" do
      id = @site.id

      assert %{plug: EdgeSiteController, plug_opts: :deploy_nats_leaf_addon} =
               Phoenix.Router.route_info(
                 Router,
                 "POST",
                 "/api/admin/edge-sites/#{id}/nats-leaf-addon",
                 "localhost"
               )
    end

    test "deploys nats-leaf add-on and redacts inline credentials in response" do
      conn =
        ["settings.edge.manage", "settings.plugins.manage"]
        |> scoped_conn()
        |> EdgeSiteController.deploy_nats_leaf_addon(%{
          "id" => @site.id,
          "agent_uid" => "agent-edge-alpha"
        })

      assert %{"data" => data} = json_response(conn, 200)
      assert data["edge_site_id"] == @site.id
      assert data["agent_uid"] == "agent-edge-alpha"
      assert data["assignment"]["addon_id"] == "nats-leaf"
      assert data["assignment"]["enabled"] == true
      assert data["package"]["version"] == "0.2.0"
      assert data["config"]["creds_content"] == "[REDACTED]"
      assert data["config"]["local_tls"]["ca_pem"] == "[REDACTED]"
      assert data["config"]["local_tls"]["cert_pem"] == "[REDACTED]"
      assert data["config"]["local_tls"]["key_pem"] == "[REDACTED]"
      refute conn.resp_body =~ "SYNTH-CREDS-MUST-BE-REDACTED"
      refute conn.resp_body =~ "SYNTH-KEY-PEM"
    end

    test "enforces authentication and both edge and plugins RBAC permissions" do
      unauth = EdgeSiteController.deploy_nats_leaf_addon(build_conn(), %{"id" => @site.id, "agent_uid" => "agent-1"})

      assert unauth == {:error, :unauthorized}

      for perms <- [
            [],
            ["settings.edge.manage"],
            ["settings.plugins.manage"]
          ] do
        result =
          perms
          |> scoped_conn()
          |> EdgeSiteController.deploy_nats_leaf_addon(%{"id" => @site.id, "agent_uid" => "agent-1"})

        assert result == {:error, :forbidden}
      end
    end

    test "maps validation, missing-package, and readiness errors to explicit HTTP statuses" do
      scope_perms = ["settings.edge.manage", "settings.plugins.manage"]

      for {params, expected_status, expected_error} <- [
            {%{"id" => @site.id, "agent_uid" => ""}, 400, "agent_uid_required"},
            {%{"id" => @site.id, "scenario" => "missing_agent"}, 400, "agent_uid_required"},
            {%{"id" => @site.id, "addon_package_id" => "not-a-uuid"}, 400, "invalid_addon_package_id"},
            {%{"id" => @site.id, "scenario" => "no_approved_package"}, 409, "no_approved_package"},
            {%{"id" => @site.id, "scenario" => "package_not_approved"}, 409, "package_not_approved"},
            {%{"id" => @site.id, "scenario" => "leaf_not_ready"}, 409, "leaf_not_ready"},
            {%{"id" => @site.id, "scenario" => "invalid_addon_package"}, 422, "invalid_addon_package"},
            {%{"id" => @site.id, "scenario" => "invalid_config"}, 422, "invalid_store_dir"}
          ] do
        conn =
          scope_perms
          |> scoped_conn()
          |> EdgeSiteController.deploy_nats_leaf_addon(params)

        assert %{"error" => ^expected_error} = json_response(conn, expected_status)
      end

      assert scope_perms
             |> scoped_conn()
             |> EdgeSiteController.deploy_nats_leaf_addon(%{"id" => @site.id, "scenario" => "not_found"}) ==
               {:error, :not_found}
    end

    test "NatsLeafAddonDeployment.compile_params/2 compiles overrides and rejects unsafe inputs" do
      assert {:ok, compiled} =
               NatsLeafAddonDeployment.compile_params(@site, %{
                 "local_listen" => "127.0.0.1:4222",
                 "monitor_listen" => "127.0.0.1:18222",
                 "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream-alt",
                 "jetstream_max_memory" => "512M",
                 "jetstream_max_file" => "4G",
                 "upstream_url" => "tls://nats-alt.example.test:7422",
                 "account" => "EDGE",
                 "require_hybrid_kex" => "false",
                 "local_auth_file" => "/etc/serviceradar/managed-components/leaf-edge-site-alpha/local-auth.conf",
                 "creds_content" => "IGNORED-INLINE-SECRET"
               })

      assert compiled["server_name"] == "nats-edge-site-alpha"
      assert compiled["local_listen"] == "127.0.0.1:4222"
      assert compiled["monitor_listen"] == "127.0.0.1:18222"
      assert compiled["store_dir"] == "/var/lib/serviceradar/addons/nats-leaf/jetstream-alt"
      assert compiled["jetstream_max_memory"] == "512M"
      assert compiled["jetstream_max_file"] == "4G"
      assert compiled["upstream_url"] == "tls://nats-alt.example.test:7422"
      assert compiled["account"] == "EDGE"
      assert compiled["require_hybrid_kex"] == false
      assert compiled["local_auth_file"] == "/etc/serviceradar/managed-components/leaf-edge-site-alpha/local-auth.conf"
      refute Map.has_key?(compiled, "creds_content")

      assert {:error, {:invalid_require_hybrid_kex, _}} =
               NatsLeafAddonDeployment.compile_params(@site, %{"require_hybrid_kex" => "maybe"})

      assert {:error, {:invalid_store_dir, _}} =
               NatsLeafAddonDeployment.compile_params(@site, %{"store_dir" => "../relative"})

      assert {:error, {:invalid_monitor_listen, _}} =
               NatsLeafAddonDeployment.compile_params(@site, %{"monitor_listen" => "0.0.0.0:8222"})

      assert {:error, {:invalid_upstream_url, _}} =
               NatsLeafAddonDeployment.compile_params(@site, %{"upstream_url" => "https://bad.example.test"})

      assert {:error, :leaf_not_ready} =
               NatsLeafAddonDeployment.compile_params(%{@site | nats_leaf_server: nil}, %{})
    end

    test "NatsLeafAddonDeployment.default_agent_uid/1 prefers managed nats-leaf host_agent_id" do
      assert NatsLeafAddonDeployment.default_agent_uid(@site) == "agent-edge-alpha"

      unmanaged = %{@site | managed_component: nil}
      assert NatsLeafAddonDeployment.default_agent_uid(unmanaged) == ""
    end
  end

  defp scoped_conn(permissions) do
    scope = %Scope{
      user: %{id: "00000000-0000-4000-8000-000000000901", email: "ops@example.test"},
      permissions: MapSet.new(permissions)
    }

    assign(build_conn(), :current_scope, scope)
  end
end
