defmodule ServiceRadar.Test.CameraRecording.NVRLifecycle do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import ServiceRadar.Test.CameraRecording.NVRDaemon
  import ServiceRadar.Test.CameraRecording.NVRFixtures
  import ServiceRadar.Test.CameraRecording.NVRPeers
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.RecordingControl
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures
  alias ServiceRadarCoreElx.CameraRecording.NVRCapture
  alias ServiceRadarCoreElx.CameraRecording.NVRWorker
  alias ServiceRadarCoreElx.CameraRecording.Supervisor, as: RecordingSupervisor
  alias ServiceRadarCoreElx.CameraRecording.Workers
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager

  def assert_failed_drain_releases_fence(ctx) do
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

  def assert_administrative_drain(ctx) do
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
    _ =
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

  def assert_rejects_excessive_timeout(ctx) do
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

  def assert_abort_closes_owned_relay(ctx) do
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

  def assert_failure_closes_hosted_relay(ctx) do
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

  def assert_release_before_worker_exit(ctx) do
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
end
