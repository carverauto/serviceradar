defmodule ServiceRadar.Camera.PtzPubSub do
  @moduledoc """
  PubSub for camera control: agent events to the session they answer, and who
  controls a camera to everyone watching it.
  """

  @pubsub ServiceRadar.PubSub

  @doc "Subscribes a session to its agent's events."
  @spec subscribe_session(String.t()) :: :ok | {:error, term()}
  def subscribe_session(session_id),
    do: Phoenix.PubSub.subscribe(@pubsub, session_topic(session_id))

  @doc """
  Delivers an agent's event to its session. `control_pid` is the authenticated
  control stream it arrived on, which the session compares with its own.
  """
  @spec broadcast_event(Monitoring.CameraPtzEvent.t(), pid()) :: :ok | {:error, term()}
  def broadcast_event(%Monitoring.CameraPtzEvent{} = event, control_pid) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      session_topic(event.session_id),
      {:camera_ptz_event, control_pid, event}
    )
  end

  @doc "Subscribes the caller to who controls a camera."
  @spec subscribe_control(String.t()) :: :ok | {:error, term()}
  def subscribe_control(camera_source_id),
    do: Phoenix.PubSub.subscribe(@pubsub, control_topic(camera_source_id))

  @doc "Tells viewers of a camera who controls it now; `nil` when nobody does."
  @spec broadcast_control(String.t(), map() | nil) :: :ok | {:error, term()}
  def broadcast_control(camera_source_id, controller) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      control_topic(camera_source_id),
      {:camera_ptz_control, camera_source_id, controller}
    )
  end

  defp session_topic(session_id), do: "camera:ptz:session:#{session_id}"
  defp control_topic(camera_source_id), do: "camera:ptz:control:#{camera_source_id}"
end
