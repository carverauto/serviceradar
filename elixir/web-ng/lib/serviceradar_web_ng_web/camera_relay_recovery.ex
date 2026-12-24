defmodule ServiceRadarWebNGWeb.CameraRelayRecovery do
  @moduledoc """
  Asks again for the relays a LiveView's camera tiles could not get, or lost.

  A tile whose relay was refused for a passing reason, as when its agent is
  offline or has no room, waits (`CameraRelayRetry`) and is tried again. When its
  agent comes back it is tried at once, also after its attempts were used up.
  A tile whose relay is being asked for is left alone until the answer comes,
  also by the page (`opening?/2`, `refresh_tile/2`). A relay opened for a tile
  that is no longer on the page is released unless another tile shows it.
  Tiles whose relay ended follow their session through
  `CameraMultiview.refresh_tile_session/2`; here they only gain from the agent's
  return.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, put_private: 3, start_async: 3]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.CameraMultiview

  require Logger

  @registrations_topic "agent:registrations"
  # Every page that shows a camera of the agent hears it return at the same time.
  @agent_back_spread_ms 2_000

  @doc """
  Recovers the tiles of a connected LiveView. `tiles` reads them from the socket
  and `show` replaces one: it receives the tile shown and the tile to show.
  """
  @spec attach(Socket.t(), (Socket.t() -> [map()]), (Socket.t(), map(), map() -> Socket.t())) :: Socket.t()
  def attach(socket, tiles, show) when is_function(tiles, 1) and is_function(show, 3) do
    if connected?(socket) do
      :ok = Phoenix.PubSub.subscribe(ServiceRadar.PubSub, @registrations_topic)
      page = %{tiles: tiles, show: show}

      socket
      |> put_private(__MODULE__, %{armed: nil, opening: %{}})
      |> attach_hook(__MODULE__, :after_render, &arm(&1, page))
      |> attach_hook(__MODULE__, :handle_info, &handle_info(&1, &2, page))
      |> attach_hook(__MODULE__, :handle_async, &handle_async(&1, &2, &3, page))
    else
      socket
    end
  end

  # One timer is outstanding, for the tile due first.
  defp arm(socket, page) do
    due = for tile <- waiting(socket, page), do: tile.relay_retry.due_at

    case {Enum.min(due, fn -> nil end), state(socket).armed} do
      {due_at, %{due_at: due_at}} ->
        socket

      {due_at, armed} ->
        if armed, do: Process.cancel_timer(armed.timer)
        put_state(socket, armed: due_at && %{due_at: due_at, timer: send_at(due_at)})
    end
  end

  defp waiting(socket, page),
    do: Enum.filter(page.tiles.(socket), &(CameraMultiview.waiting_for_relay?(&1) and not opening?(socket, &1)))

  @doc "Whether a relay is being asked for the tile's camera."
  @spec opening?(Socket.t(), map()) :: boolean()
  def opening?(socket, tile) do
    case socket.private[__MODULE__] do
      %{opening: opening} -> Map.has_key?(opening, tile[:camera_source_id])
      nil -> false
    end
  end

  @doc """
  `CameraMultiview.refresh_tile_session/2` for a page's tile, which leaves the
  tile as it is while a relay is being asked for it: the answer replaces it.
  """
  @spec refresh_tile(Socket.t(), map()) :: map() | nil
  def refresh_tile(socket, tile) do
    if opening?(socket, tile),
      do: tile,
      else: CameraMultiview.refresh_tile_session(socket.assigns.current_scope, tile)
  end

  @doc """
  Releases `session`, opened for a tile that no longer waits for it, unless it
  ended or one of `tiles` shows it. Another viewer of the relay keeps it open.
  """
  @spec release_unshown(Socket.t(), [map()], map() | nil) :: Socket.t()
  def release_unshown(socket, tiles, session) do
    id = CameraMultiview.session_id(%{session: session})

    if is_binary(id) and CameraMultiview.live_session?(session) and
         not Enum.any?(tiles, &(CameraMultiview.session_id(&1) == id)) do
      scope = socket.assigns.current_scope
      start_async(socket, {__MODULE__, :release, make_ref()}, fn -> CameraMultiview.release_relay(scope, id) end)
    else
      socket
    end
  end

  defp state(socket), do: socket.private[__MODULE__]
  defp put_state(socket, changes), do: put_private(socket, __MODULE__, Map.merge(state(socket), Map.new(changes)))

  defp send_at(due_at) do
    delay_ms = max(due_at * 1000 - System.monotonic_time(:millisecond), 0)
    Process.send_after(self(), {__MODULE__, :due}, delay_ms)
  end

  defp handle_info({__MODULE__, :due}, socket, page) do
    {:halt, socket |> put_state(armed: nil) |> retry(waiting(socket, page), page) |> arm(page)}
  end

  # Sent once the agent's control session can take commands.
  defp handle_info({:agent_registered, %{agent_id: agent_id, status: :connected}}, socket, page) do
    if renewed(socket, agent_id, page) != [],
      do: Process.send_after(self(), {__MODULE__, {:agent_back, agent_id}}, :rand.uniform(@agent_back_spread_ms))

    {:halt, socket}
  end

  defp handle_info({__MODULE__, {:agent_back, agent_id}}, socket, page) do
    renewed = renewed(socket, agent_id, page)
    socket = Enum.reduce(renewed, socket, fn {shown, tile}, socket -> page.show.(socket, shown, tile) end)
    {:halt, retry(socket, Enum.map(renewed, fn {_shown, tile} -> tile end), page)}
  end

  defp handle_info({registration, _agent}, socket, _page)
       when registration in [:agent_registered, :agent_disconnected, :agent_unregistered], do: {:halt, socket}

  defp handle_info(_message, socket, _page), do: {:cont, socket}

  defp renewed(socket, agent_id, page) do
    for shown <- page.tiles.(socket),
        not opening?(socket, shown),
        tile = CameraMultiview.renew_retry(shown, agent_id),
        do: {shown, tile}
  end

  # The attempt is counted on the page before the relay is requested, so an
  # answer that never arrives is followed by the next attempt.
  defp retry(socket, tiles, page) do
    {socket, opening} =
      Enum.reduce(tiles, {socket, []}, fn shown, {socket, opening} ->
        {outcome, tile} = CameraMultiview.start_retry(shown)
        socket = if tile == shown, do: socket, else: page.show.(socket, shown, tile)
        {socket, if(outcome == :open, do: [tile | opening], else: opening)}
      end)

    if opening == [] do
      socket
    else
      scope = socket.assigns.current_scope
      ref = make_ref()

      socket
      |> put_state(opening: Enum.reduce(opening, state(socket).opening, &Map.put(&2, &1.camera_source_id, ref)))
      |> start_async({__MODULE__, ref}, fn ->
        Enum.zip(opening, CameraMultiview.open_camera_tiles(scope, opening, fn _tile -> :ok end))
      end)
    end
  end

  defp handle_async({__MODULE__, ref}, {:ok, answers}, socket, page) do
    socket = answered(socket, ref)
    {:halt, answers |> Enum.reduce(socket, &show_answer(&2, &1, page)) |> arm(page)}
  end

  defp handle_async({__MODULE__, ref}, {:exit, reason}, socket, page) do
    Logger.warning("Camera relays could not be reopened: #{inspect(reason, limit: 20, printable_limit: 200)}")
    {:halt, socket |> answered(ref) |> arm(page)}
  end

  defp handle_async({__MODULE__, :release, _ref}, _result, socket, _page), do: {:halt, socket}

  defp handle_async(_name, _result, socket, _page), do: {:cont, socket}

  defp answered(socket, ref),
    do: put_state(socket, opening: Map.reject(state(socket).opening, fn {_camera, asked} -> asked == ref end))

  # A tile that changed since it was asked for, or left the page, keeps what it
  # is, and the relay opened for it is released.
  defp show_answer(socket, {asked, answer}, page) do
    asked_for = &{&1[:camera_source_id], &1[:relay_retry], CameraMultiview.session_id(&1)}
    tiles = page.tiles.(socket)

    case Enum.find(tiles, &(asked_for.(&1) == asked_for.(asked))) do
      nil ->
        if CameraMultiview.session_id(answer) == CameraMultiview.session_id(asked),
          do: socket,
          else: release_unshown(socket, tiles, answer.session)

      shown ->
        page.show.(socket, shown, answer)
    end
  end
end
