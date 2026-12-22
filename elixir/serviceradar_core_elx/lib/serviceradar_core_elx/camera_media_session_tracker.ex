defmodule ServiceRadarCoreElx.CameraMediaSessionTracker do
  @moduledoc """
  The authoritative camera relay sessions of this core-elx node.

  Each relay is its own `ServiceRadarCoreElx.CameraMediaSession` process; this
  module finds it. There is deliberately no process here that all cameras share:
  one such tracker used to run every camera's chunks, lease renewals and
  viewer lookups in turn, so one slow database call stalled them all.
  """

  use Supervisor

  alias ServiceRadarCoreElx.CameraMediaSession

  @session_supervisor ServiceRadarCoreElx.CameraMediaSession.Supervisor
  @task_supervisor ServiceRadarCoreElx.CameraMediaSession.TaskSupervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: CameraMediaSession.registry()},
      {Task.Supervisor, name: @task_supervisor},
      {DynamicSupervisor, strategy: :one_for_one, name: @session_supervisor}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  def open_session(attrs) when is_map(attrs) do
    case DynamicSupervisor.start_child(@session_supervisor, {CameraMediaSession, normalize_id(attrs)}) do
      {:ok, pid} -> GenServer.call(pid, :open)
      {:error, {:already_started, _pid}} -> {:error, :already_exists}
      {:error, reason} -> {:error, reason}
    end
  end

  def heartbeat(relay_session_id, media_ingest_id, attrs \\ %{}) do
    call(relay_session_id, {:heartbeat, media_ingest_id, attrs})
  end

  def record_chunk(relay_session_id, media_ingest_id, attrs) when is_map(attrs) do
    call(relay_session_id, {:record_chunk, media_ingest_id, attrs})
  end

  def close_session(relay_session_id, media_ingest_id, attrs \\ %{}) do
    call(relay_session_id, {:close_session, media_ingest_id, attrs})
  end

  def mark_closing(relay_session_id, attrs \\ %{}) when is_binary(relay_session_id) and is_map(attrs) do
    cast(relay_session_id, {:mark_closing, attrs})
  end

  def sync_viewer_count(relay_session_id, viewer_count, attrs \\ %{}) when is_binary(relay_session_id) do
    cast(relay_session_id, {:sync_viewer_count, viewer_count, attrs})
  end

  @doc """
  Reports that the relay's media pipeline stopped. The session starts
  draining so the agent closes it.
  """
  def pipeline_down(relay_session_id, reason) when is_binary(relay_session_id) do
    cast(relay_session_id, {:pipeline_down, reason})
  end

  @doc "The relay's last published session, or nil. A table read, never a call."
  def fetch_session(relay_session_id) when is_binary(relay_session_id) do
    case lookup(relay_session_id) do
      {_pid, session} -> session
      nil -> nil
    end
  end

  defp call(relay_session_id, request) do
    case lookup(relay_session_id) do
      {pid, _session} -> GenServer.call(pid, request)
      nil -> {:error, :not_found}
    end
  catch
    # The relay closed between the lookup and the call.
    :exit, {reason, {GenServer, :call, _args}} when reason in [:noproc, :normal] -> {:error, :not_found}
  end

  defp cast(relay_session_id, message) do
    case lookup(relay_session_id) do
      {pid, _session} -> GenServer.cast(pid, message)
      nil -> :ok
    end
  end

  defp lookup(relay_session_id) do
    case Registry.lookup(CameraMediaSession.registry(), relay_session_id) do
      [entry] -> entry
      [] -> nil
    end
  rescue
    # The registry is down while this node starts or restarts its sessions.
    ArgumentError -> nil
  end

  defp normalize_id(attrs) do
    case attrs |> Map.get(:relay_session_id, "") |> to_string() |> String.trim() do
      "" -> raise ArgumentError, "relay_session_id is required"
      relay_session_id -> Map.put(attrs, :relay_session_id, relay_session_id)
    end
  end
end
