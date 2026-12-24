defmodule ServiceRadar.Camera.RelayPubSub do
  @moduledoc """
  PubSub helpers for camera relay session state and media chunk fan-out.

  This is the shared backend bridge between `core-elx` media ingest and
  browser-facing viewers in `web-ng`.
  """

  @pubsub ServiceRadar.PubSub

  def topic(relay_session_id) when is_binary(relay_session_id) and relay_session_id != "" do
    "camera:relay:#{relay_session_id}"
  end

  def topic(_relay_session_id), do: nil

  def subscribe(relay_session_id) do
    case topic(relay_session_id) do
      nil -> {:error, :invalid_relay_session_id}
      topic -> Phoenix.PubSub.subscribe(@pubsub, topic)
    end
  end

  def unsubscribe(relay_session_id) do
    case topic(relay_session_id) do
      nil -> {:error, :invalid_relay_session_id}
      topic -> Phoenix.PubSub.unsubscribe(@pubsub, topic)
    end
  end

  def viewer_control_topic, do: "camera:relay:viewers"

  def subscribe_viewer_control do
    Phoenix.PubSub.subscribe(@pubsub, viewer_control_topic())
  end

  def viewer_topic(relay_session_id, viewer_id)
      when is_binary(relay_session_id) and relay_session_id != "" and is_binary(viewer_id) and
             viewer_id != "" do
    "camera:relay:#{relay_session_id}:viewer:#{viewer_id}"
  end

  def viewer_topic(_relay_session_id, _viewer_id), do: nil

  def subscribe_viewer(relay_session_id, viewer_id) do
    case viewer_topic(relay_session_id, viewer_id) do
      nil -> {:error, :invalid_viewer_topic}
      topic -> Phoenix.PubSub.subscribe(@pubsub, topic)
    end
  end

  @doc "Subscribes the calling process, a WebRTC viewer that `user_id` opened."
  @spec subscribe_user(term()) :: :ok | {:error, term()}
  def subscribe_user(user_id), do: Phoenix.PubSub.subscribe(@pubsub, user_topic(user_id))

  @doc """
  Ends the WebRTC viewers of a user on every node.

  Their media does not run through the browser's socket, so closing that does not
  end them. Each gets `{:camera_relay_user_ended, user_id}`.
  """
  @spec end_user_viewers(term()) :: :ok | {:error, term()}
  def end_user_viewers(user_id) do
    event = {:camera_relay_user_ended, user_id}

    case Process.whereis(@pubsub) do
      nil -> :ok
      _pid -> Phoenix.PubSub.broadcast(@pubsub, user_topic(user_id), event)
    end
  end

  defp user_topic(user_id), do: "camera:relay:user:#{user_id}"

  def broadcast_state(relay_session_id, payload) when is_map(payload) do
    broadcast(relay_session_id, {:camera_relay_state, payload})
  end

  def broadcast_chunk(relay_session_id, payload) when is_map(payload) do
    broadcast(relay_session_id, {:camera_relay_chunk, payload})
  end

  def broadcast_webrtc_candidate(relay_session_id, payload) when is_map(payload) do
    broadcast(
      relay_session_id,
      {:camera_relay_webrtc_candidate, Map.put_new(payload, :relay_session_id, relay_session_id)}
    )
  end

  @doc "Announces a viewer held by the calling node, which is where its media is sent."
  def viewer_join(relay_session_id, viewer_id, payload \\ %{}) when is_map(payload) do
    broadcast_control(
      {:camera_relay_viewer_join,
       Map.merge(payload, %{
         relay_session_id: relay_session_id,
         viewer_id: viewer_id,
         node: node()
       })}
    )
  end

  def viewer_leave(relay_session_id, viewer_id, payload \\ %{}) when is_map(payload) do
    payload = Map.merge(payload, %{relay_session_id: relay_session_id, viewer_id: viewer_id})
    :ok = broadcast_control({:camera_relay_viewer_leave, payload})

    if Map.get(payload, :transport) == "membrane_webrtc" do
      broadcast(relay_session_id, {:camera_relay_webrtc_closed, payload})
    else
      :ok
    end
  end

  @doc """
  Sends one media chunk to a viewer on `node`. Without a node (a viewer whose
  join came from an older release) every node gets it.
  """
  def send_viewer_chunk(node, relay_session_id, viewer_id, payload) when is_map(payload) do
    case {viewer_topic(relay_session_id, viewer_id), Process.whereis(@pubsub)} do
      {nil, _pid} ->
        {:error, :invalid_viewer_topic}

      {_topic, nil} ->
        :ok

      {topic, _pid} ->
        send_to_node(node, topic, {:camera_relay_viewer_chunk, payload})
    end
  end

  defp send_to_node(nil, topic, event), do: Phoenix.PubSub.broadcast(@pubsub, topic, event)

  defp send_to_node(node, topic, event) when node == node(),
    do: Phoenix.PubSub.local_broadcast(@pubsub, topic, event)

  defp send_to_node(node, topic, event),
    do: Phoenix.PubSub.direct_broadcast(node, @pubsub, topic, event)

  defp broadcast(relay_session_id, event) do
    case {topic(relay_session_id), Process.whereis(@pubsub)} do
      {nil, _pid} ->
        {:error, :invalid_relay_session_id}

      {_topic, nil} ->
        :ok

      {topic, _pid} ->
        Phoenix.PubSub.broadcast(@pubsub, topic, event)
    end
  end

  defp broadcast_control(event) do
    case Process.whereis(@pubsub) do
      nil -> :ok
      _pid -> Phoenix.PubSub.broadcast(@pubsub, viewer_control_topic(), event)
    end
  end
end
