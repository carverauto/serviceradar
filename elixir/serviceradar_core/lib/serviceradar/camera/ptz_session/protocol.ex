defmodule ServiceRadar.Camera.PtzSession.Protocol do
  @moduledoc """
  The control stream frames of a camera control session: requests to the agent,
  and the agent's events as terms for the session.
  """

  alias Monitoring.CameraPtzClose
  alias Monitoring.CameraPtzEvent
  alias Monitoring.CameraPtzFailed
  alias Monitoring.CameraPtzGotoPreset
  alias Monitoring.CameraPtzHold
  alias Monitoring.CameraPtzMove
  alias Monitoring.CameraPtzOpen
  alias Monitoring.CameraPtzOpened
  alias Monitoring.CameraPtzRequest
  alias Monitoring.CameraPtzStop
  alias Monitoring.CameraPtzStopped
  alias ServiceRadar.Camera.PtzCapabilities

  @failure_classes Map.new(
                     ~w(authentication ptz_not_permitted camera_control_queue_enabled
                        preset_not_found ptz_unsupported connect_failed timeout invalid_response
                        too_many_sessions assignment_not_found session_unknown
                        plugin_upgrade_required)a,
                     &{Atom.to_string(&1), &1}
                   )

  @stop_reasons Map.new(
                  ~w(released dead_man closed superseded stream_lost shutdown)a,
                  &{Atom.to_string(&1), &1}
                )

  @type action ::
          {:open, map()}
          | {:prepare, map()}
          | {:move, map()}
          | {:hold, String.t()}
          | {:preset, String.t()}
          | :stop
          | :close

  @type event ::
          {:opened, %{presets: [map()], capabilities: map() | nil}}
          | {:prepared, %{presets: [map()], capabilities: map() | nil}}
          | {:stopped, %{reason: atom(), confirmed: boolean()}}
          | {:failed, atom()}
          | :ignored

  @spec request(String.t(), pos_integer(), action()) :: CameraPtzRequest.t()
  def request(session_id, seq, action),
    do: %CameraPtzRequest{session_id: session_id, seq: seq, action: encode(action)}

  # A failure class or stop reason this release does not know is reported as an
  # invalid response rather than passed on.
  @spec event(CameraPtzEvent.t()) :: event()
  def event(%CameraPtzEvent{event: {kind, %CameraPtzOpened{} = opened}})
      when kind in [:opened, :prepared] do
    {kind,
     %{
       presets: Enum.map(opened.presets, &%{id: &1.id, name: &1.name}),
       capabilities: capabilities(opened.capabilities_json)
     }}
  end

  def event(%CameraPtzEvent{event: {:stopped, %CameraPtzStopped{} = stopped}}) do
    {:stopped,
     %{
       reason: Map.get(@stop_reasons, stopped.reason, :invalid_response),
       confirmed: stopped.confirmed
     }}
  end

  def event(%CameraPtzEvent{event: {:failed, %CameraPtzFailed{failure_class: class}}}),
    do: {:failed, Map.get(@failure_classes, class, :invalid_response)}

  def event(%CameraPtzEvent{}), do: :ignored

  defp encode({kind, target}) when kind in [:open, :prepare] do
    {kind,
     %CameraPtzOpen{
       plugin_assignment_id: target.plugin_assignment_id,
       vendor_camera_id: target.vendor_camera_id
     }}
  end

  defp encode({:move, move}),
    do: {:move, struct!(CameraPtzMove, Map.take(move, [:hold_id, :pan, :tilt, :zoom]))}

  defp encode({:hold, hold_id}), do: {:hold, %CameraPtzHold{hold_id: hold_id}}
  defp encode({:preset, id}), do: {:preset, %CameraPtzGotoPreset{preset_id: id}}
  defp encode(:stop), do: {:stop, %CameraPtzStop{}}
  defp encode(:close), do: {:close, %CameraPtzClose{}}

  defp capabilities(json) do
    with {:ok, reported} <- Jason.decode(json),
         {:ok, capabilities} <- PtzCapabilities.parse(reported) do
      capabilities
    else
      _unreadable -> nil
    end
  end
end
