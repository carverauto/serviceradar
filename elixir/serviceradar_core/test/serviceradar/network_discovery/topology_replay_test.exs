defmodule ServiceRadar.NetworkDiscovery.TopologyReplayTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.TopologyReplay

  @now ~U[2026-12-31 12:00:00.000000Z]

  describe "build_snapshot_payload/3" do
    test "compacts node health summaries and directional link telemetry with safe utilization" do
      nodes = [
        %{
          uid: "sr:rtr-east-1",
          hostname: "bb-rtr-east-1.example.net",
          site_name: "east-pop",
          latitude: 40.7128,
          longitude: -74.006,
          cpu_pct: 42.346,
          memory_pct: 61.2,
          uptime_seconds: 86_400,
          is_available: true,
          alert_count: 1
        },
        %{
          uid: "sr:rtr-equator",
          hostname: "bb-rtr-eq-1.example.net",
          site_name: "eq-pop",
          latitude: 0.0,
          longitude: 30.25,
          cpu_pct: 15,
          memory_pct: 33,
          uptime_seconds: 3_600,
          is_available: true
        },
        %{
          uid: "sr:rtr-null-island",
          hostname: "bb-rtr-bad-1.example.net",
          site_name: "unknown-pop",
          latitude: 0.0,
          longitude: 0.0
        },
        %{
          uid: "sr:rtr-east-1",
          hostname: "duplicate-ignored.example.net"
        },
        %{
          uid: "  "
        }
      ]

      edges = [
        %{
          source_uid: "sr:rtr-east-1",
          target_uid: "sr:rtr-equator",
          source_if: "et-0/0/1",
          target_if: "et-0/0/2",
          source_if_uid: "ifindex:1",
          target_if_uid: "ifindex:2",
          capacity_bps: 100_000_000_000,
          rx_bps: 45_000_000_000,
          tx_bps: 82_500_000_000,
          in_errors_per_sec: 1.5,
          out_errors_per_sec: 0.5,
          discards_per_sec: 2.25
        },
        %{
          source_uid: "sr:rtr-equator",
          target_uid: "sr:rtr-east-1",
          source_if: "et-0/0/2",
          target_if: "et-0/0/1",
          capacity_bps: 0,
          rx_bps: 1_000_000,
          tx_bps: 2_000_000
        },
        %{
          source_uid: "sr:rtr-east-1",
          target_uid: "sr:rtr-null-island",
          capacity_bps: nil,
          rx_bps: 5_000_000,
          tx_bps: 0
        },
        %{
          source_uid: "sr:rtr-east-1"
        }
      ]

      payload = TopologyReplay.build_snapshot_payload(nodes, edges, captured_at: @now)

      assert payload.captured_at == @now
      assert payload.snapshot_version == 1
      assert payload.node_count == 3
      assert payload.edge_count == 3

      assert Enum.map(payload.nodes, & &1["uid"]) == [
               "sr:rtr-east-1",
               "sr:rtr-equator",
               "sr:rtr-null-island"
             ]

      east = Enum.find(payload.nodes, &(&1["uid"] == "sr:rtr-east-1"))
      assert east["hostname"] == "bb-rtr-east-1.example.net"
      assert east["cpu_pct"] == 42.35
      assert east["alert_count"] == 1

      equator = Enum.find(payload.nodes, &(&1["uid"] == "sr:rtr-equator"))
      assert equator["latitude"] == 0.0
      assert equator["longitude"] == 30.25

      null_island = Enum.find(payload.nodes, &(&1["uid"] == "sr:rtr-null-island"))
      assert null_island["latitude"] == nil
      assert null_island["longitude"] == nil

      error_edge =
        Enum.find(
          payload.edges,
          &(&1["source_uid"] == "sr:rtr-east-1" and &1["target_uid"] == "sr:rtr-equator")
        )

      assert error_edge["utilization_pct"] == 82.5
      assert error_edge["errors_per_sec"] == 2.0
      assert error_edge["discards_per_sec"] == 2.25
      assert error_edge["source_if_uid"] == "ifindex:1"
      assert error_edge["target_if_uid"] == "ifindex:2"
      assert error_edge["status"] == "error"

      zero_cap_edge = Enum.find(payload.edges, &(&1["source_uid"] == "sr:rtr-equator"))
      assert zero_cap_edge["utilization_pct"] == 0.0
      assert zero_cap_edge["status"] == "up"

      nil_cap_edge = Enum.find(payload.edges, &(&1["target_uid"] == "sr:rtr-null-island"))
      assert nil_cap_edge["utilization_pct"] == 0.0
    end

    test "clamps utilization to 100.0 and caps node and edge counts" do
      nodes = [
        %{uid: "sr:a", latitude: 51.5, longitude: 0.0},
        %{uid: "sr:b", latitude: 34.05, longitude: -118.24}
      ]

      edges = [
        %{
          source_uid: "sr:a",
          target_uid: "sr:b",
          capacity_bps: 1_000,
          rx_bps: 2_500,
          tx_bps: 500
        },
        %{source_uid: "sr:b", target_uid: "sr:a", capacity_bps: 1_000, rx_bps: 100, tx_bps: 100}
      ]

      payload =
        TopologyReplay.build_snapshot_payload(nodes, edges,
          captured_at: @now,
          max_nodes: 1,
          max_edges: 1
        )

      assert payload.node_count == 1
      assert payload.edge_count == 1
      assert hd(payload.nodes)["uid"] == "sr:a"
      assert hd(payload.nodes)["longitude"] == 0.0
      assert hd(payload.edges)["utilization_pct"] == 100.0
      assert hd(payload.edges)["status"] == "degraded"
    end
  end

  describe "parse_range_params/2" do
    test "defaults to trailing 24 hours and limit 120" do
      assert {:ok, range} = TopologyReplay.parse_range_params(%{}, @now)
      assert range.end_at == @now
      assert range.start_at == ~U[2026-12-30 12:00:00.000000Z]
      assert range.limit == 120
    end

    test "parses ISO8601 bounds and caps limit at 240" do
      params = %{
        "start" => "2026-12-30T00:00:00Z",
        "end" => "2026-12-31T00:00:00Z",
        "limit" => "500"
      }

      assert {:ok, range} = TopologyReplay.parse_range_params(params, @now)
      assert range.start_at == ~U[2026-12-30 00:00:00Z]
      assert range.end_at == ~U[2026-12-31 00:00:00Z]
      assert range.limit == 240
    end

    test "rejects malformed timestamps, inverted windows, oversized windows, and invalid limits" do
      assert {:error, {:invalid_request, _}} =
               TopologyReplay.parse_range_params(%{"start" => "not-a-date"}, @now)

      assert {:error, {:invalid_request, _}} =
               TopologyReplay.parse_range_params(
                 %{"start" => "2026-12-31T12:00:00Z", "end" => "2026-12-31T11:00:00Z"},
                 @now
               )

      assert {:error, {:invalid_request, _}} =
               TopologyReplay.parse_range_params(
                 %{"start" => "2026-11-01T00:00:00Z", "end" => "2026-12-31T00:00:00Z"},
                 @now
               )

      assert {:error, {:invalid_request, _}} =
               TopologyReplay.parse_range_params(%{"limit" => "0"}, @now)

      assert {:error, {:invalid_request, _}} =
               TopologyReplay.parse_range_params(%{"limit" => "abc"}, @now)
    end
  end

  describe "list_frames/3 and format_response/2" do
    test "enforces devices.view or settings.networks.manage permission" do
      assert {:error, :forbidden} = TopologyReplay.list_frames(nil, %{}, now: @now)

      assert {:error, :forbidden} =
               TopologyReplay.list_frames(%{permissions: MapSet.new(["alerts.view"])}, %{},
                 now: @now
               )

      assert :ok = TopologyReplay.authorize_read(%{permissions: MapSet.new(["devices.view"])})

      assert :ok =
               TopologyReplay.authorize_read(%{
                 permissions: MapSet.new(["settings.networks.manage"])
               })

      assert :ok = TopologyReplay.authorize_read(%{role: :system})
    end

    test "returns invalid_request for bad params when caller is authorized" do
      scope = %{permissions: MapSet.new(["devices.view"])}

      assert {:error, {:invalid_request, _}} =
               TopologyReplay.list_frames(scope, %{"limit" => "-5"}, now: @now)
    end

    test "formats ordered frames with ISO8601 timestamps and meta" do
      range = %{
        start_at: ~U[2026-12-31 10:00:00Z],
        end_at: ~U[2026-12-31 12:00:00Z],
        limit: 120
      }

      snapshots = [
        %{
          id: "00000000-0000-0000-0000-000000000001",
          captured_at: ~U[2026-12-31 10:30:00.000000Z],
          snapshot_version: 1,
          node_count: 1,
          edge_count: 1,
          nodes: [%{"uid" => "sr:a"}],
          edges: [%{"source_uid" => "sr:a", "target_uid" => "sr:b", "utilization_pct" => 12.5}]
        }
      ]

      response = TopologyReplay.format_response(snapshots, range)
      assert response.meta.count == 1
      assert response.meta.limit == 120
      assert response.meta.start == "2026-12-31T10:00:00Z"
      assert response.meta.end == "2026-12-31T12:00:00Z"
      assert hd(response.frames).captured_at == "2026-12-31T10:30:00.000000Z"
      assert hd(response.frames).nodes == [%{"uid" => "sr:a"}]
    end
  end

  describe "maybe_record_snapshot_async/3" do
    test "skips when disabled, empty, or task supervisor is not started" do
      assert :disabled =
               TopologyReplay.maybe_record_snapshot_async([%{uid: "sr:a"}], [], enabled: false)

      assert :skipped =
               TopologyReplay.maybe_record_snapshot_async([], [],
                 enabled: true,
                 task_supervisor: :nonexistent_topology_replay_supervisor
               )

      assert :skipped =
               TopologyReplay.maybe_record_snapshot_async([%{uid: "sr:a"}], [],
                 enabled: true,
                 task_supervisor: :nonexistent_topology_replay_supervisor
               )
    end
  end
end
