defmodule ServiceRadarWebNG.TestSupport.CameraPtzSessionStub do
  @moduledoc false
  # Stands in for `ServiceRadar.Camera.PtzSession` in a test that plays the
  # LiveView itself: each call arrives in the calling process as `{:ptz, call}`.
  # `answer/2` sets what a call returns until it is set again.

  def answer(call, result), do: Process.put({__MODULE__, call}, result)

  def subscribe(id), do: record({:subscribe, id}, :ok)
  def controller(id), do: record({:controller, id}, nil)
  def prepare(_scope, id), do: record({:prepare, id}, :ok)
  def open(_scope, id), do: record({:open, id}, {:ok, self()})
  def move(_session, move), do: record({:move, move}, :ok)
  def hold(_session, hold_id), do: record({:hold, hold_id}, :ok)
  def stop(_session), do: record(:stop, :ok)
  def preset(_session, id), do: record({:preset, id}, :ok)
  def release(_session), do: record(:release, :ok)

  defp record(call, default) do
    send(self(), {:ptz, call})
    Process.get({__MODULE__, if(is_tuple(call), do: elem(call, 0), else: call)}, default)
  end
end
