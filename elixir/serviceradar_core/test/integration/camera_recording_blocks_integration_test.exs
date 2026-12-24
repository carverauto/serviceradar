defmodule ServiceRadar.Camera.RecordingBlocksIntegrationTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraAccessFixtures, only: [cache_actor!: 1]

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.ArchiveCapacityAlerts
  alias ServiceRadar.Camera.ArchiveRetention
  alias ServiceRadar.Camera.ArchiveStorageReport
  alias ServiceRadar.Camera.ArchiveTotals
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.LocalPublicationIntent
  alias ServiceRadar.Camera.LocalPublicationIntents
  alias ServiceRadar.Camera.LocalStorageBinding
  alias ServiceRadar.Camera.NVRArchiveReceipt
  alias ServiceRadar.Camera.RecorderClaim
  alias ServiceRadar.Camera.RecorderOwnership
  alias ServiceRadar.Camera.RecordingAccessAudit
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Camera.RecordingDisposition
  alias ServiceRadar.Camera.RecordingEventRelay
  alias ServiceRadar.Camera.RecordingEventReplay
  alias ServiceRadar.Camera.RecordingGap
  alias ServiceRadar.Camera.RecordingHealth
  alias ServiceRadar.Camera.RecordingHold
  alias ServiceRadar.Camera.RecordingHolds
  alias ServiceRadar.Camera.RecordingOperation
  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadar.Camera.RecordingTimeline.RedactedCredential
  alias ServiceRadar.Camera.RecordingUsage
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.Migrations.BackfillRecordingCatalogRunIds
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures
  alias ServiceRadarRecordingMetadata.Descriptor

  @clock %{
    "clock_epoch" => "invented-clock",
    "timebase" => 90_000,
    "dts_source" => "pts_no_reordering",
    "utc_mapping" => "unknown"
  }
  @moduletag :integration
  @moduletag sandbox: :unboxed
  @moduletag :tmp_dir

  @run_id_backfill_path Path.expand(
                          "../../priv/repo/migrations/20261219120000_backfill_recording_catalog_run_ids.exs",
                          __DIR__
                        )
  @external_resource @run_id_backfill_path
  Code.require_file(@run_id_backfill_path)

  setup %{tmp_dir: directory} do
    recovery = Fixtures.recording_recovery_gate(directory)
    Fixtures.preserve_recording_control()
    ctx = Fixtures.context()
    {:ok, relay} = Fixtures.open(ctx)
    {:ok, relay} = Fixtures.activate(ctx, relay)
    owner = Fixtures.owner(ctx)

    {:ok, claim} =
      RecorderOwnership.acquire(
        owner,
        Ecto.UUID.generate(),
        relay.media_ingest_id,
        Ecto.UUID.generate(),
        30_000,
        ctx.opts
      )

    {:ok, block} = RecorderOwnership.reserve_block(owner, claim, @clock, ctx.opts)
    Map.merge(ctx, %{owner: owner, claim: claim, block: block, relay: relay, recovery: recovery})
  end

  test "local intent acknowledgement binds frozen history without granting availability", ctx do
    operation = Ecto.UUID.generate()
    bytes = Fixtures.local_intent(ctx.block, operation)
    assert {:error, :recording_block_unfrozen} = LocalPublicationIntents.accept(bytes, ctx.opts)
    assert {:ok, frozen} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    assert {:error, _} = LocalPublicationIntents.accept(bytes, actor: %{role: :viewer})

    assert {:ok, {:error, :ambient_transaction}} =
             Repo.transaction(fn -> LocalPublicationIntents.accept(bytes, ctx.opts) end)

    assert {:ok, nil} =
             Ash.get(
               LocalPublicationIntent,
               operation,
               Keyword.put(ctx.opts, :not_found_error?, false)
             )

    for altered <- [
          %{ctx.block | storage_id: Ecto.UUID.generate()},
          %{ctx.block | clock: Map.put(@clock, "clock_epoch", "substituted-clock")}
        ] do
      assert {:error, :local_publication_authority_mismatch} =
               LocalPublicationIntents.accept(Fixtures.local_intent(altered, operation), ctx.opts)
    end

    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    assert {:ok, replacement} =
             RecorderOwnership.acquire(
               ctx.owner,
               Ecto.UUID.generate(),
               ctx.relay.media_ingest_id,
               Ecto.UUID.generate(),
               30_000,
               ctx.opts
             )

    assert replacement.recorder_epoch > ctx.claim.recorder_epoch

    assert {:ok, ack} = LocalPublicationIntents.accept(bytes, ctx.opts)

    assert Jason.decode!(ack) == %{
             "version" => 1,
             "kind" => "intent_accepted",
             "operation_id" => operation,
             "intent_sha256" => digest(bytes)
           }

    assert {:ok, persisted} = Ash.get(LocalPublicationIntent, operation, ctx.opts)
    assert persisted.recording_block_id == frozen.id
    assert persisted.storage_id == ctx.claim.storage_id
    assert persisted.intent_sha256 == digest(bytes)
    assert persisted.descriptor_sha256 == frozen.descriptor_sha256
    assert {:ok, ^ack} = LocalPublicationIntents.accept(bytes, ctx.opts)
    assert {:ok, retry} = Ash.get(LocalPublicationIntent, operation, ctx.opts)
    assert retry.inserted_at == persisted.inserted_at
    assert {:error, _} = LocalPublicationIntents.accept(bytes, actor: %{role: :viewer})

    assert {:error, :local_publication_intent_conflict} =
             LocalPublicationIntents.accept(
               Fixtures.local_intent(ctx.block, Ecto.UUID.generate()),
               ctx.opts
             )

    assert {:ok, original} = Ash.get(RecordingBlock, frozen.id, ctx.opts)
    assert original.state == :sealed
    assert is_nil(original.archive_binding_id)
    assert is_nil(original.archive_published_at)
    assert is_nil(original.upload_token)

    assert {:ok, other} =
             RecorderOwnership.reserve_block(ctx.owner, replacement, @clock, ctx.opts)

    assert {:ok, other} =
             RecordingBlocks.freeze(
               ctx.owner,
               replacement,
               other,
               Fixtures.recording_descriptor(other),
               ctx.opts
             )

    assert {:error, :local_publication_intent_conflict} =
             LocalPublicationIntents.accept(Fixtures.local_intent(other, operation), ctx.opts)

    assert {:ok, unchanged} = Ash.get(LocalPublicationIntent, operation, ctx.opts)
    assert unchanged.recording_block_id == frozen.id
  end

  test "closed deployment state refuses new intents and retries without changing receipts", ctx do
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    operation = Ecto.UUID.generate()
    bytes = Fixtures.local_intent(ctx.block, operation)
    lookup = Keyword.put(ctx.opts, :not_found_error?, false)

    File.rm!(ctx.recovery.path)
    assert {:error, :nvr_recovery_closed} = LocalPublicationIntents.accept(bytes, ctx.opts)
    assert {:ok, nil} = Ash.get(LocalPublicationIntent, operation, lookup)

    File.write!(ctx.recovery.path, ctx.recovery.ready)
    assert {:ok, acknowledgement} = LocalPublicationIntents.accept(bytes, ctx.opts)
    assert {:ok, receipt} = Ash.get(LocalPublicationIntent, operation, ctx.opts)

    for state <- [
          String.replace(ctx.recovery.ready, "ready", "closed"),
          ~s({"generation":"#{Ecto.UUID.generate()}","state":"ready"})
        ] do
      File.write!(ctx.recovery.path, state)
      assert {:error, :nvr_recovery_closed} = LocalPublicationIntents.accept(bytes, ctx.opts)
      assert {:ok, unchanged} = Ash.get(LocalPublicationIntent, operation, ctx.opts)
      assert unchanged.inserted_at == receipt.inserted_at
    end

    File.write!(ctx.recovery.path, ctx.recovery.ready)
    assert {:ok, ^acknowledgement} = LocalPublicationIntents.accept(bytes, ctx.opts)
  end

  test "closure during acceptance withholds the reply but preserves the committed intent", ctx do
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    operation = Ecto.UUID.generate()
    bytes = Fixtures.local_intent(ctx.block, operation)

    assert {:error, :nvr_recovery_closed} =
             close_recovery_during_query(
               ctx,
               fn query ->
                 String.starts_with?(query, "INSERT INTO") and
                   String.contains?(query, "camera_local_publication_intents")
               end,
               fn -> LocalPublicationIntents.accept(bytes, ctx.opts) end
             )

    assert {:ok, receipt} = Ash.get(LocalPublicationIntent, operation, ctx.opts)
    File.write!(ctx.recovery.path, ctx.recovery.ready)
    assert {:ok, acknowledgement} = LocalPublicationIntents.accept(bytes, ctx.opts)
    assert Jason.decode!(acknowledgement)["operation_id"] == operation
    assert {:ok, retry} = Ash.get(LocalPublicationIntent, operation, ctx.opts)
    assert retry.inserted_at == receipt.inserted_at
  end

  test "competing local operations retain one acknowledgement and exact concurrent retries converge",
       ctx do
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    bytes = for _ <- 1..2, do: Fixtures.local_intent(ctx.block, Ecto.UUID.generate())
    parent = self()

    tasks =
      for intent <- bytes do
        Task.async(fn ->
          send(parent, :ready)
          receive do: (:go -> LocalPublicationIntents.accept(intent, ctx.opts))
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    results = Enum.map(tasks, &Task.await(&1, 10_000))
    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))

    assert [{:error, :local_publication_intent_conflict}] =
             Enum.filter(results, &match?({:error, _}, &1))

    operation = Jason.decode!(winner)["operation_id"]
    winning_bytes = Enum.find(bytes, &(Jason.decode!(&1)["operation_id"] == operation))
    assert {:ok, persisted} = Ash.get(LocalPublicationIntent, operation, ctx.opts)

    retries =
      for _ <- 1..2,
          do: Task.async(fn -> LocalPublicationIntents.accept(winning_bytes, ctx.opts) end)

    for task <- retries do
      assert {:ok, ^winner} = Task.await(task, 10_000)
    end

    assert {:ok, retry} = Ash.get(LocalPublicationIntent, operation, ctx.opts)
    assert retry.inserted_at == persisted.inserted_at
  end

  test "freeze is immutable, identity-bound and survives recorder replacement", ctx do
    descriptor = Fixtures.recording_descriptor(ctx.block)
    assert {:error, :recording_block_unfrozen} = upload(ctx)
    wrong_identity = put_in(descriptor["identity"]["clock"]["clock_epoch"], "substituted-clock")
    assert {:error, :recording_block_mismatch} = freeze(ctx, wrong_identity)
    assert {:ok, frozen} = freeze(ctx, descriptor)
    assert frozen.state == :sealed
    assert {:ok, retry} = freeze(ctx, descriptor)
    assert retry.id == frozen.id
    assert retry.descriptor_sha256 == frozen.descriptor_sha256

    assert {:error, :recording_descriptor_conflict} =
             freeze(ctx, put_in(descriptor["media"]["sha256"], digest("changed")))

    assert {:ok, unfrozen} =
             RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    assert {:ok, replacement} =
             RecorderOwnership.acquire(
               ctx.owner,
               Ecto.UUID.generate(),
               ctx.relay.media_ingest_id,
               Ecto.UUID.generate(),
               30_000,
               ctx.opts
             )

    assert replacement.recorder_epoch > ctx.claim.recorder_epoch
    assert {:error, :recorder_claim_lost} = freeze(ctx, descriptor)

    assert {:error, :recording_block_mismatch} =
             RecordingBlocks.freeze(
               ctx.owner,
               replacement,
               unfrozen,
               Fixtures.recording_descriptor(unfrozen),
               ctx.opts
             )

    assert {:error, :recording_block_unfrozen} =
             RecordingBlocks.acquire_upload(unfrozen.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    assert {:ok, lease} = upload(ctx)
    assert lease.descriptor == descriptor
    assert lease.storage_id == ctx.claim.storage_id
    assert lease.storage_id != replacement.storage_id
    assert {:ok, :released} = RecordingBlocks.release_upload(lease, ctx.opts)

    assert {:error, :upload_token_reused} =
             RecordingBlocks.acquire_upload(lease.id, lease.upload_token, 30_000, ctx.opts)
  end

  test "upload acquisition and renewal require ready recovery outside transactions", ctx do
    assert {:ok, frozen} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    token = Ecto.UUID.generate()

    assert {:ok, {:error, :ambient_transaction}} =
             Repo.transaction(fn ->
               RecordingBlocks.acquire_upload(frozen.id, token, 30_000, ctx.opts)
             end)

    File.rm!(ctx.recovery.path)

    assert {:error, :nvr_recovery_closed} =
             RecordingBlocks.acquire_upload(frozen.id, token, 30_000, ctx.opts)

    assert {:ok, unchanged} = Ash.get(RecordingBlock, frozen.id, ctx.opts)
    assert unchanged.state == :sealed
    assert unchanged.upload_epoch == frozen.upload_epoch
    assert unchanged.upload_token == nil
    assert unchanged.upload_expires_at == nil

    File.write!(ctx.recovery.path, ctx.recovery.ready)
    assert {:ok, lease} = RecordingBlocks.acquire_upload(frozen.id, token, 30_000, ctx.opts)
    File.rm!(ctx.recovery.path)
    assert {:error, :nvr_recovery_closed} = RecordingBlocks.renew_upload(lease, 300_000, ctx.opts)

    assert {:ok, {:error, :ambient_transaction}} =
             Repo.transaction(fn -> RecordingBlocks.renew_upload(lease, 300_000, ctx.opts) end)

    assert {:ok, unchanged} = Ash.get(RecordingBlock, frozen.id, ctx.opts)
    assert unchanged.upload_token == lease.upload_token
    assert unchanged.upload_epoch == lease.upload_epoch
    assert unchanged.upload_expires_at == lease.upload_expires_at
    assert {:ok, :released} = RecordingBlocks.release_upload(lease, ctx.opts)

    File.write!(ctx.recovery.path, ctx.recovery.ready)
    assert {:ok, replacement} = upload(ctx)
    assert replacement.upload_epoch == lease.upload_epoch + 1
    assert replacement.descriptor_sha256 == frozen.descriptor_sha256
    assert {:ok, renewed} = RecordingBlocks.renew_upload(replacement, 300_000, ctx.opts)
    assert DateTime.after?(renewed.upload_expires_at, replacement.upload_expires_at)
  end

  for operation <- [:acquire, :renew] do
    test "recovery closure during upload #{operation} withholds success but retains the committed lease",
         ctx do
      assert {:ok, frozen} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
      operation = unquote(operation)
      token = Ecto.UUID.generate()

      before =
        case operation do
          :acquire ->
            frozen

          :renew ->
            {:ok, lease} = RecordingBlocks.acquire_upload(frozen.id, token, 30_000, ctx.opts)
            lease
        end

      work = fn ->
        case operation do
          :acquire -> RecordingBlocks.acquire_upload(frozen.id, token, 300_000, ctx.opts)
          :renew -> RecordingBlocks.renew_upload(before, 300_000, ctx.opts)
        end
      end

      assert {:error, :nvr_recovery_closed} =
               close_recovery_during_query(
                 ctx,
                 fn query ->
                   String.starts_with?(query, "UPDATE") and
                     String.contains?(query, "camera_recording_blocks")
                 end,
                 work
               )

      assert {:ok, retained} = Ash.get(RecordingBlock, frozen.id, ctx.opts)
      assert retained.state == :uploading
      assert retained.upload_token == token
      assert retained.descriptor_sha256 == frozen.descriptor_sha256
      assert {:error, :nvr_recovery_closed} = work.()
      File.write!(ctx.recovery.path, ctx.recovery.ready)

      case operation do
        :acquire ->
          assert retained.upload_epoch == before.upload_epoch + 1
          assert %DateTime{} = retained.upload_expires_at
          assert {:error, :upload_already_owned} = work.()
          assert {:error, :upload_already_owned} = upload(ctx)

        :renew ->
          assert retained.upload_epoch == before.upload_epoch
          assert DateTime.after?(retained.upload_expires_at, before.upload_expires_at)
          assert {:ok, renewed} = work.()
          assert renewed.upload_token == token
          assert renewed.upload_epoch == before.upload_epoch
      end
    end
  end

  test "independent upload claimants admit one winner and stale generations cannot publish",
       ctx do
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    parent = self()

    tasks =
      for _ <- 1..8 do
        Task.async(fn ->
          send(parent, :ready)
          receive do: (:go -> upload(ctx))
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    results = Enum.map(tasks, &Task.await(&1, 10_000))
    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, :upload_already_owned})) == 7
    assert {:ok, renewed} = RecordingBlocks.renew_upload(winner, 30_000, ctx.opts)
    assert renewed.upload_token == winner.upload_token
    assert {:ok, :released} = RecordingBlocks.release_upload(renewed, ctx.opts)
    assert {:ok, current} = upload(ctx)
    assert current.upload_epoch == winner.upload_epoch + 1
    assert {:error, :upload_lease_lost} = publish(ctx, winner)
    assert {:error, :upload_lease_lost} = RecordingBlocks.renew_upload(winner, 30_000, ctx.opts)
    assert {:error, :upload_lease_lost} = RecordingBlocks.release_upload(winner, ctx.opts)
    assert {:ok, %{display_name: nil}} = Source.get_by_id(ctx.source.id, ctx.opts)
    assert {:ok, %{display_name: "upload fenced"}} = publish(ctx, current)
  end

  test "upload expiry rolls back a resource renewal and an executed write after recorder release",
       ctx do
    binding = register_binding(ctx)
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)
    assert {:ok, lease} = upload(ctx, 2_000)

    assert {:error, :upload_lease_lost} =
             RecordingBlocks.with_current_upload(
               lease,
               fn block ->
                 assert {:error, :ambient_transaction} =
                          RecordingBlocks.renew_upload(lease, 30_000, ctx.opts)

                 assert {:ok, _renewed} =
                          block
                          |> Ash.Changeset.for_update(:renew_upload, %{
                            upload_expires_at:
                              DateTime.add(block.database_now, 30_000, :millisecond)
                          })
                          |> Ash.update(ctx.opts)

                 assert {:ok, _bound} = bind(ctx, lease, binding)

                 {:ok, _} =
                   Source.update_source(ctx.source, %{display_name: "must rollback"}, ctx.opts)

                 send(self(), :upload_write_executed)
                 Process.sleep(2_100)
                 :ok
               end,
               ctx.opts
             )

    assert_receive :upload_write_executed
    assert {:ok, %{display_name: nil}} = Source.get_by_id(ctx.source.id, ctx.opts)
    assert {:ok, next} = upload(ctx)
    assert next.upload_epoch == lease.upload_epoch + 1
    assert next.descriptor_sha256 == lease.descriptor_sha256
    assert next.archive_binding_id == nil
  end

  test "a retained operation deadline rolls back an executed write despite a renewed lease",
       ctx do
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    assert {:ok, lease} = upload(ctx)
    deadline = DateTime.add(lease.database_now, 2_000, :millisecond)
    assert {:ok, _} = RecordingBlocks.renew_upload(lease, 30_000, ctx.opts)

    assert {:error, :upload_dispatch_expired} =
             RecordingBlocks.with_current_upload(
               lease,
               fn _block ->
                 assert {:ok, _} =
                          Source.update_source(
                            ctx.source,
                            %{display_name: "capped write"},
                            ctx.opts
                          )

                 send(self(), :capped_write_executed)
                 Process.sleep(2_100)
                 :ok
               end,
               deadline,
               ctx.opts
             )

    assert_receive :capped_write_executed
    assert {:ok, %{display_name: nil}} = Source.get_by_id(ctx.source.id, ctx.opts)

    assert {:error, :upload_dispatch_expired} =
             RecordingBlocks.with_current_upload(
               lease,
               fn _ -> flunk("expired callback ran") end,
               deadline,
               ctx.opts
             )

    assert {:error, :invalid_upload_deadline} =
             RecordingBlocks.with_current_upload(
               lease,
               fn _ -> flunk("invalid callback ran") end,
               nil,
               ctx.opts
             )

    assert :ok = RecordingBlocks.with_current_upload(lease, fn _ -> :ok end, ctx.opts)
  end

  test "destination registration retains exact unqualified generations and rejects substitution",
       ctx do
    input = Fixtures.archive_destination(Ecto.UUID.generate())
    binding = register_binding(ctx, input)
    assert {:ok, retry} = ArchiveBinding.register(input, ctx.opts)
    assert retry.id == binding.id and retry.capability_state == :unqualified

    assert {:error, _} =
             ArchiveBinding.register(Map.put(input, "bucket", "example-substitution"), ctx.opts)

    assert {:ok, retained} = Ash.get(ArchiveBinding, binding.id, ctx.opts)

    assert retained.bucket == "example-recordings" and
             retained.destination_sha256 == binding.destination_sha256

    next = register_binding(ctx, Map.put(input, "generation", 2))
    assert next.id != binding.id and next.destination_sha256 != binding.destination_sha256
    assert {:error, _} = ArchiveBinding.register(input, actor: %{role: :viewer})
  end

  test "binding requires exact authority and cannot replace the retained destination", ctx do
    first = register_binding(ctx)
    second = register_binding(ctx)
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    assert {:ok, lease} = upload(ctx)

    assert {:error, :archive_binding_mismatch} =
             RecordingBlocks.bind_archive(lease, first.id, digest("wrong destination"), ctx.opts)

    assert {:error, :upload_lease_lost} =
             bind(ctx, %{lease | descriptor_sha256: digest("wrong descriptor")}, first)

    assert {:ok, bound} = bind(ctx, lease, first)
    assert bound.archive_binding_id == first.id and bound.storage_id == lease.storage_id
    assert bound.descriptor_sha256 == lease.descriptor_sha256 and bound.state == :uploading
    assert {:ok, retry} = bind(ctx, lease, first)
    assert retry.archive_binding_id == first.id
    assert {:error, :archive_binding_conflict} = bind(ctx, lease, second)

    assert {:error, _} =
             lease
             |> Ash.Changeset.for_update(:bind_archive, %{archive_binding_id: second.id})
             |> Ash.update(ctx.opts)

    assert {:ok, retained} = Ash.get(RecordingBlock, lease.id, ctx.opts)
    assert retained.archive_binding_id == first.id

    assert {:error,
            %Postgrex.Error{
              postgres: %{
                code: :restrict_violation,
                pg_code: "23001",
                constraint: "camera_recording_blocks_archive_binding_id_fkey"
              }
            }} =
             Repo.query("DELETE FROM platform.camera_archive_bindings WHERE id = $1", [
               Ecto.UUID.dump!(first.id)
             ])

    assert {:ok, :released} = RecordingBlocks.release_upload(lease, ctx.opts)
    assert {:ok, replacement} = upload(ctx)
    assert replacement.archive_binding_id == first.id
    assert {:error, :upload_lease_lost} = bind(ctx, lease, first)
    assert {:error, :archive_binding_conflict} = bind(ctx, replacement, second)
  end

  test "competing destinations serialize under one current upload handle", ctx do
    bindings = [register_binding(ctx), register_binding(ctx)]
    assert {:ok, _} = freeze(ctx, Fixtures.recording_descriptor(ctx.block))
    assert {:ok, lease} = upload(ctx)
    parent = self()

    tasks =
      for binding <- bindings do
        Task.async(fn ->
          send(parent, :ready)
          receive do: (:go -> bind(ctx, lease, binding))
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    results = Enum.map(tasks, &Task.await(&1, 10_000))
    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert [{:error, :archive_binding_conflict}] = Enum.filter(results, &match?({:error, _}, &1))
    assert {:ok, persisted} = Ash.get(RecordingBlock, lease.id, ctx.opts)
    assert persisted.archive_binding_id == winner.archive_binding_id
    assert persisted.descriptor_sha256 == lease.descriptor_sha256
  end

  test "recording publication retries the frozen event until acknowledged",
       ctx do
    attrs = %{
      first_unit_pts: 90_000,
      first_unit_received_at: ~U[2026-11-16 14:00:00.123456Z],
      run_id: "run-synth-01",
      anchor_id: "anchor-synth-01",
      reanchored: true,
      contiguous_with_previous: false
    }

    catalog = fn ->
      RecordingBlocks.freeze_and_catalog(
        ctx.owner,
        ctx.claim,
        ctx.block,
        Fixtures.recording_descriptor(ctx.block),
        attrs,
        ctx.opts
      )
    end

    %{rows: [[previous]]} =
      Repo.query!("SELECT enabled FROM platform.camera_recording_event_settings")

    block_id = ctx.block.id

    on_exit(fn ->
      Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = $1", [previous])

      Repo.query!(
        "DELETE FROM platform.camera_recording_event_outbox WHERE payload->>'block_id' = $1",
        [block_id]
      )
    end)

    Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = true")
    assert {:ok, entry} = catalog.()
    assert {:ok, _} = catalog.()

    fetch = fn ->
      Repo.query!(
        "SELECT id, payload::text FROM platform.camera_recording_event_outbox WHERE payload->>'block_id' = $1",
        [block_id]
      ).rows
    end

    assert [[_, _]] = fetch.()

    reject = fn "camera.recording.blocks.v1", body, opts ->
      send(self(), {:published, body, opts[:headers]})
      {:ok, %{body: ~s({"stream":"OTHER","seq":1})}}
    end

    assert {:error, :unexpected_stream} =
             RecordingEventRelay.deliver(fetch.(), request: reject)

    assert_received {:published, body,
                     [
                       {"Nats-Msg-Id", "camera_recording_event_outbox:" <> _},
                       {"Nats-Expected-Stream", "CAMERA_RECORDING_EVENTS"}
                     ] = headers}

    event = Jason.decode!(body)
    assert event["event_type"] == "block.cataloged"
    assert event["block_id"] == ctx.block.id
    assert event["descriptor_sha256"] == entry.descriptor_sha256
    assert event["clock_epoch"] == "invented-clock"
    refute Map.has_key?(event, "block_key")
    refute Map.has_key?(event, "descriptor")

    accept = fn "camera.recording.blocks.v1", ^body, opts ->
      assert opts[:headers] == headers
      {:ok, %{body: ~s({"stream":"CAMERA_RECORDING_EVENTS","seq":1,"duplicate":true})}}
    end

    assert {:ok, 1} = RecordingEventRelay.deliver(fetch.(), request: accept)
    assert [] = fetch.()
  end

  test "the run_id backfill repairs a reconciler adoption and announces it again exactly once",
       ctx do
    %{rows: [[previous]]} =
      Repo.query!("SELECT enabled FROM platform.camera_recording_event_settings")

    block_id = ctx.block.id

    on_exit(fn ->
      Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = $1", [previous])

      Repo.query!(
        "DELETE FROM platform.camera_recording_event_outbox WHERE payload->>'block_id' = $1",
        [block_id]
      )
    end)

    Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = true")
    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    assert {:ok, entry} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               Fixtures.recording_descriptor(ctx.block),
               %{policy_storage: :local_only},
               ctx.opts
             )

    events = fn ->
      Repo.query!(
        "SELECT payload FROM platform.camera_recording_event_outbox WHERE payload->>'block_id' = $1 ORDER BY id",
        [block_id]
      ).rows
    end

    # The catalog trigger's own event for this entry is the expected payload.
    assert [[cataloged]] = events.()
    assert cataloged["run_id"] == @clock["clock_epoch"]

    # Recreate what the reconciler wrote before the fix: no run, and its event
    # already relayed out of the outbox.
    Repo.query!("UPDATE platform.camera_recording_catalog SET run_id = NULL WHERE id = $1", [
      Ecto.UUID.dump!(entry.id)
    ])

    Repo.query!(
      "DELETE FROM platform.camera_recording_event_outbox WHERE payload->>'block_id' = $1",
      [block_id]
    )

    # A batch of one makes the run take a second, empty batch before it stops.
    assert :ok = BackfillRecordingCatalogRunIds.repair(Repo, 1)

    {:ok, repaired} = Ash.get(RecordingCatalogEntry, entry.id, ctx.opts)
    assert repaired.run_id == @clock["clock_epoch"]
    assert is_nil(repaired.anchor_id)
    assert [[^cataloged]] = events.()

    # Running it again repairs nothing and announces nothing twice.
    assert :ok = BackfillRecordingCatalogRunIds.repair(Repo, 1)
    assert [[^cataloged]] = events.()
  end

  test "replay re-queues the events the catalog trigger emitted, marked as replays, and leaves the catalog unchanged",
       ctx do
    capture_recording_events(ctx)
    binding = register_binding(ctx)
    archived_at = DateTime.truncate(DateTime.utc_now(), :microsecond)
    entries = for index <- 0..1, do: archived_entry(ctx, binding, archived_at, index)

    # The trigger's own events are the oracle: a block.cataloged and a
    # block.archive_verified for each entry. Then the relay has delivered them.
    originals = queued_events(ctx)
    assert length(originals) == 4
    clear_queued_events(ctx)
    catalog = catalog_rows(entries)

    refute Enum.any?(originals, &Map.has_key?(&1, "replay_request_id"))
    sealed = Enum.map(entries, & &1.sealed_at)

    windows = [
      {"block.cataloged", Enum.min(sealed, DateTime), Enum.max(sealed, DateTime)},
      {"block.archive_verified", archived_at, archived_at}
    ]

    # Each run queues the same events again under its own request id, kept
    # exactly as sent; consumers deduplicate them.
    replays =
      for case_of <- [&String.downcase/1, &String.upcase/1],
          {event_type, first, last} <- windows do
        id = case_of.(Ecto.UUID.generate())
        request = window(event_type, first, last, %{"request_id" => id})

        assert %{"request_id" => ^id, "queued" => 2, "next_cursor" => nil} =
                 RecordingEventReplay.replay(request)

        for %{"event_type" => ^event_type} = original <- originals,
            do: Map.merge(original, %{"replay" => true, "replay_request_id" => id})
      end

    assert Enum.sort(queued_events(ctx)) == Enum.sort(List.flatten(replays))
    assert catalog_rows(entries) == catalog
  end

  test "replay rebuilds the verification of a deleted or lost archive copy from its receipt",
       ctx do
    capture_recording_events(ctx)
    binding = register_binding(ctx)
    verified_at = ~U[2026-11-18 04:00:00.123000Z]

    later_states = [
      deleted:
        "archive_state = 'deleted', archive_deleted_reason = 'object_retention', " <>
          "archive_state_at = '2026-12-01 00:00:00'",
      missing: "archive_state = 'missing', archive_state_at = '2026-12-01 00:00:00'"
    ]

    for {{state, assignments}, offset} <- Enum.with_index(later_states) do
      archived_at =
        DateTime.utc_now() |> DateTime.shift(second: offset) |> DateTime.truncate(:microsecond)

      [kept, unreceipted] =
        for index <- [2 * offset, 2 * offset + 1],
            do: archived_entry(ctx, binding, archived_at, index)

      receipt(ctx, binding, kept, verified_at, 700)

      %{rows: [[digest]]} =
        Repo.query!(
          "SELECT receipt_sha256 FROM platform.camera_nvr_archive_receipts r JOIN platform.camera_recording_catalog c ON c.nvr_archive_receipt_id = r.id WHERE c.id = $1",
          [Ecto.UUID.dump!(kept.id)]
        )

      for entry <- [kept, unreceipted], do: change_row(entry, assignments)

      clear_queued_events(ctx)
      sealed = Enum.map([kept, unreceipted], & &1.sealed_at)

      assert %{"queued" => 2} =
               RecordingEventReplay.replay(
                 window("block.cataloged", Enum.min(sealed, DateTime), Enum.max(sealed, DateTime))
               )

      cataloged =
        Map.new(
          queued_events(ctx),
          &{&1["catalog_entry_id"], Map.drop(&1, ["event_type", "replay_request_id"])}
        )

      clear_queued_events(ctx)
      request_id = Ecto.UUID.generate()

      # Without a receipt the verification cannot be rebuilt.
      assert %{"queued" => 1, "next_cursor" => nil} =
               RecordingEventReplay.replay(
                 window("block.archive_verified", archived_at, archived_at, %{
                   "request_id" => request_id
                 })
               ),
             "#{state}"

      # The later transition is not when the copy was verified; the receipt is.
      assert [event] = queued_events(ctx)

      assert event ==
               Map.merge(cataloged[kept.id], %{
                 "event_type" => "block.archive_verified",
                 "replay_request_id" => request_id,
                 "receipt_sha256" => digest,
                 "sealed_at" => cataloged[kept.id]["occurred_at"],
                 "occurred_at" => "2026-11-18T04:00:00.123000Z",
                 "verified_at" => "2026-11-18T04:00:00.123000Z"
               }),
             "#{state}"

      clear_queued_events(ctx)
    end
  end

  test "replay pages by cursor and skips quarantined entries, disabled capture and a full outbox",
       ctx do
    capture_recording_events(ctx)
    binding = register_binding(ctx)
    archived_at = DateTime.truncate(DateTime.utc_now(), :microsecond)

    [first, quarantined, last] =
      for index <- 0..2, do: archived_entry(ctx, binding, archived_at, index)

    change_row(
      quarantined,
      "local_state = 'quarantined', quarantine_reason = 'unattributable', " <>
        "quarantine_receipt = '{}'::jsonb, quarantined_bytes = 7, archive_state = 'failed_terminal'"
    )

    clear_queued_events(ctx)
    request = window("block.cataloged", first.sealed_at, last.sealed_at, %{"limit" => 1})

    assert %{"queued" => 1, "next_cursor" => cursor} = RecordingEventReplay.replay(request)
    assert [%{"catalog_entry_id" => first_id}] = queued_events(ctx)
    assert first_id == first.id

    # A cursor belongs to its window.
    assert %{"error" => "invalid_cursor"} =
             request
             |> Jason.decode!()
             |> Map.merge(%{"cursor" => cursor, "from" => DateTime.to_iso8601(last.sealed_at)})
             |> Jason.encode!()
             |> RecordingEventReplay.replay()

    continue = fn cursor ->
      request |> Jason.decode!() |> Map.put("cursor", cursor) |> Jason.encode!()
    end

    assert %{"queued" => 1, "next_cursor" => cursor} =
             RecordingEventReplay.replay(continue.(cursor))

    assert %{"queued" => 0, "next_cursor" => nil} = RecordingEventReplay.replay(continue.(cursor))
    assert Enum.map(queued_events(ctx), & &1["catalog_entry_id"]) == [first.id, last.id]

    Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = false")

    assert %{"error" => "recording_events_disabled"} =
             RecordingEventReplay.replay(
               window("block.cataloged", first.sealed_at, last.sealed_at)
             )

    Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = true")

    Repo.query!(
      """
      INSERT INTO platform.camera_recording_event_outbox(payload)
      SELECT jsonb_build_object('camera_source_id', $1::text, 'filler', n)
      FROM generate_series(1, 500) AS n
      """,
      [ctx.source.id]
    )

    assert %{"error" => "busy"} = RecordingEventReplay.replay(request)
    assert length(queued_events(ctx)) == 502
  end

  test "pausing capture while a replay page is being queued waits for the page instead of emptying it",
       ctx do
    capture_recording_events(ctx)
    binding = register_binding(ctx)
    archived_at = DateTime.truncate(DateTime.utc_now(), :microsecond)
    [first, last] = for index <- 0..1, do: archived_entry(ctx, binding, archived_at, index)
    clear_queued_events(ctx)

    handler = {__MODULE__, make_ref()}
    parent = self()
    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, _config ->
          if self() == parent and metadata.query =~ "camera_recording_event_settings AS s" do
            spawn(fn ->
              Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = false")
              send(parent, :capture_paused)
            end)

            receive do
              :capture_paused -> send(parent, :capture_paused)
            after
              1_000 -> :ok
            end
          end
        end,
        nil
      )

    reply =
      RecordingEventReplay.replay(window("block.cataloged", first.sealed_at, last.sealed_at))

    :ok = :telemetry.detach(handler)

    assert %{"queued" => 2, "next_cursor" => nil} = reply

    assert Enum.sort(Enum.map(queued_events(ctx), & &1["catalog_entry_id"])) ==
             Enum.sort([first.id, last.id])

    assert_receive :capture_paused, 5_000

    assert %{"error" => "recording_events_disabled"} =
             RecordingEventReplay.replay(
               window("block.cataloged", first.sealed_at, last.sealed_at)
             )
  end

  test "freeze_and_catalog seals and catalogs in one transaction, retries idempotently, refuses conflicts and missing Core authority, and quarantines unattributable blocks",
       ctx do
    descriptor = Fixtures.recording_descriptor(ctx.block)
    received_at = ~U[2026-11-16 14:00:00.123456Z]

    catalog_attrs = %{
      first_unit_pts: 90_000,
      first_unit_received_at: received_at,
      run_id: "run-synth-01",
      anchor_id: "anchor-synth-01",
      reanchored: true,
      contiguous_with_previous: false
    }

    # Received basis rejects non-nil uncertainty (uncertainty is unmeasured NULL, never 0).
    assert {:error, :invalid_catalog_attributes} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               ctx.block,
               descriptor,
               Map.put(catalog_attrs, :time_uncertainty_us, 0),
               ctx.opts
             )

    assert {:ok, %RecordingCatalogEntry{} = entry} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               ctx.block,
               descriptor,
               catalog_attrs,
               ctx.opts
             )

    assert {:ok, sealed_block} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert sealed_block.state == :sealed
    assert entry.recording_block_id == sealed_block.id
    assert entry.camera_source_id == ctx.source.id
    assert entry.stream_profile_id == ctx.profile.id
    assert entry.storage_id == ctx.block.storage_id
    assert entry.block_key == ctx.block.block_key
    assert entry.clock_epoch == "invented-clock"
    assert entry.run_id == "run-synth-01"
    assert entry.anchor_id == "anchor-synth-01"
    assert entry.reanchored == true
    assert entry.time_basis == :received
    assert is_nil(entry.time_uncertainty_us)
    assert entry.timeline_start_us == DateTime.to_unix(received_at, :microsecond)
    assert entry.timeline_end_us == entry.timeline_start_us + 1_000_000
    assert entry.media_start_ns == 0
    assert entry.media_end_ns == 1_000_000_000
    assert entry.fragment_count == 1
    assert entry.media_bytes == 3
    assert entry.descriptor_sha256 == sealed_block.descriptor_sha256
    assert entry.local_state == :present
    assert entry.archive_state == :not_required
    assert RecordingCatalogEntry.playable?(entry) == true

    # Exact retry (including second-precision DateTime) returns existing entry idempotently.
    assert {:ok, retry} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               ctx.block,
               descriptor,
               catalog_attrs,
               ctx.opts
             )

    assert retry.id == entry.id
    assert retry.inserted_at == entry.inserted_at

    # Conflicting descriptor or conflicting catalog attributes are refused without altering state.
    assert {:error, :recording_descriptor_conflict} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               ctx.block,
               put_in(descriptor["media"]["sha256"], digest("tampered")),
               catalog_attrs,
               ctx.opts
             )

    assert {:error, :recording_descriptor_conflict} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               ctx.block,
               descriptor,
               Map.put(catalog_attrs, :reanchored, false),
               ctx.opts
             )

    # Reserve a second block, release the recorder claim, and prove missing Core authority
    # cannot freeze or catalog it.
    assert {:ok, unfrozen} =
             RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    assert {:error, :recorder_claim_lost} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               unfrozen,
               Fixtures.recording_descriptor(unfrozen),
               catalog_attrs,
               ctx.opts
             )

    assert {:ok, replacement} =
             RecorderOwnership.acquire(
               ctx.owner,
               Ecto.UUID.generate(),
               ctx.relay.media_ingest_id,
               Ecto.UUID.generate(),
               30_000,
               ctx.opts
             )

    assert {:error, :recording_block_mismatch} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               replacement,
               unfrozen,
               Fixtures.recording_descriptor(unfrozen),
               catalog_attrs,
               ctx.opts
             )

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.camera_recording_catalog WHERE block_key = $1",
               [unfrozen.block_key]
             )

    # A block on disk with no Core authority cannot be inserted as local_state = 'present',
    # and can only be cataloged as a never-frozen quarantined entry (never playable).
    unattributed_storage = Ecto.UUID.generate()
    unattributed_key = digest("unattributed-on-disk-block")

    assert {:error,
            %Postgrex.Error{
              postgres: %{constraint: "camera_recording_catalog_sealed_or_quarantined"}
            }} =
             Repo.query(
               """
               INSERT INTO platform.camera_recording_catalog (
                 id, storage_id, block_key, local_state, local_state_at,
                 archive_state, archive_state_at, archive_attempts,
                 reanchored, contiguous_with_previous, inserted_at, updated_at
               ) VALUES (
                 $1, $2, $3, 'present', now(),
                 'not_required', now(), 0,
                 false, false, now(), now()
               )
               """,
               [
                 Ecto.UUID.dump!(Ecto.UUID.generate()),
                 Ecto.UUID.dump!(unattributed_storage),
                 unattributed_key
               ]
             )

    q_receipt = %{
      "partition_path" => ".quarantine/#{unattributed_key}",
      "placed_at_ms" => 1_763_200_500_000,
      "files" => [%{"name" => "media.m4s", "length" => 4096, "sha256" => digest("q-media")}]
    }

    assert {:ok, quarantined} =
             RecordingCatalogEntry.register_quarantined(
               %{
                 storage_id: unattributed_storage,
                 block_key: unattributed_key,
                 quarantine_reason: :unattributable,
                 quarantine_receipt: q_receipt,
                 quarantined_bytes: 4096
               },
               ctx.opts
             )

    q_id_bin = Ecto.UUID.dump!(quarantined.id)

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.camera_recording_catalog WHERE id = $1", [q_id_bin])

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_recording_catalog WHERE id = $1",
                 [q_id_bin]
               )
    end)

    assert quarantined.local_state == :quarantined
    assert is_nil(quarantined.recording_block_id)
    assert quarantined.quarantine_reason == :unattributable
    assert quarantined.quarantined_bytes == 4096
    assert RecordingCatalogEntry.playable?(quarantined) == false

    # Identical quarantined retry returns retained row; conflicting reason is refused.
    assert {:ok, q_retry} =
             RecordingCatalogEntry.register_quarantined(
               %{
                 storage_id: unattributed_storage,
                 block_key: unattributed_key,
                 quarantine_reason: :unattributable,
                 quarantine_receipt: q_receipt,
                 quarantined_bytes: 4096
               },
               ctx.opts
             )

    assert q_retry.id == quarantined.id

    assert {:error, _} =
             RecordingCatalogEntry.register_quarantined(
               %{
                 storage_id: unattributed_storage,
                 block_key: unattributed_key,
                 quarantine_reason: :unrecoverable_journal,
                 quarantine_receipt: q_receipt,
                 quarantined_bytes: 4096
               },
               ctx.opts
             )

    # Helper for_blocks/2 authorizes settings.recording.view and devices.cameras.recordings.view.
    assert {:error, %Forbidden{}} =
             RecordingCatalogEntry.for_blocks([sealed_block],
               actor: %{id: "no-perm", role: :viewer, permissions: MapSet.new()}
             )

    for perm <- ["settings.recording.view", "devices.cameras.recordings.view"] do
      permitted = cache_actor!(%{id: "u-#{perm}", role: :viewer, permissions: MapSet.new([perm])})

      assert {:ok, by_pair} =
               RecordingCatalogEntry.for_blocks([sealed_block, unfrozen], actor: permitted)

      assert Map.keys(by_pair) == [{to_string(sealed_block.storage_id), sealed_block.block_key}]
      assert by_pair[{to_string(sealed_block.storage_id), sealed_block.block_key}].id == entry.id
    end
  end

  test "acquire_upload refuses NVR LocalStorageBinding blocks, terminal-state trigger refuses revival, and RecordingGap enforces single end_us close",
       ctx do
    # 1. B.4: Register an NVR LocalStorageBinding and prove acquire_upload refuses blocks on it.
    nvr_storage_id = Ecto.UUID.generate()

    provisioner =
      :nvr_guard_provisioner
      |> SystemActor.system()
      |> Map.merge(%{nvr_storage_purpose: :provision, nvr_storage_id: nvr_storage_id})

    {:ok, local_binding} =
      LocalStorageBinding.register(
        %{
          "schema_version" => 1,
          "storage_id" => nvr_storage_id,
          "generation" => 1,
          "provider_resource_ref" => "invented-nvr-volume-guard",
          "profile_sha256" => String.duplicate("a", 64)
        },
        actor: provisioner
      )

    lb_id_bin = Ecto.UUID.dump!(local_binding.id)

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.camera_local_storage_bindings WHERE id = $1", [lb_id_bin])

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_local_storage_bindings WHERE id = $1",
                 [lb_id_bin]
               )
    end)

    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    assert {:ok, nvr_claim} =
             RecorderOwnership.acquire(
               ctx.owner,
               Ecto.UUID.generate(),
               ctx.relay.media_ingest_id,
               nvr_storage_id,
               30_000,
               ctx.opts
             )

    assert {:ok, nvr_block} =
             RecorderOwnership.reserve_block(ctx.owner, nvr_claim, @clock, ctx.opts)

    # Even when frozen with plain freeze/5 (before cataloging), LocalStorageBinding blocks are refused.
    nvr_descriptor = Fixtures.recording_descriptor(nvr_block)

    assert {:ok, frozen_nvr} =
             RecordingBlocks.freeze(ctx.owner, nvr_claim, nvr_block, nvr_descriptor, ctx.opts)

    assert {:error, :nvr_local_storage_block} =
             RecordingBlocks.acquire_upload(frozen_nvr.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    # Catalog the block via freeze_and_catalog/6 on the already-frozen NVR block.
    received_at = ~U[2026-11-16 14:10:00.000000Z]

    assert {:ok, catalog_entry} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               nvr_claim,
               nvr_block,
               nvr_descriptor,
               %{first_unit_pts: 0, first_unit_received_at: received_at},
               ctx.opts
             )

    assert {:error, :nvr_local_storage_block} =
             RecordingBlocks.acquire_upload(frozen_nvr.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    # 2. B.1 / C6: PostgreSQL BEFORE UPDATE trigger refuses revival out of reclaimed and deleted.
    now = DateTime.utc_now()

    assert {:ok, reclaimed} =
             catalog_entry
             |> Ash.Changeset.for_update(:transition_local_state, %{
               local_state: :reclaimed,
               local_state_at: now
             })
             |> Ash.update(ctx.opts)

    assert reclaimed.local_state == :reclaimed

    # Ash update out of reclaimed is refused by trigger.
    assert {:error, _} =
             reclaimed
             |> Ash.Changeset.for_update(:transition_local_state, %{
               local_state: :present,
               local_state_at: DateTime.shift(now, second: 1)
             })
             |> Ash.update(ctx.opts)

    # Raw SQL update out of reclaimed is refused by trigger with camera_recording_catalog_local_state_terminal.
    entry_id_bin = Ecto.UUID.dump!(reclaimed.id)

    for target_state <- ["present", "missing", "reclaiming", "quarantined"] do
      assert {:error,
              %Postgrex.Error{
                postgres: %{constraint: "camera_recording_catalog_local_state_terminal"}
              }} =
               Repo.query(
                 "UPDATE platform.camera_recording_catalog SET local_state = $1 WHERE id = $2",
                 [target_state, entry_id_bin]
               )
    end

    # Transitioning archive_state to deleted while local_state stays reclaimed IS allowed.
    assert {:ok, both_terminal} =
             reclaimed
             |> Ash.Changeset.for_update(:transition_archive_state, %{
               archive_state: :deleted,
               archive_state_at: DateTime.shift(now, second: 2),
               archive_deleted_reason: :object_capacity
             })
             |> Ash.update(ctx.opts)

    assert both_terminal.local_state == :reclaimed
    assert both_terminal.archive_state == :deleted
    assert both_terminal.archive_deleted_reason == :object_capacity

    # Ash and raw SQL updates out of deleted are refused by the terminal-state trigger.
    assert {:error, _} =
             both_terminal
             |> Ash.Changeset.for_update(:transition_archive_state, %{
               archive_state: :verified,
               archive_state_at: DateTime.shift(now, second: 3),
               archive_deleted_reason: nil
             })
             |> Ash.update(ctx.opts)

    for target_archive <- ["pending", "verified", "deleting", "missing", "not_required"] do
      assert {:error,
              %Postgrex.Error{
                postgres: %{constraint: "camera_recording_catalog_archive_state_terminal"}
              }} =
               Repo.query(
                 "UPDATE platform.camera_recording_catalog SET archive_state = $1, archive_deleted_reason = NULL WHERE id = $2",
                 [target_archive, entry_id_bin]
               )
    end

    # Idempotent freeze_and_catalog retry on a terminal entry returns it without reviving either copy!
    assert {:ok, terminal_retry} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               nvr_claim,
               nvr_block,
               nvr_descriptor,
               %{first_unit_pts: 0, first_unit_received_at: received_at},
               ctx.opts
             )

    assert terminal_retry.id == both_terminal.id
    assert terminal_retry.local_state == :reclaimed
    assert terminal_retry.archive_state == :deleted

    # 3. B.2: RecordingGap append-only create + single close of end_us >= start_us, no destroy.
    gap_actions =
      RecordingGap
      |> Ash.Resource.Info.actions()
      |> Enum.map(& &1.type)
      |> Enum.uniq()
      |> Enum.sort()

    assert gap_actions == [:create, :read, :update]

    start_us = 1_763_300_000_000_000

    assert {:ok, open_gap} =
             RecordingGap.record(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 storage_id: nvr_storage_id,
                 run_id: "run-gap-01",
                 clock_epoch: "invented-clock",
                 start_us: start_us,
                 time_basis: :received,
                 reason: :nvr_refused,
                 detail_class: "nvr_inventory_limit"
               },
               ctx.opts
             )

    assert is_nil(open_gap.end_us)

    # Closing with end_us < start_us is refused.
    assert {:error, _} = RecordingGap.close(open_gap, start_us - 1, ctx.opts)

    # Mutating an immutable field on an open gap via SQL is refused by trigger.
    gap_id_bin = Ecto.UUID.dump!(open_gap.id)

    assert {:error,
            %Postgrex.Error{postgres: %{constraint: "camera_recording_gaps_immutable_fields"}}} =
             Repo.query(
               "UPDATE platform.camera_recording_gaps SET end_us = $1, reason = 'block_absent' WHERE id = $2",
               [start_us + 5_000_000, gap_id_bin]
             )

    # Closing end_us once succeeds.
    assert {:ok, closed_gap} = RecordingGap.close(open_gap, start_us + 5_000_000, ctx.opts)
    assert closed_gap.end_us == start_us + 5_000_000

    # Re-closing via Ash or raw SQL is refused.
    assert {:error, _} = RecordingGap.close(closed_gap, start_us + 9_000_000, ctx.opts)

    assert {:error,
            %Postgrex.Error{postgres: %{constraint: "camera_recording_gaps_already_closed"}}} =
             Repo.query(
               "UPDATE platform.camera_recording_gaps SET end_us = $1 WHERE id = $2",
               [start_us + 9_000_000, gap_id_bin]
             )
  end

  test "C.2 & C.3: PD5 hold pin moves on archive verification and missing fallback, deletion-first produces unavailable_blocks, and RecordingDisposition trigger refuses UPDATE and DELETE",
       ctx do
    t0 = ~U[2026-11-16 15:00:00.000000Z]
    t0_us = DateTime.to_unix(t0, :microsecond)

    # 1. Catalog block 1 (ctx.block) as local-only (archive_state = :not_required).
    assert {:ok, entry1} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               ctx.block,
               Fixtures.recording_descriptor(ctx.block),
               %{first_unit_pts: 0, first_unit_received_at: t0, policy_storage: :local_only},
               ctx.opts
             )

    assert entry1.local_state == :present
    assert entry1.archive_state == :not_required

    # Authorization guard: actor without devices.cameras.recordings.hold is refused.
    view_only = %{
      id: "viewer-no-hold",
      role: :viewer,
      permissions: MapSet.new(["devices.view", "devices.cameras.recordings.view"])
    }

    cache_actor!(view_only)

    assert {:error, %Forbidden{}} =
             RecordingHolds.place_hold(
               %{
                 camera_source_id: ctx.source.id,
                 start_us: t0_us - 1_000_000,
                 end_us: t0_us + 5_000_000,
                 kind: :investigation,
                 reason: "synthetic unauthorized hold attempt"
               },
               actor: view_only
             )

    hold_actor = %{
      id: "investigator-01",
      role: :admin,
      permissions:
        MapSet.new([
          "devices.view",
          "devices.cameras.recordings.view",
          "devices.cameras.recordings.hold",
          "settings.recording.operate"
        ])
    }

    cache_actor!(hold_actor)

    # Place accepted hold covering entry1: pins :local because archive_state == :not_required.
    assert {:ok, hold1} =
             RecordingHolds.place_hold(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 start_us: t0_us - 500_000,
                 end_us: t0_us + 2_000_000,
                 kind: :investigation,
                 reason: "preserve synthetic incident timeline"
               },
               actor: hold_actor
             )

    assert hold1.state == :accepted
    assert hold1.unavailable_blocks == []

    assert {:ok, summaries} =
             RecordingHolds.for_catalog_entries([entry1], actor: view_only)

    assert summaries[entry1.id].pinned_copy == :local
    assert summaries[entry1.id].hold_count == 1
    assert summaries[entry1.id].kinds == [:investigation]

    # Local deletion intent on held local-only entry MUST be refused!
    assert {:error, {:blocked_by_hold, %{pinned_copy: :local}}} =
             RecordingHolds.begin_copy_deletion_intent(
               entry1.id,
               :local,
               %{
                 reason: :local_only_overwrite,
                 effective_settings: %{"policy" => "overwrite_oldest"}
               },
               actor: hold_actor
             )

    # 2. Verify archive on entry1 -> pin moves to :archive!
    #    Now :archive deletion intent MUST be refused, while :local eviction MUST be allowed (PD5)!
    binding = register_binding(ctx)

    assert {:ok, %{entry: verified_entry, pinned_copy: :archive, holds: [moved_hold]}} =
             RecordingHolds.mark_archive_verified_and_move_pin(
               entry1.id,
               %{archive_binding_id: binding.id},
               actor: hold_actor
             )

    assert moved_hold.id == hold1.id
    assert verified_entry.archive_state == :verified

    assert {:error, {:blocked_by_hold, %{pinned_copy: :archive}}} =
             RecordingHolds.begin_copy_deletion_intent(
               entry1.id,
               :archive,
               %{reason: :object_capacity, effective_settings: %{"policy" => "reap_oldest"}},
               actor: hold_actor
             )

    # Next, simulate archive copy becoming :missing BEFORE local copy is evicted:
    # pin MUST move back to :local, return affected holds, and refuse :local deletion again!
    assert {:ok,
            %{
              entry: missing_entry,
              pinned_copy: :local,
              holds: [missing_hold],
              held_archive_missing?: true
            }} =
             RecordingHolds.mark_archive_missing_and_fallback_pin(
               entry1.id,
               %{error_class: "object_changed"},
               actor: hold_actor
             )

    assert missing_hold.id == hold1.id
    assert missing_entry.archive_state == :missing

    assert {:error, {:pinned_by_archive_state, :missing}} =
             RecordingHolds.begin_copy_deletion_intent(
               entry1.id,
               :local,
               %{reason: :budget},
               actor: hold_actor
             )

    # Re-verify archive copy -> pin moves to :archive again, and :local budget eviction SUCCEEDS!
    assert {:ok, %{entry: reverified, pinned_copy: :archive}} =
             RecordingHolds.mark_archive_verified_and_move_pin(
               entry1.id,
               %{archive_binding_id: binding.id},
               actor: hold_actor
             )

    assert reverified.archive_state == :verified

    assert {:ok, %{entry: reclaiming_entry, disposition: disp1}} =
             RecordingHolds.begin_copy_deletion_intent(
               entry1.id,
               :local,
               %{
                 reason: :budget,
                 settings_revision: "rev-1",
                 effective_settings: %{"local_high_water_percent" => 90}
               },
               actor: hold_actor
             )

    assert reclaiming_entry.local_state == :reclaiming
    assert disp1.step == :requested
    assert disp1.copy == :local
    assert disp1.reason == :budget
    assert disp1.hold_check_result["decision"] == "allowed_local_eviction_archive_pinned"

    # Append follow-up step (:executed) under the same operation_id.
    assert {:ok, disp_exec} =
             RecordingHolds.record_disposition_step(disp1, :executed, %{}, actor: hold_actor)

    assert disp_exec.operation_id == disp1.operation_id
    assert disp_exec.step == :executed

    # PostgreSQL BEFORE UPDATE OR DELETE trigger on camera_recording_dispositions refuses UPDATE and DELETE!
    disp_id_bin = Ecto.UUID.dump!(disp1.id)

    assert {:error,
            %Postgrex.Error{
              postgres: %{constraint: "camera_recording_dispositions_append_only"}
            }} =
             Repo.query(
               "UPDATE platform.camera_recording_dispositions SET reason = 'max_local_age' WHERE id = $1",
               [disp_id_bin]
             )

    assert {:error,
            %Postgrex.Error{
              postgres: %{constraint: "camera_recording_dispositions_append_only"}
            }} =
             Repo.query(
               "DELETE FROM platform.camera_recording_dispositions WHERE id = $1",
               [disp_id_bin]
             )

    # Check constraint requires catalog_entry_id IS NOT NULL for catalog-bound reasons,
    # while allowing operator_quarantine with catalog_entry_id: nil for non-catalog residue.
    assert {:error, _} =
             RecordingDisposition.record(
               %{
                 operation_id: Ecto.UUID.generate(),
                 catalog_entry_id: nil,
                 storage_id: ctx.claim.storage_id,
                 block_key: digest("non-catalog-invalid-reason"),
                 copy: :local,
                 reason: :budget,
                 step: :requested,
                 actor_id: "system"
               },
               ctx.opts
             )

    residue_op = Ecto.UUID.generate()
    on_exit(fn -> Fixtures.cleanup_dispositions_by_operation(residue_op) end)

    assert {:ok, residue_disp} =
             RecordingDisposition.record(
               %{
                 operation_id: residue_op,
                 catalog_entry_id: nil,
                 storage_id: ctx.claim.storage_id,
                 block_key: digest("non-catalog-quarantine-residue"),
                 copy: :local,
                 reason: :operator_quarantine,
                 step: :requested,
                 actor_id: "investigator-01"
               },
               ctx.opts
             )

    assert is_nil(residue_disp.catalog_entry_id)

    # 3. Deletion intent committed FIRST wins: subsequent place_hold records unavailable_blocks!
    t2 = DateTime.shift(t0, second: 30)
    t2_us = DateTime.to_unix(t2, :microsecond)

    assert {:ok, block2} =
             RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    assert {:ok, entry2} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               block2,
               Fixtures.recording_descriptor(block2),
               %{
                 first_unit_pts: 2_700_000,
                 first_unit_received_at: t2,
                 policy_storage: :local_only
               },
               ctx.opts
             )

    assert {:ok, %{entry: entry2_reclaiming}} =
             RecordingHolds.begin_copy_deletion_intent(
               entry2.id,
               :local,
               %{reason: :local_only_overwrite},
               actor: hold_actor
             )

    assert entry2_reclaiming.local_state == :reclaiming

    assert {:ok, hold_after_delete} =
             RecordingHolds.place_hold(
               %{
                 camera_source_id: ctx.source.id,
                 start_us: t2_us - 100_000,
                 end_us: t2_us + 2_000_000,
                 kind: :export,
                 reason: "export request after deletion started"
               },
               actor: hold_actor
             )

    assert [
             %{
               "catalog_entry_id" => unavail_id,
               "status" => "unavailable, deletion in progress"
             }
           ] = hold_after_delete.unavailable_blocks

    assert unavail_id == entry2.id

    # Hold never claims to protect a block listed in unavailable_blocks!
    assert {:ok, after_summaries} =
             RecordingHolds.for_catalog_entries([entry2_reclaiming], actor: view_only)

    assert after_summaries[entry2.id].hold_count == 0
    assert is_nil(after_summaries[entry2.id].pinned_copy)

    # Release hold1 explicitly and verify re-release is refused.
    assert {:ok, released_hold} =
             RecordingHolds.release_hold(
               hold1.id,
               %{release_reason: "investigation closed"},
               actor: hold_actor
             )

    assert released_hold.state == :released
    assert released_hold.released_by_id == "investigator-01"
    assert released_hold.release_reason == "investigation closed"

    assert {:error, :hold_already_released} =
             RecordingHolds.release_hold(hold1.id, %{}, actor: hold_actor)
  end

  test "C.2 & C.12: concurrent Task.async row-lock serialization prevents hold-pinning and deletion-intent from both succeeding on a single copy",
       ctx do
    hold_actor = %{
      id: "race-investigator",
      role: :admin,
      permissions:
        MapSet.new([
          "devices.view",
          "devices.cameras.recordings.hold",
          "settings.recording.operate"
        ])
    }

    cache_actor!(hold_actor)

    base_t = ~U[2026-11-16 15:30:00.000000Z]

    # Run 6 independent races on distinct single-copy local-only catalog entries across
    # concurrent DB connections synchronized on a start barrier.
    for round <- 1..6 do
      block =
        if round == 1 do
          ctx.block
        else
          {:ok, b} = RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)
          b
        end

      ts = DateTime.shift(base_t, second: round * 20)
      ts_us = DateTime.to_unix(ts, :microsecond)

      assert {:ok, entry} =
               RecordingBlocks.freeze_and_catalog(
                 ctx.owner,
                 ctx.claim,
                 block,
                 Fixtures.recording_descriptor(block),
                 %{
                   first_unit_pts: round * 900_000,
                   first_unit_received_at: ts,
                   policy_storage: :local_only
                 },
                 ctx.opts
               )

      parent = self()

      hold_task =
        Task.async(fn ->
          send(parent, {:hold_ready, self()})
          receive do: (:go -> :ok)

          RecordingHolds.place_hold(
            %{
              camera_source_id: ctx.source.id,
              stream_profile_id: ctx.profile.id,
              start_us: ts_us - 50_000,
              end_us: ts_us + 2_000_000,
              kind: :investigation,
              reason: "concurrent hold round #{round}"
            },
            actor: hold_actor
          )
        end)

      delete_task =
        Task.async(fn ->
          send(parent, {:delete_ready, self()})
          receive do: (:go -> :ok)

          RecordingHolds.begin_copy_deletion_intent(
            entry.id,
            :local,
            %{reason: :local_only_overwrite},
            actor: hold_actor
          )
        end)

      assert_receive {:hold_ready, hold_pid}, 5_000
      assert_receive {:delete_ready, delete_pid}, 5_000

      if rem(round, 2) == 0 do
        send(hold_pid, :go)
        send(delete_pid, :go)
      else
        send(delete_pid, :go)
        send(hold_pid, :go)
      end

      assert {:ok, %RecordingHold{} = hold} = Task.await(hold_task, 10_000)
      delete_result = Task.await(delete_task, 10_000)

      {:ok, refreshed} = Ash.get(RecordingCatalogEntry, entry.id, ctx.opts)

      case delete_result do
        {:error, {:blocked_by_hold, %{pinned_copy: :local}}} ->
          # Hold committed first -> deletion intent was refused and local copy stayed :present!
          assert hold.unavailable_blocks == []
          assert refreshed.local_state == :present

        {:ok, %{entry: %{local_state: :reclaiming}}} ->
          # Deletion intent committed first -> hold MUST record the block as unavailable!
          assert refreshed.local_state == :reclaiming

          assert [
                   %{
                     "catalog_entry_id" => unavail_id,
                     "status" => "unavailable, deletion in progress"
                   }
                 ] = hold.unavailable_blocks

          assert unavail_id == entry.id

        other ->
          flunk("unexpected concurrent deletion result: #{inspect(other)}")
      end
    end
  end

  test "R.1: freeze_historical refuses while writer claim is live, adopts once claim is released or expired, retries idempotently, and refuses conflicting descriptors",
       ctx do
    descriptor = Fixtures.recording_descriptor(ctx.block)
    received_at = ~U[2026-11-16 16:00:00.250000Z]

    # 1. While writer claim is still active & unexpired, freeze_historical MUST refuse!
    assert {:error, :writer_not_retired} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               descriptor,
               %{first_unit_pts: 45_000, first_unit_received_at: received_at},
               ctx.opts
             )

    {:ok, still_open} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert still_open.state == :open_local
    assert still_open.reconciliation_state == :unresolved
    assert is_nil(still_open.reconciled_at)

    # 2. Release claim -> writer is retired -> freeze_historical adopts and catalogs in one transaction!
    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    # Mismatched storage_id or descriptor identity is refused before freezing:
    assert {:error, :recording_block_mismatch} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               descriptor,
               Keyword.put(ctx.opts, :storage_id, Ecto.UUID.generate())
             )

    assert {:ok, %RecordingCatalogEntry{} = adopted_entry} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               descriptor,
               %{
                 first_unit_pts: 45_000,
                 first_unit_received_at: received_at,
                 policy_storage: :local_only
               },
               ctx.opts
             )

    {:ok, sealed_block} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert sealed_block.state == :sealed
    assert sealed_block.reconciliation_state == :adopted
    assert %DateTime{} = sealed_block.reconciled_at
    assert sealed_block.reconciliation_detail["source"] == "historical_freeze"
    assert adopted_entry.recording_block_id == sealed_block.id
    # The reconciler supplies no run: the block's run is its clock epoch, as on the
    # live path, but no first unit was observed to anchor at.
    assert adopted_entry.run_id == @clock["clock_epoch"]
    assert is_nil(adopted_entry.anchor_id)
    refute adopted_entry.contiguous_with_previous
    assert adopted_entry.local_state == :present
    assert adopted_entry.archive_state == :not_required
    assert RecordingCatalogEntry.playable?(adopted_entry) == true

    # Exact retry is idempotent (both with explicit attrs and default attrs):
    assert {:ok, retry_entry} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               descriptor,
               %{
                 first_unit_pts: 45_000,
                 first_unit_received_at: received_at,
                 policy_storage: :local_only
               },
               ctx.opts
             )

    assert retry_entry.id == adopted_entry.id

    assert {:ok, fallback_retry} =
             RecordingBlocks.freeze_historical(ctx.block.id, descriptor, ctx.opts)

    assert fallback_retry.id == adopted_entry.id

    # Conflicting descriptor or conflicting explicit catalog attrs are refused:
    assert {:error, :recording_descriptor_conflict} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               put_in(descriptor["media"]["sha256"], digest("tampered-historical")),
               ctx.opts
             )

    assert {:error, :recording_descriptor_conflict} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               descriptor,
               %{first_unit_pts: 999_999, first_unit_received_at: received_at},
               ctx.opts
             )

    # 3. Also prove lease-expired (not explicitly released) claim satisfies writer retirement!
    # The claim holds a long lease while the block is reserved, so the database
    # calls before reserve_block cannot outlast it; the lease then runs out by
    # moving its end before the database clock rather than by sleeping.
    {:ok, expiring_claim} =
      RecorderOwnership.acquire(
        ctx.owner,
        Ecto.UUID.generate(),
        ctx.relay.media_ingest_id,
        Ecto.UUID.generate(),
        60_000,
        ctx.opts
      )

    {:ok, expired_block} =
      RecorderOwnership.reserve_block(ctx.owner, expiring_claim, @clock, ctx.opts)

    assert {:error, :writer_not_retired} =
             RecordingBlocks.freeze_historical(
               expired_block,
               Fixtures.recording_descriptor(expired_block),
               ctx.opts
             )

    expire_recorder_lease!(expiring_claim)

    assert {:ok, expired_entry} =
             RecordingBlocks.freeze_historical(
               expired_block,
               Fixtures.recording_descriptor(expired_block),
               ctx.opts
             )

    assert expired_entry.recording_block_id == expired_block.id
  end

  test "R.1: a live claim still guards its last reserved block but no longer one it moved past",
       ctx do
    {:ok, next_block} = RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)
    assert next_block.block_sequence == ctx.block.block_sequence + 1

    # The recorder only reserves a block once it is done with the previous one.
    assert {:ok, adopted} =
             RecordingBlocks.freeze_historical(
               ctx.block,
               Fixtures.recording_descriptor(ctx.block),
               ctx.opts
             )

    assert adopted.recording_block_id == ctx.block.id

    assert {:error, :writer_not_retired} =
             RecordingBlocks.freeze_historical(
               next_block,
               Fixtures.recording_descriptor(next_block),
               ctx.opts
             )

    assert {:error, :writer_not_retired} =
             RecordingBlocks.resolve_reservation_absent(next_block, ctx.opts)
  end

  test "R.1 & R.11: concurrent Task.async live freeze_and_catalog racing freeze_historical serializes cleanly under row lock and yields exactly one catalog entry",
       ctx do
    # Release initial setup claim so each race round acquires a fresh claim on the shared owner.
    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    base_t = ~U[2026-11-16 16:30:00.000000Z]

    for round <- 1..6 do
      ttl_ms = if rem(round, 2) == 0, do: 1_500, else: 5_000

      {:ok, claim} =
        RecorderOwnership.acquire(
          ctx.owner,
          Ecto.UUID.generate(),
          ctx.relay.media_ingest_id,
          Ecto.UUID.generate(),
          ttl_ms,
          ctx.opts
        )

      {:ok, block} = RecorderOwnership.reserve_block(ctx.owner, claim, @clock, ctx.opts)
      descriptor = Fixtures.recording_descriptor(block)
      ts = DateTime.shift(base_t, second: round * 15)

      catalog_attrs = %{
        first_unit_pts: round * 90_000,
        first_unit_received_at: ts,
        policy_storage: :local_only
      }

      if ttl_ms == 1_500 do
        remaining_ms = DateTime.diff(claim.lease_expires_at, DateTime.utc_now(), :millisecond)
        if remaining_ms > 80, do: Process.sleep(remaining_ms - 60)
      end

      parent = self()

      live_task =
        Task.async(fn ->
          send(parent, {:live_ready, self()})
          receive do: (:go -> :ok)

          res =
            RecordingBlocks.freeze_and_catalog(
              ctx.owner,
              claim,
              block,
              descriptor,
              catalog_attrs,
              ctx.opts
            )

          _ = RecorderOwnership.release(ctx.owner, claim, ctx.opts)
          res
        end)

      hist_task =
        Task.async(fn ->
          send(parent, {:hist_ready, self()})
          receive do: (:go -> :ok)
          RecordingBlocks.freeze_historical(block, descriptor, catalog_attrs, ctx.opts)
        end)

      assert_receive {:live_ready, live_pid}, 5_000
      assert_receive {:hist_ready, hist_pid}, 5_000

      if rem(round, 2) == 0 do
        send(hist_pid, :go)
        send(live_pid, :go)
      else
        send(live_pid, :go)
        send(hist_pid, :go)
      end

      live_res = Task.await(live_task, 10_000)
      hist_res = Task.await(hist_task, 10_000)

      # Ensure claim is retired if short TTL had not yet elapsed when live_task finished:
      if ttl_ms == 1_500 do
        remaining_after_ms =
          DateTime.diff(claim.lease_expires_at, DateTime.utc_now(), :millisecond)

        if remaining_after_ms > -20, do: Process.sleep(max(remaining_after_ms + 80, 80))
      end

      # If both failed solely because live missed expiry by ms and hist ran 1ms before expiry,
      # the reconciler's immediate post-expiry pass adopts it cleanly:
      final_entry =
        case {live_res, hist_res} do
          {{:ok, %RecordingCatalogEntry{} = e1}, {:ok, %RecordingCatalogEntry{} = e2}} ->
            assert e1.id == e2.id
            e1

          {{:ok, %RecordingCatalogEntry{} = e1}, {:error, :writer_not_retired}} ->
            assert {:ok, e_retry} =
                     RecordingBlocks.freeze_historical(block, descriptor, catalog_attrs, ctx.opts)

            assert e_retry.id == e1.id
            e1

          {{:error, :recorder_claim_lost}, {:ok, %RecordingCatalogEntry{} = e2}} ->
            e2

          {{:error, :recorder_claim_lost}, {:error, :writer_not_retired}} ->
            assert {:ok, e_after} =
                     RecordingBlocks.freeze_historical(block, descriptor, catalog_attrs, ctx.opts)

            e_after

          other ->
            flunk("unexpected concurrent live/historical freeze outcome: #{inspect(other)}")
        end

      assert %{rows: [[1]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_recording_catalog WHERE recording_block_id = $1",
                 [Ecto.UUID.dump!(block.id)]
               )

      {:ok, persisted_block} = Ash.get(RecordingBlock, block.id, ctx.opts)
      assert persisted_block.state == :sealed
      assert persisted_block.reconciliation_state == :adopted
      assert final_entry.recording_block_id == block.id
    end
  end

  test "R.2 (PD1): adopt_rotated_block adopts valid seq + 1 continuation, advances RecorderClaim.next_block_sequence, and rejects PD1 mismatches as unattributable",
       ctx do
    pred = ctx.block
    pred_descriptor = Fixtures.recording_descriptor(pred)
    next_seq = pred.block_sequence + 1
    next_identity = Map.put(RecordingBlock.identity(pred), "block_sequence", next_seq)
    next_key = Descriptor.block_key(next_identity)

    rotated_descriptor =
      pred_descriptor
      |> Map.put("identity", next_identity)
      |> put_in(["media", "sha256"], digest("rotated-seq-1-media"))
      |> put_in([Access.key("fragments"), Access.at(0), "sha256"], digest("rotated-seq-1-media"))

    # 1. Predecessor still :open_local (not yet adopted/sealed) -> rejected as unattributable!
    assert {:error, {:unattributable_block, :predecessor_not_adopted, ev1}} =
             RecordingBlocks.adopt_rotated_block(pred, next_key, rotated_descriptor, ctx.opts)

    assert ev1["expected_sequence"] == next_seq

    # Seal + catalog predecessor under live claim, keeping claim active for a moment:
    assert {:ok, _pred_entry} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               pred,
               pred_descriptor,
               %{
                 first_unit_pts: 0,
                 first_unit_received_at: ~U[2026-11-16 17:00:00Z],
                 policy_storage: :local_only
               },
               ctx.opts
             )

    # 2. Writer claim NOT retired yet -> rejected as unattributable (:writer_not_retired)!
    assert {:error, {:unattributable_block, :writer_not_retired, _}} =
             RecordingBlocks.adopt_rotated_block(pred, next_key, rotated_descriptor, ctx.opts)

    # Retire the writer claim:
    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)
    {:ok, claim_before} = Ash.get(RecorderClaim, ctx.claim.id, ctx.opts)
    assert claim_before.next_block_sequence == 1

    # 3. Mismatched clock_epoch -> rejected as unattributable (:clock_epoch_mismatch)!
    wrong_clock_identity =
      put_in(next_identity, ["clock", "clock_epoch"], "forged-clock-epoch")

    wrong_clock_desc = Map.put(rotated_descriptor, "identity", wrong_clock_identity)

    assert {:error, {:unattributable_block, :clock_epoch_mismatch, clock_ev}} =
             RecordingBlocks.adopt_rotated_block(pred, next_key, wrong_clock_desc, ctx.opts)

    assert clock_ev["expected_clock_epoch"] == "invented-clock"
    assert clock_ev["candidate_clock_epoch"] == "forged-clock-epoch"

    # 4. Skipped sequence (seq + 2 without seq + 1) -> rejected as unattributable (:sequence_mismatch)!
    seq2_identity =
      Map.put(RecordingBlock.identity(pred), "block_sequence", pred.block_sequence + 2)

    seq2_key = Descriptor.block_key(seq2_identity)
    seq2_desc = Map.put(rotated_descriptor, "identity", seq2_identity)

    assert {:error, {:unattributable_block, :sequence_mismatch, seq_ev}} =
             RecordingBlocks.adopt_rotated_block(pred, seq2_key, seq2_desc, ctx.opts)

    assert seq_ev["expected_sequence"] == 1
    assert seq_ev["candidate_sequence"] == 2

    # 5. Mismatched candidate block_key -> rejected as unattributable (:block_key_mismatch)!
    assert {:error, {:unattributable_block, :block_key_mismatch, _}} =
             RecordingBlocks.adopt_rotated_block(
               pred,
               digest("wrong-directory-name"),
               rotated_descriptor,
               ctx.opts
             )

    # Prove NONE of the rejected PD1 candidates wrote a catalog row or continuation block!
    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.camera_recording_blocks WHERE block_key = $1",
               [next_key]
             )

    # 6. Valid PD1 continuation (seq + 1) -> adopts, advances next_block_sequence, and catalogs in 1 tx!
    assert {:ok, %RecordingCatalogEntry{} = adopted_rotated} =
             RecordingBlocks.adopt_rotated_block(
               pred,
               next_key,
               rotated_descriptor,
               Keyword.put(ctx.opts, :policy_storage, :local_only)
             )

    assert adopted_rotated.block_key == next_key
    assert adopted_rotated.storage_id == pred.storage_id
    assert adopted_rotated.run_id == @clock["clock_epoch"]
    assert adopted_rotated.local_state == :present
    assert RecordingCatalogEntry.playable?(adopted_rotated) == true

    {:ok, cont_block} = Ash.get(RecordingBlock, adopted_rotated.recording_block_id, ctx.opts)
    assert cont_block.block_sequence == next_seq
    assert cont_block.state == :sealed
    assert cont_block.reconciliation_state == :adopted
    assert cont_block.reconciliation_detail["source"] == "rotated_adoption"
    assert cont_block.reconciliation_detail["predecessor_block_id"] == pred.id

    {:ok, claim_after} = Ash.get(RecorderClaim, ctx.claim.id, ctx.opts)
    assert claim_after.next_block_sequence == next_seq + 1

    # Exact retry of adopt_rotated_block is idempotent, while conflicting descriptor is rejected:
    assert {:ok, retry_rotated} =
             RecordingBlocks.adopt_rotated_block(pred, next_key, rotated_descriptor, ctx.opts)

    assert retry_rotated.id == adopted_rotated.id

    tampered_rotated = put_in(rotated_descriptor["media"]["sha256"], digest("tampered-rot"))

    assert {:error, {:unattributable_block, :descriptor_conflict, _}} =
             RecordingBlocks.adopt_rotated_block(pred, next_key, tampered_rotated, ctx.opts)
  end

  test "R.3, R.10 & d0797c8bc8: reservation resolution excludes resolved rows, enforces R2 quarantined-gap rule, gates operator quarantine & held missing-archive dispositions, and enriches RecordingHealth",
       ctx do
    # Reserve 4 blocks under the live claim, then retire the claim:
    b_adopted = ctx.block
    {:ok, b_absent} = RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    {:ok, b_unrec_no_int} =
      RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    {:ok, b_unrec_known} = RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    {:ok, b_still_unresolved} =
      RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    # While the claim is still live, its last reserved block is refused:
    assert {:error, :writer_not_retired} =
             RecordingBlocks.resolve_reservation_absent(b_still_unresolved, %{}, ctx.opts)

    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    # Initially all 5 reserved blocks are unresolved:
    assert {:ok, initial_unresolved} =
             RecordingBlocks.list_unresolved_reservations(
               %{camera_source_id: ctx.source.id},
               ctx.opts
             )

    assert Enum.map(initial_unresolved, & &1.id) == [
             b_adopted.id,
             b_absent.id,
             b_unrec_no_int.id,
             b_unrec_known.id,
             b_still_unresolved.id
           ]

    # 1. Adopt b_adopted historically:
    t0 = ~U[2026-11-16 17:30:00.000000Z]
    t0_us = DateTime.to_unix(t0, :microsecond)
    binding = register_binding(ctx)

    assert {:ok, adopted_entry} =
             RecordingBlocks.freeze_historical(
               b_adopted,
               Fixtures.recording_descriptor(b_adopted),
               %{first_unit_pts: 0, first_unit_received_at: t0, policy_storage: :local_only},
               ctx.opts
             )

    # Assign archive_binding_id via mark_archive_verified_and_move_pin then mark :missing for d0797c8bc8 test:
    operate_only = %{
      id: "operator-no-hold",
      role: :operator,
      permissions: MapSet.new(["settings.recording.operate", "settings.recording.view"])
    }

    cache_actor!(operate_only)

    operate_and_hold = %{
      id: "operator-with-hold",
      role: :admin,
      permissions:
        MapSet.new([
          "devices.view",
          "devices.cameras.recordings.view",
          "devices.cameras.recordings.hold",
          "settings.recording.operate",
          "settings.recording.view"
        ])
    }

    cache_actor!(operate_and_hold)

    manager_only = %{
      id: "manager-no-operate",
      role: :operator,
      permissions: MapSet.new(["settings.recording.manage", "settings.recording.view"])
    }

    cache_actor!(manager_only)

    assert {:ok, %{entry: _verified}} =
             RecordingHolds.mark_archive_verified_and_move_pin(
               adopted_entry.id,
               %{archive_binding_id: binding.id},
               actor: operate_and_hold
             )

    # 2. Resolve b_absent as :block_absent -> records a :block_absent RecordingGap in the same tx!
    assert {:ok, %{block: resolved_absent, gap: %RecordingGap{} = absent_gap}} =
             RecordingBlocks.resolve_reservation_absent(
               b_absent,
               %{detail_class: "lookup_absent"},
               ctx.opts
             )

    assert resolved_absent.reconciliation_state == :block_absent
    assert absent_gap.reason == :block_absent
    assert absent_gap.detail_class == "lookup_absent"

    # Idempotent retry on already-resolved :block_absent returns existing resolved block without duplicating gap:
    assert {:ok, %{block: retry_absent, gap: nil}} =
             RecordingBlocks.resolve_reservation_absent(b_absent, %{}, ctx.opts)

    assert retry_absent.id == resolved_absent.id

    # 3. Resolve b_unrec_no_int WITHOUT known media interval -> R2 quarantined-gap rule records NO gap!
    q_receipt_1 = %{
      "partition_path" => ".quarantine/#{b_unrec_no_int.block_key}",
      "placed_at_ms" => 1_763_314_200_000,
      "files" => [%{"name" => "journal.bin", "length" => 2048, "sha256" => digest("j1")}]
    }

    assert {:ok,
            %{
              block: resolved_unrec_1,
              gap: nil,
              quarantined_entry: %RecordingCatalogEntry{} = q_unrec_1
            }} =
             RecordingBlocks.resolve_reservation_unrecoverable(
               b_unrec_no_int,
               %{
                 verification_class: "empty_block",
                 quarantine_receipt: q_receipt_1,
                 quarantined_bytes: 2048,
                 policy_storage: :local_only
               },
               ctx.opts
             )

    assert resolved_unrec_1.reconciliation_state == :unrecoverable_journal
    assert q_unrec_1.quarantine_reason == :unrecoverable_journal
    assert q_unrec_1.operator_disposition_state == :awaiting_operator

    # 4. Resolve b_unrec_known WITH known media interval -> records a :quarantined RecordingGap!
    assert {:ok, %{block: resolved_unrec_2, gap: %RecordingGap{} = q_gap}} =
             RecordingBlocks.resolve_reservation_unrecoverable(
               b_unrec_known,
               %{
                 verification_class: "corrupt_tail",
                 start_us: t0_us + 5_000_000,
                 end_us: t0_us + 7_000_000
               },
               ctx.opts
             )

    assert resolved_unrec_2.reconciliation_state == :unrecoverable_journal
    assert q_gap.reason == :quarantined
    assert q_gap.detail_class == "corrupt_tail"

    # 5. list_unresolved_reservations/2 now returns ONLY b_still_unresolved!
    assert {:ok, remaining_unresolved} =
             RecordingBlocks.list_unresolved_reservations(
               %{camera_source_id: ctx.source.id},
               ctx.opts
             )

    assert Enum.map(remaining_unresolved, & &1.id) == [b_still_unresolved.id]

    # operator_page/3 projects reconciliation_state for ?tab=cameras:
    assert {:ok, page} =
             RecordingBlocks.operator_page(ctx.source.id, [limit: 10], actor: operate_only)

    by_id = Map.new(page.results, &{&1.id, &1.reconciliation_state})
    assert by_id[b_adopted.id] == :adopted
    assert by_id[b_absent.id] == :block_absent
    assert by_id[b_unrec_no_int.id] == :unrecoverable_journal
    assert by_id[b_still_unresolved.id] == :unresolved

    # 6. Quarantine an unattributable block on disk & exercise R.10 operator export + delete intents:
    unattr_key = digest("unattributable-rogue-block-r10")

    unattr_receipt = %{
      "partition_path" => ".quarantine/#{unattr_key}",
      "placed_at_ms" => 1_763_314_300_000,
      "files" => [%{"name" => "media.m4s", "length" => 8192, "sha256" => digest("rogue")}]
    }

    assert {:ok, %{entry: unattr_entry, gap: nil}} =
             RecordingBlocks.quarantine_unattributable_block(
               %{
                 storage_id: ctx.claim.storage_id,
                 block_key: unattr_key,
                 quarantine_receipt: unattr_receipt,
                 quarantined_bytes: 8192,
                 quarantine_evidence: %{"reason" => "clock_epoch_mismatch"},
                 policy_storage: :local_only
               },
               ctx.opts
             )

    on_exit(fn -> Fixtures.cleanup_quarantined_entry(unattr_entry.id) end)

    assert unattr_entry.quarantine_reason == :unattributable
    assert unattr_entry.operator_disposition_state == :awaiting_operator
    assert unattr_entry.quarantine_evidence["reason"] == "clock_epoch_mismatch"

    # Manager without settings.recording.operate is denied:
    assert {:error, %Forbidden{}} =
             RecordingHolds.request_quarantine_export(unattr_entry.id, %{}, actor: manager_only)

    assert {:error, %Forbidden{}} =
             RecordingHolds.request_quarantine_delete(
               unattr_entry.id,
               %{confirm: true},
               actor: manager_only
             )

    # Operator records export intent -> keeps local_state == :quarantined, sets :export_requested:
    assert {:ok, %{entry: exported_entry, operation: %RecordingOperation{} = export_op}} =
             RecordingHolds.request_quarantine_export(
               unattr_entry.id,
               %{note: "exporting rogue block for forensic review"},
               actor: operate_only
             )

    assert exported_entry.local_state == :quarantined
    assert exported_entry.operator_disposition_state == :export_requested
    assert export_op.kind == :quarantine_export

    # Operator delete intent requires explicit confirmation, then transitions to :reclaiming + writes disposition:
    assert {:error, :confirmation_required} =
             RecordingHolds.request_quarantine_delete(
               unattr_entry.id,
               %{confirm: false},
               actor: operate_only
             )

    assert {:ok,
            %{
              entry: deleting_entry,
              disposition: %RecordingDisposition{} = q_disp,
              operation: %RecordingOperation{} = del_op
            }} =
             RecordingHolds.request_quarantine_delete(
               unattr_entry.id,
               %{confirm: true, note: "confirmed quarantine removal"},
               actor: operate_only
             )

    assert deleting_entry.local_state == :reclaiming
    assert deleting_entry.operator_disposition_state == :delete_requested
    assert del_op.kind == :quarantine_delete
    assert q_disp.reason == :operator_quarantine
    assert q_disp.copy == :local
    assert q_disp.step == :requested
    assert q_disp.actor_id == "operator-no-hold"

    # 7. Missing archive copy + hold authority enforcement (d0797c8bc8, A6 transitions 8 & 9):
    assert {:ok, _hold} =
             RecordingHolds.place_hold(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 start_us: t0_us - 500_000,
                 end_us: t0_us + 2_000_000,
                 kind: :investigation,
                 reason: "hold covering missing archive block"
               },
               actor: operate_and_hold
             )

    assert {:ok, %{entry: missing_entry, held_archive_missing?: true}} =
             RecordingHolds.mark_archive_missing_and_fallback_pin(
               adopted_entry.id,
               %{error_class: "object_absent"},
               actor: operate_only
             )

    assert missing_entry.archive_state == :missing

    # Live RecordingHealth.summary/1 against Postgres reports reservations, quarantine, and held missing copy:
    assert {:ok, live_health} = RecordingHealth.summary(actor: operate_only)

    assert live_health.reservations.by_storage[to_string(ctx.claim.storage_id)].block_absent_count >=
             1

    assert live_health.reservations.by_storage[to_string(ctx.claim.storage_id)].unrecoverable_journal_count >=
             2

    assert live_health.reservations.by_storage[to_string(ctx.claim.storage_id)].unresolved_count >=
             1

    held_missing_row =
      Enum.find(live_health.missing_archive_entries, &(&1.id == adopted_entry.id))

    assert held_missing_row.held? == true
    assert held_missing_row.requires_hold_permission? == true

    # Operator WITHOUT devices.cameras.recordings.hold MUST be refused when accepting loss on a held entry!
    assert {:error, %Forbidden{}} =
             RecordingHolds.accept_missing_archive_loss(
               adopted_entry.id,
               %{note: "attempt without hold permission"},
               actor: operate_only
             )

    {:ok, still_missing} = Ash.get(RecordingCatalogEntry, adopted_entry.id, ctx.opts)
    assert still_missing.archive_state == :missing

    # Operator WITH both settings.recording.operate AND devices.cameras.recordings.hold succeeds!
    assert {:ok,
            %{
              entry: accepted_loss_entry,
              disposition: %RecordingDisposition{} = loss_disp,
              operation: %RecordingOperation{} = loss_op
            }} =
             RecordingHolds.accept_missing_archive_loss(
               adopted_entry.id,
               %{note: "bucket loss accepted under investigation authority"},
               actor: operate_and_hold
             )

    assert accepted_loss_entry.archive_state == :not_required
    assert accepted_loss_entry.archive_binding_id == binding.id
    assert is_nil(accepted_loss_entry.archive_last_error_class)
    assert loss_op.kind == :archive_loss_acceptance
    assert loss_op.state == :succeeded
    assert loss_disp.reason == :archive_loss_accepted
    assert loss_disp.copy == :archive
    assert loss_disp.step == :verified_absent
    assert loss_disp.local_copy_remained == true
    assert loss_disp.hold_check_result["decision"] == "accepted_with_hold_authority"
  end

  test "Stage D & review-74: RecordingAccessAudit append-only trigger, hold/playlist audits, RecordingTimeline coverage & copy resolution, local integrity failure, and quarantined missing re-archive eligibility",
       ctx do
    t0 = ~U[2026-11-17 03:00:00.000000Z]
    t0_us = DateTime.to_unix(t0, :microsecond)

    binding_main =
      register_binding(ctx, Fixtures.archive_destination("stage-d-main-#{Ecto.UUID.generate()}"))

    binding_quar =
      register_binding(ctx, Fixtures.archive_destination("stage-d-quar-#{Ecto.UUID.generate()}"))

    viewer_actor = %{
      id: "stage-d-viewer",
      role: :viewer,
      permissions: MapSet.new(["devices.view", "devices.cameras.recordings.view"])
    }

    cache_actor!(viewer_actor)

    hold_and_operate_actor = %{
      id: "stage-d-investigator",
      role: :admin,
      permissions:
        MapSet.new([
          "devices.view",
          "devices.cameras.recordings.view",
          "devices.cameras.recordings.hold",
          "settings.recording.operate",
          "settings.recording.view"
        ])
    }

    cache_actor!(hold_and_operate_actor)

    # 1. Freeze and catalog block 0 (dual-copy: local present + archive verified with receipt):
    desc_0 = Fixtures.recording_descriptor(ctx.block)

    assert {:ok, entry_0} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               ctx.block,
               desc_0,
               %{
                 first_unit_pts: 0,
                 first_unit_received_at: t0,
                 anchor_id: "anchor-stage-d-1",
                 reanchored: false,
                 policy_storage: :local_and_archive,
                 archive_binding_id: binding_main.id
               },
               ctx.opts
             )

    receipt_doc =
      Jason.encode!(%{
        "version" => 2,
        "storage_id" => ctx.claim.storage_id,
        "block_key" => ctx.block.block_key,
        "destination_sha256" => binding_main.destination_sha256,
        "verified_at_ms" => 1_763_348_405_000,
        "objects" => [
          %{
            "name" => "init.mp4",
            "key" => "recordings/v1/#{ctx.claim.storage_id}/#{ctx.block.block_key}/init.mp4",
            "length" => desc_0["init"]["length"],
            "sha256" => desc_0["init"]["sha256"],
            "etag" => "\"stage-d-init-etag\"",
            "version_id" => "ver-init-1"
          },
          %{
            "name" => "media.m4s",
            "key" => "recordings/v1/#{ctx.claim.storage_id}/#{ctx.block.block_key}/media.m4s",
            "length" => desc_0["media"]["length"],
            "sha256" => desc_0["media"]["sha256"],
            "etag" => "\"stage-d-media-etag\"",
            "version_id" => "ver-media-1"
          }
        ]
      })

    assert {:ok, %NVRArchiveReceipt{} = receipt_0} =
             NVRArchiveReceipt.record(
               binding_main.id,
               receipt_doc,
               %{recording_block_id: ctx.block.id},
               ctx.opts
             )

    on_exit(fn ->
      receipt_bin = Ecto.UUID.dump!(receipt_0.id)

      Repo.query!(
        "UPDATE platform.camera_recording_catalog SET nvr_archive_receipt_id = NULL WHERE nvr_archive_receipt_id = $1",
        [receipt_bin]
      )

      Repo.query!("DELETE FROM platform.camera_nvr_archive_receipts WHERE id = $1", [receipt_bin])
    end)

    # Exercise the actual verified transition with publication enabled, without
    # changing the capture setting or leaving a queued event for other cases.
    assert {:error, :undo} =
             Repo.transaction(fn ->
               Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = true")

               Repo.query!(
                 "UPDATE platform.camera_recording_catalog SET clock_epoch = repeat('x',4096) WHERE id = $1",
                 [
                   Ecto.UUID.dump!(entry_0.id)
                 ]
               )

               assert {:ok, _} =
                        RecordingHolds.mark_archive_verified_and_move_pin(
                          entry_0.id,
                          %{
                            archive_binding_id: binding_main.id,
                            nvr_archive_receipt_id: receipt_0.id
                          },
                          actor: hold_and_operate_actor
                        )

               assert %{rows: [[event, wire_bytes]]} =
                        Repo.query!(
                          "SELECT payload,octet_length(payload::text) FROM platform.camera_recording_event_outbox WHERE payload->>'catalog_entry_id' = $1",
                          [entry_0.id]
                        )

               assert event["event_type"] == "block.archive_verified"
               assert event["receipt_sha256"] == receipt_0.receipt_sha256
               assert Map.fetch!(event, "run_id") == @clock["clock_epoch"]
               assert event["occurred_at"] != DateTime.to_iso8601(entry_0.sealed_at)
               assert event["sealed_at"] == DateTime.to_iso8601(entry_0.sealed_at)
               assert wire_bytes <= 4096
               refute event["run_id_oversized"]
               assert event["clock_epoch_oversized"]
               assert is_nil(Map.fetch!(event, "clock_epoch"))
               refute Jason.encode!(event) =~ "recordings/v1/"
               refute Jason.encode!(event) =~ "stage-d-init-etag"
               Repo.rollback(:undo)
             end)

    assert %{rows: []} =
             Repo.query!(
               "SELECT id FROM platform.camera_recording_event_outbox WHERE payload->>'catalog_entry_id' = $1 AND payload->>'event_type' = 'block.archive_verified'",
               [entry_0.id]
             )

    assert {:ok, %{entry: entry_0}} =
             RecordingHolds.mark_archive_verified_and_move_pin(
               entry_0.id,
               %{archive_binding_id: binding_main.id, nvr_archive_receipt_id: receipt_0.id},
               actor: hold_and_operate_actor
             )

    # Reserve and catalog block 1 (reanchored + local_only_after_archive):
    assert {:ok, block_1} =
             RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    desc_1 = Fixtures.recording_descriptor(block_1)

    assert {:ok, entry_1} =
             RecordingBlocks.freeze_and_catalog(
               ctx.owner,
               ctx.claim,
               block_1,
               desc_1,
               %{
                 first_unit_pts: 90_000,
                 first_unit_received_at: DateTime.shift(t0, second: 1),
                 anchor_id: "anchor-stage-d-2",
                 reanchored: true,
                 contiguous_with_previous: true,
                 policy_storage: :local_and_archive,
                 archive_binding_id: binding_main.id
               },
               ctx.opts
             )

    {:ok, entry_1} =
      entry_1
      |> Ash.Changeset.for_update(:transition_archive_state, %{
        archive_state: :deleted,
        archive_state_at: DateTime.shift(t0, second: 10),
        archive_deleted_reason: :object_retention
      })
      |> Ash.update(ctx.opts)

    # Reserve block 2 and resolve as unrecoverable with known interval ->
    # quarantined entry + RecordingGap(reason: :quarantined):
    assert {:ok, block_2} =
             RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    assert {:ok, :released} = RecorderOwnership.release(ctx.owner, ctx.claim, ctx.opts)

    q_receipt_2 = %{
      "partition_path" => ".quarantine/#{block_2.block_key}",
      "placed_at_ms" => 1_763_348_410_000,
      "files" => [%{"name" => "journal.bin", "length" => 2048, "sha256" => digest("stage-d-j2")}]
    }

    assert {:ok,
            %{
              gap: %RecordingGap{reason: :quarantined},
              quarantined_entry: %RecordingCatalogEntry{} = q_entry
            }} =
             RecordingBlocks.resolve_reservation_unrecoverable(
               block_2,
               %{
                 verification_class: "corrupt_tail",
                 start_us: t0_us + 5_000_000,
                 end_us: t0_us + 7_000_000,
                 quarantine_receipt: q_receipt_2,
                 quarantined_bytes: 2048,
                 quarantine_binding_id: binding_quar.id
               },
               ctx.opts
             )

    # 2. has_timeline_data?/2 + coverage/3 (before LocalStorageBinding registration -> provisional?: true):
    assert RecordingTimeline.has_timeline_data?(ctx.source.id, actor: viewer_actor) == true

    assert {:ok, cov_provisional} =
             RecordingTimeline.coverage(
               ctx.source.id,
               %{from_us: t0_us - 1_000_000, to_us: t0_us + 10_000_000, bucket_count: 10},
               actor: viewer_actor
             )

    assert cov_provisional.time_basis == "received"
    assert cov_provisional.time_uncertainty == "unmeasured"
    assert Enum.map(cov_provisional.blocks, & &1.id) == [entry_0.id, entry_1.id]
    refute Enum.any?(cov_provisional.blocks, &(&1.id == q_entry.id))
    assert Enum.all?(cov_provisional.blocks, &(&1.provisional? == true))

    assert Enum.find(cov_provisional.blocks, &(&1.id == entry_1.id)).copy_state ==
             :local_only_after_archive

    assert [%{entry_id: reanchor_id}] = cov_provisional.reanchors
    assert reanchor_id == entry_1.id
    assert Enum.any?(cov_provisional.gaps, &(&1.reason == :quarantined))

    # Register LocalStorageBinding for storage_id -> provisional? becomes false!
    provision_actor = %{
      id: "stage-d-provisioner",
      role: :system,
      nvr_storage_id: ctx.claim.storage_id,
      nvr_storage_purpose: :provision
    }

    assert {:ok, local_binding} =
             LocalStorageBinding.register(
               %{
                 "schema_version" => 1,
                 "storage_id" => ctx.claim.storage_id,
                 "generation" => 1,
                 "provider_resource_ref" => "pvc:synthetic-stage-d-0",
                 "profile_sha256" => digest("stage-d-profile")
               },
               actor: provision_actor
             )

    on_exit(fn ->
      Repo.query!(
        "DELETE FROM platform.camera_local_storage_bindings WHERE id = $1",
        [Ecto.UUID.dump!(local_binding.id)]
      )
    end)

    assert {:ok, cov_registered} =
             RecordingTimeline.coverage(
               ctx.source.id,
               %{from_us: t0_us - 1_000_000, to_us: t0_us + 10_000_000, bucket_count: 10},
               actor: viewer_actor
             )

    assert Enum.all?(cov_registered.blocks, &(&1.provisional? == false))

    # 3. place_hold/2, release_hold/3, and issue_playlist_window/3 write RecordingAccessAudit rows,
    #    and PostgreSQL trigger camera_recording_access_audits_append_only_trigger rejects UPDATE and DELETE!
    assert {:ok, hold} =
             RecordingHolds.place_hold(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 start_us: t0_us,
                 end_us: t0_us + 3_000_000,
                 kind: :investigation,
                 reason: "stage D access audit verification"
               },
               actor: hold_and_operate_actor
             )

    assert {:ok, _released} =
             RecordingHolds.release_hold(
               hold.id,
               %{release_reason: "completed stage D check"},
               actor: hold_and_operate_actor
             )

    assert {:ok, playlist_win} =
             RecordingTimeline.issue_playlist_window(
               ctx.source.id,
               %{from_us: t0_us, to_us: t0_us + 5_000_000, source_mode: :auto},
               actor: viewer_actor
             )

    assert playlist_win.segment_count == 2
    assert %RecordingAccessAudit{event_kind: :playlist_window} = playlist_win.audit

    assert {:ok, audits} =
             RecordingAccessAudit.list_for_camera(ctx.source.id, actor: hold_and_operate_actor)

    assert Enum.sort(Enum.map(audits, & &1.event_kind)) == [
             :hold_placed,
             :hold_released,
             :playlist_window
           ]

    audit_id_bin = Ecto.UUID.dump!(playlist_win.audit.id)

    assert_raise Postgrex.Error, ~r/camera_recording_access_audits is append-only/, fn ->
      Repo.query!(
        "UPDATE platform.camera_recording_access_audits SET actor_id = 'tampered' WHERE id = $1",
        [audit_id_bin]
      )
    end

    assert_raise Postgrex.Error, ~r/camera_recording_access_audits is append-only/, fn ->
      Repo.query!(
        "DELETE FROM platform.camera_recording_access_audits WHERE id = $1",
        [audit_id_bin]
      )
    end

    # 4. resolve_read_plans/5 + mark_local_integrity_failure/2:
    # Quarantined entry is strictly refused:
    assert {:error, :recording_unavailable} =
             RecordingTimeline.resolve_read_plans(
               ctx.source.id,
               q_entry.id,
               {:fragment, 0},
               :auto,
               actor: viewer_actor
             )

    secret_val = String.duplicate("s", 34)

    assert {:ok, [local_plan, archive_plan]} =
             RecordingTimeline.resolve_read_plans(
               ctx.source.id,
               entry_0.id,
               {:fragment, 0},
               :auto,
               actor: viewer_actor,
               credential_resolver: fn _b, :reader ->
                 {:ok,
                  %{
                    "reference" =>
                      "network_credential_secret:00000000-0000-4000-8000-000000000777",
                    "generation" => 1,
                    "access_key_id" => String.duplicate("a", 20),
                    "secret_access_key" => secret_val
                  }}
               end
             )

    assert local_plan.copy == :local
    assert local_plan.provisional? == false
    assert archive_plan.copy == :archive
    assert %RedactedCredential{} = archive_plan.credential
    refute inspect(archive_plan) =~ secret_val

    # Local integrity failure marks local_state: :present -> :missing and reports archive_verified?: true!
    assert {:ok, %{entry: marked_missing, archive_verified?: true}} =
             RecordingTimeline.mark_local_integrity_failure(entry_0.id, actor: viewer_actor)

    assert marked_missing.local_state == :missing

    # Forced :local now fails with NO fallback, while :auto resolves directly to [:archive]:
    assert {:error, :recording_unavailable} =
             RecordingTimeline.resolve_read_plans(
               ctx.source.id,
               entry_0.id,
               {:fragment, 0},
               :local,
               actor: viewer_actor
             )

    assert {:ok, [only_archive_plan]} =
             RecordingTimeline.resolve_read_plans(
               ctx.source.id,
               entry_0.id,
               {:fragment, 0},
               :auto,
               actor: viewer_actor
             )

    assert only_archive_plan.copy == :archive

    # 5. review-74: Quarantined entry missing re-archive eligibility checks quarantine_binding_id in retained history!
    # First: quarantined entry with archive_state == :missing and NO quarantine_binding_id -> refused!
    {:ok, q_no_binding} =
      q_entry
      |> Ash.Changeset.for_update(:transition_archive_state, %{
        archive_state: :missing,
        archive_state_at: DateTime.shift(t0, second: 20),
        quarantine_binding_id: nil,
        archive_binding_id: binding_main.id,
        archive_last_error_class: "object_absent"
      })
      |> Ash.update(ctx.opts)

    assert {:error, :archive_binding_not_retained} =
             RecordingHolds.request_missing_archive_rearchive(
               q_no_binding.id,
               %{note: "attempt rearchive without quarantine binding"},
               actor: hold_and_operate_actor
             )

    # Second: set retained quarantine_binding_id -> RecordingHealth reports rearchive_eligible?: true
    # and request_missing_archive_rearchive uses quarantine_binding_id (NOT archive_binding_id)!
    {:ok, q_with_binding} =
      q_no_binding
      |> Ash.Changeset.for_update(:transition_archive_state, %{
        archive_state: :missing,
        archive_state_at: DateTime.shift(t0, second: 25),
        quarantine_binding_id: binding_quar.id,
        archive_last_error_class: "object_absent"
      })
      |> Ash.update(ctx.opts)

    assert {:ok, health_r74} = RecordingHealth.summary(actor: hold_and_operate_actor)
    q_missing_row = Enum.find(health_r74.missing_archive_entries, &(&1.id == q_with_binding.id))
    assert q_missing_row.rearchive_eligible? == true
    assert q_missing_row.owed_binding_id == binding_quar.id

    assert {:ok, %{entry: rearchived_q, operation: %RecordingOperation{} = rearch_op}} =
             RecordingHolds.request_missing_archive_rearchive(
               q_with_binding.id,
               %{note: "rearchive missing quarantine copy under owed binding"},
               actor: hold_and_operate_actor
             )

    assert rearchived_q.archive_state == :pending
    assert rearch_op.kind == :missing_rearchive
    assert rearch_op.archive_binding_id == binding_quar.id
  end

  test "object retention offers only expired, unheld archive copies and records each outcome",
       ctx do
    now = ~U[2026-12-20 00:00:00.000000Z]
    settings = %{archive_retention_mode: :limited, archive_retention_days: 30}
    binding = register_binding(ctx, Fixtures.archive_destination(Ecto.UUID.generate()))

    [thirty_one, twenty_nine, held, quarantined, blocked] =
      for {days, index} <- Enum.with_index([31, 29, 31, 31, 31]),
          do: archived_entry(ctx, binding, DateTime.shift(now, day: -days), index)

    due = fn settings, entitlement ->
      assert {:ok, rows} = ArchiveRetention.due_entries(settings, entitlement, now, 10_000)
      own = MapSet.new([thirty_one, twenty_nine, held, quarantined, blocked], & &1.id)
      for {entry, days} <- rows, entry.id in own, into: %{}, do: {entry.id, days}
    end

    {:ok, hold} =
      RecordingHolds.place_hold(
        %{
          camera_source_id: ctx.source.id,
          start_us: held.timeline_start_us,
          end_us: held.timeline_end_us,
          kind: :investigation,
          reason: "invented incident"
        },
        ctx.opts
      )

    quarantined
    |> Ash.Changeset.for_update(:quarantine_in_place, %{
      quarantine_reason: :binding_compromised,
      quarantine_receipt: %{"class" => "invented"},
      quarantined_bytes: 1,
      local_state_at: now
    })
    |> Ash.update!(ctx.opts)

    refused_at = DateTime.shift(now, hour: -23)
    {:ok, begun} = ArchiveRetention.begin(blocked, %{reason: :object_retention}, refused_at)

    assert {:ok, %{archive_state: :verified, archive_last_error_class: "blocked_by_provider"}} =
             ArchiveRetention.refused(begun.entry, begun.disposition,
               intact?: true,
               now: refused_at
             )

    # Deployment default, then a plan maximum that is shorter, then no limit.
    assert due.(settings, nil) == %{thirty_one.id => 30}

    assert due.(settings, %{retention_max_days: 7}) == %{
             thirty_one.id => 7,
             twenty_nine.id => 7
           }

    unlimited = %{archive_retention_mode: :unlimited, archive_retention_days: nil}
    assert due.(unlimited, nil) == %{}

    # A refused delete is offered again after a day.
    retry_at = DateTime.shift(now, hour: 1)
    assert {:ok, rows} = ArchiveRetention.due_entries(settings, nil, retry_at, 10_000)
    assert blocked.id in Enum.map(rows, fn {entry, _} -> entry.id end)

    # If that retry is interrupted, the next pass resumes it without another day's wait.
    assert {:ok, _} = ArchiveRetention.begin(blocked, %{reason: :object_retention}, retry_at)
    next_pass = DateTime.shift(retry_at, minute: 5)
    assert {:ok, resumable} = ArchiveRetention.resumable_entries(next_pass, 10_000)
    assert blocked.id in Enum.map(resumable, & &1.id)

    # The camera's own policy wins over the deployment setting.
    {:ok, policy} =
      CameraRecordingPolicies.save_policy(
        %{
          camera_source_id: ctx.source.id,
          stream_profile_id: ctx.profile.id,
          mode: :off,
          archive_retention_override_mode: :limited,
          archive_retention_days_override: 10
        },
        ctx.opts
      )

    assert due.(unlimited, nil) == %{thirty_one.id => 10, twenty_nine.id => 10}

    {:ok, _} =
      CameraRecordingPolicies.save_policy(
        %{
          id: policy.id,
          camera_source_id: ctx.source.id,
          stream_profile_id: ctx.profile.id,
          mode: :off,
          archive_retention_override_mode: :unlimited,
          archive_retention_days_override: nil
        },
        ctx.opts
      )

    assert due.(settings, nil) == %{}

    # The hold is decided again under the row lock, whatever the query returned.
    assert {:error, {:blocked_by_hold, _}} =
             ArchiveRetention.begin(held, %{reason: :object_retention}, now)

    assert {:ok, _} = RecordingHolds.release_hold(hold.id, %{reason: "invented"}, ctx.opts)

    # Deletion in progress can be resumed, with the decision that authorized it.
    {:ok, %{entry: deleting, disposition: requested}} =
      ArchiveRetention.begin(
        thirty_one,
        %{
          reason: :object_retention,
          effective_settings: %{"archive_retention_days" => 30}
        },
        now
      )

    assert deleting.archive_state == :deleting
    assert {:ok, %{id: id}} = ArchiveRetention.requested_disposition(deleting)
    assert id == requested.id

    assert {:ok, failed} = ArchiveRetention.failed(deleting, "provider_unavailable", now)
    assert {:ok, resumable} = ArchiveRetention.resumable_entries(now, 10_000)
    assert thirty_one.id in Enum.map(resumable, & &1.id)

    assert {:ok, deleted} = ArchiveRetention.complete(failed, requested, now)

    assert %{
             archive_state: :deleted,
             archive_deleted_reason: :object_retention,
             local_state: :present,
             archive_last_error_class: nil
           } = deleted

    assert ["requested", "executed", "verified_absent"] == disposition_steps(deleted)

    # An outcome the catalog refuses, here for a copy that is already deleted,
    # leaves no disposition steps behind.
    for outcome <- [
          fn -> ArchiveRetention.complete(failed, requested, now) end,
          fn -> ArchiveRetention.refused(failed, requested, intact?: true, now: now) end,
          fn -> ArchiveRetention.missing(failed, requested, "object_changed", now) end
        ] do
      assert {:error, _} = outcome.()
      assert ["requested", "executed", "verified_absent"] == disposition_steps(deleted)
    end

    # Once an object is gone the copy cannot go back to verified.
    {:ok, partial} = ArchiveRetention.begin(twenty_nine, %{reason: :object_retention}, now)

    assert {:ok, %{archive_state: :deleting} = refused} =
             ArchiveRetention.refused(partial.entry, partial.disposition,
               intact?: false,
               now: now
             )

    assert {:ok, %{entry: %{archive_state: :missing, archive_last_error_class: "object_changed"}}} =
             ArchiveRetention.missing(refused, partial.disposition, "object_changed", now)
  end

  test "a full archive gives up its oldest unheld footage and holds uploads that do not fit",
       ctx do
    now = ~U[2026-12-20 00:00:00.000000Z]

    [binding, elsewhere] =
      for _ <- 1..2 do
        reference = Ecto.UUID.generate()

        destination = %{
          Fixtures.archive_destination(reference)
          | "bucket" => "example-#{reference}"
        }

        register_binding(ctx, destination)
      end

    # Archived newest first, so footage age and upload age disagree.
    [oldest, held, third, newest] =
      for index <- 0..3,
          do: archived_entry(ctx, binding, DateTime.shift(now, hour: -(index + 1)), index)

    other_bucket = archived_entry(ctx, elsewhere, now, 4)
    size = oldest.media_bytes

    {:ok, _hold} =
      RecordingHolds.place_hold(
        %{
          camera_source_id: ctx.source.id,
          start_us: held.timeline_start_us,
          end_us: held.timeline_end_us,
          kind: :investigation,
          reason: "invented incident"
        },
        ctx.opts
      )

    assert {:ok, usage} = ArchiveCapacity.usage(binding.id, now)
    assert %{stored_bytes: stored, pinned_bytes: ^size, queued_bytes: 0} = usage
    assert stored == 4 * size
    assert [%{camera_source_id: camera, trailing_24h_bytes: ^stored} = measured] = usage.cameras
    assert camera == ctx.source.id
    assert DateTime.compare(measured.measured_since, newest.archived_at) == :eq

    settings = fn limit, policy ->
      %{
        RecordingArchiveSettings.default_settings()
        | active_archive_binding_id: binding.id,
          object_budget_mode: :limited,
          object_budget_bytes: limit,
          object_high_water_percent: 90,
          object_low_water_percent: 60,
          object_capacity_policy: policy
      }
    end

    read_pinned = &ArchiveCapacity.pinned_bytes/1

    overwritable = fn settings, entitlement, selected ->
      assert {:ok, entries} =
               ArchiveCapacity.overwritable_entries(settings, entitlement, selected, 10)

      Enum.map(entries, & &1.id)
    end

    # Four copies in room for four: down to 60 percent means two have to go.
    full = settings.(4 * size, :reap_oldest)
    assert overwritable.(full, nil, []) == [oldest.id, third.id]
    assert overwritable.(full, nil, [oldest]) == [third.id]
    # A copy going from another bucket frees nothing here.
    assert overwritable.(full, nil, [other_bucket]) == [oldest.id, third.id]

    # Below high water, or without the recorded choice, nothing goes.
    assert overwritable.(settings.(5 * size, :reap_oldest), nil, []) == []
    assert overwritable.(settings.(4 * size, :stop_archiving), nil, []) == []
    assert overwritable.(settings.(4 * size, nil), nil, []) == []

    # A plan's space replaces the operator's. A plan that is not applied yet, or
    # that turned recordings off, must not read as "no space left".
    plan = %{
      hosted?: true,
      applied?: true,
      recordings: %{
        hard_limit_bytes: 4 * size,
        capacity_policy: :reap_oldest,
        entitlement_revision: 7,
        retention_max_days: 30
      }
    }

    roomy = settings.(100 * size, :stop_archiving)
    assert overwritable.(roomy, plan, []) == [oldest.id, third.id]
    assert overwritable.(roomy, put_in(plan.recordings.hard_limit_bytes, 0), []) == []
    assert overwritable.(full, %{hosted?: true, applied?: false, recordings: nil}, []) == []

    assert {:ok, true} = ArchiveCapacity.upload_held?(full, nil, binding.id, size, read_pinned)

    # An upload still owed to another bucket does not wait for this one.
    assert {:ok, false} = ArchiveCapacity.upload_held?(full, nil, elsewhere.id, size, read_pinned)

    assert {:ok, false} =
             ArchiveCapacity.upload_held?(
               settings.(5 * size, :reap_oldest),
               nil,
               binding.id,
               size,
               read_pinned
             )

    # Held footage at high water holds uploads even where the next one would fit.
    assert {:ok, true} =
             ArchiveCapacity.upload_held?(
               %{settings.(6 * size, :reap_oldest) | object_high_water_percent: 16},
               nil,
               binding.id,
               size,
               read_pinned
             )

    unlimited = %{full | object_budget_mode: :unlimited, object_budget_bytes: nil}

    assert {:ok, false} =
             ArchiveCapacity.upload_held?(unlimited, nil, binding.id, size, read_pinned)

    # A plan always has a limit. Without one that applies, its uploads wait.
    for {entitlement, held?} <- [
          {%{hosted?: false, applied?: false, recordings: nil}, false},
          {%{hosted?: true, applied?: false, recordings: nil}, true},
          {put_in(plan.recordings.hard_limit_bytes, 0), true}
        ] do
      assert {:ok, held?} ==
               ArchiveCapacity.upload_held?(unlimited, entitlement, binding.id, size, read_pinned)
    end

    # The decision records why the copy went, and frees the space once it is gone.
    {:ok, begun} = ArchiveRetention.begin(oldest, %{reason: :object_capacity}, now)

    assert {:ok, %{archive_state: :deleted, archive_deleted_reason: :object_capacity}} =
             ArchiveRetention.complete(begun.entry, begun.disposition, now)

    assert {:ok, %{stored_bytes: left}} = ArchiveCapacity.usage(binding.id, now)
    assert left == 3 * size

    # Once a day of uploads is overwritten, they still tell how fast the camera
    # uploads. What is in the bucket is counted without them.
    day_ago = archived_entry(ctx, binding, DateTime.shift(now, hour: -25), 5)
    week_ago = archived_entry(ctx, binding, DateTime.shift(now, day: -8), 6)

    for entry <- [day_ago, week_ago] do
      {:ok, begun} = ArchiveRetention.begin(entry, %{reason: :object_capacity}, now)
      {:ok, _} = ArchiveRetention.complete(begun.entry, begun.disposition, now)
    end

    assert {:ok, %{cameras: [measured]} = after_overwriting} =
             ArchiveCapacity.usage(binding.id, now)

    assert %{stored_bytes: ^left, pinned_bytes: ^size, queued_bytes: 0, pinned_7d_bytes: ^size} =
             after_overwriting

    # There was footage before these 7 days, so the camera recorded during all of them.
    assert measured.measured_since == DateTime.shift(now, week: -1)
    assert measured.trailing_24h_bytes == 4 * size
    assert measured.trailing_7d_bytes == 5 * size

    assert {:ok, %{archive_state: :verified}} =
             Ash.get(RecordingCatalogEntry, newest.id, ctx.opts)

    assert {:ok, %{stored_bytes: ^size}} = ArchiveCapacity.usage(elsewhere.id, now)
    assert other_bucket.archive_binding_id == elsewhere.id
  end

  test "buckets a control plane adds to one storage share its limit", ctx do
    now = ~U[2026-12-20 00:00:00.000000Z]

    two_buckets = fn reference ->
      for generation <- 1..2 do
        destination = %{
          Fixtures.archive_destination(reference)
          | "generation" => generation,
            "bucket" => "example-#{generation}-#{Ecto.UUID.generate()}"
        }

        register_binding(ctx, destination)
      end
    end

    [earlier, active] = two_buckets.(Ecto.UUID.generate())
    [moved_from, moved_to] = two_buckets.("operator:#{Ecto.UUID.generate()}")

    oldest = archived_entry(ctx, earlier, DateTime.shift(now, hour: -4), 0)
    archived_entry(ctx, active, DateTime.shift(now, hour: -3), 1)
    archived_entry(ctx, active, DateTime.shift(now, hour: -2), 2)
    size = oldest.media_bytes
    total = 3 * size

    # The operator's buckets hold older footage, which must stay out of it.
    archived_entry(ctx, moved_from, DateTime.shift(now, hour: -6), 3)
    archived_entry(ctx, moved_to, DateTime.shift(now, hour: -5), 4)

    for binding <- [earlier, active] do
      assert {:ok, %{stored_bytes: ^total}} = ArchiveCapacity.usage(binding.id, now)
    end

    full = %{
      RecordingArchiveSettings.default_settings()
      | active_archive_binding_id: active.id,
        object_budget_mode: :limited,
        object_budget_bytes: total,
        object_high_water_percent: 90,
        object_low_water_percent: 70,
        object_capacity_policy: :reap_oldest
    }

    assert {:ok, [entry]} = ArchiveCapacity.overwritable_entries(full, nil, [], 10)
    assert entry.id == oldest.id

    # An upload still owed to the earlier bucket takes space from the same limit.
    read_pinned = &ArchiveCapacity.pinned_bytes/1
    assert {:ok, true} = ArchiveCapacity.upload_held?(full, nil, earlier.id, size, read_pinned)

    # An operator who moved to another bucket only counts the one in use.
    assert {:ok, %{stored_bytes: ^size}} = ArchiveCapacity.usage(moved_to.id, now)

    operator = %{full | active_archive_binding_id: moved_to.id, object_budget_bytes: size}
    assert {:ok, [entry]} = ArchiveCapacity.overwritable_entries(operator, nil, [], 10)
    assert entry.archive_binding_id == moved_to.id

    assert {:ok, false} =
             ArchiveCapacity.upload_held?(operator, nil, moved_from.id, size, read_pinned)

    # The policy preview counts the same storage.
    change_row(oldest, "archive_last_error_class = 'blocked_by_provider'")

    for {settings, stored_bytes, pinned_bytes} <- [{full, total, size}, {operator, size, 0}] do
      assert {:ok, %{object_projection: projection}} =
               CameraRecordingPolicies.what_if_preview(
                 %{
                   camera_source_id: ctx.source.id,
                   stream_profile_id: ctx.profile.id,
                   mode: :continuous,
                   nvr_member: "nvr-0",
                   storage: :local_and_archive
                 },
                 Keyword.merge(ctx.opts, settings: settings, now: now)
               )

      assert projection.usage_bytes == stored_bytes
      assert projection.non_reapable_bytes == pinned_bytes
    end
  end

  test "warns that archived footage will not last as long as the chosen days", ctx do
    now = ~U[2026-12-20 00:00:00.000000Z]
    binding = register_binding(ctx, Fixtures.archive_destination(Ecto.UUID.generate()))
    archived_entry(ctx, binding, DateTime.shift(now, hour: -4), 0)
    save_limited_archive(binding, 1_073_741_824)

    # 8 Mbit/s is over 80 GB a day, and the archive has room for 1 GiB.
    {:ok, _profile} =
      StreamProfile.update_profile(
        ctx.profile,
        %{metadata: %{"nominal_bitrate_bps" => 8_000_000}},
        ctx.opts
      )

    {:ok, _policy} =
      CameraRecordingPolicies.save_policy(
        %{
          camera_source_id: ctx.source.id,
          stream_profile_id: ctx.profile.id,
          mode: :continuous,
          nvr_member: "nvr-example-0",
          storage: :local_and_archive,
          archive_retention_override_mode: :limited,
          archive_retention_days_override: 365
        },
        ctx.opts
      )

    parent = self()

    recorder = fn name, healthy?, metadata, _opts ->
      send(parent, {:recorded, name, healthy?, metadata})
      :ok
    end

    assert :ok = ArchiveCapacityAlerts.run(now: now, recorder: recorder)

    assert_received {:recorded, "storage.recordings.object_capacity_binds", false, metadata}
    assert %{"configured_days" => 365, "effective_days" => 0} = metadata
    assert_received {:recorded, "storage.recordings.object_held_exceeds", true, _metadata}
  end

  defp save_limited_archive(binding, limit_bytes) do
    table = "platform.camera_recording_archive_settings"
    %{rows: prior} = Repo.query!("SELECT to_jsonb(s) FROM #{table} AS s")

    on_exit(fn ->
      Repo.query!("DELETE FROM #{table}")

      for [row] <- prior do
        Repo.query!(
          "INSERT INTO #{table} SELECT * FROM jsonb_populate_record(NULL::#{table}, $1)",
          [row]
        )
      end
    end)

    Repo.query!("DELETE FROM #{table}")

    Repo.query!(
      """
      INSERT INTO #{table}
        (id, active_archive_binding_id, archive_enabled, object_budget_mode,
         object_budget_bytes, object_capacity_policy, object_capacity_policy_confirmed_by_id,
         object_capacity_policy_confirmed_at, inserted_at, updated_at)
      VALUES ('deployment', $1, true, 'limited', $2, 'stop_archiving', 'example-operator', now(),
              now(), now())
      """,
      [Ecto.UUID.dump!(binding.id), limit_bytes]
    )
  end

  test "storage history keeps a day's uploads after the footage is deleted", ctx do
    now = ~U[2026-12-20 12:00:00.000000Z]
    uploaded_at = ~U[2026-12-17 23:59:59.000000Z]

    [binding, elsewhere] =
      for _ <- 1..2 do
        reference = Ecto.UUID.generate()

        register_binding(ctx, %{
          Fixtures.archive_destination(reference)
          | "bucket" => "example-#{reference}"
        })
      end

    entry = receipt(ctx, binding, archived_entry(ctx, binding, uploaded_at, 0), uploaded_at, 700)
    receipt(ctx, elsewhere, archived_entry(ctx, elsewhere, now, 1), now, 5_000)

    long_ago = ~U[2026-10-01 00:00:00.000000Z]
    receipt(ctx, binding, archived_entry(ctx, binding, long_ago, 2), long_ago, 300)

    {:ok, begun} = ArchiveRetention.begin(entry, %{reason: :object_retention}, now)
    {:ok, _deleted} = ArchiveRetention.complete(begun.entry, begun.disposition, now)

    # Footage from before these days is still stored, so all of them count.
    assert {:ok, %{days: days, first_upload_on: ~D[2026-11-21]}} =
             ArchiveStorageReport.history(binding.id, ~D[2026-12-20], 300)

    assert hd(days).date == ~D[2026-11-21]
    assert List.last(days).date == ~D[2026-12-20]

    moved = for day <- days, day.added_bytes + day.removed_bytes > 0, do: day

    assert moved == [
             %{date: ~D[2026-12-17], added_bytes: 700, removed_bytes: 0},
             %{date: ~D[2026-12-20], added_bytes: 0, removed_bytes: 700}
           ]

    # Without earlier footage the first upload starts the count.
    assert {:ok, %{first_upload_on: ~D[2026-12-17]}} =
             ArchiveStorageReport.history(binding.id, ~D[2026-12-20], 0)

    assert {:ok, %{days: idle, first_upload_on: ~D[2027-01-31]}} =
             ArchiveStorageReport.history(binding.id, ~D[2027-03-01], 300)

    assert length(idle) == 30
    assert Enum.all?(idle, &(&1.added_bytes == 0 and &1.removed_bytes == 0))
  end

  test "the kept totals follow every way a recording enters or leaves an archive", ctx do
    [binding, elsewhere] = separate_bindings(ctx, 2)
    uploaded = ~U[2026-12-17 10:20:30.000000Z]
    entry = archived_entry(ctx, binding, uploaded, 0)
    size = entry.media_bytes
    quarantine_receipt = ~s('{"partition_path":"example"}'::jsonb)

    quarantined =
      "local_state = 'quarantined', quarantine_reason = 'binding_compromised', " <>
        "quarantine_receipt = #{quarantine_receipt}, quarantined_bytes = 50, " <>
        "quarantine_binding_id = '#{elsewhere.id}'"

    released =
      "local_state = 'present', quarantine_reason = NULL, quarantine_receipt = NULL, " <>
        "quarantined_bytes = NULL, quarantine_binding_id = NULL"

    other_stream = {Ecto.UUID.generate(), Ecto.UUID.generate()}
    {other_camera, other_profile} = other_stream
    stream = {ctx.source.id, ctx.profile.id}

    assert kept_total(binding) == %{stream => {size, 3, 1}}
    assert kept_uploads(binding) == %{{stream, ~N[2026-12-17 10:00:00.000000]} => {size, 3, 1}}

    # A deleted recording cannot go back, so that comes last.
    for {change, at_binding, at_elsewhere} <- [
          {"archive_state = 'pending', archived_at = NULL", %{}, %{}},
          {"archive_state = 'verified', archived_at = '#{uploaded}'", {size, 3, 1}, %{}},
          {"media_bytes = 900", {900, 3, 1}, %{}},
          {:receipt, {700, 1, 1}, %{}},
          {"media_bytes = 950", {700, 1, 1}, %{}},
          {"archive_state = 'deleting'", {700, 1, 1}, %{}},
          {"archive_state = 'missing'", %{}, %{}},
          {"archive_state = 'verified'", {700, 1, 1}, %{}},
          {"archive_binding_id = '#{elsewhere.id}'", %{}, {700, 1, 1}},
          {"archive_binding_id = '#{binding.id}'", {700, 1, 1}, %{}},
          {quarantined, %{}, {700, 1, 1}},
          {"nvr_archive_receipt_id = NULL", %{}, {50, 1, 1}},
          {"quarantined_bytes = 60", %{}, {60, 1, 1}},
          {released, {950, 3, 1}, %{}}
        ] do
      case change do
        :receipt -> receipt(ctx, binding, entry, uploaded, 700)
        assignments -> change_row(entry, assignments)
      end

      for {kept, expected} <- [{binding, at_binding}, {elsewhere, at_elsewhere}] do
        expected = if expected == %{}, do: %{}, else: %{stream => expected}
        assert {change, kept_total(kept)} == {change, expected}

        assert {change, kept_uploads(kept)} ==
                 {change,
                  Map.new(expected, fn {stream, figures} ->
                    {{stream, ~N[2026-12-17 10:00:00.000000]}, figures}
                  end)}
      end
    end

    change_row(
      entry,
      "camera_source_id = '#{other_camera}', stream_profile_id = '#{other_profile}'"
    )

    assert kept_total(binding) == %{other_stream => {950, 3, 1}}

    change_row(
      entry,
      "camera_source_id = '#{ctx.source.id}', stream_profile_id = '#{ctx.profile.id}'"
    )

    # The upload happened all the same, so its hour keeps it.
    change_row(
      entry,
      "archive_state = 'deleted', archive_deleted_reason = 'operator', archive_state_at = '2026-12-18 04:05:06'"
    )

    assert kept_total(binding) == %{}
    assert kept_uploads(binding) == %{{stream, ~N[2026-12-17 10:00:00.000000]} => {950, 3, 1}}

    assert {:ok,
            [
              %{date: ~D[2026-12-17], uploaded_bytes: 950, removed_bytes: 0},
              %{
                date: ~D[2026-12-18],
                uploaded_bytes: 0,
                removed_bytes: 950,
                removed_objects: 3,
                removed_by_operator_bytes: 950,
                removed_for_space_bytes: 0
              }
            ]} = sorted_days(binding, ~D[2026-12-17], ~D[2026-12-18])

    # A row that goes away takes its figures along.
    second = archived_entry(ctx, binding, uploaded, 1)
    assert kept_total(binding) == %{stream => {second.media_bytes, 3, 1}}

    Repo.query!("DELETE FROM platform.camera_recording_catalog WHERE id = ANY($1)", [
      Enum.map([entry, second], &Ecto.UUID.dump!(&1.id))
    ])

    assert kept_total(binding) == %{}
    assert kept_uploads(binding) == %{}
    assert {:ok, []} = sorted_days(binding, ~D[2026-12-17], ~D[2026-12-18])
  end

  test "the recount corrects totals that no longer match the recordings", ctx do
    [binding] = separate_bindings(ctx, 1)
    uploaded = ~U[2026-12-17 10:20:30.000000Z]
    stream = {ctx.source.id, ctx.profile.id}
    [first, _second] = for index <- 0..1, do: archived_entry(ctx, binding, uploaded, index)
    size = first.media_bytes
    total = %{stream => {2 * size, 6, 2}}

    assert {:ok, streams} = ArchiveTotals.streams()
    assert stream in streams
    assert ArchiveTotals.recount(stream) == {:ok, []}

    Repo.query!(
      "UPDATE platform.camera_archive_totals SET bytes = bytes + 1000, copies = 5 WHERE archive_binding_id = $1",
      [Ecto.UUID.dump!(binding.id)]
    )

    assert ArchiveTotals.recount(stream) ==
             {:ok, [%{archive_binding_id: binding.id, bytes: -1000, objects: 0, copies: -3}]}

    assert kept_total(binding) == total

    Repo.query!("DELETE FROM platform.camera_archive_totals WHERE archive_binding_id = $1", [
      Ecto.UUID.dump!(binding.id)
    ])

    assert {:ok, [%{bytes: missing, copies: 2}]} = ArchiveTotals.recount(stream)
    assert missing == 2 * size
    assert kept_total(binding) == total

    # A receipt whose recording has no catalog entry still takes space.
    receipt(
      ctx,
      binding,
      %{
        first
        | id: Ecto.UUID.generate(),
          block_key: digest("uncataloged"),
          recording_block_id: nil
      },
      uploaded,
      400
    )

    assert {:ok, changed} = ArchiveTotals.recount_uncataloged()

    assert %{bytes: 400, objects: 1, copies: 1} =
             Enum.find(changed, &(&1.archive_binding_id == binding.id))

    assert {:ok, usage} = ArchiveCapacity.usage(binding.id, ~U[2026-12-18 00:00:00.000000Z])
    assert usage.stored_bytes == 2 * size + 400
    assert usage.pinned_bytes == 400
  end

  test "usage tells apart footage that cannot be overwritten, and goes back to an earlier hour",
       ctx do
    [binding] = separate_bindings(ctx, 1)
    now = ~U[2026-12-18 00:00:00.000000Z]
    at = fn hours -> DateTime.shift(now, hour: -hours) end

    [quarantined, refused, held, deleted, queued, after_hold] =
      for {hours, index} <- Enum.with_index([30, 29, 28, 27, 26, 25]),
          do: archived_entry(ctx, binding, at.(hours), index)

    size = held.media_bytes

    change_row(
      quarantined,
      "local_state = 'quarantined', quarantine_reason = 'binding_compromised', " <>
        "quarantine_receipt = '{}'::jsonb, quarantined_bytes = 50, quarantine_binding_id = '#{binding.id}'"
    )

    change_row(refused, "archive_last_error_class = 'blocked_by_provider'")

    # A block that starts well over ten minutes before the hold still belongs to it.
    change_row(
      held,
      "timeline_start_us = timeline_start_us - 7200000000"
    )

    {:ok, hold} =
      RecordingHolds.place_hold(
        %{
          camera_source_id: ctx.source.id,
          start_us: held.timeline_start_us,
          end_us: held.timeline_end_us,
          kind: :investigation,
          reason: "invented incident"
        },
        Keyword.put(ctx.opts, :now, at.(20))
      )

    assert hold.state == :accepted

    change_row(
      deleted,
      "archive_state = 'deleted', archive_deleted_reason = 'object_capacity', archive_state_at = '#{at.(3)}'"
    )

    change_row(queued, "archive_state = 'pending', archived_at = NULL")

    assert {:ok, [row]} = RecordingUsage.archive(binding.id, now)

    assert %{
             stored_bytes: stored,
             stored_copies: 4,
             quarantined_bytes: 50,
             quarantined_copies: 1,
             blocked_bytes: ^size,
             held_bytes: ^size,
             held_copies: 1,
             queued_bytes: ^size,
             queued_copies: 1,
             pinned_bytes: pinned
           } = row

    assert stored == 50 + 3 * size
    assert pinned == 50 + 2 * size

    # Four hours ago the deleted copy was there. A day ago nothing was held, and
    # 26 hours ago the last copy was not uploaded yet.
    for {hours, copies, held_copies} <- [{4, 5, 1}, {24, 5, 0}, {26, 4, 0}] do
      assert {:ok, [then]} = RecordingUsage.archive(binding.id, at.(hours), at.(hours))
      assert {hours, then.stored_copies, then.held_copies} == {hours, copies, held_copies}
    end

    assert after_hold.archive_state == :verified

    # A hold that is released, and a deletion that starts, do not change what was
    # held before them.
    {:ok, _} =
      RecordingHolds.release_hold(
        hold.id,
        %{reason: "invented"},
        Keyword.put(ctx.opts, :now, at.(2))
      )

    {:ok, %{entry: %{archive_state: :deleting}}} =
      ArchiveRetention.begin(held, %{reason: :object_capacity}, at.(1))

    for {hours, copies, held_bytes, pinned_bytes} <- [
          {4, 5, size, pinned},
          {1, 4, 0, pinned - size}
        ] do
      assert {:ok, [then]} = RecordingUsage.archive(binding.id, at.(hours), at.(hours))

      assert {hours, then.stored_copies, then.held_bytes, then.pinned_bytes} ==
               {hours, copies, held_bytes, pinned_bytes}
    end
  end

  test "usage of a recorder and the backlog count each block by what still keeps it", ctx do
    [binding] = separate_bindings(ctx, 1)
    storage_id = ctx.claim.storage_id
    now = DateTime.utc_now()
    {:ok, backlog_before} = RecordingUsage.backlog()

    sealed_at = DateTime.shift(now, hour: -1)

    [archived, queued, local_only, deleted, missing, gone, elsewhere, quarantined] =
      for index <- 0..7 do
        ctx
        |> archived_entry(binding, sealed_at, index)
        |> change_row("sealed_at = '#{sealed_at}', media_bytes = #{100 * Integer.pow(2, index)}")
      end

    # Both copies of `gone` were being deleted when the hold was placed, so it cannot
    # keep that block.
    change_row(gone, "local_state = 'reclaiming', archive_state = 'deleting'")

    {:ok, _hold} =
      RecordingHolds.place_hold(
        %{
          camera_source_id: ctx.source.id,
          start_us: archived.timeline_start_us,
          end_us: gone.timeline_end_us,
          kind: :investigation,
          reason: "invented incident"
        },
        ctx.opts
      )

    change_row(gone, "local_state = 'present', archive_state = 'not_required'")

    change_row(
      queued,
      "archive_state = 'pending', sealed_at = '#{DateTime.shift(now, minute: -5)}'"
    )

    change_row(local_only, "archive_state = 'not_required'")
    change_row(deleted, "archive_state = 'deleted', archive_deleted_reason = 'object_retention'")
    change_row(missing, "archive_state = 'missing'")
    change_row(elsewhere, "local_state = 'reclaimed'")

    change_row(
      quarantined,
      "local_state = 'quarantined', quarantine_reason = 'unattributable', " <>
        "quarantine_receipt = '{}'::jsonb, quarantined_bytes = 7, archive_state = 'failed_terminal'"
    )

    assert {:ok, [local]} = RecordingUsage.local(storage_id)

    assert local == %{
             storage_id: storage_id,
             present_blocks: 6,
             present_bytes: 100 + 200 + 400 + 800 + 1600 + 3200,
             unarchived_blocks: 2,
             unarchived_bytes: 200 + 1600,
             local_only_bytes: 400 + 3200,
             after_archive_blocks: 1,
             after_archive_bytes: 800,
             oldest_after_archive_at: sealed_at,
             quarantined_blocks: 1,
             quarantined_bytes: 7,
             held_blocks: 4,
             held_bytes: 200 + 400 + 800 + 1600,
             held_local_only_bytes: 400,
             held_after_archive_bytes: 800,
             held_missing: 1
           }

    assert {:ok, recent} = RecordingUsage.recent(now)

    assert [%{blocks_15m: 1, bytes_15m: 200, blocks_6h: 7, bytes_6h: 12_700} = recorded] =
             Enum.filter(recent, &(&1.storage_id == storage_id))

    assert recorded.oldest_sealed_at == sealed_at

    {:ok, backlog} = RecordingUsage.backlog()
    added = fn key -> Map.fetch!(backlog, key) - Map.fetch!(backlog_before, key) end

    assert %{
             unarchived_count: 2,
             unarchived_bytes: 207,
             pending_count: 1,
             failed_terminal_count: 1,
             missing_count: 1,
             quarantined_count: 1,
             quarantined_bytes: 7,
             unattributable_count: 1
           } =
             Map.new(
               ~w(unarchived_count unarchived_bytes pending_count failed_terminal_count
                  missing_count quarantined_count quarantined_bytes unattributable_count)a,
               &{&1, added.(&1)}
             )

    assert {:ok, health} = RecordingHealth.summary(actor: ctx.opts[:actor])
    assert missing.id in Enum.map(health.missing_archive_entries, & &1.id)
    assert quarantined.id in Enum.map(health.quarantined_entries, & &1.id)

    assert {:ok, uploaded} =
             RecordingUsage.archived_since(storage_id, DateTime.shift(now, hour: -2))

    assert uploaded == archived.media_bytes + elsewhere.media_bytes
    assert {:ok, 0} = RecordingUsage.archived_since(storage_id, now)
  end

  defp separate_bindings(ctx, count) do
    for _ <- 1..count do
      reference = Ecto.UUID.generate()

      register_binding(ctx, %{
        Fixtures.archive_destination(reference)
        | "bucket" => "example-#{reference}"
      })
    end
  end

  # {bytes, objects, copies} per camera stream, without the ones that hold nothing.
  defp kept_total(binding) do
    for [camera, profile | figures] <-
          Repo.query!(
            """
            SELECT camera_source_id::text, stream_profile_id::text, bytes, objects, copies
            FROM platform.camera_archive_totals WHERE archive_binding_id = $1
            """,
            [Ecto.UUID.dump!(binding.id)]
          ).rows,
        figures != [0, 0, 0],
        into: %{},
        do: {{camera, profile}, List.to_tuple(figures)}
  end

  defp kept_uploads(binding) do
    for [camera, profile, hour | figures] <-
          Repo.query!(
            """
            SELECT camera_source_id::text, stream_profile_id::text, hour,
                   uploaded_bytes, uploaded_objects, uploaded_copies
            FROM platform.camera_archive_hours WHERE archive_binding_id = $1
            """,
            [Ecto.UUID.dump!(binding.id)]
          ).rows,
        figures != [0, 0, 0],
        into: %{},
        do: {{{camera, profile}, hour}, List.to_tuple(figures)}
  end

  defp sorted_days(binding, from, to) do
    with {:ok, days} <- RecordingUsage.days(binding.id, from, to) do
      moved = Enum.filter(days, &(&1.uploaded_bytes + &1.removed_bytes > 0))
      {:ok, Enum.sort_by(moved, & &1.date, Date)}
    end
  end

  defp receipt(ctx, binding, entry, verified_at, length) do
    key = "recordings/v1/#{entry.storage_id}/#{entry.block_key}/media.m4s"

    {:ok, receipt} =
      NVRArchiveReceipt.record(
        binding.id,
        Jason.encode!(%{
          "version" => 2,
          "storage_id" => entry.storage_id,
          "block_key" => entry.block_key,
          "destination_sha256" => binding.destination_sha256,
          "verified_at_ms" => DateTime.to_unix(verified_at, :millisecond),
          "objects" => [
            %{
              "name" => "media.m4s",
              "key" => key,
              "length" => length,
              "sha256" => String.duplicate("a", 64),
              "etag" => "\"example-etag\"",
              "version_id" => nil
            }
          ]
        }),
        %{recording_block_id: entry.recording_block_id},
        ctx.opts
      )

    on_exit(fn ->
      id = Ecto.UUID.dump!(receipt.id)

      Repo.query!(
        "UPDATE platform.camera_recording_catalog SET nvr_archive_receipt_id = NULL WHERE nvr_archive_receipt_id = $1",
        [id]
      )

      Repo.query!("DELETE FROM platform.camera_nvr_archive_receipts WHERE id = $1", [id])
    end)

    change_row(entry, "nvr_archive_receipt_id = '#{receipt.id}'")
  end

  # Turns event capture on for one test and removes the events it queues.
  defp capture_recording_events(ctx) do
    %{rows: [[previous]]} =
      Repo.query!("SELECT enabled FROM platform.camera_recording_event_settings")

    source = ctx.source.id

    on_exit(fn ->
      Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = $1", [previous])

      Repo.query!(
        "DELETE FROM platform.camera_recording_event_outbox WHERE payload->>'camera_source_id' = $1",
        [source]
      )
    end)

    Repo.query!("UPDATE platform.camera_recording_event_settings SET enabled = true")
  end

  defp queued_events(ctx) do
    List.flatten(
      Repo.query!(
        "SELECT payload FROM platform.camera_recording_event_outbox WHERE payload->>'camera_source_id' = $1 ORDER BY id",
        [ctx.source.id]
      ).rows
    )
  end

  defp clear_queued_events(ctx) do
    Repo.query!(
      "DELETE FROM platform.camera_recording_event_outbox WHERE payload->>'camera_source_id' = $1",
      [ctx.source.id]
    )
  end

  defp catalog_rows(entries) do
    Repo.query!(
      "SELECT to_jsonb(c) FROM platform.camera_recording_catalog c WHERE id = ANY($1) ORDER BY id",
      [Enum.map(entries, &Ecto.UUID.dump!(&1.id))]
    ).rows
  end

  # A replay request whose window holds exactly the instants first..last.
  defp window(event_type, first, last, fields \\ %{}) do
    %{"request_id" => Ecto.UUID.generate()}
    |> Map.merge(fields)
    |> Map.merge(%{
      "event_type" => event_type,
      "from" => DateTime.to_iso8601(first),
      "to" => last |> DateTime.add(1, :microsecond) |> DateTime.to_iso8601()
    })
    |> Jason.encode!()
  end

  # Changes a catalog entry without the actions, which do not allow every change.
  defp change_row(entry, assignments) do
    Repo.query!(
      "UPDATE platform.camera_recording_catalog SET #{assignments} WHERE id = $1",
      [Ecto.UUID.dump!(entry.id)]
    )

    Ash.get!(RecordingCatalogEntry, entry.id,
      actor: SystemActor.system(:camera_archive_totals_test),
      not_found_error?: false
    )
  end

  defp archived_entry(ctx, binding, archived_at, index) do
    {:ok, block} = RecorderOwnership.reserve_block(ctx.owner, ctx.claim, @clock, ctx.opts)

    {:ok, entry} =
      RecordingBlocks.freeze_and_catalog(
        ctx.owner,
        ctx.claim,
        block,
        Fixtures.recording_descriptor(block),
        %{
          first_unit_pts: index * 900_000,
          first_unit_received_at: DateTime.shift(~U[2026-11-18 03:00:00.000000Z], minute: index),
          policy_storage: :local_and_archive,
          archive_binding_id: binding.id
        },
        ctx.opts
      )

    entry
    |> Ash.Changeset.for_update(:transition_archive_state, %{
      archive_state: :verified,
      archive_state_at: archived_at,
      archived_at: archived_at,
      archive_binding_id: binding.id
    })
    |> Ash.update!(ctx.opts)
  end

  defp disposition_steps(entry) do
    List.flatten(
      Repo.query!(
        "SELECT step FROM platform.camera_recording_dispositions WHERE catalog_entry_id = $1 ORDER BY inserted_at",
        [Ecto.UUID.dump!(entry.id)]
      ).rows
    )
  end

  defp close_recovery_during_query(ctx, query?, work) do
    handler = {__MODULE__, make_ref()}
    parent = self()
    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, _config ->
          if self() == parent and query?.(metadata.query) do
            File.write!(ctx.recovery.path, String.replace(ctx.recovery.ready, "ready", "closed"))
            send(parent, {:recovery_closed_during_query, handler})
          end
        end,
        nil
      )

    result = work.()
    assert_received {:recovery_closed_during_query, ^handler}
    :ok = :telemetry.detach(handler)
    result
  end

  defp bind(ctx, lease, binding),
    do: RecordingBlocks.bind_archive(lease, binding.id, binding.destination_sha256, ctx.opts)

  defp register_binding(ctx, input \\ Fixtures.archive_destination(Ecto.UUID.generate())) do
    {:ok, binding} = ArchiveBinding.register(input, ctx.opts)
    id = Ecto.UUID.dump!(binding.id)
    source = Ecto.UUID.dump!(ctx.source.id)

    on_exit(fn ->
      Repo.query!(
        """
        UPDATE platform.camera_recording_catalog
        SET archive_binding_id = NULL, quarantine_binding_id = NULL
        WHERE archive_binding_id = $1 OR quarantine_binding_id = $1
        """,
        [id]
      )

      Repo.query!(
        "DELETE FROM platform.camera_recording_blocks WHERE camera_source_id = $1 AND archive_binding_id = $2",
        [source, id]
      )

      Repo.query!("DELETE FROM platform.camera_archive_bindings WHERE id = $1", [id])

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_bindings WHERE id = $1",
                 [id]
               )
    end)

    binding
  end

  defp freeze(ctx, descriptor),
    do: RecordingBlocks.freeze(ctx.owner, ctx.claim, ctx.block, descriptor, ctx.opts)

  defp upload(ctx, ttl \\ 30_000),
    do: RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), ttl, ctx.opts)

  defp publish(ctx, lease),
    do:
      RecordingBlocks.with_current_upload(
        lease,
        fn _ -> Source.update_source(ctx.source, %{display_name: "upload fenced"}, ctx.opts) end,
        ctx.opts
      )

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  # The lease ends where the claim's lease_expires_at says, judged against the
  # database clock; ending it a second ago is the clock passing that bound.
  defp expire_recorder_lease!(claim) do
    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE platform.camera_recorder_claims " <>
                 "SET lease_expires_at = clock_timestamp() - interval '1 second' WHERE id = $1",
               [Ecto.UUID.dump!(claim.id)]
             )
  end
end
