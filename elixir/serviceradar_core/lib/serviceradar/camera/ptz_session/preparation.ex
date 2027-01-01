defmodule ServiceRadar.Camera.PtzSession.Preparation do
  @moduledoc """
  Asks an agent to prepare a camera, and passes its answer to the page that shows
  the camera. A task does both, so a slow agent does not hold up the page.
  """

  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Camera.PtzSession.Protocol
  alias ServiceRadar.Camera.PtzSession.Server
  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadar.Edge.AgentCommandBus

  # The agent gives up on a camera after 10 seconds.
  @answer_timeout_ms 12_000

  @spec start(pid(), PtzTarget.t(), pid()) :: :ok
  def start(owner, target, control_pid) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Server.task_supervisor(), fn ->
        run(owner, target, control_pid)
      end)

    :ok
  end

  defp run(owner, target, control_pid) do
    request_id = Ash.UUIDv7.generate()
    :ok = PtzPubSub.subscribe_session(request_id)
    request = Protocol.request(request_id, 1, {:prepare, target})

    # Without an answer the page works as it does with an older agent.
    with :ok <- AgentCommandBus.send_camera_ptz_request(control_pid, request),
         {:prepared, prepared} <- answer(request_id, control_pid) do
      send(owner, {:camera_ptz_prepared, target.camera_source_id, prepared})
    end
  end

  defp answer(request_id, control_pid) do
    receive do
      {:camera_ptz_event, ^control_pid, %{session_id: ^request_id} = event} ->
        Protocol.event(event)
    after
      @answer_timeout_ms -> :no_answer
    end
  end
end
