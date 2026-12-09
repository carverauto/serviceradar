defmodule ServiceRadarWebNGWeb.TopologyLive.GodViewHorizonEgressOverlayTest do
  use ExUnit.Case, async: false

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.TopologyLive.GodViewControlState
  alias ServiceRadarWebNGWeb.TopologyLive.GodViewHorizonEgressOverlay

  @moduletag :db_free

  defp base_socket(assigns \\ %{}) do
    defaults = %{
      __changed__: %{},
      flash: %{},
      horizon_egress_cache: nil,
      mtr_paths_cache: nil,
      topology_layers: %{
        backbone: true,
        inferred: false,
        endpoints: false,
        mtr_paths: true,
        horizon_egress: false
      }
    }

    %Socket{assigns: Map.merge(defaults, assigns)}
  end

  defp pop_push_events(socket) do
    get_in(socket.private, [:live_temp, :push_events]) || []
  end

  test "normalizes string-keyed egress topology payload and preserves all Horizon fields" do
    sample_response = %{
      "max_hops" => 4,
      "truncated" => false,
      "egress_devices" => [
        %{
          "id" => "sr:edge-rtr-01",
          "kind" => "Device",
          "label" => "edge-rtr-01",
          "ip" => "192.0.2.1",
          "if_name" => "et-0/0/0",
          "if_index" => 12,
          "egress_source" => "manual",
          "port_speed_mbps" => 10_000
        }
      ],
      "external_nodes" => [
        %{
          "id" => "asn:64512",
          "kind" => "ASN",
          "label" => "Example Upstream",
          "asn" => 64_512,
          "region" => "us-east",
          "ip" => "198.51.100.1",
          "rpki_state" => "invalid",
          "rtbh_active" => true,
          "outage_state" => "confirmed_outage",
          "port_speed_mbps" => 100_000,
          "metro" => "Ashburn",
          "iata" => "IAD",
          "country_code" => "US",
          "irr_status" => "valid"
        }
      ],
      "edges" => [
        %{
          "src_id" => "sr:edge-rtr-01",
          "dst_id" => "asn:64512",
          "kind" => "EGRESSES_TO",
          "border_asn" => 64_512,
          "as_boundary_confidence" => 0.95,
          "avg_rtt_us" => 14_200,
          "loss_pct" => 1.5,
          "port_speed_mbps" => 10_000,
          "if_name" => "et-0/0/0",
          "if_index" => 12,
          "egress_source" => "manual",
          "last_seen" => "2026-11-27T12:00:00Z"
        }
      ]
    }

    socket =
      GodViewHorizonEgressOverlay.push_egress_data(base_socket(),
        now_ms: 1_000,
        egress_topology_fun: fn opts ->
          assert opts[:max_hops] == 4
          assert opts[:limit] == 200
          {:ok, sample_response}
        end
      )

    assert [["god_view:horizon_egress_data", payload]] = pop_push_events(socket)
    assert payload.max_hops == 4
    assert payload.truncated == false
    assert [device] = payload.egress_devices
    assert device.id == "sr:edge-rtr-01"
    assert device.egress_source == "manual"
    assert device.port_speed_mbps == 10_000
    assert device.if_name == "et-0/0/0"
    assert device.if_index == 12

    assert [ext_node] = payload.external_nodes
    assert ext_node.id == "asn:64512"
    assert ext_node.asn == 64_512
    assert ext_node.rpki_state == "invalid"
    assert ext_node.rtbh_active == true
    assert ext_node.outage_state == "confirmed_outage"
    assert ext_node.port_speed_mbps == 100_000
    assert ext_node.metro == "Ashburn"
    assert ext_node.iata == "IAD"
    assert ext_node.country_code == "US"
    assert ext_node.irr_status == "valid"

    assert [edge] = payload.edges
    assert edge.src_id == "sr:edge-rtr-01"
    assert edge.dst_id == "asn:64512"
    assert edge.avg_rtt_us == 14_200
    assert edge.loss_pct == 1.5
    assert edge.port_speed_mbps == 10_000
    assert edge.egress_source == "manual"
    assert edge.egress_primary == true
    assert edge.health == "degraded"
    assert edge.has_bmp_session_data == false
    assert edge.last_seen == "2026-11-27T12:00:00Z"

    # Must be JSON-encodable without raising
    assert is_binary(Jason.encode!(payload))
  end

  test "filters out nodes beyond upstream ASN, preserves one edge per (interface, ASN), and computes BMP + Horizon health" do
    sample_response = %{
      "max_hops" => 4,
      "truncated" => false,
      "egress_devices" => [
        %{
          "id" => "sr:edge-rtr-01",
          "kind" => "Device",
          "label" => "edge-rtr-01",
          "ip" => "192.0.2.1",
          "if_name" => "et-0/0/0",
          "egress_source" => "bmp"
        }
      ],
      "external_nodes" => [
        %{
          "id" => "asn:64500",
          "kind" => "ASN",
          "label" => "Primary Transit",
          "asn" => 64_500,
          "outage_state" => "up"
        },
        %{
          "id" => "asn:64501",
          "kind" => "ASN",
          "label" => "Secondary Transit",
          "asn" => 64_501,
          "outage_state" => "confirmed_outage"
        },
        %{
          "id" => "198.51.100.0/24",
          "kind" => "Prefix",
          "asn" => 64_500,
          "rtbh_active" => true,
          "rpki_state" => "valid"
        },
        %{"id" => "ixp:iad-01", "kind" => "IXP", "label" => "Example IXP"},
        %{"id" => "saas:app-east", "kind" => "SaasTarget", "label" => "Example SaaS"},
        %{"id" => "vantage:probe-01", "kind" => "Vantage", "label" => "Probe 1"},
        %{"id" => "asn:64599", "kind" => "ASN", "label" => "Second Hop Upstream", "asn" => 64_599}
      ],
      "edges" => [
        %{
          "src_id" => "sr:edge-rtr-01",
          "dst_id" => "asn:64500",
          "kind" => "EGRESSES_TO",
          "border_asn" => 64_500,
          "if_name" => "et-0/0/0",
          "egress_source" => "bmp",
          "egress_primary" => true
        },
        %{
          "src_id" => "sr:edge-rtr-01",
          "dst_id" => "asn:64500",
          "kind" => "EGRESSES_TO",
          "border_asn" => 64_500,
          "if_name" => "et-0/0/1",
          "egress_source" => "bmp",
          "egress_primary" => true
        },
        %{
          "src_id" => "sr:edge-rtr-01",
          "dst_id" => "asn:64501",
          "kind" => "EGRESSES_TO",
          "border_asn" => 64_501,
          "if_name" => "et-0/0/0",
          "egress_source" => "manual",
          "egress_primary" => false
        },
        %{"src_id" => "sr:edge-rtr-01", "dst_id" => "198.51.100.0/24", "kind" => "INTERFACE_PREFIX"},
        %{"src_id" => "asn:64500", "dst_id" => "198.51.100.0/24", "kind" => "ORIGIN_PREFIX"},
        %{"src_id" => "asn:64599", "dst_id" => "asn:64500", "kind" => "AS_REL_PROVIDER"},
        %{"src_id" => "asn:64500", "dst_id" => "ixp:iad-01", "kind" => "IXP_MEMBER"},
        %{"src_id" => "asn:64500", "dst_id" => "saas:app-east", "kind" => "ANYCAST_SERVES"}
      ]
    }

    bmp_sessions = [
      # et-0/0/0 -> AS64500: live up, but prefix 198.51.100.0/24 has RTBH -> degraded
      %{
        device_uid: "sr:edge-rtr-01",
        interface_uid: "if-0",
        if_name: "et-0/0/0",
        peer_asn: 64_500,
        state: "up",
        confidence: "live",
        last_transition_at: ~U[2026-11-27 12:05:00Z]
      },
      # et-0/0/1 -> AS64500: live down -> down
      %{
        device_uid: "sr:edge-rtr-01",
        interface_uid: "if-1",
        if_name: "et-0/0/1",
        peer_asn: 64_500,
        state: "down",
        confidence: "live",
        last_transition_at: ~U[2026-11-27 12:10:00Z]
      }
      # et-0/0/0 -> AS64501: no BMP sessions, Horizon outage -> degraded, has_bmp_session_data: false
    ]

    socket =
      GodViewHorizonEgressOverlay.push_egress_data(base_socket(),
        now_ms: 1_000,
        egress_topology_fun: fn _opts -> {:ok, sample_response} end,
        bmp_sessions_fun: fn ["sr:edge-rtr-01"] -> bmp_sessions end
      )

    assert [["god_view:horizon_egress_data", payload]] = pop_push_events(socket)

    # Only directly connected upstream ASNs render (no Prefix, IXP, SaasTarget, Vantage, or 2nd-hop ASN)
    assert Enum.sort(Enum.map(payload.external_nodes, & &1.id)) == ["asn:64500", "asn:64501"]

    # Both interfaces to AS64500 and the edge to AS64501 remain distinct
    assert length(payload.edges) == 3

    edge_if0 = Enum.find(payload.edges, &(&1.if_name == "et-0/0/0" and &1.dst_id == "asn:64500"))
    assert edge_if0.health == "degraded"
    assert edge_if0.has_bmp_session_data == true
    assert edge_if0.last_transition_at == "2026-11-27T12:05:00Z"
    assert Enum.any?(edge_if0.health_sources, &(&1.kind == "horizon_prefix" and &1.rtbh_active == true))

    edge_if1 = Enum.find(payload.edges, &(&1.if_name == "et-0/0/1" and &1.dst_id == "asn:64500"))
    assert edge_if1.health == "down"
    assert edge_if1.has_bmp_session_data == true
    assert edge_if1.last_transition_at == "2026-11-27T12:10:00Z"

    edge_horizon_only = Enum.find(payload.edges, &(&1.dst_id == "asn:64501"))
    assert edge_horizon_only.health == "degraded"
    assert edge_horizon_only.has_bmp_session_data == false
    assert edge_horizon_only.egress_primary == false

    assert [
             %{kind: "horizon_outage", state: "confirmed_outage"},
             %{
               kind: "horizon_prefix",
               rtbh_active: true,
               rpki_invalid: false,
               prefixes: ["198.51.100.0/24"]
             }
           ] = edge_horizon_only.health_sources

    asn_64500 = Enum.find(payload.external_nodes, &(&1.id == "asn:64500"))
    assert asn_64500.health == "down"
  end

  test "degrades a live-up BMP edge when a device egress prefix originated by a different ASN has RTBH active" do
    sample_response = %{
      "max_hops" => 2,
      "truncated" => false,
      "egress_devices" => [
        %{
          "id" => "sr:edge-rtr-02",
          "kind" => "Device",
          "label" => "edge-rtr-02",
          "ip" => "192.0.2.2",
          "if_name" => "et-0/0/0",
          "egress_source" => "bmp"
        }
      ],
      "external_nodes" => [
        %{
          "id" => "asn:64512",
          "kind" => "ASN",
          "label" => "Transit Peer",
          "asn" => 64_512,
          "outage_state" => "up"
        },
        %{
          "id" => "198.51.100.0/24",
          "kind" => "Prefix",
          "asn" => 65_000,
          "rtbh_active" => true,
          "rpki_state" => "valid"
        }
      ],
      "edges" => [
        %{
          "src_id" => "sr:edge-rtr-02",
          "dst_id" => "asn:64512",
          "kind" => "EGRESSES_TO",
          "border_asn" => 64_512,
          "if_name" => "et-0/0/0",
          "egress_source" => "bmp",
          "egress_primary" => true
        },
        %{
          "src_id" => "sr:edge-rtr-02",
          "dst_id" => "198.51.100.0/24",
          "kind" => "INTERFACE_PREFIX"
        },
        %{
          "src_id" => "sr:edge-rtr-02",
          "dst_id" => "198.51.100.0/24",
          "kind" => "INTERFACE_PREFIX"
        }
      ]
    }

    bmp_sessions = [
      %{
        device_uid: "sr:edge-rtr-02",
        interface_uid: "if-0",
        if_name: "et-0/0/0",
        peer_asn: 64_512,
        state: "up",
        confidence: "live",
        last_transition_at: ~U[2026-11-27 12:20:00Z]
      }
    ]

    socket =
      GodViewHorizonEgressOverlay.push_egress_data(base_socket(),
        now_ms: 1_000,
        egress_topology_fun: fn _opts -> {:ok, sample_response} end,
        bmp_sessions_fun: fn ["sr:edge-rtr-02"] -> bmp_sessions end
      )

    assert [["god_view:horizon_egress_data", payload]] = pop_push_events(socket)
    assert [edge] = payload.edges
    assert edge.dst_id == "asn:64512"
    assert edge.health == "degraded"
    assert edge.has_bmp_session_data == true

    assert Enum.any?(edge.health_sources, fn src ->
             src.kind == "horizon_prefix" and src.rtbh_active == true and
               src.prefixes == ["198.51.100.0/24"]
           end)
  end

  test "caches normalized payload for 10_000ms and refreshes after TTL expires" do
    calls = :counters.new(1, [])

    loader = fn _opts ->
      count = :counters.get(calls, 1) + 1
      :counters.put(calls, 1, count)

      {:ok,
       %{
         "max_hops" => count,
         "truncated" => false,
         "egress_devices" => [],
         "external_nodes" => [],
         "edges" => []
       }}
    end

    %Socket{} =
      socket1 =
      GodViewHorizonEgressOverlay.push_egress_data(base_socket(),
        now_ms: 10_000,
        egress_topology_fun: loader
      )

    assert [["god_view:horizon_egress_data", %{max_hops: 1}]] = pop_push_events(socket1)
    assert :counters.get(calls, 1) == 1

    # Within 10s TTL -> uses cache
    %Socket{} =
      socket2 =
      GodViewHorizonEgressOverlay.push_egress_data(
        %{socket1 | private: %{live_temp: %{}}},
        now_ms: 19_999,
        egress_topology_fun: loader
      )

    assert [["god_view:horizon_egress_data", %{max_hops: 1}]] = pop_push_events(socket2)
    assert :counters.get(calls, 1) == 1

    # At 10s TTL boundary -> reloads
    socket3 =
      GodViewHorizonEgressOverlay.push_egress_data(
        %{socket2 | private: %{live_temp: %{}}},
        now_ms: 20_000,
        egress_topology_fun: loader
      )

    assert [["god_view:horizon_egress_data", %{max_hops: 2}]] = pop_push_events(socket3)
    assert :counters.get(calls, 1) == 2
  end

  test "handles :graph_store_unavailable gracefully with empty payload and no error flash" do
    socket =
      GodViewHorizonEgressOverlay.push_egress_data(base_socket(),
        now_ms: 1_000,
        egress_topology_fun: fn _opts -> {:error, :graph_store_unavailable} end
      )

    assert socket.assigns.flash == %{}

    assert [["god_view:horizon_egress_data", payload]] = pop_push_events(socket)
    assert payload == GodViewHorizonEgressOverlay.empty_payload()
  end

  test "flashes error and clears payload on unexpected graph read failure" do
    socket =
      GodViewHorizonEgressOverlay.push_egress_data(base_socket(),
        now_ms: 1_000,
        egress_topology_fun: fn _opts -> {:error, :timeout} end
      )

    assert socket.assigns.flash["error"] =~ "Internet Egress / Horizon topology is unavailable"
    assert is_nil(socket.assigns.horizon_egress_cache)
    assert [["god_view:horizon_egress_data", payload]] = pop_push_events(socket)
    assert payload == GodViewHorizonEgressOverlay.empty_payload()
  end

  test "toggle_topology_layer toggles horizon_egress and pushes or clears egress data" do
    previous_fun = Application.get_env(:serviceradar_web_ng, :horizon_egress_topology_fun)

    Application.put_env(:serviceradar_web_ng, :horizon_egress_topology_fun, fn _opts ->
      {:ok,
       %{
         "max_hops" => 2,
         "truncated" => false,
         "egress_devices" => [%{"id" => "sr:gw-1", "egress_source" => "automagic"}],
         "external_nodes" => [%{"id" => "asn:64513", "kind" => "ASN", "asn" => 64_513}],
         "edges" => [%{"src_id" => "sr:gw-1", "dst_id" => "asn:64513", "kind" => "EGRESSES_TO"}]
       }}
    end)

    on_exit(fn ->
      if is_nil(previous_fun),
        do: Application.delete_env(:serviceradar_web_ng, :horizon_egress_topology_fun),
        else: Application.put_env(:serviceradar_web_ng, :horizon_egress_topology_fun, previous_fun)
    end)

    %Socket{} =
      socket_on = GodViewControlState.toggle_topology_layer(base_socket(), "horizon_egress")

    assert socket_on.assigns.topology_layers.horizon_egress == true

    events_on = pop_push_events(socket_on)

    assert Enum.any?(events_on, fn
             ["god_view:set_topology_layers", %{layers: %{"horizon_egress" => true}}] -> true
             _ -> false
           end)

    assert Enum.any?(events_on, fn
             ["god_view:horizon_egress_data", data] -> length(data.egress_devices) == 1
             _ -> false
           end)

    socket_off =
      GodViewControlState.toggle_topology_layer(
        %{socket_on | private: %{live_temp: %{}}},
        "horizon_egress"
      )

    assert socket_off.assigns.topology_layers.horizon_egress == false

    events_off = pop_push_events(socket_off)

    assert Enum.any?(events_off, fn
             ["god_view:set_topology_layers", %{layers: %{"horizon_egress" => false}}] -> true
             _ -> false
           end)

    assert ["god_view:horizon_egress_data", GodViewHorizonEgressOverlay.empty_payload()] in events_off
  end
end
