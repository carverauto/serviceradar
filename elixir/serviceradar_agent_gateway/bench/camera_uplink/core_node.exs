# Core side of the uplink bench: the real relay ingress, session and Membrane
# pipeline from the core-elx release. Only the database writes of the relay
# lifecycle are replaced, so the node needs no Postgres, NATS or credentials.

Code.require_file("node_stats.exs", __DIR__)

defmodule UplinkBench.RelayLifecycle do
  @moduledoc """
  Stands in for ServiceRadar.Camera.RelaySessionLifecycle, the only database
  access of a relay. Accepts everything and stores nothing.
  """

  def activate_session(_relay_session_id, _media_ingest_id, _attrs, _opts), do: {:ok, %{}}
  def heartbeat_session(_relay_session_id, _media_ingest_id, _attrs, _opts), do: {:ok, %{}}
  def close_session(_relay_session_id, _media_ingest_id, _attrs, _opts), do: {:ok, %{}}
  def fail_session(_relay_session_id, _media_ingest_id, _attrs, _opts), do: {:ok, %{}}
end

defmodule UplinkBench.Cameras do
  @moduledoc """
  Counts what core accepted, per camera, from the tag the generator puts into
  every frame. One ingress process writes one camera's counters. It makes the
  version odd while it writes, so that a snapshot never reads half a frame, which
  would look like a lost one.
  """

  alias UplinkBench.Histogram

  @table :uplink_bench_cameras
  @magic "SRUPLINK1"
  # The tag follows the parameter sets, well inside the first bytes of a frame.
  @tag_scope 256

  @received 1
  @first 2
  @next 3
  @repeated 4
  @bytes 5
  @version 6
  @histogram 6

  # The table lives as long as its owner, so a supervised process makes it.
  def child_spec(_opts), do: %{id: __MODULE__, start: {Agent, :start_link, [&create_table/0]}}

  defp create_table, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  def record(payload, blocked?) do
    now_us = System.os_time(:microsecond)
    {camera, number, due_us} = tag!(payload)
    counters = counters(camera, blocked?)
    next = :counters.get(counters, @next)
    :counters.add(counters, @version, 1)

    cond do
      next == 0 ->
        :counters.put(counters, @first, number)
        :counters.put(counters, @next, number + 1)

      number >= next ->
        :counters.put(counters, @next, number + 1)

      true ->
        :counters.add(counters, @repeated, 1)
    end

    :counters.add(counters, @received, 1)
    :counters.add(counters, @bytes, byte_size(payload))
    :counters.add(counters, @histogram + Histogram.bucket(now_us - due_us), 1)
    :counters.add(counters, @version, 1)
  end

  def snapshot do
    for {camera, blocked?, counters} <- :ets.tab2list(@table) do
      [received, first, next, repeated, bytes, _version | delay] = read(counters)

      %{
        camera: camera,
        blocked: blocked?,
        received: received,
        first: first,
        next: next,
        repeated: repeated,
        bytes: bytes,
        delay: delay
      }
    end
  end

  defp read(counters) do
    version = :counters.get(counters, @version)
    values = Enum.map(1..(@histogram + Histogram.bucket_count()), &:counters.get(counters, &1))

    if rem(version, 2) == 0 and :counters.get(counters, @version) == version do
      values
    else
      read(counters)
    end
  end

  defp counters(camera, blocked?) do
    case :ets.lookup(@table, camera) do
      [{^camera, _blocked?, counters}] ->
        counters

      [] ->
        counters = :counters.new(@histogram + Histogram.bucket_count(), [:atomics])
        true = :ets.insert_new(@table, {camera, blocked?, counters})
        counters
    end
  end

  defp tag!(payload) do
    scope = {0, min(byte_size(payload), @tag_scope)}
    {position, length} = :binary.match(payload, @magic, scope: scope)
    offset = position + length

    <<_before::binary-size(^offset), camera::binary-size(8), number::binary-size(16), due_us::binary-size(16),
      _rest::binary>> = payload

    {String.to_integer(camera, 16), String.to_integer(number, 16), String.to_integer(due_us, 16)}
  end
end

defmodule UplinkBench.MeasuredTracker do
  @moduledoc """
  The core session tracker with a counter behind it. A frame counts as accepted
  only after the real tracker has handed it to an active session's pipeline.

  A relay whose id starts with "blocked-" stops being served after
  `UPLINK_BLOCK_AFTER_FRAMES` frames, as if its consumer hung: its ingress process
  never answers again, while the lease is kept so that the stream stays open.
  """

  alias ServiceRadarCoreElx.CameraMediaSessionTracker
  alias UplinkBench.Cameras

  @lease_renewal_ms 10_000

  defdelegate open_session(attrs), to: CameraMediaSessionTracker
  defdelegate heartbeat(relay_session_id, media_ingest_id, attrs), to: CameraMediaSessionTracker
  defdelegate close_session(relay_session_id, media_ingest_id, attrs), to: CameraMediaSessionTracker
  defdelegate pipeline_down(relay_session_id, reason), to: CameraMediaSessionTracker

  def record_chunk(relay_session_id, media_ingest_id, attrs) do
    blocked? = String.starts_with?(relay_session_id, "blocked-")

    if blocked? and attrs.sequence > block_after(), do: block(relay_session_id, media_ingest_id, attrs.sequence)

    case CameraMediaSessionTracker.record_chunk(relay_session_id, media_ingest_id, attrs) do
      {:ok, %{status: "active"}} = accepted ->
        Cameras.record(attrs.payload, blocked?)
        accepted

      other ->
        other
    end
  end

  defp block_after, do: Application.fetch_env!(:serviceradar_core_elx, :uplink_block_after_frames)

  defp block(relay_session_id, media_ingest_id, sequence) do
    Process.sleep(@lease_renewal_ms)
    {:ok, _session} = CameraMediaSessionTracker.heartbeat(relay_session_id, media_ingest_id, %{last_sequence: sequence})
    block(relay_session_id, media_ingest_id, sequence)
  end
end

defmodule UplinkBench.Echo do
  @moduledoc "Returns each round trip message to the gateway node that sent it."

  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_info({:uplink_ping, from, due_us}, state) do
    send(from, {:uplink_pong, due_us})
    {:noreply, state}
  end
end

defmodule UplinkBench.Pipelines do
  @moduledoc """
  Core accepts a frame by sending it to the relay's pipeline process, so frames
  can queue there after they were counted. These lengths show whether they do.
  """

  def queues do
    lengths =
      for {_relay_session_id, pid, _media_ingest_id} <- :ets.tab2list(:camera_relay_pipelines),
          {:message_queue_len, length} <- [Process.info(pid, :message_queue_len)],
          do: length

    %{pipelines: length(lengths), pipeline_queue_max: Enum.max(lengths, fn -> 0 end)}
  end
end

for app <- [:logger, :telemetry, :phoenix_pubsub, :membrane_core, :protobuf, :bandit, :jason] do
  {:ok, _started} = Application.ensure_all_started(app)
end

Application.put_env(:serviceradar_core_elx, :camera_relay_session_lifecycle, UplinkBench.RelayLifecycle)
Application.put_env(:serviceradar_core_elx, :camera_media_session_tracker_module, UplinkBench.MeasuredTracker)

Application.put_env(
  :serviceradar_core_elx,
  :uplink_block_after_frames,
  "UPLINK_BLOCK_AFTER_FRAMES" |> System.get_env("250") |> String.to_integer()
)

UplinkBench.Node.run!(
  "core",
  [
    UplinkBench.Cameras,
    {Phoenix.PubSub, name: ServiceRadar.PubSub},
    ServiceRadar.Camera.RelayHosts,
    {Task.Supervisor, name: ServiceRadarCoreElx.CameraRelay.ViewerRegistry.TaskSupervisor},
    ServiceRadarCoreElx.CameraRelay.ViewerRegistry,
    ServiceRadarCoreElx.CameraRelay.PipelineManager,
    ServiceRadarCoreElx.CameraMediaSessionTracker,
    {Registry, keys: :unique, name: ServiceRadarCoreElx.CameraMediaIngressRegistry},
    ServiceRadarCoreElx.CameraMediaIngressSupervisor,
    UplinkBench.Echo
  ],
  fn -> Map.put(UplinkBench.Pipelines.queues(), :cameras, UplinkBench.Cameras.snapshot()) end
)
