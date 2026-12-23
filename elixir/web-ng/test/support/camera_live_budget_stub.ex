defmodule ServiceRadarWebNG.TestSupport.CameraLiveBudgetStub do
  @moduledoc false
  # Runs in the calling process, so its answer and its messages stay there.

  def answer(result), do: Process.put(__MODULE__, result)

  def hold(_scope, relay_session_id, viewer_id) do
    send(self(), {:hold, relay_session_id, viewer_id})
    Process.get(__MODULE__, :ok)
  end

  def release(_scope, relay_session_id, viewer_id) do
    send(self(), {:release, relay_session_id, viewer_id})
    :ok
  end
end
