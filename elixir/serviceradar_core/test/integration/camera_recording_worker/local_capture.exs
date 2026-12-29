defmodule ServiceRadar.Test.CameraRecording.LocalCapture do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Camera.RecordingControl
  alias ServiceRadarCoreElx.CameraRecording.Capture
  alias ServiceRadarCoreElx.CameraRecording.Supervisor, as: RecordingSupervisor
  alias ServiceRadarCoreElx.CameraRecording.Worker
  alias ServiceRadarCoreElx.CameraRecording.Workers
  alias ServiceRadarRecording.Spool

  require Ash.Query

  def assert_one_shot_freeze(ctx) do
    owner = owner(ctx, 30_000)

    {:ok, viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    {task, worker, ref} = start_capture(ctx, owner)

    for unit <- Enum.take(ctx.media.units, 45) do
      send(ctx.pipeline, {:media_chunk, unit})
      assert :ok = await_capture_progress(worker, unit.sequence)
    end

    assert {:ok, %{snapshot: snapshot}} = Worker.status(worker)
    assert snapshot.high_water > 0

    repeated =
      Enum.map(ctx.media.units, fn unit ->
        %{unit | pts: unit.pts + 450_000, dts: unit.dts + 450_000, sequence: unit.sequence + 75}
      end)

    _ =
      Enum.reduce_while(Enum.drop(ctx.media.units, 45) ++ repeated, nil, fn unit, _acc ->
        send(ctx.pipeline, {:media_chunk, unit})

        case await_capture_progress(worker, unit.sequence) do
          :ok -> {:cont, nil}
          :stopped -> {:halt, nil}
        end
      end)

    assert {:ok, %{block_id: block_id} = receipt} = Task.await(task, 5_000)
    assert Map.keys(receipt) == [:block_id]
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    assert [%{id: viewer_id, kind: :viewer}] = consumers(owner, ctx.actor)
    assert viewer_id == viewer.id
    assert recorder_claim(ctx).state == :released

    [block] = recording_blocks(ctx)
    assert block.id == block_id
    assert block.state == :sealed
    assert block.archive_published_at == nil
    assert block.descriptor["identity"]["clock"]["utc_mapping"] == "unknown"
    assert length(block.descriptor["fragments"]) == 3
    assert block.descriptor["init"]["length"] <= 1_048_576
    assert block.descriptor["media"]["length"] <= 16_777_216
    assert Enum.all?(block.descriptor["fragments"], &(&1["length"] <= 4_194_304))

    assert {:ok, recovered} = Spool.recover(ctx.storage, snapshot.directory, snapshot.identity)
    recovered = Spool.snapshot(recovered)
    assert recovered.sealed?

    assert Enum.map(recovered.entries, & &1["sha256"]) ==
             Enum.map(block.descriptor["fragments"], & &1["sha256"])

    assert recovered.sha256 == block.descriptor["media"]["sha256"]
    assert_packet_count(recovered, ctx.tmp_dir, 105)
    assert_live_delivery(ctx, List.last(repeated))
  end

  def assert_caller_loss_preserves_viewer(ctx) do
    owner = owner(ctx, 30_000)

    {:ok, viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    {task, worker, ref} = start_capture(ctx, owner)

    for unit <- Enum.take(ctx.media.units, 45) do
      send(ctx.pipeline, {:media_chunk, unit})
      assert :ok = await_capture_progress(worker, unit.sequence)
    end

    assert {:ok, %{snapshot: snapshot}} = Worker.status(worker)
    assert snapshot.high_water > 0

    files =
      Map.new(
        ~w(init.mp4 media.m4s journal),
        &{&1, File.read!(Path.join(snapshot.directory, &1))}
      )

    Task.shutdown(task, :brutal_kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    assert [%{id: viewer_id, kind: :viewer}] = consumers(owner, ctx.actor)
    assert viewer_id == viewer.id
    assert recorder_claim(ctx).state == :released

    assert [%{state: :open_local, descriptor: nil, archive_published_at: nil}] =
             recording_blocks(ctx)

    for {name, bytes} <- files do
      assert File.read!(Path.join(snapshot.directory, name)) == bytes
    end

    assert_live_delivery(ctx, List.last(ctx.media.units))
  end

  def assert_stalled_start_obeys_deadline(ctx) do
    owner = owner(ctx, 90_000)
    tasks = start_supervised!(Task.Supervisor)
    workers = Workers
    :ok = :sys.suspend(workers)

    try do
      task = Task.Supervisor.async_nolink(tasks, fn -> Capture.once(ctx.relay.id) end)
      abandoned = Task.Supervisor.async_nolink(tasks, fn -> Capture.once(ctx.relay.id) end)
      coordinator = await_stalled_capture(abandoned, workers)
      coordinator_ref = Process.monitor(coordinator)
      Task.shutdown(abandoned, :brutal_kill)
      assert {:error, :capture_timeout} = Task.await(task, 35_000)
      assert_receive {:DOWN, ^coordinator_ref, :process, ^coordinator, :killed}, 5_000
    after
      :ok = :sys.resume(workers)
    end

    # The call is ordered behind the late start request. That request must not
    # create a recorder with a fresh budget after its coordinator has gone away.
    assert [] == DynamicSupervisor.which_children(workers)
    assert {:ok, current_owner} = IngestOwnership.for_relay(ctx.relay.id, actor: ctx.actor)
    assert current_owner.id == owner.id
    assert current_owner.epoch == owner.epoch
    assert [] == recording_blocks(ctx)
    assert [] == consumers(owner, ctx.actor)
    assert_live_delivery(ctx, List.last(ctx.media.units))
  end

  def assert_admission_guards(ctx) do
    owner = owner(ctx, 30_000)
    Application.put_env(:serviceradar_core_elx, :camera_recording_enabled, false)
    assert {:error, :recording_disabled} = Capture.once(ctx.relay.id)
    assert [] == recording_blocks(ctx)
    assert [] == consumers(owner, ctx.actor)
    Application.put_env(:serviceradar_core_elx, :camera_recording_enabled, true)

    assert {:ok, _control} =
             RecordingControl.stop(
               %{deployment_ref: Ecto.UUID.generate(), generation: 1},
               %{"contract_version" => 1, "revision" => "1", "admission" => "stopped"},
               actor: ctx.actor
             )

    assert {:error, :recording_stopped} = Capture.once(ctx.relay.id)
    assert [] == recording_blocks(ctx)
    assert [] == consumers(owner, ctx.actor)
    assert_live_delivery(ctx, List.last(ctx.media.units))
  end

  def assert_recorder_retains_ingest(ctx) do
    owner = owner(ctx, 30_000)

    {:ok, viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    {before_attach, after_attach} = Enum.split(ctx.media.units, 15)
    for unit <- before_attach, do: send(ctx.pipeline, {:media_chunk, unit})
    assert false == Membrane.Pipeline.call(ctx.pipeline, {:webrtc_viewer_alive?, "no-viewer"})
    {worker, ref} = start_worker(ctx, owner)
    assert :ok = IngestOwnership.release_consumer(owner, viewer.id, actor: ctx.actor)
    assert {:error, :consumers_active} = IngestOwnership.begin_idle_close(owner, actor: ctx.actor)
    assert [%{kind: :recorder}] = consumers(owner, ctx.actor)

    for unit <- after_attach do
      send(ctx.pipeline, {:media_chunk, unit})
      assert :ok = await_progress(worker, unit.sequence)
    end

    # Retain an independent consumer while teardown asks the public manager to
    # close idle ingest. This also keeps the test away from agent command dispatch.
    {:ok, analysis} =
      IngestOwnership.acquire_consumer(owner, :analysis, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    send(ctx.pipeline, :end_of_stream)

    assert_receive {:camera_recording, ^worker,
                    {:stopped, %{reason: :completed, snapshot: snapshot}}},
                   5_000

    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    assert [%{id: id}] = consumers(owner, ctx.actor)
    assert id == analysis.id
    assert snapshot.sealed?

    [block] =
      RecordingBlock
      |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
      |> Ash.read!(actor: ctx.actor)

    assert block.state == :sealed
    assert block.descriptor["identity"] == snapshot.identity
    assert block.descriptor["init"] == snapshot.init
    assert block.descriptor["media"]["sha256"] == snapshot.sha256
    assert block.descriptor["format"]["codec"] =~ "avc1.42"

    assert {:ok, upload} =
             RecordingBlocks.acquire_upload(block.id, Ecto.UUID.generate(), 30_000,
               actor: ctx.actor
             )

    assert upload.storage_id ==
             Application.fetch_env!(:serviceradar_core_elx, :camera_recording_storage_id)

    assert {:ok, :released} = RecordingBlocks.release_upload(upload, actor: ctx.actor)

    assert %{next_block_sequence: 1, recorder_epoch: epoch, state: :released} =
             recorder_claim(ctx)

    assert snapshot.identity["recorder_epoch"] == epoch
    assert snapshot.identity["clock"]["utc_mapping"] == "unknown"
    assert List.last(snapshot.entries)["tail_duration_source"] == "previous_sample"
    assert {:ok, recovered} = Spool.recover(ctx.storage, snapshot.directory, snapshot.identity)
    assert hd(snapshot.entries)["start_ns"] == 3_000_000_000
    assert_packet_count(Spool.snapshot(recovered), ctx.tmp_dir, 45)
  end

  def assert_finite_capacity_seal(ctx) do
    owner = owner(ctx, 30_000)

    {:ok, _analysis} =
      IngestOwnership.acquire_consumer(owner, :analysis, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    {worker, ref} = start_worker(ctx, owner, spool_limits: %{max_fragments: 1})

    stopped =
      Enum.reduce_while(ctx.media.units, nil, fn unit, _acc ->
        send(ctx.pipeline, {:media_chunk, unit})

        case await_progress(worker, unit.sequence) do
          :ok -> {:cont, nil}
          {:stopped, result} -> {:halt, result}
        end
      end)

    assert %{reason: :block_full, seal_error: nil, snapshot: snapshot} = stopped
    assert snapshot.sealed?
    assert length(snapshot.entries) == 1
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    assert_live_delivery(ctx, List.last(ctx.media.units))

    # A fresh recorder on the same still-running ingest must allocate a new
    # generation, preserving the previous immutable directory on this storage.
    {replacement, replacement_ref} = start_worker(ctx, owner)

    for unit <- Enum.take(ctx.media.units, 45) do
      unit = %{
        unit
        | pts: unit.pts + 450_000,
          dts: unit.dts + 450_000,
          sequence: unit.sequence + 75
      }

      send(ctx.pipeline, {:media_chunk, unit})
      assert :ok = await_progress(replacement, unit.sequence)
    end

    send(ctx.pipeline, :end_of_stream)

    assert_receive {:camera_recording, ^replacement,
                    {:stopped, %{reason: :completed, snapshot: next}}},
                   5_000

    assert_receive {:DOWN, ^replacement_ref, :process, ^replacement, :normal}, 5_000
    assert next.identity["recorder_epoch"] == snapshot.identity["recorder_epoch"] + 1
    assert next.directory != snapshot.directory
    assert next.identity["clock"]["clock_epoch"] != snapshot.identity["clock"]["clock_epoch"]
    assert %{next_block_sequence: 1} = recorder_claim(ctx)
    assert {:ok, _old} = Spool.recover(ctx.storage, snapshot.directory, snapshot.identity)
    assert {:ok, _new} = Spool.recover(ctx.storage, next.directory, next.identity)
  end

  def assert_administrative_stop(ctx) do
    owner = owner(ctx, 30_000)

    {:ok, viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    {worker, ref} = start_worker(ctx, owner)

    for unit <- Enum.take(ctx.media.units, 45) do
      send(ctx.pipeline, {:media_chunk, unit})
      assert :ok = await_progress(worker, unit.sequence)
    end

    assert {:ok, _control} =
             RecordingControl.stop(
               %{deployment_ref: Ecto.UUID.generate(), generation: 1},
               %{"contract_version" => 1, "revision" => "1", "admission" => "stopped"},
               actor: ctx.actor
             )

    stopped_claim = recorder_claim(ctx)

    # Let the existing renewal timer discover the durable stop. A synthetic
    # renewal message would not prove that an idle camera stops recording.
    assert_receive {:camera_recording, ^worker,
                    {:stopped, %{reason: :recording_stopped, snapshot: snapshot, seal_error: nil}}},
                   7_000

    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    assert snapshot.sealed?
    assert [%{id: viewer_id, kind: :viewer}] = consumers(owner, ctx.actor)
    assert viewer_id == viewer.id
    released_claim = recorder_claim(ctx)
    assert released_claim.state == :released
    assert released_claim.lease_expires_at == stopped_claim.lease_expires_at
    assert_live_delivery(ctx, List.last(ctx.media.units))

    [block] =
      RecordingBlock
      |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
      |> Ash.read!(actor: ctx.actor)

    assert block.state == :sealed
    assert block.descriptor["media"]["sha256"] == snapshot.sha256
    assert List.last(snapshot.entries)["tail_duration_source"] == "previous_sample"
    assert {:ok, recovered} = Spool.recover(ctx.storage, snapshot.directory, snapshot.identity)
    assert_packet_count(Spool.snapshot(recovered), ctx.tmp_dir, 45)

    assert {:ok, replacement} =
             RecordingSupervisor.start_recorder(
               owner: owner,
               media_ingest_id: ctx.relay.media_ingest_id,
               spool_root: ctx.root,
               notify: self()
             )

    replacement_ref = Process.monitor(replacement)

    assert_receive {:camera_recording, ^replacement,
                    {:stopped, %{reason: :recording_stopped, snapshot: nil}}},
                   5_000

    refute_receive {:camera_recording, ^replacement, :ready}
    assert_receive {:DOWN, ^replacement_ref, :process, ^replacement, replacement_reason}, 5_000
    assert replacement_reason in [:normal, :noproc]
    assert recorder_claim(ctx).recorder_epoch == released_claim.recorder_epoch

    assert [block.id] ==
             RecordingBlock
             |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
             |> Ash.read!(actor: ctx.actor)
             |> Enum.map(& &1.id)
  end

  defp start_capture(ctx, owner) do
    tasks = start_supervised!(Task.Supervisor)
    task = Task.Supervisor.async_nolink(tasks, fn -> Capture.once(ctx.relay.id) end)
    deadline = System.monotonic_time(:millisecond) + 5_000

    worker =
      await_capture(
        fn ->
          case Registry.lookup(
                 ServiceRadarCoreElx.CameraRecording.Registry,
                 {owner.id, owner.epoch}
               ) do
            [{worker, _}] ->
              case Worker.status(worker) do
                {:ok, _} -> {:ready, worker}
                _ -> :waiting
              end

            [] ->
              :waiting
          end
        end,
        deadline
      )

    {task, worker, Process.monitor(worker)}
  end

  defp await_stalled_capture(task, workers) do
    await_capture(
      fn ->
        {:monitors, monitors} = Process.info(task.pid, :monitors)
        {:messages, messages} = Process.info(Process.whereis(workers), :messages)

        case Enum.find_value(messages, fn
               {:"$gen_call", {pid, _tag}, _request} ->
                 if {:process, pid} in monitors, do: pid

               _ ->
                 nil
             end) do
          nil -> :waiting
          coordinator -> {:ready, coordinator}
        end
      end,
      System.monotonic_time(:millisecond) + 5_000
    )
  end

  defp await_capture_progress(worker, sequence) do
    await_capture(
      fn ->
        case Worker.status(worker) do
          {:ok, %{last_sequence: ^sequence}} -> {:ready, :ok}
          _ -> :waiting
        end
      end,
      System.monotonic_time(:millisecond) + 5_000
    )
  catch
    :exit, {:noproc, _} -> :stopped
    :exit, {:normal, _} -> :stopped
  end
end
