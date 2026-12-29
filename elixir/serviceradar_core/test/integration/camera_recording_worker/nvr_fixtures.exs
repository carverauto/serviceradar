defmodule ServiceRadar.Test.CameraRecording.NVRFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ServiceRadar.Test.CameraRecording.NVRPeers
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.RecorderOwnership
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures
  alias ServiceRadarCoreElx.CameraRecording.NVRCapture
  alias ServiceRadarRecordingMetadata.Descriptor

  def close_recovery_gate do
    gate = Application.fetch_env!(:serviceradar_core, :nvr_recovery_gate)
    File.write!(gate.path, "closed")
  end

  def assert_registration_refused(ctx, capture, reason \\ :nvr_recovery_closed) do
    assert {:ok, receipt} = Task.await(capture.task)
    assert receipt.status == :sealed_local
    assert receipt.catalog == {:unregistered, reason}
    assert receipt.release == :released

    assert [%{state: :open_local, descriptor: nil}] = recording_blocks(ctx)
    assert catalog_entries(capture.nvr.storage_id) == []
    assert recorder_claim(ctx).state == :released
  end

  def registering_capture(capture, answer) do
    {_descriptor, bytes} = capture.descriptor
    {status, body} = answer.(bytes)
    send(capture.nvr.peer, {:descriptor, status, body})
    assert {:ok, receipt} = Task.await(capture.task, 10_000)
    Map.put(capture, :receipt, receipt)
  end

  def sealing_capture(ctx), do: sealing_capture(ctx, owner(ctx, 30_000))

  def sealing_capture(ctx, owner, before_seal \\ fn -> :ok end) do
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

  def await_nvr_worker_attached(owner) do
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

  def start_fake_nvr_capture(ctx, nvr, max_frames, timeout_ms \\ 8_000) do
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

  def await_sender_blocked_in_pull(worker) do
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

  def await_worker_message(worker, matches?) do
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
  def fake_nvr_member(ctx, name, start_peer) do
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
end
