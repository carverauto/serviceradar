defmodule ServiceRadar.Test.CameraRecording.LocalStorage do
  @moduledoc false

  import ExUnit.Assertions
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadarCoreElx.CameraRecording.Supervisor, as: RecordingSupervisor
  alias ServiceRadarCoreElx.CameraRecording.Worker
  alias ServiceRadarRecording.Spool
  alias ServiceRadarRecording.Storage

  require Ash.Query

  def assert_expired_consumer_refused(ctx) do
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

  def assert_storage_binding_required(ctx) do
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

  def assert_marker_change_stops_recording(ctx) do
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

  def assert_end_of_stream_receipt_retained(ctx) do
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

  def assert_capacity_receipt_retained(ctx) do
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
end
