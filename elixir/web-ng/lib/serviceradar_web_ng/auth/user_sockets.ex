defmodule ServiceRadarWebNG.Auth.UserSockets do
  @moduledoc """
  Ends a user's open sockets when the sign-ins behind them end.

  A page and a channel disconnect on every message to the user's topic. They
  connect again at once where the session is still good, for example when the user
  has signed out in another browser, and are asked then whether it is. A stream is
  work in progress that nobody starts again, such as a console or a survey being
  recorded, so on such a message it asks about its own sign-in and stops only if
  that has ended (see `ServiceRadarWebNGWeb.StreamSignIn`).

  The media of a camera viewer over WebRTC flows from another node past every
  socket, so the viewers of the user are ended too. A page whose sign-in is still
  good shows the camera over its stream instead.
  """

  alias Phoenix.PubSub
  alias Phoenix.Socket.Broadcast
  alias ServiceRadar.Camera.RelayPubSub

  @pubsub ServiceRadarWebNG.PubSub
  @prefix "users_sessions:"

  @doc "Matches every message that tells a user's sockets to disconnect."
  defmacro disconnect do
    quote do: %Broadcast{event: "disconnect"}
  end

  @doc "Whether the message says that all sign-ins of the user have ended."
  @spec all_ended?(Broadcast.t()) :: boolean()
  def all_ended?(%Broadcast{payload: payload}), do: match?(%{sign_ins_ended: true}, payload)

  @doc "Subscribes the calling process, a stream that `user_id` opened."
  @spec subscribe(term()) :: :ok | {:error, term()}
  def subscribe(user_id), do: PubSub.subscribe(@pubsub, topic(user_id))

  @doc "Disconnects the user's pages and channels, and ends the user's streams and camera viewers."
  @spec end_all(term()) :: :ok | {:error, term()}
  def end_all(user_id), do: disconnect(user_id, %{sign_ins_ended: true})

  @doc """
  Has every open socket of the user ask again whether its sign-in may go on.

  Call it when the user may no longer sign in with a password.
  """
  @spec recheck(term()) :: :ok | {:error, term()}
  def recheck(user_id), do: disconnect(user_id, %{})

  @doc """
  Does so for every user with an open socket on this node.

  See `ServiceRadarWebNGWeb.Auth.ConfigCache` for the policy changes that trigger this check.
  """
  @spec recheck_node() :: :ok
  def recheck_node do
    if Process.whereis(@pubsub) do
      @pubsub
      |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
      |> Enum.uniq()
      |> Enum.filter(&match?(@prefix <> _user_id, &1))
      |> Enum.each(&PubSub.local_broadcast(@pubsub, &1, message(&1, %{})))
    end

    :ok
  end

  defp disconnect(user_id, payload) do
    _ = RelayPubSub.end_user_viewers(user_id)
    topic = topic(user_id)
    PubSub.broadcast(@pubsub, topic, message(topic, payload))
  end

  defp message(topic, payload), do: %Broadcast{topic: topic, event: "disconnect", payload: payload}

  defp topic(user_id), do: @prefix <> to_string(user_id)
end
