defmodule ServiceRadar.Camera.PtzSession.Supervisor do
  @moduledoc "This node's camera control sessions and the tasks that write and read for them."

  use Supervisor

  alias ServiceRadar.Camera.PtzSession.Server

  @spec start_link(term()) :: Supervisor.on_start()
  def start_link(_arg), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  # The task supervisor stops last, so that a closing session can still write its
  # audit rows.
  @impl true
  def init(nil) do
    Supervisor.init(
      [
        {Task.Supervisor, name: Server.task_supervisor()},
        {DynamicSupervisor, name: Server.supervisor(), strategy: :one_for_one}
      ],
      strategy: :rest_for_one
    )
  end
end
