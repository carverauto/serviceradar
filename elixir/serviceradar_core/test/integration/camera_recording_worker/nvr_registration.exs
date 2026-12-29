defmodule ServiceRadar.Test.CameraRecording.NVRRegistration do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import ServiceRadar.Test.CameraRecording.NVRFixtures
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.RecorderOwnership
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures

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

  def assert_received_time_basis(ctx) do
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

  def assert_unreadable_seal_left_for_reconciliation(ctx) do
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

  def assert_closed_gate_before_read(ctx) do
    capture = sealing_capture(ctx, owner(ctx, 30_000), &close_recovery_gate/0)

    assert_registration_refused(ctx, capture)
    refute_received {:nvr_descriptor_read, _}
  end

  def assert_closed_gate_during_read(ctx) do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _}, 5_000
    close_recovery_gate()
    {_descriptor, bytes} = capture.descriptor
    send(capture.nvr.peer, {:descriptor, 200, bytes})
    assert_registration_refused(ctx, capture)
  end

  def assert_closed_gate_during_policy_lookup(ctx) do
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

  def assert_closed_gate_during_freeze(ctx) do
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

  def assert_local_registration_without_policy(ctx) do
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

  def assert_descriptor_lease_timeout(ctx) do
    capture = sealing_capture(ctx, owner(ctx, 9_000))
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000

    assert {:ok, %{status: :sealed_local, catalog: {:unconfirmed, :timeout}, release: :released}} =
             Task.await(capture.task, 10_000)

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  def assert_lost_descriptor_response(ctx) do
    capture = sealing_capture(ctx)
    assert_receive {:nvr_descriptor_read, _request_line}, 5_000
    Process.exit(capture.nvr.peer, :kill)

    assert {:ok, %{status: :sealed_local, catalog: {:unregistered, :descriptor_unavailable}}} =
             Task.await(capture.task, 10_000)

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  def assert_policy_checkout_failure(ctx) do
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

  def assert_unconfirmed_durable_commit(ctx) do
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
end
