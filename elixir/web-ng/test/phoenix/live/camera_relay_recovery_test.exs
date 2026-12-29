defmodule ServiceRadarWebNGWeb.CameraRelayRecoveryTest do
  @moduledoc """
  The /cameras page, without its markup, when a relay cannot be opened.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.CameraRelayRetry

  @moduletag :db_free
  @endpoint ServiceRadarWebNGWeb.Endpoint

  @offline {:error, {:agent_offline, "agent-1"}}
  @env [
    :camera_relay_candidate_loader,
    :camera_relay_session_fetcher,
    :camera_relay_session_manager,
    :camera_relay_session_manager_open_result,
    :camera_relay_session_manager_test_pid
  ]

  defmodule Page do
    @moduledoc false
    use Phoenix.LiveView

    alias ServiceRadarWebNGWeb.CameraLive.Index

    def mount(_params, %{"scope" => scope} = session, socket) do
      {:ok, socket} = Index.mount(%{}, %{}, assign(socket, :current_scope, scope))
      {:noreply, socket} = Index.handle_params(%{"layout" => "4"}, "/cameras", socket)
      {:ok, observe_relays(socket, session)}
    end

    defp observe_relays(socket, %{"observer" => observer}) do
      attach_hook(socket, :rendered_relays, :after_render, fn rendered ->
        for %{camera_source_id: camera, session: %{id: relay}} <- rendered.assigns.camera_tiles do
          send(observer, {:relay_rendered, self(), camera, relay})
        end

        rendered
      end)
    end

    defp observe_relays(socket, _session), do: socket

    defdelegate handle_info(message, socket), to: Index
    defdelegate handle_async(name, result, socket), to: Index

    def render(assigns) do
      ~H"""
      <p :for={tile <- @camera_tiles} :if={tile[:camera_source_id]} id={tile.camera_source_id}>
        {if tile.session, do: tile.session.id, else: tile.error}
      </p>
      <p id="notice">{@relay_notice}</p>
      """
    end
  end

  defmodule Wall do
    @moduledoc false
    use Phoenix.LiveView

    alias ServiceRadarWebNGWeb.CameraRelayRecovery

    def mount(_params, %{"scope" => scope, "tiles" => tiles}, socket) do
      socket = assign(socket, current_scope: scope, tiles: tiles)
      {:ok, CameraRelayRecovery.attach(socket, & &1.assigns.tiles, &show/3)}
    end

    def handle_info({:tiles, tiles}, socket), do: {:noreply, assign(socket, :tiles, tiles)}

    # As a page's relay refresh does.
    def handle_info({:refresh, session_id}, socket) do
      tiles =
        Enum.map(socket.assigns.tiles, fn tile ->
          if CameraMultiview.session_id(tile) == session_id,
            do: CameraRelayRecovery.refresh_tile(socket, tile),
            else: tile
        end)

      {:noreply, assign(socket, :tiles, tiles)}
    end

    def render(assigns) do
      ~H"""
      <p :for={tile <- @tiles} id={tile.camera_source_id}>
        {if tile.session, do: tile.session.id, else: tile.error}
      </p>
      """
    end

    defp show(socket, shown, tile),
      do: assign(socket, :tiles, Enum.map(socket.assigns.tiles, &if(&1 == shown, do: tile, else: &1)))
  end

  setup_all do
    {:ok, _apps} = Application.ensure_all_started([:phoenix_pubsub, :phoenix_live_view])
    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    :ok
  end

  setup do
    previous = Map.new(@env, &{&1, Application.fetch_env(:serviceradar_web_ng, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:serviceradar_web_ng, key, value)
        {key, :error} -> Application.delete_env(:serviceradar_web_ng, key)
      end)
    end)

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager, CameraRelaySessionManagerStub)
    :ok
  end

  test "a camera refused while its agent was offline opens when the agent is back" do
    answer(%{"front" => @offline, "yard" => {:error, :camera_retired}, "gate" => @offline})
    view = open_page([candidate("front", "agent-1"), candidate("yard", "agent-1"), candidate("gate", "agent-2")])

    assert has_element?(view, "#front", "Assigned agent agent-1 is offline")
    assert_asked(~w(front gate yard))

    answer(%{"front" => {:ok, %RelaySession{id: "relay-front", status: :opening}}})
    agent_registered("agent-1")

    assert_receive {:asked, "front"}, 10_000
    render_async(view)
    assert has_element?(view, "#front", "relay-front")
    assert has_element?(view, "#notice", "1 of 4 viewports")

    # The removed camera, and the one of another agent, were not asked for.
    refute_received {:asked, _camera}
  end

  test "a camera refused as unavailable is not retried when its agent returns" do
    answer(%{
      "front" => @offline,
      "offline-cam" => {:error, {:camera_unavailable, "offline"}},
      "disabled-cam" => {:error, {:camera_unavailable, "disabled"}}
    })

    view =
      open_page([
        candidate("front", "agent-1"),
        candidate("offline-cam", "agent-1"),
        candidate("disabled-cam", "agent-1")
      ])

    assert has_element?(view, "#offline-cam", "This camera is offline, so it has no live view.")
    assert has_element?(view, "#disabled-cam", "This camera is disabled, so it has no live view.")
    assert_asked(~w(disabled-cam front offline-cam))

    answer(%{"front" => {:ok, %RelaySession{id: "relay-front", status: :opening}}})
    agent_registered("agent-1")

    assert_receive {:asked, "front"}, 10_000
    render_async(view)
    assert has_element?(view, "#front", "relay-front")

    refute_received {:asked, _camera}
  end

  test "an attempt that is due asks once and waits longer for the next" do
    answer(%{"front" => @offline})
    # As left by a first refusal ten seconds ago.
    refused = CameraRelayRetry.refused(System.monotonic_time(:second) - 10)
    waiting = Map.put(candidate("front", "agent-1"), :relay_retry, refused)

    view = open_page([waiting])

    # Once for the layout, once for the attempt that was due.
    assert_receive {:asked, "front"}, 10_000
    assert_receive {:asked, "front"}, 10_000
    render_async(view)

    assert has_element?(view, "#front", "Assigned agent agent-1 is offline")
    refute_received {:asked, "front"}
  end

  test "a tile whose relay is still being asked for is not asked for again, and shows the answer once it comes" do
    test = self()
    asks = :counters.new(1, [])

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, fn camera, _profile, _opts ->
      :counters.add(asks, 1, 1)
      send(test, {:asked, camera, self()})

      # The layout's open is refused; the retry's waits for the test, longer than any retry delay.
      if :counters.get(asks, 1) == 1 do
        @offline
      else
        receive do
          {:answer, answer} -> answer
        end
      end
    end)

    refused = CameraRelayRetry.refused(System.monotonic_time(:second) - 10)
    waiting = Map.put(candidate("front", "agent-1"), :relay_retry, refused)
    Application.put_env(:serviceradar_web_ng, :camera_relay_candidate_loader, fn _scope, _limit -> [waiting] end)
    # Not awaited: the retry's open stays running.
    session = %{"scope" => scope(), "observer" => self()}
    {:ok, view, _html} = live_isolated(build_conn(), Page, session: session)

    assert_receive {:asked, "front", _layout}, 10_000
    assert_receive {:asked, "front", retry}, 10_000

    # The next attempt falls due, and the agent comes back, while that open still runs.
    send(view.pid, {ServiceRadarWebNGWeb.CameraRelayRecovery, :due})
    send(view.pid, {ServiceRadarWebNGWeb.CameraRelayRecovery, {:agent_back, "agent-1"}})
    agent_registered("agent-1")
    render(view)
    refute_received {:asked, _camera, _opener}

    send(retry, {:answer, {:ok, %RelaySession{id: "relay-front", status: :opening}}})
    # The task exiting and the LiveView applying its answer are separate events.
    page = view.pid
    assert_receive {:relay_rendered, ^page, "front", "relay-front"}, 10_000
    assert has_element?(view, "#front", "relay-front")
    refute_received {:asked, _camera, _opener}
  end

  # Core closes a relay that no viewer joins, and keeps one that another viewer or
  # consumer holds; the page cannot know whether one is about to join.
  test "an answer for a tile that left the page is ignored, and the page closes nothing" do
    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_test_pid, self())
    hold_opens()
    back = Map.put(candidate("back", "agent-1"), :session, %RelaySession{id: "relay-back", status: :active})
    view = open_wall([waiting("front"), back])

    assert_receive {:asked, "front", opener}, 10_000
    send(view.pid, {:tiles, [back]})
    render(view)

    send(opener, {:answer, {:ok, %RelaySession{id: "relay-front", status: :active}}})
    render_async(view)

    refute has_element?(view, "#front")
    assert has_element?(view, "#back", "relay-back")
    refute_received {:close_session, _session, _opts}
  end

  test "agent partition membership broadcasts leave the page running" do
    back = Map.put(candidate("back", "agent-1"), :session, %RelaySession{id: "relay-back", status: :active})
    view = open_wall([back])

    for message <- [
          {:agent_connected_in_partition, "agent-1", "partition-a"},
          {:agent_disconnected_in_partition, "agent-1", "partition-a"}
        ] do
      Phoenix.PubSub.broadcast(ServiceRadar.PubSub, "agent:registrations", message)
    end

    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#back", "relay-back")
    assert Process.alive?(view.pid)
  end

  test "the page does not ask for a relay of a tile while one is being asked for, and shows the answer" do
    hold_opens()
    ended = %{id: "relay-old", status: :closed, close_reason: "relay lease expired"}
    # What a refresh would read: a session stuck opening, which the page asks for again.
    opened_at = DateTime.shift(DateTime.utc_now(), minute: -1)
    stuck = %{id: "relay-old", status: :opening, media_ingest_id: nil, updated_at: opened_at}
    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn _id, _opts -> {:ok, stuck} end)

    view = open_wall([Map.put(candidate("front", "agent-1"), :session, ended)])
    send(view.pid, {ServiceRadarWebNGWeb.CameraRelayRecovery, {:agent_back, "agent-1"}})
    assert_receive {:asked, "front", opener}, 10_000

    send(view.pid, {:refresh, "relay-old"})
    render(view)
    refute_received {:asked, _camera, _opener}

    send(opener, {:answer, {:ok, %RelaySession{id: "relay-new", status: :opening}}})
    render_async(view)
    assert has_element?(view, "#front", "relay-new")
  end

  test "the agent's return revives a tile that used up its attempts, and no tile whose camera refused its credentials" do
    stopped = Map.merge(candidate("front", "agent-1"), %{session: nil, relay_retry: CameraRelayRetry.stopped()})
    refute CameraMultiview.waiting_for_relay?(stopped)
    assert "agent-1" |> then(&CameraMultiview.renew_retry(stopped, &1)) |> CameraMultiview.waiting_for_relay?()
    refute CameraMultiview.renew_retry(stopped, "agent-2")

    refused = %RelaySession{id: "relay-1", status: :failed, failure_reason: "authentication_failed: 401"}
    refute CameraMultiview.renew_retry(%{stopped | session: refused}, "agent-1")
    refute CameraMultiview.renew_retry(%{stopped | session: %{refused | status: :active}}, "agent-1")
  end

  defp hold_opens do
    test = self()

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, fn camera, _profile, _opts ->
      send(test, {:asked, camera, self()})

      receive do
        {:answer, answer} -> answer
      end
    end)
  end

  # Due at once; its attempt starts when the timer fires, or here.
  defp open_wall(tiles) do
    {:ok, view, _html} = live_isolated(build_conn(), Wall, session: %{"scope" => scope(), "tiles" => tiles})
    send(view.pid, {ServiceRadarWebNGWeb.CameraRelayRecovery, :due})
    view
  end

  defp waiting(id) do
    retry = CameraRelayRetry.refused(System.monotonic_time(:second) - 10)
    Map.merge(candidate(id, "agent-1"), %{error: "Assigned agent agent-1 is offline", relay_retry: retry})
  end

  defp open_page(candidates) do
    Application.put_env(:serviceradar_web_ng, :camera_relay_candidate_loader, fn _scope, _limit -> candidates end)
    {:ok, view, _html} = live_isolated(build_conn(), Page, session: %{"scope" => scope()})
    render_async(view)
    view
  end

  defp answer(answers) do
    test = self()

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, fn camera, _profile, _opts ->
      send(test, {:asked, camera})
      Map.fetch!(answers, camera)
    end)
  end

  defp assert_asked(cameras), do: Enum.each(cameras, fn camera -> assert_received {:asked, ^camera} end)

  defp agent_registered(agent_id) do
    message = {:agent_registered, %{agent_id: agent_id, status: :connected}}
    Phoenix.PubSub.broadcast(ServiceRadar.PubSub, "agent:registrations", message)
  end

  defp candidate(id, agent_id) do
    %{
      camera_source_id: id,
      stream_profile_id: "profile-#{id}",
      agent_id: agent_id,
      label: id,
      detail: "main",
      session: nil,
      error: nil
    }
  end

  defp scope do
    permissions = MapSet.new(["devices.view", "devices.cameras.view", "devices.cameras.recordings.view"])
    user_id = "00000000-0000-4000-8000-000000000898"
    if !Process.whereis(Cache), do: start_supervised!(Cache)
    Cache.put(user_id, %AuthorizationContext{permissions: permissions})
    on_exit(fn -> Cache.invalidate(user_id) end)

    %Scope{
      user: %{id: user_id, email: "camera-recovery@example.test", role: :admin, timezone: "Etc/UTC"},
      permissions: permissions
    }
  end
end
