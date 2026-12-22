defmodule ServiceRadarCoreElx.TestSupport.CameraMediaSessions do
  @moduledoc """
  Configures the relay sessions a test opens and ends whatever it left behind,
  including database writes a test held open.

  A session reads its collaborators when it opens, so settings apply to the
  sessions opened after `put/1`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias ServiceRadarCoreElx.CameraMediaSession
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager

  @persistence_tasks ServiceRadarCoreElx.CameraMediaSession.TaskSupervisor

  def configure(settings) do
    previous = Map.new(settings, fn {key, _value} -> {key, Application.fetch_env(:serviceradar_core_elx, key)} end)
    put(settings)

    on_exit(fn ->
      end_all()

      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:serviceradar_core_elx, key, value)
        {key, :error} -> Application.delete_env(:serviceradar_core_elx, key)
      end)
    end)
  end

  def put(settings) do
    Enum.each(settings, fn {key, value} -> Application.put_env(:serviceradar_core_elx, key, value) end)
  end

  defp end_all do
    for {relay_session_id, pid} <-
          Registry.select(CameraMediaSession.registry(), [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]) do
      _ = DynamicSupervisor.terminate_child(CameraMediaSession.Supervisor, pid)
      _ = PipelineManager.close_session(relay_session_id)
    end

    for pid <- Task.Supervisor.children(@persistence_tasks) do
      _ = Task.Supervisor.terminate_child(@persistence_tasks, pid)
    end
  end
end
