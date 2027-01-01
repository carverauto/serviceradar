defmodule ServiceRadarWebNGWeb.Api.EdgeSiteNatsLeafAddonTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.NatsLeafServer
  alias ServiceRadar.Plugins.AddonStatus
  alias ServiceRadar.Plugins.AddonStatusIngestor
  alias ServiceRadarWebNG.Edge.NatsLeafAddonStatus
  alias ServiceRadarWebNGWeb.Api.EdgeSiteController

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
end
