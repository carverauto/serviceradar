defmodule ServiceRadarWebNGWeb.Channels.StreamsEndWithSignInsTest do
  # async: false -- the camera stream needs the shared ServiceRadar.PubSub.
  use ExUnit.Case, async: false

  alias Phoenix.PubSub
  alias Phoenix.Socket.Broadcast
  alias ServiceRadar.Camera.RelayPubSub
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
    # A sign-in that cannot be read at that moment ends nothing either.
    for answer <- [:ok, {:error, :unavailable}], {handler, options} <- streams(user_id) do
      state = open(handler, options)
      UserSockets.recheck(user_id)

      assert_receive %Broadcast{} = message
      assert {:ok, _state} = handler.handle_info(message, %{state | check_sign_in: fn -> answer end})
      close(user_id)
    end
  end

  test "a stream stops when its own sign-in is refused by then", %{user_id: user_id} do
    for {handler, options} <- streams(user_id) do
      state = open(handler, options)
      UserSockets.recheck(user_id)

      assert_receive %Broadcast{} = message
      refused = %{state | check_sign_in: fn -> {:error, :ended} end}
      assert close_code(handler.handle_info(message, refused)) == 1008, "#{inspect(handler)} stays open"
      close(user_id)
    end
  end

  test "a stream whose sign-in ends before it opens does not open", %{user_id: user_id} do
    for {handler, options} <- streams(user_id) do
      # The end comes after the subscription, so the stream hears of it as well.
      check = fn ->
        UserSockets.end_all(user_id)
        {:error, :ended}
      end

      assert close_code(handler.init(Keyword.put(options, :check_sign_in, check))) == 1008, "#{inspect(handler)} opens"
      assert_received %Broadcast{}
      close(user_id)
    end
  end

  test "a stream whose sign-in cannot be read does not open", %{user_id: user_id} do
    for {handler, options} <- streams(user_id) do
      options = Keyword.put(options, :check_sign_in, fn -> {:error, :unavailable} end)
      assert close_code(handler.init(options)) in [1008, 1011], "#{inspect(handler)} opens"
      close(user_id)
    end
  end

  test "camera viewers over WebRTC end with the sign-ins and with a refused camera stream", %{user_id: user_id} do
    :ok = RelayPubSub.subscribe_user(user_id)
    UserSockets.end_all(user_id)
    assert_received {:camera_relay_user_ended, ^user_id}

    {handler, options} = List.keyfind!(streams(user_id), CameraRelayStreamHandler, 0)
    refused = %{open(handler, options) | check_sign_in: fn -> {:error, :ended} end}
    handler.handle_info(%Broadcast{topic: "users_sessions:#{user_id}", event: "disconnect", payload: %{}}, refused)
    assert_received {:camera_relay_user_ended, ^user_id}
  end

  test "a stream goes on when the sign-ins of another user are ended", %{user_id: user_id} do
    for {handler, options} <- streams(user_id), do: open(handler, options)
    UserSockets.end_all(Ecto.UUID.generate())

    refute_received %Broadcast{}
  end

  defp streams(user_id) do
    scope = Scope.for_user(%{id: user_id, email: "viewer@example.com", role: :viewer})
    id = Ecto.UUID.generate()

    streams = [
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

    for {handler, options} <- streams, do: {handler, [check_sign_in: fn -> :ok end] ++ options}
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
