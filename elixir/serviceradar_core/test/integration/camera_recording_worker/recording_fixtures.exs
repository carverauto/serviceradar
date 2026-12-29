defmodule ServiceRadar.Test.CameraRecording.RecordingFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ConsumerLease
  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadar.Camera.RecorderClaim
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Repo
  alias ServiceRadarCoreElx.CameraRecording.Supervisor, as: RecordingSupervisor
  alias ServiceRadarCoreElx.CameraRecording.Worker
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry
  alias ServiceRadarCoreElx.TestSupport.SyntheticCameraMedia
  alias ServiceRadarRecording.Spool

  require Ash.Query

  @replaced_marker "00000000-0000-4000-8000-000000000099\n"

  def recording_blocks(ctx) do
    RecordingBlock
    |> Ash.Query.filter(camera_source_id == ^ctx.source.id)
    |> Ash.read!(actor: ctx.actor)
  end

  def await_capture(probe, deadline) do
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

  def owner(ctx, ttl) do
    {:ok, owner} =
      IngestOwnership.acquire(ctx.source.id, ctx.profile.id, Ecto.UUID.generate(), ttl,
        actor: ctx.actor
      )

    {:ok, owner} = IngestOwnership.bind_relay(owner, ctx.relay.id, actor: ctx.actor)
    owner
  end

  def start_worker(ctx, owner, opts \\ []) do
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

  def consumers(owner, actor) do
    {:ok, consumers} =
      ConsumerLease
      |> Ash.Query.filter(ingest_owner_id == ^owner.id and owner_epoch == ^owner.epoch)
      |> Ash.read(actor: actor)

    consumers
  end

  def recorder_claim(ctx) do
    RecorderClaim
    |> Ash.Query.filter(relay_session_id == ^ctx.relay.id)
    |> Ash.read_one!(actor: ctx.actor)
  end

  def await_progress(worker, sequence, attempts \\ 100)
  def await_progress(_worker, _sequence, 0), do: flunk("recorder did not make bounded progress")

  def await_progress(worker, sequence, attempts) do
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

  def assert_live_delivery(ctx, unit) do
    viewer = "synthetic-observer"
    :ok = RelayPubSub.subscribe_viewer(ctx.relay.id, viewer)
    :ok = RelayPubSub.viewer_join(ctx.relay.id, viewer)
    :sys.get_state(ViewerRegistry)
    send(ctx.pipeline, {:media_chunk, unit})
    sequence = unit.sequence
    assert_receive {:camera_relay_viewer_chunk, %{sequence: ^sequence}}, 1_000
    assert Process.alive?(ctx.pipeline)
  end

  def capture_freeze_marker_replacement(root) do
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

  def capture_recorder_release(delay_ms) do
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

  def detach_freeze_hook(handler_id) do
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

  def assert_packet_count(snapshot, directory, expected) do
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

  def catalog_entries(storage_id) do
    RecordingCatalogEntry
    |> Ash.Query.filter(storage_id == ^storage_id)
    |> Ash.read!(actor: SystemActor.system(:camera_recording_test))
  end
end
