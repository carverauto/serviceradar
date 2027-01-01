defmodule ServiceRadar.NetworkDiscovery.TopologyReplayDbTest do
  @moduledoc """
  Behavioral CNPG database tests for `TopologyReplay` snapshot persistence,
  bounded retention pruning, and time-range frame queries.
  """
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkDiscovery.TopologyReplay
  alias ServiceRadar.NetworkDiscovery.TopologyReplaySnapshot
  alias ServiceRadar.TestSupport

  require Ash.Query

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

    assert {:ok, old_snap} =
             TopologyReplay.record_snapshot(nodes, edges,
               actor: actor,
               captured_at: t_old,
               prune: false
             )

    assert {:ok, first_snap} =
             TopologyReplay.record_snapshot(nodes, edges,
               actor: actor,
               captured_at: t_one,
               prune: false
             )

    assert {:ok, second_snap} =
             TopologyReplay.record_snapshot(nodes, edges,
               actor: actor,
               captured_at: t_two,
               prune: true,
               retention_hours: 24,
               prune_limit: 50
             )

    # Verify the expired snapshot ID itself was pruned while the retained IDs remain persisted.
    assert {:ok, nil} =
             TopologyReplaySnapshot
             |> Ash.Query.filter(id == ^old_snap.id)
             |> Ash.read_one(actor: actor)

    assert {:ok, retained} =
             TopologyReplaySnapshot
             |> Ash.Query.filter(id in ^[first_snap.id, second_snap.id])
             |> Ash.read(actor: actor)

    assert MapSet.new(Enum.map(retained, & &1.id)) ==
             MapSet.new([first_snap.id, second_snap.id])

    assert {:ok, response} =
             TopologyReplay.list_frames(
               actor,
               %{
                 "start" => "2026-12-31T10:55:00Z",
                 "end" => "2026-12-31T12:00:00Z",
                 "limit" => "240"
               },
               now: ~U[2026-12-31 12:00:00.000000Z]
             )

    frame_ids = Enum.map(response.frames, & &1.id)
    refute old_snap.id in frame_ids

    first_idx = Enum.find_index(frame_ids, &(&1 == first_snap.id))
    second_idx = Enum.find_index(frame_ids, &(&1 == second_snap.id))
    assert is_integer(first_idx)
    assert is_integer(second_idx)
    assert first_idx < second_idx

    latest = Enum.find(response.frames, &(&1.id == second_snap.id))
    assert latest.captured_at == "2026-12-31T11:30:00.000000Z"
    assert [edge] = latest.edges
    assert edge["source_if_uid"] == "ifindex:1"
    assert edge["utilization_pct"] == 42.0
    assert edge["status"] == "error"
  end
end
