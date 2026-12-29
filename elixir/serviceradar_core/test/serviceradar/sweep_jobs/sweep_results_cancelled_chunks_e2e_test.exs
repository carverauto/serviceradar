defmodule ServiceRadar.SweepJobs.SweepResultsCancelledChunksE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepPubSub

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  describe "chunks that arrive after their execution was closed" do
    test "a cancelled execution stays cancelled when the agent's remaining chunks arrive", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "cancelled-run", [])
      execution_id = Ash.UUID.generate()
      first_ip = unique_ip("cancelled-first-#{unique_id}")
      late_ip = unique_ip("cancelled-late-#{unique_id}")
      final_ip = unique_ip("cancelled-final-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(first_ip)],
                 chunk_index: 0,
                 total_chunks: 3,
                 is_final: false
               )

      # The subscription is live: a running execution reports its progress.
      assert_receive {:sweep_execution_progress, %{execution_id: ^execution_id}}

      {:ok, running} = Ash.get(SweepGroupExecution, execution_id, actor: actor)
      assert running.status == :running
      assert running.hosts_available == 1

      assert {:ok, _cancelled} =
               running
               |> Ash.Changeset.for_update(
                 :fail,
                 %{error_message: "cancelled by operator@example.com"},
                 actor: actor
               )
               |> Ash.update()

      closed = execution_snapshot(execution_id)
      assert closed.status == :failed

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(late_ip)],
                 chunk_index: 1,
                 total_chunks: 3,
                 is_final: false
               )

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [unavailable_result(final_ip)],
                 chunk_index: 2,
                 total_chunks: 3,
                 is_final: true
               )

      # Neither chunk advanced, completed or re-announced the closed run...
      assert execution_snapshot(execution_id) == closed
      assert closed.error_message == "cancelled by operator@example.com"
      refute_received {:sweep_execution_progress, %{execution_id: ^execution_id}}
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      # ...but the hosts it did scan are still recorded.
      assert actor
             |> host_result_snapshots(execution_id)
             |> Enum.map(& &1.ip)
             |> Enum.sort() == Enum.sort([first_ip, late_ip, final_ip])
    end

    test "a superseded execution stays superseded while the newer run completes", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "superseded-run", [])
      older_id = Ash.UUID.generate()
      newer_id = Ash.UUID.generate()
      older_ip = unique_ip("superseded-older-#{unique_id}")
      newer_ip = unique_ip("superseded-newer-#{unique_id}")
      newer_final_ip = unique_ip("superseded-newer-final-#{unique_id}")

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, older_id, [available_result(older_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
               )

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, newer_id, [available_result(newer_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
               )

      superseded = execution_snapshot(older_id)
      assert superseded.status == :failed
      assert superseded.error_message == "superseded by new execution"

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, older_id, [available_result(older_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: true
               )

      assert execution_snapshot(older_id) == superseded

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 newer_id,
                 [unavailable_result(newer_final_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: true
               )

      completed = execution_snapshot(newer_id)
      assert completed.status == :completed
      assert completed.hosts_available == 1
      assert completed.hosts_failed == 1
      assert %DateTime{} = completed.completed_at
    end
  end

  describe "a final chunk the agent marked cancelled" do
    test "stays running until every chunk arrives, then cancels with both chunks' hosts", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "cancelled-final", [])
      execution_id = Ash.UUID.generate()
      final_ip = unique_ip("cancelled-final-#{unique_id}")
      sibling_ip = unique_ip("cancelled-sibling-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [available_result(final_ip)],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: true,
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
                 [unavailable_result(sibling_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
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
             |> Enum.sort() == Enum.sort([{final_ip, :available}, {sibling_ip, :unavailable}])
    end

    test "a cancelled data chunk with no hosts is counted as a data chunk", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "empty-cancelled-chunk", [])
      execution_id = Ash.UUID.generate()
      first_ip = unique_ip("empty-cancelled-chunk-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 chunk_index: 1,
                 total_chunks: 2,
                 is_final: true,
                 is_cancelled: true
               )

      marked = execution_snapshot(execution_id)
      assert marked.status == :running
      assert marked.completed_at == nil
      assert marked.hosts_available == 0
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(first_ip)],
                 chunk_index: 0,
                 total_chunks: 2,
                 is_final: false
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert %DateTime{} = cancelled.completed_at
      assert cancelled.hosts_available == 1
      assert cancelled.hosts_failed == 0

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}

      assert [%{ip: ^first_ip, status: :available}] = host_result_snapshots(actor, execution_id)
    end

    test "a marker that omits a dropped chunk closes once the chunks it names arrive", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "marker-dropped-chunk", [])
      execution_id = Ash.UUID.generate()
      first_ip = unique_ip("marker-dropped-a-#{unique_id}")
      last_ip = unique_ip("marker-dropped-c-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(first_ip)],
                 chunk_index: 0,
                 total_chunks: 3,
                 is_final: false
               )

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 total_chunks: 2,
                 is_final: true,
                 is_cancelled: true,
                 cancel_marker: true,
                 marker_chunk_indexes: [0, 2]
               )

      running = execution_snapshot(execution_id)
      assert running.status == :running
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert {:ok, _stats} =
               ingest_chunk(
                 actor,
                 group.id,
                 agent_id,
                 execution_id,
                 [unavailable_result(last_ip)],
                 chunk_index: 2,
                 total_chunks: 3,
                 is_final: true
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert %DateTime{} = cancelled.completed_at
      assert cancelled.hosts_available == 1
      assert cancelled.hosts_failed == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}
    end

    test "a marker for a one-chunk sweep waits for that host chunk", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "one-chunk-marker-first", [])
      execution_id = Ash.UUID.generate()
      ip = unique_ip("one-chunk-marker-#{unique_id}")
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 total_chunks: 1,
                 is_final: true,
                 is_cancelled: true,
                 cancel_marker: true,
                 marker_chunk_indexes: [0]
               )

      assert execution_snapshot(execution_id).status == :running
      refute_received {:sweep_execution_completed, %{execution_id: ^execution_id}}

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [available_result(ip)],
                 chunk_index: 0,
                 total_chunks: 1,
                 is_final: true
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert cancelled.hosts_available == 1

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}

      assert [%{ip: ^ip, status: :available}] = host_result_snapshots(actor, execution_id)
    end

    test "a marker that names no data chunks closes immediately", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "zero-chunk-marker", [])
      execution_id = Ash.UUID.generate()
      :ok = SweepPubSub.subscribe()

      assert {:ok, _stats} =
               ingest_chunk(actor, group.id, agent_id, execution_id, [],
                 total_chunks: 0,
                 is_final: true,
                 is_cancelled: true,
                 cancel_marker: true,
                 marker_chunk_indexes: []
               )

      cancelled = execution_snapshot(execution_id)
      assert cancelled.status == :cancelled
      assert %DateTime{} = cancelled.completed_at
      assert cancelled.hosts_available == 0
      assert cancelled.hosts_failed == 0

      assert_receive {:sweep_execution_completed,
                      %{execution_id: ^execution_id, status: :cancelled}}

      assert host_result_snapshots(actor, execution_id) == []
    end
  end
end
