# Only this serial lane provides Core Elx, the NVR release and the media tools.
Code.require_file("camera_recording_worker/recording_fixtures.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_peers.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_fixtures.exs", __DIR__)
Code.require_file("camera_recording_worker/local_capture.exs", __DIR__)
Code.require_file("camera_recording_worker/local_storage.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_daemon.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_transport.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_sealing.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_lifecycle.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_registration.exs", __DIR__)
Code.require_file("camera_recording_worker/nvr_checkout.exs", __DIR__)
Code.require_file("camera_recording_worker/archive_commit.exs", __DIR__)

defmodule ServiceRadar.Camera.RecordingWorkerIntegrationTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraRecording.NVRFixtures, only: [sealing_capture: 3]

  import ServiceRadar.Test.CameraRecording.RecordingFixtures,
    only: [catalog_entries: 1, owner: 2, recorder_claim: 1, recording_blocks: 1]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Test.CameraRecording.ArchiveCommit
  alias ServiceRadar.Test.CameraRecording.LocalCapture
  alias ServiceRadar.Test.CameraRecording.LocalStorage
  alias ServiceRadar.Test.CameraRecording.NVRCheckout
  alias ServiceRadar.Test.CameraRecording.NVRDaemon
  alias ServiceRadar.Test.CameraRecording.NVRLifecycle
  alias ServiceRadar.Test.CameraRecording.NVRRegistration
  alias ServiceRadar.Test.CameraRecording.NVRSealing
  alias ServiceRadar.Test.CameraRecording.NVRTransport
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures
  alias ServiceRadarCoreElx.CameraRecording.ContinuousManager
  alias ServiceRadarCoreElx.CameraRecording.RecorderRenewal
  alias ServiceRadarCoreElx.CameraRecording.Supervisor, as: RecordingSupervisor
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry
  alias ServiceRadarCoreElx.TestSupport.SyntheticCameraMedia
  alias ServiceRadarRecording.Storage

  @moduletag :integration
  @moduletag :tmp_dir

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
    LocalCapture.assert_one_shot_freeze(ctx)
  end

  test "losing the one-shot caller stops recording while preserving local bytes and its viewer",
       ctx do
    LocalCapture.assert_caller_loss_preserves_viewer(ctx)
  end

  test "one-shot deadline includes a stalled start and survives loss of its caller", ctx do
    LocalCapture.assert_stalled_start_obeys_deadline(ctx)
  end

  test "one-shot admission cannot bypass installed opt-in or durable stop", ctx do
    LocalCapture.assert_admission_guards(ctx)
  end

  test "recorder retains ingest after viewer release and seals real media under its own lease",
       ctx do
    LocalCapture.assert_recorder_retains_ingest(ctx)
  end

  test "finite local capacity seals committed fragments and leaves live delivery running", ctx do
    LocalCapture.assert_finite_capacity_seal(ctx)
  end

  test "administrative stop drains and seals the recorder without renewing or interrupting its viewer",
       ctx do
    LocalCapture.assert_administrative_stop(ctx)
  end

  test "an expired real consumer lease admits no queued work or readable receipt", ctx do
    LocalStorage.assert_expired_consumer_refused(ctx)
  end

  test "missing or misbound storage refuses startup before recorder authority and leaves live delivery",
       ctx do
    LocalStorage.assert_storage_binding_required(ctx)
  end

  test "a changed marker stops recording without a new receipt or freeze and preserves live delivery",
       ctx do
    LocalStorage.assert_marker_change_stops_recording(ctx)
  end

  test "marker replacement across freeze keeps the end-of-stream receipt and refuses current reads",
       ctx do
    LocalStorage.assert_end_of_stream_receipt_retained(ctx)
  end

  test "marker replacement across freeze keeps the finite-capacity receipt and refuses current reads",
       ctx do
    LocalStorage.assert_capacity_receipt_retained(ctx)
  end

  test "NVRCapture.once_source streams bounded relay media into serviceradar_nvr, retains decodable fMP4 across restart, and catalogs the sealed block",
       ctx do
    NVRDaemon.assert_playback_after_restart(ctx)
  end

  test "NVRCapture mid-stream transport drop returns uncertain without retrying, failing over, or releasing the active recorder fence",
       ctx do
    NVRTransport.assert_transport_drop_keeps_fence(ctx)
  end

  test "NVRCapture treats an NVR refusal mid-stream as definite, releasing the recorder fence for the next capture",
       ctx do
    NVRTransport.assert_refusal_releases_fence(ctx)
  end

  test "NVRCapture treats a capture Core aborts before the end marker as definite, releasing the recorder fence",
       ctx do
    NVRTransport.assert_core_abort_releases_fence(ctx)
  end

  test "NVRCapture registers a verified seal after a late Core abort", ctx do
    NVRSealing.assert_seal_after_late_abort(ctx)
  end

  test "NVRCapture delivers a verified reply processed after its capture deadline", ctx do
    NVRSealing.assert_reply_after_deadline(ctx)
  end

  test "NVRCapture registers a verified reply queued behind a timeout interrupt before the deadline",
       ctx do
    NVRSealing.assert_reply_queued_before_deadline(ctx)
  end

  test "NVRCapture registers the seal when recovery reopens before the reply", ctx do
    NVRSealing.assert_recovery_reopens_before_reply(ctx)
  end

  test "NVRCapture keeps a capture uncertain when its caller dies while a unit is queued before the end marker, holding the recorder fence",
       ctx do
    NVRTransport.assert_queued_unit_on_caller_loss(ctx)
  end

  test "NVRCapture keeps a capture uncertain when a queued unit meets the capture deadline before the end marker, holding the recorder fence",
       ctx do
    NVRTransport.assert_queued_unit_at_deadline(ctx)
  end

  test "NVRCapture refuses a clean seal when the relay drain fails after a bound and releases the recorder fence",
       ctx do
    NVRLifecycle.assert_failed_drain_releases_fence(ctx)
  end

  test "NVRCapture administrative stop drains admitted units, seals them, and releases the recorder fence",
       ctx do
    NVRLifecycle.assert_administrative_drain(ctx)
  end

  test "NVRCapture rejects a capture timeout beyond the NVR client limit before taking the recorder fence",
       ctx do
    NVRLifecycle.assert_rejects_excessive_timeout(ctx)
  end

  # The worker renews at half the remaining capture time, so before the deadline
  # it runs renewals with sub-second database budgets, and one may overrun. An
  # overrun is a legal production outcome that drops only the worker's own
  # connection; in the shared sandbox it would drop the connection every process
  # in the test shares. Unboxed, each process holds its own connection.
  @tag sandbox: :unboxed
  test "NVRCapture keeps renewing the recorder fence after a bound while the NVR seal response is outstanding",
       ctx do
    NVRSealing.assert_fence_renewal_during_seal(ctx)
  end

  test "NVRCapture.once_source closes only a relay it opened when capture aborts before recorder start",
       ctx do
    NVRLifecycle.assert_abort_closes_owned_relay(ctx)
  end

  test "NVRCapture.once_source closes a relay it opened when capture fails after the relay is hosted",
       ctx do
    NVRLifecycle.assert_failure_closes_hosted_relay(ctx)
  end

  test "NVRCapture skips fence renewals that would run under the budget floor in its last seconds and still seals",
       ctx do
    NVRSealing.assert_renewal_budget_floor(ctx)
  end

  test "NVRCapture catalogs a sealed block under its live recorder claim with the received time basis",
       ctx do
    NVRRegistration.assert_received_time_basis(ctx)
  end

  test "NVRCapture leaves a sealed block it cannot read back to the reconciler and still releases its claim",
       ctx do
    NVRRegistration.assert_unreadable_seal_left_for_reconciliation(ctx)
  end

  test "NVRCapture preserves the seal when recovery closes before descriptor read", ctx do
    NVRRegistration.assert_closed_gate_before_read(ctx)
  end

  test "NVRCapture refuses the freeze when recovery closes during the descriptor read", ctx do
    NVRRegistration.assert_closed_gate_during_read(ctx)
  end

  test "NVRCapture refuses the freeze when recovery closes during the policy read", ctx do
    NVRRegistration.assert_closed_gate_during_policy_lookup(ctx)
  end

  @tag sandbox: :unboxed
  test "NVRCapture withholds registration success when recovery closes during freeze", ctx do
    NVRRegistration.assert_closed_gate_during_freeze(ctx)
  end

  test "NVRCapture registers a slow descriptor locally when the camera has no policy", ctx do
    NVRRegistration.assert_local_registration_without_policy(ctx)
  end

  test "NVRCapture skips registration when the held lease only covers cleanup", ctx do
    # Let the worker attach and stream before holding the seal until the cleanup
    # window. A recorder renewal cannot extend the ingest owner's lease.
    ingest = owner(ctx, 12_000)
    remaining_ms = DateTime.diff(ingest.lease_expires_at, ingest.database_now, :millisecond)

    cleanup_at =
      System.monotonic_time(:millisecond) + remaining_ms - RecorderRenewal.teardown_ms()

    capture =
      sealing_capture(ctx, ingest, fn ->
        assert_receive :nvr_sealing_peer_request_complete, 5_000
        Process.sleep(max(0, cleanup_at - System.monotonic_time(:millisecond)))
      end)

    assert {:ok,
            %{status: :sealed_local, catalog: {:unregistered, :registration_cleanup_reserve}}} =
             Task.await(capture.task)

    refute_received {:nvr_descriptor_read, _}
    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  test "NVRCapture releases its claim when the descriptor read exhausts its lease budget", ctx do
    NVRRegistration.assert_descriptor_lease_timeout(ctx)
  end

  test "NVRCapture reports a lost descriptor response before freeze as unregistered", ctx do
    NVRRegistration.assert_lost_descriptor_response(ctx)
  end

  test "NVRCapture keeps the seal and releases the claim when policy checkout exits", ctx do
    NVRRegistration.assert_policy_checkout_failure(ctx)
  end

  @tag sandbox: :unboxed
  test "NVRCapture reports an unconfirmed commit even when the catalog entry is durable", ctx do
    NVRRegistration.assert_unconfirmed_durable_commit(ctx)
  end

  @tag sandbox: :unboxed
  test "NVRCapture delivers its receipt when a pool shuts down during freeze checkout", ctx do
    NVRCheckout.assert_checkout_pool_shutdown(ctx)
  end

  @tag sandbox: :unboxed
  test "NVRCapture cuts off queued registration in time to release its claim", ctx do
    NVRCheckout.assert_queued_registration_cutoff(ctx)
  end

  test "NVRCapture delivers the receipt while release is still waiting for checkout", ctx do
    NVRCheckout.assert_receipt_during_blocked_release(ctx)
  end

  @tag sandbox: :unboxed
  test "NVRCapture reports blocked release, requests relay close and permits capture after expiry",
       ctx do
    NVRCheckout.assert_capture_after_lease_expiry(ctx)
  end

  test "NVRCapture reports the verified seal and claim release before a delayed worker exits",
       ctx do
    NVRLifecycle.assert_release_before_worker_exit(ctx)
  end

  describe "ArchiveBlockJob transactional commit" do
    test "records NVRArchiveReceipt and marks RecordingCatalogEntry verified in one transaction",
         ctx do
      ArchiveCommit.assert_receipt_and_catalog_committed(ctx)
    end

    test "rolls back NVRArchiveReceipt atomically when the catalog verified update fails", ctx do
      ArchiveCommit.assert_receipt_rollback(ctx)
    end

    test "refuses an identical retained receipt on Transition 8 re-archive and returns entry to missing",
         ctx do
      ArchiveCommit.assert_retained_receipt_not_reused(ctx)
    end

    test "marks entry failed_terminal and discards when NVRArchiveReceipt conflicts with retained receipt",
         ctx do
      ArchiveCommit.assert_conflicting_receipt_terminal(ctx)
    end
  end
end
