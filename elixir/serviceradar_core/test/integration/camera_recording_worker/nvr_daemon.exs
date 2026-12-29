defmodule ServiceRadar.Test.CameraRecording.NVRDaemon do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import ServiceRadar.Test.CameraRecording.NVRFixtures
  import ServiceRadar.Test.CameraRecording.NVRPeers
  import ServiceRadar.Test.CameraRecording.RecordingFixtures

  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadar.Camera.RecorderClaim
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures
  alias ServiceRadarCoreElx.CameraRecording.NVRCapture
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.TestSupport.SyntheticCameraMedia
  alias ServiceRadarRecording.Storage

  require Ash.Query

  def assert_playback_after_restart(ctx) do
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

  def setup_nvr_release(base_dir) do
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

  def start_nvr_daemon(nvr) do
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
