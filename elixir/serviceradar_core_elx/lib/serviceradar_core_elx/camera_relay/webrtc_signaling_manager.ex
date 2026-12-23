defmodule ServiceRadarCoreElx.CameraRelay.WebRTCSignalingManager do
  @moduledoc """
  Relay-scoped WebRTC signaling owned by `core-elx`.

  Each viewer is its own `ServiceRadarCoreElx.CameraRelay.WebRTCViewerSession`
  process; this module starts it and finds it again. Viewers share no process,
  so a viewer whose relay pipeline is slow to answer delays nobody else.
  """

  use Supervisor

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadarCoreElx.CameraMediaSessionTracker
  alias ServiceRadarCoreElx.CameraRelay.MediaPorts
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.WebRTCViewerSession

  @default_session_ttl_ms 60_000
  @default_offer_timeout_ms 5_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, {name, opts}, name: name)
  end

  @impl true
  def init({name, opts}) do
    children = [
      {Registry, keys: :unique, name: registry(name), meta: [config: config(opts)]},
      {DynamicSupervisor, strategy: :one_for_one, name: viewer_supervisor(name)}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  def create_session(relay_session_id, opts \\ []) when is_binary(relay_session_id) do
    server = server_name(opts)
    {:ok, config} = Registry.meta(registry(server), :config)
    started_at = System.monotonic_time(:millisecond)

    with {:ok, _relay_session} <- available_relay_session(config.session_tracker.fetch_session(relay_session_id)) do
      viewer_session_id = Ecto.UUID.generate()

      viewer = %{
        name: {:via, Registry, {registry(server), viewer_session_id}},
        relay_session_id: relay_session_id,
        viewer_session_id: viewer_session_id,
        started_at: started_at,
        config: config
      }

      {:ok, pid} = DynamicSupervisor.start_child(viewer_supervisor(server), {WebRTCViewerSession, viewer})
      GenServer.call(pid, {:create_offer, opts}, Keyword.get(opts, :timeout, 15_000))
    end
  end

  def submit_answer(relay_session_id, viewer_session_id, answer_sdp, opts \\ [])
      when is_binary(relay_session_id) and is_binary(viewer_session_id) and is_binary(answer_sdp) do
    call(viewer_session_id, {:submit_answer, relay_session_id, answer_sdp}, opts)
  end

  def add_ice_candidate(relay_session_id, viewer_session_id, candidate, opts \\ [])
      when is_binary(relay_session_id) and is_binary(viewer_session_id) do
    call(viewer_session_id, {:add_ice_candidate, relay_session_id, candidate}, opts)
  end

  def get_session(relay_session_id, viewer_session_id, opts \\ [])
      when is_binary(relay_session_id) and is_binary(viewer_session_id) do
    call(viewer_session_id, {:get_session, relay_session_id}, opts)
  end

  def close_session(relay_session_id, viewer_session_id, opts \\ [])
      when is_binary(relay_session_id) and is_binary(viewer_session_id) do
    call(viewer_session_id, {:close_session, relay_session_id, opts}, opts)
  end

  @doc "The registry that maps a viewer session id to its process."
  def registry(server \\ __MODULE__), do: Module.concat(server, Registry)

  defp viewer_supervisor(server), do: Module.concat(server, ViewerSupervisor)

  defp call(viewer_session_id, request, opts) do
    case Registry.lookup(registry(server_name(opts)), viewer_session_id) do
      [{pid, _value}] -> GenServer.call(pid, request)
      [] -> {:error, :viewer_session_not_found}
    end
  catch
    # The viewer ended between the lookup and the call.
    :exit, {reason, {GenServer, :call, _args}} when reason in [:noproc, :normal] -> {:error, :viewer_session_not_found}
  end

  defp config(opts) do
    setting = fn key, env_key, default ->
      Keyword.get_lazy(opts, key, fn -> Application.get_env(:serviceradar_core_elx, env_key, default) end)
    end

    %{
      session_ttl_ms: setting.(:session_ttl_ms, :camera_relay_webrtc_session_ttl_ms, @default_session_ttl_ms),
      offer_timeout_ms: setting.(:offer_timeout_ms, :camera_relay_webrtc_offer_timeout_ms, @default_offer_timeout_ms),
      media_ports: Keyword.get(opts, :media_ports, MediaPorts),
      relay_pubsub: setting.(:relay_pubsub, :camera_relay_pubsub, RelayPubSub),
      session_tracker: setting.(:session_tracker, :camera_relay_webrtc_session_tracker, CameraMediaSessionTracker),
      pipeline_manager: setting.(:pipeline_manager, :camera_relay_pipeline_manager, PipelineManager)
    }
  end

  defp server_name(opts), do: Keyword.get(opts, :server, __MODULE__)

  defp available_relay_session({:ok, relay_session}) when is_map(relay_session), do: {:ok, relay_session}
  defp available_relay_session(relay_session) when is_map(relay_session), do: {:ok, relay_session}
  defp available_relay_session(nil), do: {:error, :not_found}
  defp available_relay_session(other), do: other
end
