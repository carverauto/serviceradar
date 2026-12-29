defmodule ServiceRadar.Test.CameraRecording.NVRTransport do
  @moduledoc false

  import ExUnit.Assertions
  import ServiceRadar.Test.CameraRecording.NVRFixtures
  import ServiceRadar.Test.CameraRecording.NVRPeers
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadarCoreElx.CameraRecording.NVRCapture

  def assert_transport_drop_keeps_fence(ctx) do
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
    _ =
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

  def assert_refusal_releases_fence(ctx) do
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

  def assert_core_abort_releases_fence(ctx) do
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

  def assert_queued_unit_on_caller_loss(ctx) do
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

  def assert_queued_unit_at_deadline(ctx) do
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
end
