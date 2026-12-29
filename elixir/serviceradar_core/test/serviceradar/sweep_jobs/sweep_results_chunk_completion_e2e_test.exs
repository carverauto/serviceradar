defmodule ServiceRadar.SweepJobs.SweepResultsChunkCompletionE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.SweepJobs.SweepPubSub

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  describe "execution completion waits for every chunk" do
    test "a final chunk leaves the execution running until the other chunk arrives", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "final-before-sibling", [])
      execution_id = Ash.UUID.generate()
      final_ip = unique_ip("final-before-#{unique_id}")
      sibling_ip = unique_ip("sibling-after-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      # Indexes are 1 and 2. Completion counts distinct ingested chunks, so the
      # final chunk alone does not close an execution whose total is 2.
      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [available_result(final_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: true
               )

      running = execution_snapshot(execution_id)
      assert running.status == :running
      assert running.completed_at == nil
      assert running.hosts_available == 1
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [unavailable_result(sibling_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
               )

      completed = execution_snapshot(execution_id)
      assert completed.status == :completed
      assert %DateTime{} = completed.completed_at
      assert completed.hosts_available == 1
      assert completed.hosts_failed == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :completed}}

      assert actor
             |> host_result_snapshots(execution_id)
             |> Enum.map(& &1.ip)
             |> Enum.sort() == Enum.sort([final_ip, sibling_ip])
    end

    test "a marker between host chunks keeps the execution running until both arrive", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "cancel-between", [])
      execution_id = Ash.UUID.generate()
      first_ip = unique_ip("cancel-between-a-#{unique_id}")
      second_ip = unique_ip("cancel-between-b-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(first_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
               )

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 total_chunks: 2,
                 is_final: true,
                 is_cancelled: true,
                 cancel_marker: true,
                 marker_chunk_indexes: [0, 1]
               )

      running = execution_snapshot(execution_id)
      assert running.status == :running
      assert running.hosts_available == 1
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [unavailable_result(second_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: false
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert cancelled.hosts_available == 1
      assert cancelled.hosts_failed == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}

      assert actor
             |> host_result_snapshots(execution_id)
             |> Enum.map(&{&1.ip, &1.status})
             |> Enum.sort() ==
               Enum.sort([{first_ip, :available}, {second_ip, :unavailable}])
    end

    test "a one-chunk sweep completes, and a not-cancelled one does too", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "one-chunk-plain", [])
      execution_id = Ash.UUID.generate()
      ip = unique_ip("one-chunk-plain-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(ip)],
                 chunk_index: 0,
                 total_chunks: 1,
                 is_final: true
               )

      completed = execution_snapshot(execution_id)
      assert completed.status == :completed
      assert completed.hosts_available == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :completed}}
    end

    test "a cancel record after completion cancels the execution without counting hosts again",
         %{actor: actor, agent_id: agent_id} do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "cancel-after-complete", [])
      execution_id = Ash.UUID.generate()
      first_ip = unique_ip("cancel-after-a-#{unique_id}")
      second_ip = unique_ip("cancel-after-b-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(first_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
               )

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [available_result(second_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: true
               )

      completed = execution_snapshot(execution_id)
      assert completed.status == :completed
      assert completed.hosts_available == 2

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :completed}}

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 total_chunks: 2,
                 is_final: true,
                 is_cancelled: true,
                 cancel_marker: true,
                 marker_chunk_indexes: [0, 1]
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert cancelled.hosts_available == 2
      assert cancelled.hosts_failed == 0
      assert cancelled.completed_at == completed.completed_at

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}

      assert actor
             |> host_result_snapshots(execution_id)
             |> Enum.map(& &1.ip)
             |> Enum.sort() == Enum.sort([first_ip, second_ip])
    end

    test "a non-final cancelled chunk stays running until the final chunk", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "cancelled-chunks", [])
      execution_id = Ash.UUID.generate()
      first_ip = unique_ip("cancelled-chunk-a-#{unique_id}")
      final_ip = unique_ip("cancelled-chunk-b-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(first_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false,
                 is_cancelled: true
               )

      running = execution_snapshot(execution_id)
      assert running.status == :running
      assert running.completed_at == nil
      assert running.hosts_available == 1
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [unavailable_result(final_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: true,
                 is_cancelled: true
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert %DateTime{} = cancelled.completed_at
      assert cancelled.hosts_available == 1
      assert cancelled.hosts_failed == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}

      assert actor
             |> host_result_snapshots(execution_id)
             |> Enum.map(&{&1.ip, &1.status})
             |> Enum.sort() == Enum.sort([{first_ip, :available}, {final_ip, :unavailable}])
    end

    test "two host chunks without a final stay running until the marker", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "marker-after", [])
      execution_id = Ash.UUID.generate()
      first_ip = unique_ip("marker-after-a-#{unique_id}")
      second_ip = unique_ip("marker-after-b-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(first_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
               )

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [unavailable_result(second_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: false
               )

      running = execution_snapshot(execution_id)
      assert running.status == :running
      assert running.hosts_available == 1
      assert running.hosts_failed == 1
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 total_chunks: 2,
                 is_final: true,
                 is_cancelled: true,
                 cancel_marker: true,
                 marker_chunk_indexes: [0, 1]
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert cancelled.hosts_available == 1
      assert cancelled.hosts_failed == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}
    end

    test "a one-chunk sweep the marker follows keeps the host and cancels", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "one-chunk-marker-after", [])
      execution_id = Ash.UUID.generate()
      ip = unique_ip("one-chunk-after-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(ip)],
                 chunk_index: 0,
                 total_chunks: 1,
                 is_final: true
               )

      completed = execution_snapshot(execution_id)
      assert completed.status == :completed
      assert completed.hosts_available == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :completed}}

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 total_chunks: 1,
                 is_final: true,
                 is_cancelled: true,
                 cancel_marker: true,
                 marker_chunk_indexes: [0]
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert cancelled.hosts_available == 1
      assert cancelled.completed_at == completed.completed_at

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}

      assert [%{ip: ^ip, status: :available}] = host_result_snapshots(actor, execution_id)
    end
  end
end
