defmodule ServiceRadar.Test.CameraRecording.NVRSealing do
  @moduledoc false

  import ExUnit.Assertions
  import ServiceRadar.Test.CameraRecording.NVRFixtures
  import ServiceRadar.Test.CameraRecording.NVRPeers
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures
  alias ServiceRadarCoreElx.CameraRecording.NVRCapture
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarRecordingMetadata.Descriptor

  def assert_seal_after_late_abort(ctx) do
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

  def assert_reply_after_deadline(ctx) do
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

  def assert_reply_queued_before_deadline(ctx) do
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

  def assert_recovery_reopens_before_reply(ctx) do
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

  def assert_fence_renewal_during_seal(ctx) do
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

  def assert_renewal_budget_floor(ctx) do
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
end
