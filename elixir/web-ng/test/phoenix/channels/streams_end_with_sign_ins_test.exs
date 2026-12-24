defmodule ServiceRadarWebNGWeb.Channels.StreamsEndWithSignInsTest do
  # async: false -- the camera stream needs the shared ServiceRadar.PubSub.
  use ExUnit.Case, async: false

  alias Phoenix.PubSub
  alias Phoenix.Socket.Broadcast
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.UserSockets
  alias ServiceRadarWebNGWeb.Channels.ArrowStreamHandler
  alias ServiceRadarWebNGWeb.Channels.CameraRelayStreamHandler
  alias ServiceRadarWebNGWeb.Channels.FieldSurveyArrowStreamHandler
  alias ServiceRadarWebNGWeb.Channels.ProxmoxConsoleStreamHandler
  alias ServiceRadarWebNGWeb.Channels.RemoteAccessStreamHandler

  @moduletag :db_free

  defmodule SessionsStub do
    @moduledoc false
    def request_close(session_id, opts) do
      send(self(), {:request_close, session_id, opts[:reason]})
      {:ok, %{id: session_id}}
    end
  end

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({PubSub, name: ServiceRadar.PubSub})
    %{user_id: Ecto.UUID.generate()}
  end

  test "every stream of a user stops when the user's sign-ins are ended", %{user_id: user_id} do
    for {handler, options} <- streams(user_id) do
      state = open(handler, options)
      UserSockets.end_all(user_id)

      assert_receive %Broadcast{} = message
      assert close_code(handler.handle_info(message, state)) == 1008, "#{inspect(handler)} stays open"
      close(user_id)
    end
  end

  test "a console that stops asks for its session to be closed", %{user_id: user_id} do
    for {handler, options} <- streams(user_id), session_id = options[:session_id], options[:sessions_module] do
      state = open(handler, options)
      UserSockets.end_all(user_id)
      assert_receive %Broadcast{} = message
      handler.handle_info(message, state)

      assert_received {:request_close, ^session_id, "permission_revoked"}
      close(user_id)
    end
  end

  test "a stream goes on when its user signs out in another browser", %{user_id: user_id} do
    for {handler, options} <- streams(user_id) do
      state = open(handler, options)
      topic = "users_sessions:#{user_id}"
      PubSub.broadcast(ServiceRadarWebNG.PubSub, topic, %Broadcast{topic: topic, event: "disconnect", payload: %{}})

      assert_receive %Broadcast{} = message
      assert {:ok, _state} = handler.handle_info(message, state)
      close(user_id)
    end
  end

  test "a stream goes on when the sign-ins of another user are ended", %{user_id: user_id} do
    for {handler, options} <- streams(user_id), do: open(handler, options)
    UserSockets.end_all(Ecto.UUID.generate())

    refute_received %Broadcast{}
  end

  defp streams(user_id) do
    scope = Scope.for_user(%{id: user_id, email: "viewer@example.com", role: :viewer})
    id = Ecto.UUID.generate()

    [
      {ArrowStreamHandler, session_id: id, user_id: user_id},
      {FieldSurveyArrowStreamHandler,
       session_id: id,
       user_id: user_id,
       stream_type: :rf_observations,
       acquire_stream: fn _user_id, _session_id -> {:ok, nil} end},
      {CameraRelayStreamHandler,
       relay_session_id: id, scope: scope, fetcher: fn ^id, _opts -> {:ok, relay(id)} end, poll_interval_ms: 60_000},
      {ProxmoxConsoleStreamHandler, session_id: id, scope: scope, sessions_module: SessionsStub},
      {RemoteAccessStreamHandler, session_id: id, scope: scope, sessions_module: SessionsStub}
    ]
  end

  defp relay(id) do
    %{
      id: id,
      camera_source_id: Ecto.UUID.generate(),
      stream_profile_id: Ecto.UUID.generate(),
      status: :opening,
      viewer_count: 0,
      media_ingest_id: nil,
      close_reason: nil,
      failure_reason: nil,
      lease_expires_at: ~U[2027-01-15 08:00:00Z],
      updated_at: ~U[2027-01-15 08:00:00Z]
    }
  end

  defp open(handler, options) do
    case handler.init(options) do
      {:ok, state} -> state
      {:push, _snapshot, state} -> state
    end
  end

  # The test process stands in for one socket after another.
  defp close(user_id), do: PubSub.unsubscribe(ServiceRadarWebNG.PubSub, "users_sessions:#{user_id}")

  defp close_code({:stop, :normal, {code, _reason}, _state}), do: code
  defp close_code({:stop, :normal, code, _frames, _state}), do: code
  defp close_code(_open), do: nil
end
