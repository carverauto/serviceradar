defmodule ServiceRadar.Camera.RecordingWorkerIntegrationTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.ConsumerLease
  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadar.Camera.NVRArchiveReceipt
  alias ServiceRadar.Camera.RecorderClaim
  alias ServiceRadar.Camera.RecorderOwnership
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Camera.RecordingControl
  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.RelaySessionManager
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.Credentials.NativeDescriptors
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Repo
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures
  alias ServiceRadarCoreElx.CameraRecording.ArchiveBlockJob
  alias ServiceRadarCoreElx.CameraRecording.Capture
  alias ServiceRadarCoreElx.CameraRecording.ContinuousManager
  alias ServiceRadarCoreElx.CameraRecording.NVRCapture
  alias ServiceRadarCoreElx.CameraRecording.NVRWorker
  alias ServiceRadarCoreElx.CameraRecording.Supervisor, as: RecordingSupervisor
  alias ServiceRadarCoreElx.CameraRecording.Worker
  alias ServiceRadarCoreElx.CameraRecording.Workers
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry
  alias ServiceRadarCoreElx.TestSupport.SyntheticCameraMedia
  alias ServiceRadarRecording.Spool
  alias ServiceRadarRecording.Storage
  alias ServiceRadarRecordingMetadata.CanonicalJSON
  alias ServiceRadarRecordingMetadata.Descriptor

  require Ash.Query

  @moduletag :integration
  @moduletag :tmp_dir
  @replaced_marker "00000000-0000-4000-8000-000000000099\n"
  # The NVR client's 4-byte zero end marker as a chunk, then the chunked body end.
  @ingest_request_end "4\r\n" <> <<0::32>> <> "\r\n0\r\n\r\n"

  defmodule RegistrationFault do
    @moduledoc false
    use Ash.Notifier
    use Ash.Tracer

    def start_span(_, _), do: :ok
    def stop_span, do: :ok
    def set_error(_, _), do: :ok
    def get_span_context, do: nil
    def set_span_context(_), do: :ok
    def trace_type?(type), do: type == :action

    def set_metadata(:action, %{action: action, resource: resource}) do
      with {worker, ^resource, ^action, fault} <- Application.get_env(:ash, __MODULE__),
           true <- self() == worker or worker in Process.get(:"$callers", []) do
        fault.()
      else
        _ -> :ok
      end
    end

    def set_metadata(_, _), do: :ok

    def notify(%{metadata: %{observer: observer}}) do
      send(observer, :freeze_reply_lost)
      raise DBConnection.ConnectionError, "synthetic connection loss after commit"
    end
  end

  setup ctx do
    Fixtures.recording_recovery_gate(ctx.tmp_dir)
    {:ok, _} = Application.ensure_all_started(:membrane_core)
    previous = Application.get_env(:serviceradar_core_elx, :camera_recording_enabled, false)
    previous_storage = Application.get_env(:serviceradar_core_elx, :camera_recording_storage_id)
    previous_root = Application.get_env(:serviceradar_core_elx, :camera_recording_spool_root)
    Application.put_env(:serviceradar_core_elx, :camera_recording_enabled, true)

    Application.put_env(
      :serviceradar_core_elx,
      :camera_recording_storage_id,
      Ecto.UUID.generate()
    )

    on_exit(fn ->
      Application.put_env(:serviceradar_core_elx, :camera_recording_enabled, previous)
      Application.put_env(:serviceradar_core_elx, :camera_recording_storage_id, previous_storage)
      Application.put_env(:serviceradar_core_elx, :camera_recording_spool_root, previous_root)
    end)

    start_supervised!(RecordingSupervisor)
    # No test here uses ContinuousManager; stopping it while idle avoids its
    # 5 s policy-query tick colliding with teardown and closing the sandbox.
    :ok = Supervisor.terminate_child(RecordingSupervisor, ContinuousManager)
    start_supervised!(ViewerRegistry)
    start_supervised!(PipelineManager)
    actor = SystemActor.system(:camera_recording_test)
    key = Ecto.UUID.generate()

    {:ok, source} =
      Source.create_source(
        %{device_uid: "sr:synthetic-recorder-#{key}", vendor: "acme", vendor_camera_id: key},
        actor: actor
      )

    # An unboxed test commits its rows: delete them by the source they all hang
    # off, and restore the deployment recording-control row that admission
    # initializes.
    if ctx[:sandbox] == :unboxed do
      Fixtures.preserve_recording_control()
      on_exit(fn -> Fixtures.cleanup(source.id) end)
    end

    {:ok, profile} =
      StreamProfile.create_profile(%{camera_source_id: source.id, profile_name: "main"},
        actor: actor
      )

    {:ok, relay} =
      RelaySession.create_session(
        %{
          camera_source_id: source.id,
          stream_profile_id: profile.id,
          agent_id: "agent-example",
          gateway_id: "gateway-example"
        },
        actor: actor
      )

    ingest_id = Ecto.UUID.generate()

    {:ok, relay} =
      RelaySession.activate(
        relay,
        %{
          media_ingest_id: ingest_id,
          lease_expires_at: DateTime.shift(DateTime.utc_now(), minute: 1)
        },
        actor: actor
      )

    {:ok, %{pipeline_pid: pipeline}} =
      PipelineManager.open_session(%{relay_session_id: relay.id, media_ingest_id: ingest_id})

    on_exit(fn -> Membrane.Pipeline.terminate(pipeline, force?: true) end)
    root = Path.join(ctx.tmp_dir, "spool")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    Application.put_env(:serviceradar_core_elx, :camera_recording_spool_root, root)

    {:ok, storage} =
      Storage.initialize(
        root,
        Application.fetch_env!(:serviceradar_core_elx, :camera_recording_storage_id)
      )

    media = SyntheticCameraMedia.generate(ctx.tmp_dir, "source")
    media = %{media | units: Enum.map(media.units, &Map.put(&1, :media_ingest_id, ingest_id))}

    %{
      source: source,
      profile: profile,
      relay: relay,
      pipeline: pipeline,
      actor: actor,
      root: root,
      storage: storage,
      media: media
    }
  end

  test "one-shot capture freezes only three complete fragments and releases its own consumer",
       ctx do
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

  test "losing the one-shot caller stops recording while preserving local bytes and its viewer",
       ctx do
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

  test "one-shot deadline includes a stalled start and survives loss of its caller", ctx do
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

  test "one-shot admission cannot bypass installed opt-in or durable stop", ctx do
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

  test "recorder retains ingest after viewer release and seals real media under its own lease",
       ctx do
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

  test "finite local capacity seals committed fragments and leaves live delivery running", ctx do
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

  test "administrative stop drains and seals the recorder without renewing or interrupting its viewer",
       ctx do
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

  test "an expired real consumer lease admits no queued work or readable receipt", ctx do
    owner = owner(ctx, 5_000)
    {worker, ref} = start_worker(ctx, owner)
    :ok = :sys.suspend(worker)
    [first, second | _] = ctx.media.units
    send(ctx.pipeline, {:media_chunk, first})
    # Expire the real, capped lease while its actual worker cannot consume media.
    Process.sleep(5_100)
    assert_live_delivery(ctx, second)
    :ok = :sys.resume(worker)

    assert_receive {:camera_recording, ^worker,
                    {:stopped, %{reason: :lease_expired, snapshot: nil}}},
                   5_000

    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    assert File.ls!(ctx.root) == [".storage-id"]

    [block] =
      RecordingBlock
      |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
      |> Ash.read!(actor: ctx.actor)

    assert block.state == :open_local

    assert {:error, :recording_block_unfrozen} =
             RecordingBlocks.acquire_upload(block.id, Ecto.UUID.generate(), 30_000,
               actor: ctx.actor
             )
  end

  test "missing or misbound storage refuses startup before recorder authority and leaves live delivery",
       ctx do
    owner = owner(ctx, 30_000)

    {:ok, viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    marker = Path.join(ctx.root, ".storage-id")
    File.rm!(marker)

    for {reason, sequence} <- [{:storage_identity_missing, 0}, {:storage_identity_mismatch, 1}] do
      if reason == :storage_identity_mismatch do
        {:ok, _} = Storage.initialize(ctx.root, Ecto.UUID.generate())
      end

      assert {:error, ^reason} =
               RecordingSupervisor.start_recorder(
                 owner: owner,
                 media_ingest_id: ctx.relay.media_ingest_id,
                 spool_root: ctx.root,
                 notify: self()
               )

      assert recorder_claim(ctx) == nil

      assert [] =
               RecordingBlock
               |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
               |> Ash.read!(actor: ctx.actor)

      assert [%{id: viewer_id, kind: :viewer}] = consumers(owner, ctx.actor)
      assert viewer_id == viewer.id
      assert_live_delivery(ctx, Enum.at(ctx.media.units, sequence))
    end
  end

  test "a changed marker stops recording without a new receipt or freeze and preserves live delivery",
       ctx do
    owner = owner(ctx, 30_000)

    {:ok, _viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    {worker, ref} = start_worker(ctx, owner)
    first = Enum.take(ctx.media.units, 45)

    for unit <- first do
      send(ctx.pipeline, {:media_chunk, unit})
      assert :ok = await_progress(worker, unit.sequence)
    end

    assert {:ok, %{snapshot: %{entries: [_ | _]} = snapshot}} = Worker.status(worker)

    before =
      Map.new(File.ls!(snapshot.directory), &{&1, File.read!(Path.join(snapshot.directory, &1))})

    File.write!(Path.join(ctx.root, ".storage-id"), "00000000-0000-4000-8000-000000000012\n")
    assert {:error, :storage_identity_mismatch} = Worker.status(worker)
    release_hook = capture_recorder_release(1_100)
    # A burst of the remaining units can fill the finite inbox and stop as
    # queue_full before persistence reaches the storage guard. Renewal is the
    # scheduled production event that checks storage first.
    send(worker, :renew_lease)

    assert_receive {:camera_recording, ^worker,
                    {:stopped, %{reason: :storage_identity_mismatch, snapshot: nil}}},
                   5_000

    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    detach_freeze_hook(release_hook)
    assert_receive {:recorder_claim_released_by, ^worker, _callers}, 1_000

    assert Map.new(
             File.ls!(snapshot.directory),
             &{&1, File.read!(Path.join(snapshot.directory, &1))}
           ) == before

    assert %{state: :released, next_block_sequence: 1} = recorder_claim(ctx)
    assert [%{kind: :viewer}] = consumers(owner, ctx.actor)
    assert_live_delivery(ctx, List.last(ctx.media.units))

    [block] =
      RecordingBlock
      |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
      |> Ash.read!(actor: ctx.actor)

    assert block.state == :open_local
    assert block.descriptor == nil

    assert {:error, :recording_block_unfrozen} =
             RecordingBlocks.acquire_upload(block.id, Ecto.UUID.generate(), 30_000,
               actor: ctx.actor
             )
  end

  test "marker replacement across freeze keeps the end-of-stream receipt and refuses current reads",
       ctx do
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

    # Rewrite the marker when the freeze update returns, before the worker
    # treats that committed row as its stopped receipt.
    handler = capture_freeze_marker_replacement(ctx.root)
    send(ctx.pipeline, :end_of_stream)

    assert_receive {:camera_recording, ^worker,
                    {:stopped, %{reason: :completed, snapshot: snapshot, seal_error: nil}}},
                   5_000

    detach_freeze_hook(handler)
    assert_historical_receipt(ctx, worker, ref, snapshot)
    assert [%{id: viewer_id, kind: :viewer}] = consumers(owner, ctx.actor)
    assert viewer_id == viewer.id
  end

  test "marker replacement across freeze keeps the finite-capacity receipt and refuses current reads",
       ctx do
    owner = owner(ctx, 30_000)

    {:ok, _viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    {worker, ref} = start_worker(ctx, owner, spool_limits: %{max_fragments: 1})
    handler = capture_freeze_marker_replacement(ctx.root)

    stopped =
      Enum.reduce_while(ctx.media.units, nil, fn unit, _acc ->
        send(ctx.pipeline, {:media_chunk, unit})

        case await_progress(worker, unit.sequence) do
          :ok -> {:cont, nil}
          {:stopped, result} -> {:halt, result}
        end
      end)

    detach_freeze_hook(handler)
    assert %{reason: :block_full, seal_error: nil, snapshot: snapshot} = stopped
    assert snapshot.sealed?
    assert length(snapshot.entries) == 1
    assert_historical_receipt(ctx, worker, ref, snapshot)
    assert [%{kind: :viewer}] = consumers(owner, ctx.actor)
    assert_live_delivery(ctx, List.last(ctx.media.units))
  end

  defp recording_blocks(ctx) do
    RecordingBlock
    |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
    |> Ash.read!(actor: ctx.actor)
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

  defp await_capture(probe, deadline) do
    case probe.() do
      {:ready, result} ->
        result

      :waiting ->
        assert System.monotonic_time(:millisecond) < deadline,
               "one-shot recorder did not make bounded progress"

        receive do
        after
          10 -> await_capture(probe, deadline)
        end
    end
  end

  defp owner(ctx, ttl) do
    {:ok, owner} =
      IngestOwnership.acquire(ctx.source.id, ctx.profile.id, Ecto.UUID.generate(), ttl,
        actor: ctx.actor
      )

    {:ok, owner} = IngestOwnership.bind_relay(owner, ctx.relay.id, actor: ctx.actor)
    owner
  end

  defp start_worker(ctx, owner, opts \\ []) do
    {:ok, worker} =
      RecordingSupervisor.start_recorder(
        [
          owner: owner,
          media_ingest_id: ctx.relay.media_ingest_id,
          spool_root: ctx.root,
          notify: self()
        ] ++ opts
      )

    ref = Process.monitor(worker)
    assert_receive {:camera_recording, ^worker, :ready}, 5_000
    {worker, ref}
  end

  defp consumers(owner, actor) do
    {:ok, consumers} =
      ConsumerLease
      |> Ash.Query.filter(ingest_owner_id == ^owner.id and owner_epoch == ^owner.epoch)
      |> Ash.read(actor: actor)

    consumers
  end

  defp recorder_claim(ctx) do
    RecorderClaim
    |> Ash.Query.filter(relay_session_id == ^ctx.relay.id)
    |> Ash.read_one!(actor: ctx.actor)
  end

  defp await_progress(worker, sequence, attempts \\ 100)
  defp await_progress(_worker, _sequence, 0), do: flunk("recorder did not make bounded progress")

  defp await_progress(worker, sequence, attempts) do
    receive do
      {:camera_recording, ^worker, {:stopped, result}} -> {:stopped, result}
    after
      0 ->
        case Worker.status(worker) do
          {:ok, %{last_sequence: ^sequence}} ->
            :ok

          _ ->
            Process.sleep(10)
            await_progress(worker, sequence, attempts - 1)
        end
    end
  catch
    :exit, _ ->
      assert_receive {:camera_recording, ^worker, {:stopped, result}}, 5_000
      {:stopped, result}
  end

  defp assert_live_delivery(ctx, unit) do
    viewer = "synthetic-observer"
    :ok = RelayPubSub.subscribe_viewer(ctx.relay.id, viewer)
    :ok = RelayPubSub.viewer_join(ctx.relay.id, viewer)
    :sys.get_state(ViewerRegistry)
    send(ctx.pipeline, {:media_chunk, unit})
    sequence = unit.sequence
    assert_receive {:camera_relay_viewer_chunk, %{sequence: ^sequence}}, 1_000
    assert Process.alive?(ctx.pipeline)
  end

  defp capture_freeze_marker_replacement(root) do
    handler_id = {__MODULE__, make_ref()}
    parent = self()
    {:ok, once} = Agent.start_link(fn -> false end)

    on_exit(fn ->
      detach_freeze_hook(handler_id)
      if Process.alive?(once), do: Agent.stop(once)
    end)

    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])

    :ok =
      :telemetry.attach(
        handler_id,
        event,
        fn _event, _measurements, metadata, _config ->
          if freeze_update?(metadata) and claim_once(once) do
            File.write!(Path.join(root, ".storage-id"), @replaced_marker)
            send(parent, {:marker_replaced_across_freeze, self()})
          end
        end,
        nil
      )

    handler_id
  end

  defp capture_recorder_release(delay_ms) do
    handler_id = {__MODULE__, make_ref()}
    parent = self()
    {:ok, once} = Agent.start_link(fn -> false end)

    on_exit(fn ->
      detach_freeze_hook(handler_id)
      if Process.alive?(once), do: Agent.stop(once)
    end)

    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])

    :ok =
      :telemetry.attach(
        handler_id,
        event,
        fn _event, _measurements, metadata, _config ->
          if recorder_claim_release_update?(metadata) and claim_once(once) do
            Process.sleep(delay_ms)
            send(parent, {:recorder_claim_released_by, self(), Process.get(:"$callers", [])})
          end
        end,
        nil
      )

    handler_id
  end

  defp detach_freeze_hook(handler_id) do
    _ = :telemetry.detach(handler_id)
    :ok
  end

  defp claim_once(agent) do
    Agent.get_and_update(agent, fn seen -> {not seen, true} end)
  end

  defp recorder_claim_release_update?(%{query: query} = metadata) do
    sql = query |> query_text() |> String.downcase()
    source = metadata[:source]

    claims? =
      source == "camera_recorder_claims" or String.contains?(sql, "camera_recorder_claims")

    params = List.wrap(metadata[:params])

    released? =
      Enum.any?(params, &(&1 in ["released", :released])) or String.contains?(sql, "'released'")

    successful_query?(metadata) and claims? and released? and update_statement?(sql)
  end

  defp recorder_claim_release_update?(_metadata), do: false

  defp freeze_update?(%{query: query} = metadata) do
    sql = query |> query_text() |> String.downcase()
    source = metadata[:source]

    blocks? =
      source == "camera_recording_blocks" or String.contains?(sql, "camera_recording_blocks")

    successful_query?(metadata) and blocks? and String.contains?(sql, "descriptor") and
      update_statement?(sql)
  end

  defp freeze_update?(_metadata), do: false

  defp update_statement?(sql) do
    String.match?(sql, ~r/(?:^|\s)update\s/) and
      not String.match?(sql, ~r/(?:^|\s)for\s+update\b/)
  end

  defp successful_query?(%{result: {:ok, _}}), do: true
  defp successful_query?(%{result: %{num_rows: rows}}) when is_integer(rows), do: true
  defp successful_query?(_metadata), do: false

  defp query_text(query) when is_binary(query), do: query
  defp query_text(query) when is_list(query), do: IO.iodata_to_binary(query)
  defp query_text(%{query: query}), do: query_text(query)
  defp query_text(_query), do: ""

  defp assert_historical_receipt(ctx, worker, ref, snapshot) do
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
    assert_receive {:marker_replaced_across_freeze, ^worker}, 1_000
    assert snapshot.sealed?
    assert {:error, :storage_identity_mismatch} = Storage.verify(ctx.storage)
    assert {:error, :storage_identity_mismatch} = Spool.read_init(snapshot)

    assert {:error, :storage_identity_mismatch} =
             Spool.recover(ctx.storage, snapshot.directory, snapshot.identity)

    [block] =
      RecordingBlock
      |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
      |> Ash.read!(actor: ctx.actor)

    assert block.state == :sealed
    assert block.descriptor["identity"] == snapshot.identity
    assert block.descriptor["media"]["sha256"] == snapshot.sha256

    assert {:ok, upload} =
             RecordingBlocks.acquire_upload(block.id, Ecto.UUID.generate(), 30_000,
               actor: ctx.actor
             )

    assert upload.storage_id ==
             Application.fetch_env!(:serviceradar_core_elx, :camera_recording_storage_id)

    assert {:ok, :released} = RecordingBlocks.release_upload(upload, actor: ctx.actor)
  end

  defp assert_packet_count(snapshot, directory, expected) do
    {:ok, init} = Spool.read_init(snapshot)

    payload =
      Enum.map(snapshot.entries, fn entry ->
        {:ok, bytes} = Spool.read_fragment(snapshot, entry["sequence"])
        bytes
      end)

    path = Path.join(directory, "recovered.mp4")
    File.write!(path, [init | payload])

    args = [
      "-v",
      "error",
      "-count_packets",
      "-select_streams",
      "v:0",
      "-show_entries",
      "stream=nb_read_packets",
      "-of",
      "csv=p=0",
      path
    ]

    assert {output, 0} =
             System.cmd(SyntheticCameraMedia.tool("ffprobe"), args, stderr_to_stdout: true)

    assert String.trim(output) == Integer.to_string(expected)
  end

  test "NVRCapture.once_source streams bounded relay media into serviceradar_nvr, retains decodable fMP4 across restart, and catalogs the sealed block",
       ctx do
    nvr_ctx = Fixtures.context()
    nvr = setup_nvr_release(ctx.tmp_dir)
    daemon = start_nvr_daemon(nvr)
    parent = self()

    task =
      Task.async(fn ->
        NVRCapture.once_source(
          nvr_ctx.source.id,
          nvr_ctx.profile.id,
          "serviceradar-nvr-0",
          actor: nvr_ctx.actor,
          control_gateway_resolver: fn _agent, gateway -> {:ok, gateway} end,
          dispatch_open: fn _agent, payload, opts, _requester ->
            send(parent, {:nvr_relay_open_dispatched, payload.relay_session_id})
            {:ok, opts[:command_id]}
          end,
          config_file: nvr.client_config,
          token_file: nvr.token_file,
          bounds: %{max_frames: 60, max_bytes: 8_388_608, max_duration_ms: 6_000}
        )
      end)

    assert_receive {:nvr_relay_open_dispatched, relay_id}, 5_000
    assert {:ok, pending_relay} = RelaySession.get_by_id(relay_id, actor: nvr_ctx.actor)
    ingest_id = Ecto.UUID.generate()
    assert {:ok, active_relay} = Fixtures.activate(nvr_ctx, pending_relay, ingest_id)
    nvr_owner = Fixtures.owner(nvr_ctx)

    {:ok, viewer} =
      IngestOwnership.acquire_consumer(nvr_owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: nvr_ctx.actor
      )

    {:ok, %{pipeline_pid: pipeline}} =
      PipelineManager.open_session(%{
        relay_session_id: active_relay.id,
        media_ingest_id: ingest_id
      })

    on_exit(fn -> Membrane.Pipeline.terminate(pipeline, force?: true) end)

    _worker = await_nvr_worker_attached(nvr_owner)
    units = Enum.map(ctx.media.units, &Map.put(&1, :media_ingest_id, ingest_id))
    Enum.each(units, &send(pipeline, {:media_chunk, &1}))

    assert {:ok, receipt} = Task.await(task, 15_000)
    assert receipt.status == :sealed_local
    assert receipt.storage_id == nvr.storage_id
    assert receipt.member == "serviceradar-nvr-0"
    assert receipt.relay_session_id == active_relay.id
    assert receipt.recorder_epoch == 1
    assert receipt.frames_sent == 60
    assert receipt.bytes_sent > 0
    assert String.match?(receipt.block_key, ~r/\A[0-9a-f]{64}\z/)

    assert [%{id: viewer_id, kind: :viewer}] = consumers(nvr_owner, nvr_ctx.actor)
    assert viewer_id == viewer.id

    claim =
      RecorderClaim
      |> Ash.Query.filter(relay_session_id == ^active_relay.id)
      |> Ash.read_one!(actor: nvr_ctx.actor)

    assert claim.state == :released
    assert claim.storage_id == nvr.storage_id
    assert claim.recorder_epoch == 1
    assert claim.next_block_sequence == 1

    [block] =
      RecordingBlock
      |> Ash.Query.filter(camera_source_id == ^nvr_ctx.source.id)
      |> Ash.read!(actor: nvr_ctx.actor)

    assert block.id == receipt.recording_block_id
    assert block.block_key == receipt.block_key
    assert block.storage_id == nvr.storage_id
    assert block.archive_published_at == nil

    # The frozen descriptor is the NVR's own description of the bytes it sealed.
    assert block.state == :sealed
    assert block.descriptor["identity"] == RecordingBlock.identity(block)
    media_path = Path.join([nvr.spool_dir, block.block_key, "media.m4s"])
    assert block.descriptor["media"]["length"] == File.stat!(media_path).size

    assert {:registered, entry_id} = receipt.catalog
    assert [entry] = catalog_entries(nvr.storage_id)
    assert entry.id == entry_id
    assert entry.recording_block_id == block.id
    assert entry.block_key == block.block_key
    assert entry.descriptor_sha256 == block.descriptor_sha256
    assert entry.local_state == :present

    # A block on an NVR volume is archived by the NVR, never by the older upload path.
    assert {:error, :nvr_local_storage_block} =
             RecordingBlocks.acquire_upload(block.id, Ecto.UUID.generate(), 30_000,
               actor: nvr_ctx.actor
             )

    # Playback: the catalog entry's local read plans, served by the NVR read
    # listener with the read-purpose credentials, are the init segment and the
    # fragments of the captured media.
    played = play_cataloged_block(nvr, nvr_ctx.source.id, entry, block.descriptor)
    played_mp4 = Path.join(nvr.dir, "played.mp4")
    File.write!(played_mp4, played)

    assert_live_delivery(%{relay: active_relay, pipeline: pipeline}, List.last(units))

    stop_nvr_daemon(daemon)
    restarted = start_nvr_daemon(nvr)
    stop_nvr_daemon(restarted)

    exported_mp4 = export_nvr_block(nvr, receipt.block_key)
    mp4_bytes = File.read!(exported_mp4)
    assert byte_size(mp4_bytes) in 1..16_777_216

    expected_raw = binary_part(decode_rawvideo(ctx.media.path), 0, 60 * div(64 * 64 * 3, 2))
    assert decode_rawvideo(exported_mp4) == expected_raw
    assert decode_rawvideo(played_mp4) == expected_raw
  end

  # Reads the entry's init segment and every fragment the way web-ng's local
  # reader does: the plan `RecordingTimeline.resolve_read_plans/5` builds from the
  # catalog, sent to the member that stores the entry with the read credentials.
  defp play_cataloged_block(nvr, camera_source_id, entry, descriptor) do
    {:ok, members} =
      ServiceRadarNVRClient.Members.load(nvr.read_client_config, nvr.read_token_file)

    {:ok, target} = ServiceRadarNVRClient.Members.by_storage_id(members, entry.storage_id)
    selectors = [:init | Enum.map(descriptor["fragments"], &{:fragment, &1["sequence"]})]

    Enum.map_join(selectors, fn selector ->
      assert {:ok, [plan]} =
               RecordingTimeline.resolve_read_plans(camera_source_id, entry.id, selector, :local)

      assert plan.provisional?

      assert {:ok, bytes} =
               ServiceRadarNVRClient.read_block(
                 target.client_config,
                 plan.block_key,
                 plan.descriptor_sha256,
                 plan.selector,
                 %{length: plan.expected_length, sha256: plan.expected_sha256}
               )

      bytes
    end)
  end

  test "NVRCapture mid-stream transport drop returns uncertain without retrying, failing over, or releasing the active recorder fence",
       ctx do
    owner = owner(ctx, 30_000)

    {:ok, viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    abs_tmp = Path.expand(ctx.tmp_dir)
    certs = write_nvr_mtls_certs(Path.join(abs_tmp, "uncertain-certs"))
    parent = self()
    nvr0_port = start_dropping_tls_peer(certs, parent)
    nvr1_port = start_forbidding_tls_peer(certs, parent)
    nvr0_storage_id = Ecto.UUID.generate()
    nvr1_storage_id = Ecto.UUID.generate()

    token_file = Path.join(abs_tmp, "uncertain-token")
    config_file = Path.join(abs_tmp, "uncertain-client.json")
    File.write!(token_file, "synthetic-nvr-uncertain-token-0123456789")

    File.write!(
      config_file,
      Jason.encode!(%{
        "version" => 1,
        "port" => nvr0_port,
        "ca_file" => certs.client_ca,
        "cert_file" => certs.client_cert,
        "key_file" => certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => nvr0_storage_id},
          "serviceradar-nvr-1" => %{
            "host" => "localhost",
            "port" => nvr1_port,
            "storage_id" => nvr1_storage_id
          }
        }
      })
    )

    task =
      Task.async(fn ->
        NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
          actor: ctx.actor,
          config_file: config_file,
          token_file: token_file,
          timeout_ms: 8_000,
          bounds: %{max_frames: 20, max_bytes: 8_388_608, max_duration_ms: 6_000}
        )
      end)

    worker = await_nvr_worker_attached(owner)
    worker_ref = Process.monitor(worker)
    Enum.each(Enum.take(ctx.media.units, 5), &send(ctx.pipeline, {:media_chunk, &1}))
    assert_receive {:nvr0_closed_mid_stream, 1}, 5_000

    # The client checks the socket only before sending a unit, so it observes the
    # drop when the next unit arrives; keep feeding units until the worker exits.
    Enum.reduce_while(Enum.slice(ctx.media.units, 5, 15), :ok, fn unit, :ok ->
      if Process.alive?(worker) do
        send(ctx.pipeline, {:media_chunk, unit})
        Process.sleep(20)
        {:cont, :ok}
      else
        {:halt, :ok}
      end
    end)

    assert {:error, {:nvr_ingest_uncertain, details}} = Task.await(task, 10_000)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000
    refute_receive {:nvr0_closed_mid_stream, _}, 200
    refute_receive {:unexpected_nvr1_failover, _}, 200

    assert details.storage_id == nvr0_storage_id
    assert details.member == "serviceradar-nvr-0"
    assert details.recorder_epoch == 1
    assert details.relay_session_id == ctx.relay.id

    claim = recorder_claim(ctx)
    assert claim.state == :active
    assert claim.storage_id == nvr0_storage_id
    assert claim.recorder_epoch == 1

    [block] = recording_blocks(ctx)
    assert block.id == details.recording_block_id
    assert block.block_key == details.block_key
    assert block.state == :open_local
    assert block.descriptor == nil

    assert [%{kind: :recorder}, %{id: viewer_id, kind: :viewer}] =
             Enum.sort_by(consumers(owner, ctx.actor), & &1.kind)

    assert viewer_id == viewer.id
    assert_live_delivery(ctx, List.last(ctx.media.units))
  end

  test "NVRCapture treats an NVR refusal mid-stream as definite, releasing the recorder fence for the next capture",
       ctx do
    owner = owner(ctx, 30_000)

    {:ok, _viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    abs_tmp = Path.expand(ctx.tmp_dir)
    certs = write_nvr_mtls_certs(Path.join(abs_tmp, "refused-certs"))
    port = start_refusing_tls_peer(certs, self())
    storage_id = Ecto.UUID.generate()
    token_file = Path.join(abs_tmp, "refused-token")
    config_file = Path.join(abs_tmp, "refused-client.json")
    File.write!(token_file, "synthetic-nvr-refused-token-0123456789")

    File.write!(
      config_file,
      Jason.encode!(%{
        "version" => 1,
        "port" => port,
        "ca_file" => certs.client_ca,
        "cert_file" => certs.client_cert,
        "key_file" => certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => storage_id}
        }
      })
    )

    capture = fn ->
      Task.async(fn ->
        NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
          actor: ctx.actor,
          config_file: config_file,
          token_file: token_file,
          timeout_ms: 8_000,
          bounds: %{max_frames: 60, max_bytes: 8_388_608, max_duration_ms: 6_000}
        )
      end)
    end

    {first, units} = feed_until_refused(ctx, owner, capture.(), ctx.media.units)
    assert {:error, {:nvr_ingest_refused, details}} = first
    assert details.status == 422
    assert details.storage_id == storage_id
    assert details.member == "serviceradar-nvr-0"
    assert details.recorder_epoch == 1
    assert details.relay_session_id == ctx.relay.id

    claim = recorder_claim(ctx)
    assert claim.state == :released
    assert claim.recorder_epoch == 1

    assert [%{id: block_id, state: :open_local}] = recording_blocks(ctx)
    assert block_id == details.recording_block_id

    # Inside the first claim's 30s lease, a retained fence would refuse this
    # capture with :recorder_already_owned before it reached the NVR.
    {second, _units} = feed_until_refused(ctx, owner, capture.(), units)
    assert {:error, {:nvr_ingest_refused, %{status: 422, recorder_epoch: 2}}} = second
  end

  test "NVRCapture treats a capture Core aborts before the end marker as definite, releasing the recorder fence",
       ctx do
    owner = owner(ctx, 30_000)

    # The viewer keeps the relay open after the released recorder detaches.
    {:ok, _viewer} =
      IngestOwnership.acquire_consumer(owner, :viewer, Ecto.UUID.generate(), 30_000,
        actor: ctx.actor
      )

    nvr = fake_nvr_member(ctx, "aborted", &start_reading_tls_peer/1)
    [first_unit, second_unit, third_unit, fourth_unit | _] = ctx.media.units

    first = capture_with_backwards_unit(ctx, owner, nvr, first_unit, second_unit)
    assert {:error, {:nvr_ingest_aborted, details}} = first
    assert details.reason == :non_monotonic_timestamp
    assert details.storage_id == nvr.storage_id
    assert details.member == "serviceradar-nvr-0"
    assert details.recorder_epoch == 1
    assert details.relay_session_id == ctx.relay.id

    claim = recorder_claim(ctx)
    assert claim.state == :released
    assert claim.recorder_epoch == 1

    assert [%{id: block_id, state: :open_local}] = recording_blocks(ctx)
    assert block_id == details.recording_block_id

    # Inside the first claim's 30s lease, a retained fence would refuse this
    # capture with :recorder_already_owned before it reached the NVR.
    second = capture_with_backwards_unit(ctx, owner, nvr, third_unit, fourth_unit)

    assert {:error, {:nvr_ingest_aborted, %{reason: :non_monotonic_timestamp, recorder_epoch: 2}}} =
             second
  end

  test "NVRCapture registers a verified seal after a late Core abort", ctx do
    %{
      worker: worker,
      task: task,
      nvr: nvr,
      block: block,
      seal: seal,
      descriptor: {_descriptor, bytes}
    } =
      capture_waiting_for_seal(ctx)

    # Closing the relay pipeline stops the stream from Core's side while the
    # seal answer is outstanding.
    :ok = PipelineManager.close_session(ctx.relay.id)

    await_capture(
      fn ->
        if :sys.get_state(worker).abort_reason == :ingest_stopped,
          do: {:ready, :ok},
          else: :waiting
      end,
      System.monotonic_time(:millisecond) + 5_000
    )

    send(nvr.peer, {:seal, Jason.encode!(seal)})
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    send(nvr.peer, {:descriptor, 200, bytes})

    assert {:ok, receipt} = Task.await(task, 10_000)
    assert receipt.status == :sealed_local
    assert {:registered, entry_id} = receipt.catalog
    assert receipt.release == :released
    assert receipt.frames_sent == 3

    assert [%{id: sealed_id, state: :sealed}] = recording_blocks(ctx)
    assert sealed_id == block.id
    assert [%{id: ^entry_id, recording_block_id: ^sealed_id}] = catalog_entries(nvr.storage_id)

    claim = recorder_claim(ctx)
    assert claim.state == :released
    assert claim.recorder_epoch == 1
  end

  test "NVRCapture delivers a verified reply processed after its capture deadline", ctx do
    capture = capture_waiting_for_seal(ctx)
    %{sender_ref: sender_ref, capture: %{deadline: deadline}} = :sys.get_state(capture.worker)
    :ok = :sys.suspend(capture.worker)

    try do
      send(capture.nvr.peer, {:seal, Jason.encode!(capture.seal)})

      await_worker_message(
        capture.worker,
        &match?({^sender_ref, {:ok, %{status: :sealed_local}}}, &1)
      )

      Process.sleep(max(0, deadline - System.monotonic_time(:millisecond) + 1))
    after
      :ok = :sys.resume(capture.worker)
    end

    assert_registration_refused(ctx, capture, :registration_deadline)
    refute_received {:nvr_descriptor_read, _}
  end

  test "NVRCapture registers a verified reply queued behind a timeout interrupt before the deadline",
       ctx do
    capture = capture_waiting_for_seal(ctx)
    %{sender_ref: sender_ref} = :sys.get_state(capture.worker)
    {_descriptor, bytes} = capture.descriptor
    :ok = :sys.suspend(capture.worker)

    try do
      GenServer.cast(capture.worker, {:interrupt, :capture_timeout})
      send(capture.nvr.peer, {:seal, Jason.encode!(capture.seal)})

      await_worker_message(
        capture.worker,
        &match?({^sender_ref, {:ok, %{status: :sealed_local}}}, &1)
      )
    after
      :ok = :sys.resume(capture.worker)
    end

    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    send(capture.nvr.peer, {:descriptor, 200, bytes})

    assert {:ok, receipt} = Task.await(capture.task, 10_000)
    assert receipt.status == :sealed_local
    assert {:registered, entry_id} = receipt.catalog
    assert receipt.release == :released
    assert [%{id: ^entry_id}] = catalog_entries(capture.nvr.storage_id)
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture registers the seal when recovery reopens before the reply", ctx do
    capture = capture_waiting_for_seal(ctx)
    {_descriptor, bytes} = capture.descriptor
    gate = Application.fetch_env!(:serviceradar_core, :nvr_recovery_gate)
    ready = File.read!(gate.path)
    close_recovery_gate()
    send(capture.worker, :renew_lease)
    assert %{abort_reason: :nvr_recovery_closed} = :sys.get_state(capture.worker)
    File.write!(gate.path, ready)
    send(capture.nvr.peer, {:seal, Jason.encode!(capture.seal)})
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    send(capture.nvr.peer, {:descriptor, 200, bytes})

    assert {:ok, receipt} = Task.await(capture.task, 10_000)
    assert receipt.status == :sealed_local
    assert {:registered, entry_id} = receipt.catalog
    assert receipt.release == :released
    assert [%{id: ^entry_id}] = catalog_entries(capture.nvr.storage_id)
    assert recorder_claim(ctx).state == :released
  end

  defp capture_waiting_for_seal(ctx) do
    owner = owner(ctx, 30_000)
    nvr = fake_nvr_member(ctx, "pending-seal", &start_registering_tls_peer(&1, self()))
    task = start_fake_nvr_capture(ctx, nvr, 3)
    worker = await_nvr_worker_attached(owner)
    %{block: block} = :sys.get_state(worker)
    descriptor = Fixtures.recording_descriptor(block)
    {:ok, bytes} = Descriptor.encode(descriptor)
    Enum.each(Enum.take(ctx.media.units, 3), &send(ctx.pipeline, {:media_chunk, &1}))
    assert_receive :nvr_sealing_peer_request_complete, 5_000

    seal = %{
      "version" => 1,
      "status" => "sealed_local",
      "storage_id" => nvr.storage_id,
      "block_ids" => [block.block_key]
    }

    %{
      worker: worker,
      task: task,
      nvr: nvr,
      block: block,
      seal: seal,
      descriptor: {descriptor, bytes}
    }
  end

  test "NVRCapture keeps a capture uncertain when its caller dies while a unit is queued before the end marker, holding the recorder fence",
       ctx do
    owner = owner(ctx, 30_000)
    nvr = fake_nvr_member(ctx, "caller-lost", &start_reading_tls_peer/1)
    caller = spawn(fn -> Process.sleep(:infinity) end)
    task = start_fake_nvr_host_capture(ctx, nvr, caller)
    worker = await_nvr_worker_attached(owner)
    worker_ref = Process.monitor(worker)
    [first_unit, second_unit | _] = ctx.media.units

    send(ctx.pipeline, {:media_chunk, first_unit})
    await_sender_blocked_in_pull(worker)

    # The worker meets the caller's DOWN while it handles the queued unit, and
    # the capture's watcher is held so its interrupt cannot reach the worker
    # before the sender's result does.
    :ok = :sys.suspend(worker)
    send(ctx.pipeline, {:media_chunk, second_unit})
    await_worker_message(worker, &match?({:recording_media, _id, _unit}, &1))
    true = :erlang.suspend_process(task.pid)
    Process.exit(caller, :kill)
    await_worker_message(worker, &match?({:DOWN, _ref, :process, ^caller, _reason}, &1))
    :ok = :sys.resume(worker)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000
    true = :erlang.resume_process(task.pid)

    assert {:error, {:nvr_ingest_uncertain, details}} = Task.await(task, 10_000)
    assert details.reason == :capture_cancelled
    assert details.frames_sent == 1

    claim = recorder_claim(ctx)
    assert claim.state == :active
    assert claim.recorder_epoch == 1
  end

  test "NVRCapture keeps a capture uncertain when a queued unit meets the capture deadline before the end marker, holding the recorder fence",
       ctx do
    owner = owner(ctx, 30_000)
    nvr = fake_nvr_member(ctx, "deadline-seen", &start_reading_tls_peer/1)
    task = start_fake_nvr_host_capture(ctx, nvr, self())
    worker = await_nvr_worker_attached(owner)
    worker_ref = Process.monitor(worker)
    [first_unit, second_unit | _] = ctx.media.units

    send(ctx.pipeline, {:media_chunk, first_unit})
    await_sender_blocked_in_pull(worker)

    # The worker sees the deadline pass while handling the next unit, before its
    # own deadline message or the watcher's interrupt arrives.
    :sys.replace_state(worker, fn state ->
      put_in(state.capture.deadline, System.monotonic_time(:millisecond) - 1)
    end)

    send(ctx.pipeline, {:media_chunk, second_unit})
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000

    assert {:error, {:nvr_ingest_uncertain, details}} = Task.await(task, 10_000)
    assert details.reason == :capture_timeout
    assert details.frames_sent == 1

    claim = recorder_claim(ctx)
    assert claim.state == :active
    assert claim.recorder_epoch == 1
  end

  test "NVRCapture refuses a clean seal when the relay drain fails after a bound and releases the recorder fence",
       ctx do
    owner = owner(ctx, 30_000)
    nvr = setup_nvr_release(ctx.tmp_dir)
    _daemon = start_nvr_daemon(nvr)

    task =
      Task.async(fn ->
        NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
          actor: ctx.actor,
          config_file: nvr.client_config,
          token_file: nvr.token_file,
          bounds: %{max_frames: 5, max_bytes: 8_388_608, max_duration_ms: 6_000}
        )
      end)

    worker = await_nvr_worker_attached(owner)
    :ok = :sys.suspend(worker)
    Enum.each(Enum.take(ctx.media.units, 5), &send(ctx.pipeline, {:media_chunk, &1}))
    _ = :sys.get_state(ctx.pipeline)
    :ok = :sys.suspend(ctx.pipeline)

    result =
      try do
        :ok = :sys.resume(worker)
        Task.await(task, 20_000)
      after
        :sys.resume(ctx.pipeline)
      end

    # The drain failed before the worker handed its sender `:eof`, so no end
    # marker went out and the NVR sealed nothing: a definite failure.
    assert {:error, {:nvr_ingest_aborted, details}} = result
    assert details.reason == :recording_drain_failed
    assert details.storage_id == nvr.storage_id
    assert details.recorder_epoch == 1

    claim = recorder_claim(ctx)
    assert claim.state == :released
    assert claim.storage_id == nvr.storage_id
    assert claim.recorder_epoch == 1

    [block] = recording_blocks(ctx)
    assert block.block_key == details.block_key
    assert block.state == :open_local
    assert block.descriptor == nil
  end

  test "NVRCapture administrative stop drains admitted units, seals them, and releases the recorder fence",
       ctx do
    owner = owner(ctx, 30_000)
    nvr = setup_nvr_release(ctx.tmp_dir)
    _daemon = start_nvr_daemon(nvr)

    task =
      Task.async(fn ->
        NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
          actor: ctx.actor,
          config_file: nvr.client_config,
          token_file: nvr.token_file,
          bounds: %{max_frames: 60, max_bytes: 8_388_608, max_duration_ms: 20_000}
        )
      end)

    worker = await_nvr_worker_attached(owner)
    worker_ref = Process.monitor(worker)

    Enum.each(Enum.take(ctx.media.units, 8), fn unit ->
      send(ctx.pipeline, {:media_chunk, unit})
      Process.sleep(50)
    end)

    _ = :sys.get_state(ctx.pipeline)

    assert {:ok, _control} =
             RecordingControl.stop(
               %{deployment_ref: Ecto.UUID.generate(), generation: 1},
               %{"contract_version" => 1, "revision" => "1", "admission" => "stopped"},
               actor: ctx.actor
             )

    # The worker observes the stop on its next lease renewal, drains, seals and
    # exits. Keep the NVR ingest read alive until it exits, staying inside the
    # first GOP (sequences 9..33 at most span 7.5s, past the 5s renewal, with gaps
    # well under the 1s NVR read timeout). The drain detaches the recorder from the
    # pipeline, so units sent after it reach only live delivery. Wait on the
    # worker's exit rather than probing its state: it may exit at any moment.
    Enum.reduce_while(Enum.slice(ctx.media.units, 8, 25), :ok, fn unit, :ok ->
      send(ctx.pipeline, {:media_chunk, unit})

      receive do
        {:DOWN, ^worker_ref, :process, ^worker, _reason} -> {:halt, :ok}
      after
        300 -> {:cont, :ok}
      end
    end)

    assert {:ok, receipt} = Task.await(task, 20_000)
    assert receipt.status == :sealed_local
    assert receipt.storage_id == nvr.storage_id
    assert receipt.frames_sent in 8..33

    claim = recorder_claim(ctx)
    assert claim.state == :released
    assert claim.recorder_epoch == 1

    [block] = recording_blocks(ctx)
    assert block.block_key == receipt.block_key
    assert block.state == :sealed
    assert {:registered, _entry_id} = receipt.catalog
  end

  test "NVRCapture rejects a capture timeout beyond the NVR client limit before taking the recorder fence",
       ctx do
    _owner = owner(ctx, 30_000)

    assert {:error, :invalid_capture_timeout} =
             NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
               actor: ctx.actor,
               timeout_ms: 600_000
             )

    assert {:error, :invalid_capture_timeout} =
             NVRCapture.capture_on_host(ctx.relay.id, "serviceradar-nvr-0", self(), 600_000, [])

    assert recorder_claim(ctx) == nil
    assert recording_blocks(ctx) == []
  end

  # The worker renews at half the remaining capture time, so before the deadline
  # it runs renewals with sub-second database budgets, and one may overrun. An
  # overrun is a legal production outcome that drops only the worker's own
  # connection; in the shared sandbox it would drop the connection every process
  # in the test shares. Unboxed, each process holds its own connection.
  @tag sandbox: :unboxed
  test "NVRCapture keeps renewing the recorder fence after a bound while the NVR seal response is outstanding",
       ctx do
    # The recorder lease is capped by the relay and owner leases; give both room
    # beyond the worker's 30s lease so a renewal can advance it.
    {:ok, _relay} =
      RelaySession.renew_lease(
        ctx.relay,
        %{lease_expires_at: DateTime.shift(DateTime.utc_now(), minute: 3)},
        actor: ctx.actor
      )

    owner = owner(ctx, 120_000)
    abs_tmp = Path.expand(ctx.tmp_dir)
    certs = write_nvr_mtls_certs(Path.join(abs_tmp, "holding-certs"))
    port = start_holding_tls_peer(certs, self())
    storage_id = Ecto.UUID.generate()
    token_file = Path.join(abs_tmp, "holding-token")
    config_file = Path.join(abs_tmp, "holding-client.json")
    File.write!(token_file, "synthetic-nvr-holding-token-0123456789")

    File.write!(
      config_file,
      Jason.encode!(%{
        "version" => 1,
        "port" => port,
        "ca_file" => certs.client_ca,
        "cert_file" => certs.client_cert,
        "key_file" => certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => storage_id}
        }
      })
    )

    task =
      Task.async(fn ->
        NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
          actor: ctx.actor,
          config_file: config_file,
          token_file: token_file,
          timeout_ms: 8_500,
          bounds: %{max_frames: 3, max_bytes: 8_388_608, max_duration_ms: 6_000}
        )
      end)

    worker = await_nvr_worker_attached(owner)
    Enum.each(Enum.take(ctx.media.units, 3), &send(ctx.pipeline, {:media_chunk, &1}))
    assert_receive :nvr_holding_peer_accepted, 5_000

    await_capture(
      fn -> if :sys.get_state(worker).detached?, do: {:ready, :ok}, else: :waiting end,
      System.monotonic_time(:millisecond) + 5_000
    )

    detached_lease = recorder_claim(ctx).lease_expires_at

    await_capture(
      fn ->
        claim = recorder_claim(ctx)

        if DateTime.after?(claim.lease_expires_at, detached_lease),
          do: {:ready, :ok},
          else: :waiting
      end,
      System.monotonic_time(:millisecond) + 9_000
    )

    assert recorder_claim(ctx).state == :active
    assert {:error, {:nvr_ingest_uncertain, details}} = Task.await(task, 30_000)
    assert details.storage_id == storage_id

    claim = recorder_claim(ctx)
    assert claim.state == :active
    assert claim.storage_id == storage_id
  end

  test "NVRCapture.once_source closes only a relay it opened when capture aborts before recorder start",
       ctx do
    abs_tmp = Path.expand(ctx.tmp_dir)
    certs = write_nvr_mtls_certs(Path.join(abs_tmp, "origin-certs"))
    token_file = Path.join(abs_tmp, "origin-token")
    config_file = Path.join(abs_tmp, "origin-client.json")
    File.write!(token_file, "synthetic-nvr-origin-token-0123456789")

    File.write!(
      config_file,
      Jason.encode!(%{
        "version" => 1,
        "port" => free_local_port(),
        "ca_file" => certs.client_ca,
        "cert_file" => certs.client_cert,
        "key_file" => certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => Ecto.UUID.generate()}
        }
      })
    )

    capture_opts = [
      config_file: config_file,
      token_file: token_file,
      timeout_ms: 300,
      control_gateway_resolver: fn _agent, gateway -> {:ok, gateway} end,
      dispatch_open: fn _agent, _payload, opts, _requester -> {:ok, opts[:command_id]} end
    ]

    shared_ctx = Fixtures.context()
    assert {:ok, shared} = Fixtures.open(shared_ctx)

    assert {:error, :capture_timeout} =
             NVRCapture.once_source(
               shared_ctx.source.id,
               shared_ctx.profile.id,
               "serviceradar-nvr-0",
               [actor: shared_ctx.actor] ++ capture_opts
             )

    assert [retained] = Fixtures.sessions(shared_ctx)
    assert retained.id == shared.id
    assert retained.status == shared.status

    own_ctx = Fixtures.context()

    assert {:error, :capture_timeout} =
             NVRCapture.once_source(
               own_ctx.source.id,
               own_ctx.profile.id,
               "serviceradar-nvr-0",
               [actor: own_ctx.actor] ++ capture_opts
             )

    assert [opened] = Fixtures.sessions(own_ctx)
    assert opened.status in [:closing, :closed, :failed]
  end

  test "NVRCapture.once_source closes a relay it opened when capture fails after the relay is hosted",
       ctx do
    nvr_ctx = Fixtures.context()
    nvr = setup_nvr_release(ctx.tmp_dir)
    parent = self()

    task =
      Task.async(fn ->
        NVRCapture.once_source(
          nvr_ctx.source.id,
          nvr_ctx.profile.id,
          "serviceradar-nvr-0",
          actor: nvr_ctx.actor,
          control_gateway_resolver: fn _agent, gateway -> {:ok, gateway} end,
          dispatch_open: fn _agent, payload, opts, _requester ->
            send(parent, {:nvr_relay_open_dispatched, payload.relay_session_id})
            {:ok, opts[:command_id]}
          end,
          config_file: nvr.client_config,
          token_file: nvr.token_file,
          timeout_ms: 15_000
        )
      end)

    assert_receive {:nvr_relay_open_dispatched, relay_id}, 5_000
    Application.put_env(:serviceradar_core_elx, :camera_recording_enabled, false)
    assert {:ok, pending_relay} = RelaySession.get_by_id(relay_id, actor: nvr_ctx.actor)
    ingest_id = Ecto.UUID.generate()
    assert {:ok, active_relay} = Fixtures.activate(nvr_ctx, pending_relay, ingest_id)

    {:ok, %{pipeline_pid: pipeline}} =
      PipelineManager.open_session(%{
        relay_session_id: active_relay.id,
        media_ingest_id: ingest_id
      })

    on_exit(fn -> Membrane.Pipeline.terminate(pipeline, force?: true) end)

    assert {:error, :recording_disabled} = Task.await(task, 30_000)
    assert [closed] = Fixtures.sessions(nvr_ctx)
    assert closed.id == relay_id
    assert closed.status in [:closing, :closed, :failed]
  end

  test "NVRCapture skips fence renewals that would run under the budget floor in its last seconds and still seals",
       ctx do
    # The recorder lease is capped by the relay and owner leases; give both room
    # beyond the worker's 30s lease so each renewal advances it.
    {:ok, _relay} =
      RelaySession.renew_lease(
        ctx.relay,
        %{lease_expires_at: DateTime.shift(DateTime.utc_now(), minute: 3)},
        actor: ctx.actor
      )

    owner = owner(ctx, 120_000)
    abs_tmp = Path.expand(ctx.tmp_dir)
    certs = write_nvr_mtls_certs(Path.join(abs_tmp, "sealing-certs"))
    {port, sealing_peer} = start_sealing_tls_peer(certs, self())
    storage_id = Ecto.UUID.generate()
    token_file = Path.join(abs_tmp, "sealing-token")
    config_file = Path.join(abs_tmp, "sealing-client.json")
    File.write!(token_file, "synthetic-nvr-sealing-token-0123456789")

    File.write!(
      config_file,
      Jason.encode!(%{
        "version" => 1,
        "port" => port,
        "ca_file" => certs.client_ca,
        "cert_file" => certs.client_cert,
        "key_file" => certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => storage_id}
        }
      })
    )

    # Renewals fall due about 6s, 3s, 1.5s, 0.75s and 0.375s before this 12s
    # capture's deadline. The first two get database budgets of 5s and about 3s.
    # The later ones would get less than the 2s floor while the held 30s lease
    # already covers the capture, so they are skipped.
    task =
      Task.async(fn ->
        NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
          actor: ctx.actor,
          config_file: config_file,
          token_file: token_file,
          timeout_ms: 12_000,
          bounds: %{max_frames: 3, max_bytes: 8_388_608, max_duration_ms: 6_000}
        )
      end)

    worker = await_nvr_worker_attached(owner)
    %{capture: %{deadline: deadline}, block: %{block_key: block_key}} = :sys.get_state(worker)
    attached_lease = recorder_claim(ctx).lease_expires_at
    Enum.each(Enum.take(ctx.media.units, 3), &send(ctx.pipeline, {:media_chunk, &1}))
    assert_receive :nvr_sealing_peer_request_complete, 5_000

    first_renewal = await_lease_after(ctx, attached_lease, deadline - 2_000)

    seal =
      Jason.encode!(%{
        "version" => 1,
        "status" => "sealed_local",
        "storage_id" => storage_id,
        "block_ids" => [block_key]
      })

    # Answer after the first under-floor point, with a second's margin for the
    # receipt to reach the worker before the deadline.
    seal_at = deadline - 1_000 - System.monotonic_time(:millisecond)
    Process.send_after(sealing_peer, {:seal, seal}, max(0, seal_at))

    # A renewal that starts with 2s or more left has a budget ending by the
    # capture deadline, so any second permitted renewal commits by then. Without
    # one, the first renewal is the last permitted.
    last_permitted_renewal =
      await_capture(
        fn ->
          lease = recorder_claim(ctx).lease_expires_at

          cond do
            DateTime.after?(lease, first_renewal) -> {:ready, lease}
            System.monotonic_time(:millisecond) >= deadline -> {:ready, first_renewal}
            true -> :waiting
          end
        end,
        deadline + 1_000
      )

    assert {:ok, receipt} = Task.await(task, 15_000)
    assert receipt.status == :sealed_local
    assert receipt.block_key == block_key
    assert receipt.frames_sent == 3

    claim = recorder_claim(ctx)
    assert claim.state == :released
    assert claim.lease_expires_at == last_permitted_renewal
  end

  test "NVRCapture catalogs a sealed block under its live recorder claim with the received time basis",
       ctx do
    enable_deployment_archive(ctx)

    {:ok, _profile} =
      StreamProfile.update_profile(ctx.profile, %{relay_eligible: true}, actor: ctx.actor)

    {:ok, policy} =
      CameraRecordingPolicy
      |> Ash.Changeset.for_create(:create, %{
        camera_source_id: ctx.source.id,
        stream_profile_id: ctx.profile.id,
        storage: :local_only
      })
      |> Ash.create(actor: ctx.actor)

    %{
      receipt: receipt,
      nvr: nvr,
      block: block,
      descriptor: {descriptor, bytes},
      units: units,
      admitted: admitted,
      recording_while_attached: recording_while_attached
    } =
      registering_capture(sealing_capture(ctx), fn bytes -> {200, bytes} end)

    assert receipt.status == :sealed_local
    assert {:registered, entry_id} = receipt.catalog
    assert_receive {:nvr_descriptor_read, request_line}, 1_000
    assert request_line == "GET /v1/blocks/#{block.block_key}/descriptor HTTP/1.1"

    frozen = Ash.get!(RecordingBlock, block.id, actor: ctx.actor)
    assert frozen.state == :sealed
    assert frozen.descriptor == descriptor

    assert frozen.descriptor_sha256 ==
             :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    assert [entry] = catalog_entries(nvr.storage_id)
    assert entry.id == entry_id
    assert entry.recording_block_id == block.id
    assert entry.block_key == block.block_key
    assert entry.local_state == :present
    # A local-only camera's block is not owed an archive copy.
    assert entry.policy_id == policy.id
    assert entry.archive_state == :not_required
    assert is_nil(entry.archive_binding_id)

    # One capture is one run anchored at its first admitted unit; the window
    # spans the descriptor's one second of media, and its uncertainty is unmeasured.
    assert entry.time_basis == :received
    assert entry.time_uncertainty_us == nil
    assert entry.first_unit_pts == hd(units).pts
    received_us = DateTime.to_unix(entry.first_unit_received_at, :microsecond)
    assert received_us in admitted
    assert entry.timeline_start_us == received_us
    assert entry.timeline_end_us == received_us + 1_000_000
    assert entry.run_id == "#{ctx.relay.id}:1"
    assert entry.anchor_id == "#{ctx.relay.id}:1:0"

    # The freeze ran under the claim; only then was the claim released.
    assert recorder_claim(ctx).state == :released

    # Recorder status follows the live claim, not the policy.
    assert MapSet.member?(recording_while_attached, {ctx.source.id, ctx.profile.id})
    assert {:ok, recording_after} = RecorderOwnership.recording_now(ctx.source.id)
    refute MapSet.member?(recording_after, {ctx.source.id, ctx.profile.id})
  end

  test "NVRCapture leaves a sealed block it cannot read back to the reconciler and still releases its claim",
       ctx do
    unavailable = ~s({"error":"descriptor_unavailable"})

    %{receipt: receipt, nvr: nvr, block: block} =
      registering_capture(sealing_capture(ctx), fn _bytes -> {503, unavailable} end)

    # The NVR sealed the media, so the capture completes; the block is not cataloged.
    assert receipt.status == :sealed_local
    assert receipt.block_key == block.block_key

    assert receipt.catalog ==
             {:unregistered, {:descriptor_status, 503, %{"error" => "descriptor_unavailable"}}}

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(nvr.storage_id) == []
    # A released claim is the writer retirement the reconciler's historical freeze needs.
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture preserves the seal when recovery closes before descriptor read", ctx do
    capture = sealing_capture(ctx, owner(ctx, 30_000), &close_recovery_gate/0)

    assert_registration_refused(ctx, capture)
    refute_received {:nvr_descriptor_read, _}
  end

  test "NVRCapture refuses the freeze when recovery closes during the descriptor read", ctx do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _}, 5_000
    close_recovery_gate()
    {_descriptor, bytes} = capture.descriptor
    send(capture.nvr.peer, {:descriptor, 200, bytes})
    assert_registration_refused(ctx, capture)
  end

  test "NVRCapture refuses the freeze when recovery closes during the policy read", ctx do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _}, 5_000

    fault_on_action(
      capture.worker,
      CameraRecordingPolicy,
      :by_camera_profile,
      &close_recovery_gate/0
    )

    {_descriptor, bytes} = capture.descriptor
    send(capture.nvr.peer, {:descriptor, 200, bytes})
    assert_registration_refused(ctx, capture)
  end

  @tag sandbox: :unboxed
  test "NVRCapture withholds registration success when recovery closes during freeze", ctx do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _}, 5_000

    fault_on_action(
      capture.worker,
      RecordingCatalogEntry,
      :register_sealed,
      &close_recovery_gate/0
    )

    %{receipt: receipt} = registering_capture(capture, fn bytes -> {200, bytes} end)
    assert receipt.status == :sealed_local
    assert receipt.catalog == {:unconfirmed, :nvr_recovery_closed_after_freeze}
    assert receipt.release == :released
    assert recorder_claim(ctx).state == :released
    assert [%{state: :sealed, id: id}] = recording_blocks(ctx)
    assert id == capture.block.id
    assert [%{recording_block_id: ^id}] = catalog_entries(capture.nvr.storage_id)
  end

  defp close_recovery_gate do
    gate = Application.fetch_env!(:serviceradar_core, :nvr_recovery_gate)
    File.write!(gate.path, "closed")
  end

  defp assert_registration_refused(ctx, capture, reason \\ :nvr_recovery_closed) do
    assert {:ok, receipt} = Task.await(capture.task)
    assert receipt.status == :sealed_local
    assert receipt.catalog == {:unregistered, reason}
    assert receipt.release == :released

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture registers a slow descriptor locally when the camera has no policy", ctx do
    enable_deployment_archive(ctx)
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    {_descriptor, bytes} = capture.descriptor
    Process.sleep(12_500)
    send(capture.nvr.peer, {:descriptor, 200, bytes})

    assert {:ok, %{status: :sealed_local, catalog: {:registered, entry_id}}} =
             Task.await(capture.task)

    assert [entry] = catalog_entries(capture.nvr.storage_id)
    assert entry.id == entry_id
    assert is_nil(entry.policy_id)
    assert entry.archive_state == :not_required
    assert is_nil(entry.archive_binding_id)
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture skips registration when the held lease only covers cleanup", ctx do
    capture = sealing_capture(ctx, owner(ctx, 4_000))

    assert {:ok,
            %{status: :sealed_local, catalog: {:unregistered, :registration_cleanup_reserve}}} =
             Task.await(capture.task)

    refute_received {:nvr_descriptor_read, _}
    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture releases its claim when the descriptor read exhausts its lease budget", ctx do
    capture = sealing_capture(ctx, owner(ctx, 9_000))
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000

    assert {:ok, %{status: :sealed_local, catalog: {:unconfirmed, :timeout}, release: :released}} =
             Task.await(capture.task, 10_000)

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture reports a lost descriptor response before freeze as unregistered", ctx do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    Process.exit(capture.nvr.peer, :kill)

    assert {:ok, %{status: :sealed_local, catalog: {:unregistered, :descriptor_unavailable}}} =
             Task.await(capture.task, 10_000)

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture keeps the seal and releases the claim when policy checkout exits", ctx do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000

    {pool, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^pool, :normal}

    fault_on_action(capture.worker, CameraRecordingPolicy, :by_camera_profile, fn ->
      DBConnection.run(pool, fn _conn -> :ok end)
    end)

    {_descriptor, bytes} = capture.descriptor
    send(capture.nvr.peer, {:descriptor, 200, bytes})

    assert {:ok,
            %{
              status: :sealed_local,
              catalog:
                {:unconfirmed, {:noproc, {DBConnection.Holder, :checkout, [^pool, _opts]}}},
              release: :released
            }} =
             Task.await(capture.task)

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  @tag sandbox: :unboxed
  test "NVRCapture reports an unconfirmed commit even when the catalog entry is durable", ctx do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    observer = self()

    fault_on_action(capture.worker, RecordingCatalogEntry, :register_sealed, fn ->
      Ash.Actions.Helpers.queue_notifications(
        Ash.Notifier.Notification.new(RecordingCatalogEntry,
          for: RegistrationFault,
          metadata: %{observer: observer}
        )
      )
    end)

    {descriptor, bytes} = capture.descriptor
    send(capture.nvr.peer, {:descriptor, 200, bytes})
    assert_receive :freeze_reply_lost, 5_000

    assert {:ok,
            %{
              status: :sealed_local,
              catalog: {:unconfirmed, :ingest_ownership_unavailable},
              release: :released
            }} =
             Task.await(capture.task)

    assert [%{recording_block_id: block_id}] = catalog_entries(capture.nvr.storage_id)
    assert block_id == capture.block.id
    assert [%{id: ^block_id, descriptor: ^descriptor, state: :sealed}] = recording_blocks(ctx)
    assert recorder_claim(ctx).state == :released
  end

  @tag sandbox: :unboxed
  test "NVRCapture delivers its receipt when a pool shuts down during freeze checkout", ctx do
    repo = saturated_checkout_repo()
    capture = sealing_capture(ctx)
    queue_freeze_checkout(capture, repo)
    %{pid: pool} = Ecto.Adapter.lookup_meta(repo)
    stop_supervised!(:checkout_repo)

    assert {:ok,
            %{
              status: :sealed_local,
              catalog: {:unconfirmed, {:shutdown, {DBConnection.Holder, :checkout, [^pool, _]}}},
              release: :released
            }} =
             Task.await(capture.task)

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  @tag sandbox: :unboxed
  test "NVRCapture cuts off queued registration in time to release its claim", ctx do
    repo = saturated_checkout_repo()
    ingest = owner(ctx, 8_000)
    # Registration cuts off at lease_deadline - teardown_ms() (~4 s); bound
    # strictly before the 8 s lease expiry (and well below the 15 s checkout
    # timeout) without flaking on 750 ms of CI scheduling jitter.
    latest = System.monotonic_time(:millisecond) + 7_500

    {:ok, _viewer} =
      IngestOwnership.acquire_consumer(ingest, :viewer, Ecto.UUID.generate(), 8_000,
        actor: ctx.actor
      )

    capture = sealing_capture(ctx, ingest)
    queue_freeze_checkout(capture, repo)

    assert {:ok, %{status: :sealed_local, catalog: {:unconfirmed, :timeout}, release: :released}} =
             Task.await(capture.task, max(1, latest - System.monotonic_time(:millisecond)))

    assert System.monotonic_time(:millisecond) <= latest
    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture delivers the receipt while release is still waiting for checkout", ctx do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000

    Repo.checkout(fn ->
      send(capture.nvr.peer, {:descriptor, 503, ~s({"error":"descriptor_unavailable"})})
      await_queued_checkout(Repo, :proxy)

      # release_clean_consumer/1 hits two sequential 2 s cleanup timeouts
      # (teardown_ms() = 4 s) against the held checkout; 10 s stays strictly
      # below DBConnection's 15 s checkout timeout while absorbing CI load.
      assert {:ok, %{status: :sealed_local, release: {:release_pending_lease_expiry, :timeout}}} =
               Task.await(capture.task, 10_000)
    end)

    assert recorder_claim(ctx).state == :active
  end

  defp saturated_checkout_repo do
    repo =
      start_supervised!(
        {Repo,
         name: nil,
         pool: DBConnection.ConnectionPool,
         pool_size: 1,
         queue_interval: 30_000,
         queue_target: 30_000},
        id: :checkout_repo
      )

    %{pid: pool} = Ecto.Adapter.lookup_meta(repo)
    parent = self()

    hold = fn _conn ->
      send(parent, :connection_held)
      Process.sleep(:infinity)
    end

    holder =
      start_supervised!({Task, fn -> DBConnection.run(pool, hold, timeout: :infinity) end})

    ref = Process.monitor(holder)

    # The pool's first connection takes as long as the shared database needs.
    receive do
      :connection_held ->
        Process.demonitor(ref, [:flush])

      {:DOWN, ^ref, :process, ^holder, reason} ->
        flunk("no connection to hold: #{inspect(reason)}")
    end

    repo
  end

  defp queue_freeze_checkout(capture, repo) do
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    hook = {__MODULE__, make_ref()}
    event = [:ash, Ash.Domain.Info.short_name(ServiceRadar.Camera), :read, :stop]
    worker = capture.worker

    :ok =
      :telemetry.attach(
        hook,
        event,
        fn
          _, _, %{resource: CameraRecordingPolicy, action: :by_camera_profile}, _ ->
            if self() == worker or worker in Process.get(:"$callers", []) do
              Repo.put_dynamic_repo(repo)
            end

          _, _, _, _ ->
            :ok
        end,
        nil
      )

    try do
      {_descriptor, bytes} = capture.descriptor
      send(capture.nvr.peer, {:descriptor, 200, bytes})
      await_queued_checkout(repo, :pool)
    after
      :telemetry.detach(hook)
    end
  end

  defp await_queued_checkout(repo, source) do
    %{pid: pool, opts: opts} = Ecto.Adapter.lookup_meta(repo)

    await_capture(
      fn ->
        metrics = DBConnection.get_connection_metrics(pool, opts)

        case Enum.filter(metrics, &match?(%{source: {^source, _}}, &1)) do
          [%{ready_conn_count: 0, checkout_queue_length: 1}] -> {:ready, :queued}
          _ -> :waiting
        end
      end,
      System.monotonic_time(:millisecond) + 3_000
    )
  end

  @tag sandbox: :unboxed
  test "NVRCapture reports blocked release, requests relay close and permits capture after expiry",
       ctx do
    ingest = owner(ctx, 10_000)
    capture = sealing_capture(ctx, ingest)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    claim = recorder_claim(ctx)
    assert {:ok, renewed} = IngestOwnership.renew(ingest, 30_000, actor: ctx.actor)
    assert renewed.epoch == capture.block.ingest_epoch
    assert DateTime.after?(renewed.lease_expires_at, claim.lease_expires_at)
    trace = :trace.session_create(:recorder_close, self(), [])
    on_exit(fn -> :trace.session_destroy(trace) end)
    Code.ensure_loaded!(RelaySessionManager)
    :trace.function(trace, {RelaySessionManager, :request_close, 2}, true, [])
    :trace.process(trace, capture.worker, true, [:call, :set_on_spawn])

    assert {:ok, {:ok, receipt}} =
             Repo.transaction(fn ->
               assert %{num_rows: 1} =
                        Repo.query!(
                          "SELECT id FROM platform.camera_recorder_claims WHERE id = $1 FOR UPDATE",
                          [
                            Ecto.UUID.dump!(claim.id)
                          ]
                        )

               send(capture.nvr.peer, {:descriptor, 503, ~s({"error":"descriptor_unavailable"})})

               await_capture(
                 fn ->
                   sql =
                     "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid)))"

                   if Repo.query!(sql).rows == [[true]], do: {:ready, :locked}, else: :waiting
                 end,
                 System.monotonic_time(:millisecond) + 2_000
               )

               Task.await(capture.task, 10_000)
             end)

    assert receipt.status == :sealed_local
    assert {:unregistered, {:descriptor_status, 503, _}} = receipt.catalog
    assert {:release_pending_lease_expiry, reason} = receipt.release
    assert reason
    relay_id = ctx.relay.id

    assert_receive {:trace, _pid, :call,
                    {RelaySessionManager, :request_close, [^relay_id, _opts]}},
                   2_000

    assert recorder_claim(ctx).state == :active
    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []

    await_capture(
      fn ->
        {:ok, current} = Ash.load(recorder_claim(ctx), :database_now, actor: ctx.actor)

        if DateTime.after?(current.database_now, current.lease_expires_at),
          do: {:ready, :expired},
          else: :waiting
      end,
      System.monotonic_time(:millisecond) + 12_000
    )

    remaining = update_in(ctx.media.units, &Enum.drop(&1, length(capture.units)))
    next = registering_capture(sealing_capture(remaining, renewed), fn bytes -> {200, bytes} end)
    assert next.block.ingest_owner_id == capture.block.ingest_owner_id
    assert next.block.ingest_epoch == capture.block.ingest_epoch
    assert next.receipt.recorder_epoch > claim.recorder_epoch
    assert {:registered, _id} = next.receipt.catalog
    assert next.receipt.release == :released
  end

  defp fault_on_action(worker, resource, action, fault) do
    previous = Application.fetch_env(:ash, :tracer)
    Application.put_env(:ash, RegistrationFault, {worker, resource, action, fault})

    Application.put_env(:ash, :tracer, [
      RegistrationFault | List.wrap(Application.get_env(:ash, :tracer))
    ])

    on_exit(fn ->
      case previous do
        {:ok, tracers} -> Application.put_env(:ash, :tracer, tracers)
        :error -> Application.delete_env(:ash, :tracer)
      end

      Application.delete_env(:ash, RegistrationFault)
    end)
  end

  defp enable_deployment_archive(ctx) do
    {:ok, binding} =
      ArchiveBinding.register(Fixtures.archive_destination(Ecto.UUID.generate()),
        actor: ctx.actor
      )

    {:ok, _settings} =
      RecordingArchiveSettings.save_settings(
        %{archive_enabled: true, active_archive_binding_id: binding.id},
        actor: ctx.actor
      )
  end

  defp registering_capture(capture, answer) do
    {_descriptor, bytes} = capture.descriptor
    {status, body} = answer.(bytes)
    send(capture.nvr.peer, {:descriptor, status, body})
    assert {:ok, receipt} = Task.await(capture.task, 10_000)
    Map.put(capture, :receipt, receipt)
  end

  defp sealing_capture(ctx), do: sealing_capture(ctx, owner(ctx, 30_000))

  defp sealing_capture(ctx, owner, before_seal \\ fn -> :ok end) do
    nvr = fake_nvr_member(ctx, "registering", &start_registering_tls_peer(&1, self()))
    task = start_fake_nvr_capture(ctx, nvr, 3, 25_000)
    worker = await_nvr_worker_attached(owner)
    {:ok, recording_while_attached} = RecorderOwnership.recording_now(ctx.source.id)
    [block] = Enum.filter(recording_blocks(ctx), &(&1.storage_id == nvr.storage_id))
    descriptor = Fixtures.recording_descriptor(block)
    {:ok, bytes} = Descriptor.encode(descriptor)

    receipt =
      Jason.encode!(%{
        "version" => 1,
        "status" => "sealed_local",
        "storage_id" => nvr.storage_id,
        "block_ids" => [block.block_key]
      })

    [first | later] = units = Enum.take(ctx.media.units, 3)
    admitted = admit_first_unit(ctx.pipeline, worker, first)
    await_sender_blocked_in_pull(worker)
    Enum.each(later, &send(ctx.pipeline, {:media_chunk, &1}))
    before_seal.()
    send(nvr.peer, {:seal, receipt})

    %{
      task: task,
      worker: worker,
      nvr: nvr,
      block: block,
      descriptor: {descriptor, bytes},
      units: units,
      admitted: admitted,
      recording_while_attached: recording_while_attached
    }
  end

  defp admit_first_unit(pipeline, worker, %{sequence: sequence} = first) do
    :ok = :sys.suspend(worker)

    try do
      admitted_from = System.os_time(:microsecond)
      send(pipeline, {:media_chunk, first})
      await_worker_message(worker, &match?({:recording_media, _, %{sequence: ^sequence}}, &1))
      admitted_from..System.os_time(:microsecond)
    after
      :ok = :sys.resume(worker)
    end
  end

  defp catalog_entries(storage_id) do
    RecordingCatalogEntry
    |> Ash.Query.filter(storage_id == ^storage_id)
    |> Ash.read!(actor: SystemActor.system(:camera_recording_test))
  end

  test "NVRCapture reports the verified seal and claim release before a delayed worker exits",
       ctx do
    owner = owner(ctx, 30_000)
    nvr = setup_nvr_release(ctx.tmp_dir)
    _daemon = start_nvr_daemon(nvr)
    workers = Workers
    :ok = Supervisor.terminate_child(RecordingSupervisor, workers)
    Process.register(self(), workers)

    task =
      Task.async(fn ->
        NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
          actor: ctx.actor,
          config_file: nvr.client_config,
          token_file: nvr.token_file,
          exit_wait_ms: 150,
          bounds: %{max_frames: 5, max_bytes: 8_388_608, max_duration_ms: 6_000}
        )
      end)

    worker = start_worker_with_exit_barrier(owner)
    assert ^worker = await_nvr_worker_attached(owner)
    _release_hook = capture_recorder_release(0)
    worker_ref = Process.monitor(worker)
    Enum.each(Enum.take(ctx.media.units, 5), &send(ctx.pipeline, {:media_chunk, &1}))

    assert {:ok, receipt} = Task.await(task, 30_000)
    assert receipt.status == :sealed_local
    assert receipt.storage_id == nvr.storage_id
    assert receipt.frames_sent == 5

    assert receipt.release == :released
    assert_receive {:recorder_claim_released_by, releaser, callers}, 5_000
    refute releaser == worker
    assert worker in callers
    assert_receive {:worker_terminating, ^worker}, 5_000
    assert Process.alive?(worker)
    send(worker, :finish_exit)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000
    assert recorder_claim(ctx).state == :released
  end

  defp start_worker_with_exit_barrier(owner) do
    assert_receive {:"$gen_call", from,
                    {:start_child, {{NVRWorker, :start_link, [opts]}, _, _, _, _}}},
                   5_000

    parent = self()

    worker =
      start_supervised!({Task, fn -> run_worker_with_exit_barrier(owner, opts, parent) end})

    GenServer.reply(from, {:ok, worker})
    worker
  end

  defp run_worker_with_exit_barrier(owner, opts, parent) do
    {:ok, _} =
      Registry.register(
        ServiceRadarCoreElx.CameraRecording.Registry,
        {owner.id, owner.epoch},
        nil
      )

    {:ok, state, continuation} = NVRWorker.init(opts)

    try do
      :gen_server.enter_loop(NVRWorker, [], state, continuation)
    after
      send(parent, {:worker_terminating, self()})

      receive do
        :finish_exit -> :ok
      after
        5_000 -> exit(:exit_barrier_timeout)
      end
    end
  end

  defp await_nvr_worker_attached(owner) do
    await_capture(
      fn ->
        case Registry.lookup(
               ServiceRadarCoreElx.CameraRecording.Registry,
               {owner.id, owner.epoch}
             ) do
          [{worker, _}] ->
            case :sys.get_state(worker) do
              %{inbox: %{id: inbox_id}} when is_reference(inbox_id) -> {:ready, worker}
              _ -> :waiting
            end

          [] ->
            :waiting
        end
      end,
      System.monotonic_time(:millisecond) + 5_000
    )
  end

  # Sends five units, waits for the refusing peer to answer, then feeds one unit
  # at a time until the worker exits: the client reads the answer before its
  # next send. Returns the capture result and the units not yet sent.
  defp feed_until_refused(ctx, owner, task, units) do
    worker = await_nvr_worker_attached(owner)
    worker_ref = Process.monitor(worker)
    {opening, rest} = Enum.split(units, 5)
    Enum.each(opening, &send(ctx.pipeline, {:media_chunk, &1}))
    assert_receive :nvr_refused_mid_stream, 5_000

    unsent =
      Enum.drop_while(rest, fn unit ->
        if Process.alive?(worker) do
          send(ctx.pipeline, {:media_chunk, unit})
          Process.sleep(20)
          true
        else
          false
        end
      end)

    {await_stopped_nvr_capture(task, owner, worker, worker_ref), unsent}
  end

  # Starts a capture against `nvr`, feeds `unit`, then `next` with its timestamp
  # moved before `unit`'s, as a fresh relay can deliver, and returns the result.
  defp capture_with_backwards_unit(ctx, owner, nvr, unit, next) do
    task = start_fake_nvr_capture(ctx, nvr, 60)
    worker = await_nvr_worker_attached(owner)
    worker_ref = Process.monitor(worker)
    backwards_pts = unit.pts - 3_000
    send(ctx.pipeline, {:media_chunk, unit})
    send(ctx.pipeline, {:media_chunk, %{next | pts: backwards_pts, dts: backwards_pts}})
    await_stopped_nvr_capture(task, owner, worker, worker_ref)
  end

  # Returns the capture result once its worker has stopped and left the
  # registry, which drops a stopped worker asynchronously: the next capture's
  # attach check must not find this one.
  defp await_stopped_nvr_capture(task, owner, worker, worker_ref) do
    result = Task.await(task, 10_000)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000

    await_capture(
      fn ->
        case Registry.lookup(
               ServiceRadarCoreElx.CameraRecording.Registry,
               {owner.id, owner.epoch}
             ) do
          [{^worker, _}] -> :waiting
          _ -> {:ready, :ok}
        end
      end,
      System.monotonic_time(:millisecond) + 5_000
    )

    result
  end

  defp start_fake_nvr_capture(ctx, nvr, max_frames, timeout_ms \\ 8_000) do
    Task.async(fn ->
      NVRCapture.once_relay(ctx.relay.id, "serviceradar-nvr-0",
        actor: ctx.actor,
        config_file: nvr.config_file,
        token_file: nvr.token_file,
        timeout_ms: timeout_ms,
        bounds: %{max_frames: max_frames, max_bytes: 8_388_608, max_duration_ms: 6_000}
      )
    end)
  end

  # Runs the host-side capture directly so the test owns the capture's caller.
  defp start_fake_nvr_host_capture(ctx, nvr, caller) do
    Task.async(fn ->
      NVRCapture.capture_on_host(ctx.relay.id, "serviceradar-nvr-0", caller, 8_000,
        config_file: nvr.config_file,
        token_file: nvr.token_file,
        bounds: %{max_frames: 60, max_bytes: 8_388_608, max_duration_ms: 6_000}
      )
    end)
  end

  defp await_sender_blocked_in_pull(worker) do
    await_capture(
      fn ->
        case :sys.get_state(worker) do
          %{frames_sent: 1, waiting_puller: from} when from != nil -> {:ready, :ok}
          _ -> :waiting
        end
      end,
      System.monotonic_time(:millisecond) + 5_000
    )
  end

  defp await_worker_message(worker, matches?) do
    await_capture(
      fn ->
        {:messages, messages} = Process.info(worker, :messages)
        if Enum.any?(messages, matches?), do: {:ready, :ok}, else: :waiting
      end,
      System.monotonic_time(:millisecond) + 5_000
    )
  end

  # Writes synthetic mTLS material and a client config naming one NVR member,
  # served by the TLS peer `start_peer` starts on those certificates.
  defp fake_nvr_member(ctx, name, start_peer) do
    storage_id = Ecto.UUID.generate()
    dir = Path.join(Path.expand(ctx.tmp_dir), "#{name}-#{storage_id}")
    certs = write_nvr_mtls_certs(Path.join(dir, "certs"))
    {port, peer} = start_peer.(certs)
    token_file = Path.join(dir, "token")
    config_file = Path.join(dir, "client.json")
    File.write!(token_file, "synthetic-nvr-#{name}-token-0123456789")

    File.write!(
      config_file,
      Jason.encode!(%{
        "version" => 1,
        "port" => port,
        "ca_file" => certs.client_ca,
        "cert_file" => certs.client_cert,
        "key_file" => certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => storage_id}
        }
      })
    )

    %{peer: peer, storage_id: storage_id, config_file: config_file, token_file: token_file}
  end

  defp setup_nvr_release(base_dir) do
    dir = Path.join(Path.expand(base_dir), "nvr-fixture")
    release_dir = Path.join(dir, "release")
    spool_dir = Path.join(dir, "spool")
    certs_dir = Path.join(dir, "certs")
    File.mkdir_p!(release_dir)
    File.mkdir_p!(spool_dir)
    File.chmod!(spool_dir, 0o700)

    tarball = Path.expand("../../elixir/serviceradar_nvr/serviceradar-nvr-release.tar.gz")

    assert {"", 0} =
             System.cmd("tar", ["-xzf", tarball, "-C", release_dir], stderr_to_stdout: true)

    storage_id = Ecto.UUID.generate()
    peer_storage_id = Ecto.UUID.generate()
    assert {:ok, _} = Storage.initialize(spool_dir, storage_id)

    certs = write_nvr_mtls_certs(certs_dir)
    read_certs = write_nvr_mtls_certs(Path.join(dir, "read-certs"))
    ingest_port = free_local_port()
    read_port = free_local_port()
    health_port = free_local_port()
    unused_port = free_local_port()
    gate = Application.fetch_env!(:serviceradar_core, :nvr_recovery_gate)

    ingest_config = Path.join(dir, "ingest.json")
    token_file = Path.join(dir, "ingest-token")
    client_config = Path.join(dir, "client.json")
    token = "synthetic-nvr-recording-coordinator-token"
    File.write!(token_file, token)

    File.write!(
      ingest_config,
      Jason.encode!(%{
        "port" => ingest_port,
        "client_sha256" => certs.client_sha256,
        "cert_file" => certs.server_cert,
        "key_file" => certs.server_key,
        "ca_file" => certs.server_ca
      })
    )

    read_config = Path.join(dir, "read.json")
    read_token_file = Path.join(dir, "read-token")
    read_client_config = Path.join(dir, "read-client.json")
    File.write!(read_token_file, "synthetic-nvr-playback-reader-token-0123")

    File.write!(
      read_config,
      Jason.encode!(%{
        "port" => read_port,
        "client_sha256" => read_certs.client_sha256,
        "cert_file" => read_certs.server_cert,
        "key_file" => read_certs.server_key,
        "ca_file" => read_certs.server_ca
      })
    )

    File.write!(
      read_client_config,
      Jason.encode!(%{
        "version" => 1,
        "port" => read_port,
        "ca_file" => read_certs.client_ca,
        "cert_file" => read_certs.client_cert,
        "key_file" => read_certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => storage_id}
        }
      })
    )

    File.write!(
      client_config,
      Jason.encode!(%{
        "version" => 1,
        "port" => ingest_port,
        "ca_file" => certs.client_ca,
        "cert_file" => certs.client_cert,
        "key_file" => certs.client_key,
        "members" => %{
          "serviceradar-nvr-0" => %{"host" => "localhost", "storage_id" => storage_id},
          "serviceradar-nvr-1" => %{
            "host" => "localhost",
            "port" => unused_port,
            "storage_id" => peer_storage_id
          }
        }
      })
    )

    %{
      dir: dir,
      binary: Path.join(release_dir, "bin/serviceradar_nvr"),
      spool_dir: spool_dir,
      storage_id: storage_id,
      ingest_port: ingest_port,
      health_port: health_port,
      ingest_config: ingest_config,
      token_file: token_file,
      client_config: client_config,
      read_config: read_config,
      read_token_file: read_token_file,
      read_client_config: read_client_config,
      certs: certs,
      gate: gate
    }
  end

  defp start_nvr_daemon(nvr) do
    env = [
      {~c"HOME", String.to_charlist(nvr.dir)},
      {~c"TMPDIR", String.to_charlist(nvr.dir)},
      {~c"RELEASE_COOKIE", ~c"synthetic_nvr_cookie"},
      {~c"ERL_CRASH_DUMP", ~c"/dev/null"},
      {~c"SERVICERADAR_NVR_SPOOL_ROOT", String.to_charlist(nvr.spool_dir)},
      {~c"SERVICERADAR_NVR_STORAGE_ID", String.to_charlist(nvr.storage_id)},
      {~c"SERVICERADAR_NVR_RECOVERY_GENERATION", String.to_charlist(nvr.gate.generation)},
      {~c"SERVICERADAR_NVR_RECOVERY_STATE_FILE", String.to_charlist(nvr.gate.path)},
      {~c"SERVICERADAR_NVR_MAX_SESSIONS", ~c"2"},
      {~c"SERVICERADAR_NVR_HEALTH_PORT", String.to_charlist(Integer.to_string(nvr.health_port))},
      {~c"SERVICERADAR_NVR_INGEST_CONFIG_FILE", String.to_charlist(nvr.ingest_config)},
      {~c"SERVICERADAR_NVR_INGEST_TOKEN_FILE", String.to_charlist(nvr.token_file)},
      {~c"SERVICERADAR_NVR_READ_CONFIG_FILE", String.to_charlist(nvr.read_config)},
      {~c"SERVICERADAR_NVR_READ_TOKEN_FILE", String.to_charlist(nvr.read_token_file)}
    ]

    port =
      Port.open({:spawn_executable, nvr.binary}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["start"],
        env: env
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    daemon = %{port: port, os_pid: os_pid}
    on_exit(fn -> stop_nvr_daemon(daemon) end)
    await_nvr_ready(nvr, daemon)
    daemon
  end

  defp stop_nvr_daemon(%{port: port, os_pid: os_pid}) do
    if Port.info(port) != nil do
      _ = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        10_000 ->
          _ = System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
          :ok
      end
    end
  end

  defp await_nvr_ready(nvr, %{port: port}) do
    deadline = System.monotonic_time(:millisecond) + 15_000

    await_capture(
      fn ->
        if Port.info(port) == nil do
          flunk("serviceradar_nvr exited before becoming ready")
        end

        if nvr_health_ready?(nvr.health_port) and nvr_tls_ready?(nvr) do
          {:ready, :ok}
        else
          :waiting
        end
      end,
      deadline
    )
  end

  defp nvr_health_ready?(health_port) do
    case :gen_tcp.connect({127, 0, 0, 1}, health_port, [:binary, active: false], 500) do
      {:ok, sock} ->
        :ok =
          :gen_tcp.send(
            sock,
            "GET /readyz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
          )

        resp = :gen_tcp.recv(sock, 0, 1_000)
        :gen_tcp.close(sock)
        match?({:ok, "HTTP/1.1 200" <> _}, resp)

      _ ->
        false
    end
  end

  defp nvr_tls_ready?(nvr) do
    ssl_opts = [
      :binary,
      active: false,
      verify: :verify_peer,
      cacertfile: String.to_charlist(nvr.certs.client_ca),
      certfile: String.to_charlist(nvr.certs.client_cert),
      keyfile: String.to_charlist(nvr.certs.client_key),
      server_name_indication: ~c"localhost"
    ]

    case :ssl.connect(~c"localhost", nvr.ingest_port, ssl_opts, 500) do
      {:ok, sock} ->
        _ = :ssl.close(sock)
        true

      _ ->
        false
    end
  end

  defp export_nvr_block(nvr, block_key) do
    out_path = Path.join(nvr.dir, "#{block_key}.mp4")

    script = """
    {:ok, _} = Application.ensure_all_started(:serviceradar_nvr)
    block_id = System.fetch_env!("NVR_EXPORT_BLOCK_ID")
    out_path = System.fetch_env!("NVR_EXPORT_OUT_PATH")
    {:ok, [^block_id]} = ServiceRadarNVR.list_blocks()
    {:ok, descriptor_json} = ServiceRadarNVR.block_descriptor(block_id)
    digest = Base.encode16(:crypto.hash(:sha256, descriptor_json), case: :lower)
    %{"fragments" => fragments} = Jason.decode!(descriptor_json)
    {:ok, init} = ServiceRadarNVR.read_block(block_id, digest, :init)
    media =
      Enum.map(fragments, fn %{"sequence" => seq} ->
        {:ok, bytes} = ServiceRadarNVR.read_block(block_id, digest, {:fragment, seq})
        bytes
      end)
    File.write!(out_path, [init | media])
    """

    env = [
      {"HOME", nvr.dir},
      {"TMPDIR", nvr.dir},
      {"RELEASE_COOKIE", "synthetic_nvr_cookie"},
      {"ERL_CRASH_DUMP", "/dev/null"},
      {"SERVICERADAR_NVR_SPOOL_ROOT", nvr.spool_dir},
      {"SERVICERADAR_NVR_STORAGE_ID", nvr.storage_id},
      {"SERVICERADAR_NVR_RECOVERY_GENERATION", nvr.gate.generation},
      {"SERVICERADAR_NVR_RECOVERY_STATE_FILE", nvr.gate.path},
      {"SERVICERADAR_NVR_HEALTH_PORT", Integer.to_string(free_local_port())},
      {"NVR_EXPORT_BLOCK_ID", block_key},
      {"NVR_EXPORT_OUT_PATH", out_path}
    ]

    assert {output, 0} =
             System.cmd(nvr.binary, ["eval", script], env: env, stderr_to_stdout: true)

    assert File.exists?(out_path), "expected exported mp4, got output: #{output}"
    out_path
  end

  defp write_nvr_mtls_certs(dir) do
    File.mkdir_p!(dir)
    algorithm = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    certs =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: algorithm,
          intermediates: [],
          peer: algorithm ++ [extensions: [san]]
        },
        client_chain: %{root: algorithm, intermediates: [], peer: algorithm}
      })

    for {prefix, tls} <- [{"server", certs.server_config}, {"client", certs.client_config}] do
      {key_type, key_der} = tls[:key]

      File.write!(
        Path.join(dir, "#{prefix}.pem"),
        :public_key.pem_encode([{:Certificate, tls[:cert], :not_encrypted}])
      )

      File.write!(
        Path.join(dir, "#{prefix}-key.pem"),
        :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
      )

      File.write!(
        Path.join(dir, "#{prefix}-ca.pem"),
        :public_key.pem_encode(Enum.map(tls[:cacerts], &{:Certificate, &1, :not_encrypted}))
      )
    end

    client_der = certs.client_config[:cert]

    %{
      server_cert: Path.join(dir, "server.pem"),
      server_key: Path.join(dir, "server-key.pem"),
      server_ca: Path.join(dir, "server-ca.pem"),
      client_cert: Path.join(dir, "client.pem"),
      client_key: Path.join(dir, "client-key.pem"),
      client_ca: Path.join(dir, "client-ca.pem"),
      client_sha256: Base.encode16(:crypto.hash(:sha256, client_der), case: :lower)
    }
  end

  defp start_dropping_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)

    pid =
      spawn(fn ->
        dropping_peer_loop(listen, notify_pid, 0)
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp dropping_peer_loop(listen, notify_pid, count) do
    case :ssl.transport_accept(listen, 10_000) do
      {:ok, transport} ->
        next_count = count + 1

        case :ssl.handshake(transport, 5_000) do
          {:ok, ssl_sock} ->
            _ = read_until_body_started(ssl_sock, <<>>)
            _ = :ssl.close(ssl_sock)
            send(notify_pid, {:nvr0_closed_mid_stream, next_count})

          _ ->
            :ok
        end

        dropping_peer_loop(listen, notify_pid, next_count)

      _ ->
        :ok
    end
  end

  defp read_until_body_started(ssl_sock, acc) do
    if String.contains?(acc, "\r\n\r\n") and byte_size(acc) > 350 do
      acc
    else
      case :ssl.recv(ssl_sock, 0, 5_000) do
        {:ok, chunk} -> read_until_body_started(ssl_sock, acc <> chunk)
        _ -> acc
      end
    end
  end

  # Answers as the NVR does when it refuses a stream mid-body, then keeps reading
  # until the client closes, as for each connection it accepts.
  defp start_refusing_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> refusing_peer_loop(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp refusing_peer_loop(listen, notify_pid) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000) do
      _ = read_until_body_started(ssl_sock, <<>>)
      body = ~s({"error":"ingest_incomplete"})
      status = "HTTP/1.1 422 Unprocessable Entity\r\n"
      headers = "content-type: application/json\r\nconnection: close\r\n"
      length = "content-length: #{byte_size(body)}\r\n\r\n"
      :ok = :ssl.send(ssl_sock, [status, headers, length, body])
      send(notify_pid, :nvr_refused_mid_stream)
      holding_peer_read(ssl_sock)
      _ = :ssl.close(ssl_sock)
      refusing_peer_loop(listen, notify_pid)
    end
  end

  # Reads each connection it accepts until the client closes and never answers,
  # so only the client can end a request.
  defp start_reading_tls_peer(certs) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> reading_peer_loop(listen) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    {port, pid}
  end

  defp reading_peer_loop(listen) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000) do
      holding_peer_read(ssl_sock)
      _ = :ssl.close(ssl_sock)
      reading_peer_loop(listen)
    end
  end

  defp start_holding_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> holding_peer_accept(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp holding_peer_accept(listen, notify_pid) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000) do
      send(notify_pid, :nvr_holding_peer_accepted)
      holding_peer_read(ssl_sock)
    end
  end

  defp holding_peer_read(ssl_sock) do
    case :ssl.recv(ssl_sock, 0, 30_000) do
      {:ok, _chunk} -> holding_peer_read(ssl_sock)
      _ -> :ok
    end
  end

  defp start_forbidding_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)

    pid =
      spawn(fn ->
        case :ssl.transport_accept(listen, 10_000) do
          {:ok, sock} ->
            _ = :ssl.close(sock)
            send(notify_pid, {:unexpected_nvr1_failover, port})

          _ ->
            :ok
        end
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp tls_server_opts(certs) do
    [
      :binary,
      ip: {127, 0, 0, 1},
      active: false,
      reuseaddr: true,
      verify: :verify_peer,
      fail_if_no_peer_cert: true,
      cacertfile: String.to_charlist(certs.server_ca),
      certfile: String.to_charlist(certs.server_cert),
      keyfile: String.to_charlist(certs.server_key)
    ]
  end

  defp free_local_port do
    {:ok, sock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(sock)
    :ok = :gen_tcp.close(sock)
    port
  end

  # Returns the recorder claim's lease once a renewal has advanced it past
  # `previous`, failing at `deadline`.
  defp await_lease_after(ctx, previous, deadline) do
    await_capture(
      fn ->
        lease = recorder_claim(ctx).lease_expires_at
        if DateTime.after?(lease, previous), do: {:ready, lease}, else: :waiting
      end,
      deadline
    )
  end

  # Reads the ingest request through its end marker and body end, reports that,
  # then answers with the seal response it is handed and waits for the close.
  defp start_sealing_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> sealing_peer_accept(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    {port, pid}
  end

  defp sealing_peer_accept(listen, notify_pid) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000),
         :ok <- read_until_request_end(ssl_sock, <<>>) do
      send(notify_pid, :nvr_sealing_peer_request_complete)

      receive do
        {:seal, body} ->
          headers = "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n"
          :ok = :ssl.send(ssl_sock, ["HTTP/1.1 200 OK\r\n", headers, body])
          _ = :ssl.recv(ssl_sock, 0, 15_000)
      end
    end
  end

  defp read_until_request_end(ssl_sock, tail) do
    with {:ok, chunk} <- :ssl.recv(ssl_sock, 0, 10_000) do
      seen = tail <> chunk
      keep = min(byte_size(seen), byte_size(@ingest_request_end))
      tail = binary_part(seen, byte_size(seen) - keep, keep)
      if tail == @ingest_request_end, do: :ok, else: read_until_request_end(ssl_sock, tail)
    end
  end

  # Answers the ingest request with the receipt it is handed, then answers the
  # descriptor read on the next connection with the status and body it is handed,
  # reporting that read's request line.
  defp start_registering_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> registering_peer_accept(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    {port, pid}
  end

  defp registering_peer_accept(listen, notify_pid) do
    with {:ok, ingest} <- accept_tls_peer(listen),
         :ok <- read_until_request_end(ingest, <<>>) do
      send(notify_pid, :nvr_sealing_peer_request_complete)

      receive do
        {:seal, body} -> answer_tls_peer(ingest, 200, body)
      end

      _ = :ssl.close(ingest)

      with {:ok, read} <- accept_tls_peer(listen),
           {:ok, request_line} <- read_request_line(read, <<>>) do
        send(notify_pid, {:nvr_descriptor_read, request_line})

        receive do
          {:descriptor, status, body} -> answer_tls_peer(read, status, body)
        end

        _ = :ssl.recv(read, 0, 5_000)
      end
    end
  end

  defp accept_tls_peer(listen) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         do: :ssl.handshake(transport, 5_000)
  end

  defp read_request_line(ssl_sock, seen) do
    case :binary.split(seen, "\r\n\r\n") do
      [head, _rest] ->
        {:ok, head |> String.split("\r\n") |> hd()}

      [_partial] ->
        with {:ok, chunk} <- :ssl.recv(ssl_sock, 0, 10_000),
             do: read_request_line(ssl_sock, seen <> chunk)
    end
  end

  defp answer_tls_peer(ssl_sock, status, body) do
    headers =
      "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

    :ok = :ssl.send(ssl_sock, ["HTTP/1.1 #{status} Answer\r\n", headers, body])
  end

  describe "ArchiveBlockJob transactional commit" do
    test "records NVRArchiveReceipt and marks RecordingCatalogEntry verified in one transaction",
         ctx do
      %{entry: entry, binding: binding} = setup_pending_archive_catalog_entry(ctx)
      receipt = synthetic_archive_receipt(entry, binding)
      {:ok, expected_bytes} = CanonicalJSON.encode(receipt)
      expected_sha = :sha256 |> :crypto.hash(expected_bytes) |> Base.encode16(case: :lower)

      assert :ok =
               ArchiveBlockJob.run(
                 entry.id,
                 member_resolver: fn sid ->
                   assert sid == entry.storage_id
                   {:ok, "serviceradar-nvr-0"}
                 end,
                 archive_fn: fn "serviceradar-nvr-0",
                                block_key,
                                passed_binding,
                                _secret_id,
                                _opts ->
                   assert block_key == entry.block_key
                   assert passed_binding.id == binding.id
                   {:ok, receipt}
                 end,
                 rand_fn: fn -> 0.0 end
               )

      assert [persisted_receipt] =
               NVRArchiveReceipt
               |> Ash.Query.filter(
                 storage_id == ^entry.storage_id and block_key == ^entry.block_key and
                   archive_binding_id == ^binding.id
               )
               |> Ash.read!(actor: ctx.actor)

      assert persisted_receipt.recording_block_id == entry.recording_block_id
      assert persisted_receipt.destination_sha256 == binding.destination_sha256
      assert persisted_receipt.receipt_sha256 == expected_sha
      assert length(persisted_receipt.objects) == 3

      reloaded = Ash.get!(RecordingCatalogEntry, entry.id, actor: ctx.actor)
      assert reloaded.archive_state == :verified
      assert reloaded.archive_binding_id == binding.id
      assert reloaded.nvr_archive_receipt_id == persisted_receipt.id
      assert reloaded.archived_at == persisted_receipt.verified_at
      assert reloaded.archive_attempts == 1
      assert is_nil(reloaded.archive_last_error_class)
    end

    test "rolls back NVRArchiveReceipt atomically when the catalog verified update fails", ctx do
      %{entry: entry, binding: binding} = setup_pending_archive_catalog_entry(ctx)
      receipt = synthetic_archive_receipt(entry, binding)

      Repo.query!("""
      CREATE OR REPLACE FUNCTION platform.test_fail_catalog_verified_update()
      RETURNS trigger
      LANGUAGE plpgsql
      AS $$
      BEGIN
        IF NEW.archive_state = 'verified' THEN
          RAISE EXCEPTION 'synthetic catalog verified update failure'
            USING ERRCODE = 'check_violation',
                  CONSTRAINT = 'synthetic_catalog_verified_update_failure';
        END IF;
        RETURN NEW;
      END;
      $$;
      """)

      Repo.query!("""
      CREATE TRIGGER trg_test_fail_catalog_verified_update
      BEFORE UPDATE ON platform.camera_recording_catalog
      FOR EACH ROW
      EXECUTE FUNCTION platform.test_fail_catalog_verified_update();
      """)

      assert {:snooze, 30} =
               ArchiveBlockJob.run(
                 entry.id,
                 member_resolver: fn _sid -> {:ok, "serviceradar-nvr-0"} end,
                 archive_fn: fn _m, _k, _b, _s, _o -> {:ok, receipt} end,
                 rand_fn: fn -> 0.0 end
               )

      assert [] ==
               NVRArchiveReceipt
               |> Ash.Query.filter(
                 storage_id == ^entry.storage_id and block_key == ^entry.block_key and
                   archive_binding_id == ^binding.id
               )
               |> Ash.read!(actor: ctx.actor)

      reloaded = Ash.get!(RecordingCatalogEntry, entry.id, actor: ctx.actor)
      assert reloaded.archive_state == :failed_retryable
      assert is_nil(reloaded.nvr_archive_receipt_id)
      assert is_nil(reloaded.archived_at)
      assert reloaded.archive_attempts == 1
    end

    test "refuses an identical retained receipt on Transition 8 re-archive and returns entry to missing",
         ctx do
      %{entry: entry, binding: binding} = setup_pending_archive_catalog_entry(ctx)
      receipt = synthetic_archive_receipt(entry, binding)
      {:ok, receipt_bytes} = CanonicalJSON.encode(receipt)

      {:ok, retained_receipt} =
        NVRArchiveReceipt
        |> Ash.Changeset.for_create(:record, %{
          archive_binding_id: binding.id,
          receipt_bytes: receipt_bytes,
          recording_block_id: entry.recording_block_id
        })
        |> Ash.create(actor: ctx.actor)

      now = DateTime.utc_now()

      {:ok, verified_entry} =
        entry
        |> Ash.Changeset.for_update(:transition_archive_state, %{
          archive_state: :verified,
          archive_state_at: now,
          nvr_archive_receipt_id: retained_receipt.id,
          archived_at: retained_receipt.verified_at
        })
        |> Ash.update(actor: ctx.actor)

      {:ok, pending_rearchive} =
        verified_entry
        |> Ash.Changeset.for_update(:transition_archive_state, %{
          archive_state: :pending,
          archive_state_at: now
        })
        |> Ash.update(actor: ctx.actor)

      parent = self()
      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:serviceradar, :camera_recording, :archive_block, :outcome],
          fn _event, _measurements, metadata, _config ->
            send(parent, {:archive_outcome, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok =
               ArchiveBlockJob.run(
                 pending_rearchive.id,
                 member_resolver: fn _sid -> {:ok, "serviceradar-nvr-0"} end,
                 archive_fn: fn _m, _k, _b, _s, _o -> {:ok, receipt} end,
                 rand_fn: fn -> 0.0 end
               )

      assert_receive {:archive_outcome,
                      %{
                        outcome: :rearchive_refused,
                        catalog_entry_id: catalog_entry_id,
                        error_class: "rearchive_retained_receipt_refused"
                      }}

      assert catalog_entry_id == pending_rearchive.id

      assert [only_receipt] =
               NVRArchiveReceipt
               |> Ash.Query.filter(
                 storage_id == ^entry.storage_id and block_key == ^entry.block_key and
                   archive_binding_id == ^binding.id
               )
               |> Ash.read!(actor: ctx.actor)

      assert only_receipt.id == retained_receipt.id

      reloaded = Ash.get!(RecordingCatalogEntry, pending_rearchive.id, actor: ctx.actor)
      assert reloaded.archive_state == :missing
      assert reloaded.nvr_archive_receipt_id == retained_receipt.id
      assert reloaded.archive_last_error_class == "rearchive_retained_receipt_refused"
      assert reloaded.archive_attempts == 1
    end

    test "marks entry failed_terminal and discards when NVRArchiveReceipt conflicts with retained receipt",
         ctx do
      %{entry: entry, binding: binding} = setup_pending_archive_catalog_entry(ctx)
      retained_map = synthetic_archive_receipt(entry, binding, etag: ~s("retained-etag"))
      {:ok, retained_bytes} = CanonicalJSON.encode(retained_map)

      {:ok, retained_receipt} =
        NVRArchiveReceipt
        |> Ash.Changeset.for_create(:record, %{
          archive_binding_id: binding.id,
          receipt_bytes: retained_bytes,
          recording_block_id: entry.recording_block_id
        })
        |> Ash.create(actor: ctx.actor)

      conflicting_map = synthetic_archive_receipt(entry, binding, etag: ~s("conflicting-etag"))

      assert {:discard, "archive_receipt_conflict"} =
               ArchiveBlockJob.run(
                 entry.id,
                 member_resolver: fn _sid -> {:ok, "serviceradar-nvr-0"} end,
                 archive_fn: fn _m, _k, _b, _s, _o -> {:ok, conflicting_map} end,
                 rand_fn: fn -> 0.0 end
               )

      assert [still_retained] =
               NVRArchiveReceipt
               |> Ash.Query.filter(
                 storage_id == ^entry.storage_id and block_key == ^entry.block_key and
                   archive_binding_id == ^binding.id
               )
               |> Ash.read!(actor: ctx.actor)

      assert still_retained.id == retained_receipt.id
      assert still_retained.receipt_sha256 == retained_receipt.receipt_sha256

      reloaded = Ash.get!(RecordingCatalogEntry, entry.id, actor: ctx.actor)
      assert reloaded.archive_state == :failed_terminal
      assert reloaded.archive_last_error_class == "archive_receipt_conflict"
      assert is_nil(reloaded.nvr_archive_receipt_id)
      assert reloaded.archive_attempts == 1
    end
  end

  defp setup_pending_archive_catalog_entry(ctx) do
    {:ok, binding} =
      ArchiveBinding.register(
        Fixtures.archive_destination("archive-job-#{Ecto.UUID.generate()}"),
        actor: ctx.actor
      )

    {:ok, built_secret} =
      CredentialSecretBuilder.build(
        NativeDescriptors.s3_compatible(),
        "access_key",
        %{
          "access_key_id" => "SYNTHETICARCHIVEWRITER01",
          "secret_access_key" => "invented-archive-writer-secret-material"
        },
        %{name: "Archive Writer #{System.unique_integer([:positive])}"}
      )

    writer_secret = NetworkCredentialSecret.create_secret!(built_secret, actor: ctx.actor)

    {:ok, _settings} =
      RecordingArchiveSettings.save_settings(
        %{
          archive_enabled: true,
          active_archive_binding_id: binding.id,
          writer_credential_secret_id: writer_secret.id
        },
        actor: ctx.actor
      )

    {:ok, _profile} =
      StreamProfile.update_profile(ctx.profile, %{relay_eligible: true}, actor: ctx.actor)

    {:ok, policy} =
      CameraRecordingPolicy
      |> Ash.Changeset.for_create(:create, %{
        camera_source_id: ctx.source.id,
        stream_profile_id: ctx.profile.id,
        storage: :local_and_archive
      })
      |> Ash.create(actor: ctx.actor)

    ingest = owner(ctx, 30_000)

    {:ok, claim} =
      RecorderOwnership.acquire(
        ingest,
        Ecto.UUID.generate(),
        ctx.relay.media_ingest_id,
        Ecto.UUID.generate(),
        30_000,
        actor: ctx.actor
      )

    clock = %{
      "clock_epoch" => "#{ctx.relay.id}:#{claim.recorder_epoch}",
      "timebase" => 90_000,
      "dts_source" => "pts_no_reordering",
      "utc_mapping" => "unknown"
    }

    {:ok, block} = RecorderOwnership.reserve_block(ingest, claim, clock, actor: ctx.actor)
    descriptor = Fixtures.recording_descriptor(block)

    {:ok, entry} =
      RecordingBlocks.freeze_and_catalog(
        ingest,
        claim,
        block,
        descriptor,
        %{
          policy_id: policy.id,
          policy_storage: :local_and_archive,
          first_unit_pts: 90_000,
          first_unit_received_at: ~U[2026-11-22 05:00:00.000000Z],
          run_id: "#{ctx.relay.id}:#{claim.recorder_epoch}",
          anchor_id: "#{ctx.relay.id}:#{claim.recorder_epoch}:0",
          reanchored: false,
          contiguous_with_previous: false
        },
        actor: ctx.actor
      )

    assert entry.archive_state == :pending
    assert entry.archive_binding_id == binding.id
    assert is_nil(entry.nvr_archive_receipt_id)

    %{entry: entry, binding: binding, writer_secret: writer_secret}
  end

  defp synthetic_archive_receipt(entry, binding, opts \\ []) do
    etag = Keyword.get(opts, :etag, ~s("example-etag"))
    prefix = "#{binding.namespace}/#{entry.storage_id}/#{entry.block_key}/"

    %{
      "version" => 1,
      "storage_id" => entry.storage_id,
      "block_id" => entry.block_key,
      "destination" => %{
        "host" => URI.parse(binding.endpoint).host,
        "region" => binding.region,
        "bucket" => binding.bucket,
        "object_prefix" => binding.namespace
      },
      "objects" =>
        Enum.map(["init.mp4", "media.m4s", "descriptor.json"], fn name ->
          %{
            "name" => name,
            "key" => prefix <> name,
            "length" => 4_096,
            "sha256" => String.duplicate("ab", 32),
            "etag" => etag
          }
        end),
      "verified_at_ms" => 1_763_164_800_000
    }
  end

  defp decode_rawvideo(path) do
    args = [
      "-nostdin",
      "-v",
      "error",
      "-threads",
      "1",
      "-filter_threads",
      "1",
      "-i",
      path,
      "-f",
      "rawvideo",
      "-pix_fmt",
      "yuv420p",
      "-threads",
      "1",
      "-"
    ]

    assert {bytes, 0} = System.cmd(SyntheticCameraMedia.tool("ffmpeg"), args)
    bytes
  end
end
