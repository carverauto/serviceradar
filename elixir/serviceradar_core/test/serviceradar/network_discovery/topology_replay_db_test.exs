defmodule ServiceRadar.NetworkDiscovery.TopologyReplayDbTest do
  @moduledoc """
  Behavioral CNPG database tests for `TopologyReplay` snapshot persistence,
  bounded retention pruning, and time-range frame queries.
  """
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkDiscovery.TopologyReplay
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "record_snapshot persists compact frames, prunes expired snapshots, and list_frames returns ordered frames in window" do
    actor = SystemActor.system(:topology_replay_db_test)
    t_old = ~U[2026-12-20 00:00:00.000000Z]
    t_one = ~U[2026-12-31 11:00:00.000000Z]
    t_two = ~U[2026-12-31 11:30:00.000000Z]

    nodes = [
      %{
        uid: "sr:bb-west-1",
        hostname: "bb-west-1.example.net",
        site_code: "WEST",
        site_name: "west-pop",
        latitude: 37.7749,
        longitude: -122.4194,
        cpu_pct: 25.0,
        memory_pct: 40.0,
        uptime_seconds: 86_400,
        is_available: true
      }
    ]

    edges = [
      %{
        source_uid: "sr:bb-west-1",
        target_uid: "sr:bb-east-1",
        source_if: "et-0/0/1",
        source_if_uid: "ifindex:1",
        capacity_bps: 100_000_000_000,
        rx_bps: 42_000_000_000,
        tx_bps: 30_000_000_000,
        errors_per_sec: 1.5,
        discards_per_sec: 0.5
      }
    ]

    assert {:ok, _old} =
             TopologyReplay.record_snapshot(nodes, edges,
               actor: actor,
               captured_at: t_old,
               prune: false
             )

    assert {:ok, _first} =
             TopologyReplay.record_snapshot(nodes, edges,
               actor: actor,
               captured_at: t_one,
               prune: false
             )

    assert {:ok, _second} =
             TopologyReplay.record_snapshot(nodes, edges,
               actor: actor,
               captured_at: t_two,
               prune: true,
               retention_hours: 24,
               prune_limit: 50
             )

    assert {:ok, response} =
             TopologyReplay.list_frames(
               actor,
               %{
                 "start" => "2026-12-19T00:00:00Z",
                 "end" => "2026-12-31T12:00:00Z",
                 "limit" => "50"
               },
               now: ~U[2026-12-31 12:00:00.000000Z]
             )

    captured_timestamps = Enum.map(response.frames, & &1.captured_at)
    assert "2026-12-31T11:00:00.000000Z" in captured_timestamps
    assert "2026-12-31T11:30:00.000000Z" in captured_timestamps
    refute "2026-12-20T00:00:00.000000Z" in captured_timestamps

    latest = Enum.find(response.frames, &(&1.captured_at == "2026-12-31T11:30:00.000000Z"))
    assert [edge] = latest.edges
    assert edge["source_if_uid"] == "ifindex:1"
    assert edge["utilization_pct"] == 42.0
    assert edge["status"] == "error"
  end
end
