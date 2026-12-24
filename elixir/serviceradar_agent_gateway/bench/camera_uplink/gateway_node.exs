# Gateway side of the uplink bench: the gateway release's mTLS listener, identity
# check, interceptors, forwarder and today's CameraMediaServer, plus the prototype
# StreamMedia service. Needs only certificates and a core bench node.

Code.require_file("node_stats.exs", __DIR__)

for app <- [:logger, :telemetry, :protobuf, :grpc_server, :bandit, :jason] do
  {:ok, _started} = Application.ensure_all_started(app)
end

"UPLINK_PROTO_DIR"
|> System.fetch_env!()
|> Path.join("**/*.pb.ex")
|> Path.wildcard()
|> Enum.each(&Code.require_file/1)

Code.require_file("stream_media_server.exs", __DIR__)

defmodule UplinkBench.Endpoint do
  @moduledoc false

  use GRPC.Endpoint

  intercept(ServiceRadarAgentGateway.GRPCTraceInterceptor)
  intercept(ServiceRadarAgentGateway.GRPCSafeLoggerInterceptor)

  run(ServiceRadarAgentGateway.CameraMediaServer)
  run(UplinkBench.StreamMediaServer)
end

defmodule UplinkBench.RoundTrip do
  @moduledoc """
  Sends core a message every 100 ms and records the time until the answer is
  back. The time runs from the moment the message was due, so a send that is held
  up by a busy distribution channel counts, and so do the ones behind it.
  """

  use GenServer

  alias UplinkBench.Histogram

  @interval_us 100_000
  @counters {__MODULE__, :counters}

  def start_link(core_node), do: GenServer.start_link(__MODULE__, core_node)

  def snapshot do
    counters = :persistent_term.get(@counters)
    Enum.map(1..Histogram.bucket_count(), &:counters.get(counters, &1))
  end

  @impl true
  def init(core_node) do
    :persistent_term.put(@counters, :counters.new(Histogram.bucket_count(), []))
    due_us = now_us()
    receiver = spawn_link(&receive_answers/0)
    {:ok, schedule(%{peer: {UplinkBench.Echo, core_node}, receiver: receiver, due_us: due_us})}
  end

  @impl true
  def handle_info(:ping, state) do
    _ = send(state.peer, {:uplink_ping, state.receiver, state.due_us})
    {:noreply, schedule(%{state | due_us: state.due_us + @interval_us})}
  end

  # Its own process: the sender can be suspended when the channel is full.
  defp receive_answers do
    receive do
      {:uplink_pong, due_us} ->
        :counters.add(:persistent_term.get(@counters), Histogram.bucket(now_us() - due_us), 1)
        receive_answers()
    end
  end

  defp schedule(state) do
    Process.send_after(self(), :ping, max(0, div(state.due_us - now_us(), 1000)))
    state
  end

  defp now_us, do: System.monotonic_time(:microsecond)
end

defmodule UplinkBench.CoreNode do
  @moduledoc false

  @retry_ms 500

  # dist_auto_connect is `once`, so the first connection is made explicitly.
  def connect!(node, attempts \\ 240)
  def connect!(node, 0), do: raise("core node #{node} is not reachable")

  def connect!(node, attempts) do
    if Node.connect(node) != true do
      Process.sleep(@retry_ms)
      connect!(node, attempts - 1)
    end
  end
end

core_node = "UPLINK_CORE_NODE" |> System.fetch_env!() |> String.to_atom()
UplinkBench.CoreNode.connect!(core_node)

Application.put_env(:serviceradar_agent_gateway, :camera_media_forwarder_core_node, core_node)
# Today's limits (16 and 32) would end the UploadMedia comparison run at 32 cameras.
Application.put_env(:serviceradar_agent_gateway, :camera_relay_max_sessions_per_agent, 10_000)
Application.put_env(:serviceradar_agent_gateway, :camera_relay_max_sessions_per_gateway, 10_000)

ServiceRadarAgentGateway.Config.setup(gateway_id: "uplink-bench-gateway", domain: "uplink-bench", capabilities: [])

listener =
  "GATEWAY_GRPC_PORT"
  |> System.fetch_env!()
  |> String.to_integer()
  |> ServiceRadarAgentGateway.Application.edge_grpc_server_opts(
    GRPC.Credential.new(ssl: ServiceRadarAgentGateway.Application.edge_server_ssl_opts!())
  )
  |> Keyword.put(:endpoint, UplinkBench.Endpoint)

UplinkBench.Node.run!(
  "gateway",
  [
    ServiceRadarAgentGateway.AgentCertificateRevocation,
    ServiceRadarAgentGateway.CameraMediaSessionTracker,
    {UplinkBench.RoundTrip, core_node},
    {GRPC.Server.Supervisor, listener}
  ],
  fn -> %{round_trip: UplinkBench.RoundTrip.snapshot()} end
)
