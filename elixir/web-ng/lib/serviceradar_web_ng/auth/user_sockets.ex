defmodule ServiceRadarWebNG.Auth.UserSockets do
  @moduledoc """
  Ends a user's open sockets when the user's sign-ins are ended.

  A page and a channel disconnect on every message to the user's topic. They
  connect again at once where the session is still good, for example when the user
  has signed out in another browser. A stream is work in progress that nobody
  starts again, such as a console or a survey being recorded, so it stops only when
  all sign-ins of the user have ended. It subscribes when it opens and matches
  `ended/0`.
  """

  alias Phoenix.PubSub
  alias Phoenix.Socket.Broadcast

  @pubsub ServiceRadarWebNG.PubSub

  @doc "Matches the message that ends a user's streams."
  defmacro ended do
    quote do: %Broadcast{event: "disconnect", payload: %{sign_ins_ended: true}}
  end

  @doc "Subscribes the calling process, a stream that `user_id` opened."
  @spec subscribe(term()) :: :ok | {:error, term()}
  def subscribe(user_id), do: PubSub.subscribe(@pubsub, topic(user_id))

  @doc "Disconnects the user's pages and channels, and ends the user's streams."
  @spec end_all(term()) :: :ok | {:error, term()}
  def end_all(user_id) do
    topic = topic(user_id)
    PubSub.broadcast(@pubsub, topic, %Broadcast{topic: topic, event: "disconnect", payload: %{sign_ins_ended: true}})
  end

  defp topic(user_id), do: "users_sessions:#{user_id}"
end
