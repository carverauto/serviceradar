defmodule ServiceRadarWebNGWeb.CameraLive.LayoutOpeningLiveTest do
  @moduledoc """
  The /cameras multiview shows each viewport as its relay opens. These drive
  the page through its own events while the test decides when each camera's
  relay open answers.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub

  # Boxed sandbox: every row below is rolled back with the test.
  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    for key <- [
          :camera_relay_session_manager,
          :camera_relay_session_manager_test_pid,
          :camera_relay_session_manager_open_result,
          :camera_relay_candidate_loader,
          :camera_relay_session_fetcher,
          :camera_relay_poll_interval_ms
        ] do
      previous = Application.fetch_env(:serviceradar_web_ng, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:serviceradar_web_ng, key, value)
          :error -> Application.delete_env(:serviceradar_web_ng, key)
        end
      end)
    end

    parent = self()
    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager, CameraRelaySessionManagerStub)

    # Every relay open waits until the test answers it.
    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_session_manager_open_result,
      fn source_id, _profile, _opts ->
        send(parent, {:open_requested, source_id, self()})

        receive do
          {:answer, result} -> result
        end
      end
    )

    %{conn: log_in_user(conn, AshTestHelpers.admin_user_fixture()), system: AshTestHelpers.system_actor()}
  end

  test "every camera is named with its still before a relay answers, and its session keeps that still", %{conn: conn} do
    put_cameras(["camera-a", "camera-b"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    opener = await_open("camera-a")
    assert eventually(fn -> Enum.all?(["camera-a", "camera-b"], &has_element?(view, still(&1))) end)
    assert slots(view) == [nil, nil, nil, nil]
    assert has_element?(view, "#camera-multiview-tile-link-camera-a", "Camera camera-a")

    session = answer(opener)
    assert eventually(fn -> has_element?(view, "#{still("camera-a")} ~ #{player(session)}") end)

    answer_open("camera-b")
    render_async(view)
    assert has_element?(view, still("camera-b"))
  end

  test "a camera that fails to open gives its viewport, named, to the spare before the spare's relay answers",
       %{conn: conn} do
    put_cameras(["camera-a", "camera-b", "camera-c", "camera-d", "camera-e"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    send(await_open("camera-a"), {:answer, {:error, :timeout}})
    spare = await_open("camera-e")

    assert eventually(fn -> view |> cell_stills() |> hd() == still("camera-e") end)
    refute has_element?(view, still("camera-a"))
    assert has_element?(view, "#camera-multiview-tile-link-camera-e", "Camera camera-e")

    session = answer(spare)
    assert eventually(fn -> view |> slots() |> hd() == session end)
  end

  test "the single-camera page names its camera with its still before the relay answers, and keeps both when it fails",
       %{conn: conn, system: system} do
    source = create_source!(system, relay?: true)
    {:ok, view, _html} = live(conn, ~p"/cameras/#{source.id}")

    opener = await_open(source.id)
    assert eventually(fn -> has_element?(view, "#camera-detail-still-#{source.id}") end)
    assert has_element?(view, "h2", source.display_name)

    send(opener, {:answer, {:error, {:agent_offline, "agent-invented"}}})
    render_async(view)

    assert has_element?(view, "#camera-detail-still-#{source.id}")
    assert has_element?(view, "h2", source.display_name)
    assert has_element?(view, ".sr-camera-cell-empty", "Assigned agent agent-invented is offline")
  end

  test "the single-camera page names a camera that has no relay, with its still", %{conn: conn, system: system} do
    source = create_source!(system)
    {:ok, view, _html} = live(conn, ~p"/cameras/#{source.id}")
    render_async(view)

    assert has_element?(view, "#camera-detail-still-#{source.id}")
    assert has_element?(view, "h2", source.display_name)
    assert has_element?(view, ".sr-camera-cell-empty", "Camera source has no assigned agent")
  end

  test "a quality chosen while a layout opens drops the old layout's later viewports and result", %{conn: conn} do
    put_cameras(["camera-a", "camera-b"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    old_a = answer_open("camera-a")
    assert eventually(fn -> has_element?(view, player(old_a)) end)

    view |> element("#camera-multiview-quality-high") |> render_click()
    old_b = answer_open("camera-b")

    # The replacement opens only once the superseded layout has finished.
    new_a_opener = await_open("camera-a")
    new_b_opener = await_open("camera-b")
    refute has_element?(view, player(old_a))
    refute has_element?(view, player(old_b))
    assert slots(view) == [nil, nil, nil, nil]

    new_a = answer(new_a_opener)
    new_b = answer(new_b_opener)
    render_async(view)

    assert has_element?(view, player(new_a))
    assert has_element?(view, player(new_b))
    refute has_element?(view, player(old_a))
    refute has_element?(view, player(old_b))
  end

  test "removing a camera while the layout opens leaves every other viewport in its slot",
       %{conn: conn, system: system} do
    [removed, waiting, shown] = sources = for _ <- 1..3, do: create_source!(system)
    put_cameras(Enum.map(sources, & &1.id))
    {:ok, view, _html} = live(conn, ~p"/cameras")

    removed_session = answer_open(removed.id)
    shown_session = answer_open(shown.id)
    assert eventually(fn -> Enum.all?([removed_session, shown_session], &has_element?(view, player(&1))) end)

    view |> element("#camera-multiview-remove-#{removed.id}") |> render_click()
    waiting_session = answer_open(waiting.id)
    render_async(view)

    refute has_element?(view, player(removed_session))
    assert has_element?(view, player(waiting_session))
    assert has_element?(view, player(shown_session))
    assert slots(view) == [nil, waiting_session, shown_session, nil]
  end

  test "the full screen button shows the element that holds the cameras", %{conn: conn} do
    put_cameras(["camera-a"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    [target] =
      view
      |> element("#camera-wall-fullscreen")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-target")

    assert has_element?(view, "##{target} .sr-camera-cell")
  end

  test "a layout change keeps each camera on the page once, in the slot it had", %{conn: conn} do
    put_cameras(["camera-a", "camera-b"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    shown = answer_open("camera-b")
    assert eventually(fn -> slots(view) == [nil, shown, nil, nil] end)

    view |> element("#camera-multiview-layout-8") |> render_click()
    assert slots(view) == [nil, shown, nil, nil, nil, nil, nil, nil]
    answer_open("camera-a")

    answer_open("camera-b", session: shown)
    refute eventually(fn -> not shown_once?(view, "camera-b", shown) end, 8)

    new_a = answer_open("camera-a")
    render_async(view)

    assert slots(view) == [new_a, shown, nil, nil, nil, nil, nil, nil]
    assert shown_once?(view, "camera-b", shown)
  end

  test "with Auto quality, growing to eight viewports replaces a shown camera's stream with the lower one",
       %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :camera_relay_candidate_loader, fn _scope, _limit, opts ->
      profile = if Keyword.fetch!(opts, :layout_count) <= 4, do: "medium", else: "low"

      [
        %{
          camera_source_id: "camera-a",
          stream_profile_id: "profile-#{profile}",
          label: "Camera A",
          detail: "#{profile} stream",
          session: nil,
          error: nil
        }
      ]
    end)

    {:ok, view, _html} = live(conn, ~p"/cameras")
    medium = answer_open("camera-a")
    render_async(view)

    view |> element("#camera-multiview-layout-8") |> render_click()
    low = answer_open("camera-a")
    render_async(view)

    assert slots(view) == [low, nil, nil, nil, nil, nil, nil, nil]
    refute has_element?(view, player(medium))
  end

  test "a layout change reopens a camera whose shown session ended", %{conn: conn} do
    put_cameras(["camera-a"])
    {:ok, view, _html} = live(conn, ~p"/cameras")
    ended = answer_open("camera-a")
    render_async(view)

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn id, _opts ->
      {:ok, %RelaySession{id: id, status: :closed}}
    end)

    send(view.pid, {:camera_relay_state, %{relay_session_id: ended}})
    render(view)

    view |> element("#camera-multiview-layout-8") |> render_click()
    reopened = answer_open("camera-a")
    render_async(view)

    assert slots(view) == [reopened, nil, nil, nil, nil, nil, nil, nil]
    refute has_element?(view, player(ended))
  end

  test "a session closed while the layout still opens stays closed when the layout finishes", %{conn: conn} do
    put_cameras(["camera-a", "camera-b"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    closed = answer_open("camera-a")
    assert eventually(fn -> has_element?(view, player(closed)) end)

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn id, _opts ->
      status = if id == closed, do: :closed, else: :active
      {:ok, %RelaySession{id: id, status: status, media_ingest_id: "ingest-invented"}}
    end)

    send(view.pid, {:camera_relay_state, %{relay_session_id: closed}})
    assert eventually(fn -> has_element?(view, "#{player(closed)}[data-playback-state=closed]") end)

    answer_open("camera-b")
    render_async(view)

    assert has_element?(view, "#{player(closed)}[data-playback-state=closed]")
  end

  test "a shown session refreshed to a new one survives the finished layout", %{conn: conn} do
    put_cameras(["camera-a", "camera-b"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    first = answer_open("camera-a")
    assert eventually(fn -> has_element?(view, player(first)) end)

    replacement = Ecto.UUID.generate()

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn id, _opts ->
      id = if id == first, do: replacement, else: id
      {:ok, %RelaySession{id: id, status: :active, media_ingest_id: "ingest-invented"}}
    end)

    send(view.pid, {:camera_relay_state, %{relay_session_id: first}})
    assert eventually(fn -> has_element?(view, player(replacement)) end)

    second = answer_open("camera-b")
    render_async(view)

    assert slots(view) == [replacement, second, nil, nil]
    refute has_element?(view, player(first))
  end

  test "a relay session kept across layout changes has a single fallback refresh", %{conn: conn} do
    parent = self()
    Application.put_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms, 300)

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn id, _opts ->
      send(parent, {:refreshed, id})
      {:ok, %RelaySession{id: id, status: :active, media_ingest_id: "ingest-invented"}}
    end)

    put_cameras(["camera-a"])
    {:ok, view, _html} = live(conn, ~p"/cameras")
    session = answer_open("camera-a")
    render_async(view)

    for count <- [8, 2] do
      view |> element("#camera-multiview-layout-#{count}") |> render_click()
      answer_open("camera-a", session: session)
      render_async(view)
    end

    assert_receive {:refreshed, ^session}, 2_000
    refute_receive {:refreshed, ^session}, 200
  end

  defp put_cameras(source_ids) do
    candidates =
      Enum.map(source_ids, fn source_id ->
        %{
          camera_source_id: source_id,
          stream_profile_id: "profile-#{source_id}",
          label: "Camera #{source_id}",
          detail: "Primary stream",
          session: nil,
          error: nil
        }
      end)

    Application.put_env(:serviceradar_web_ng, :camera_relay_candidate_loader, fn _scope, _limit, _opts ->
      candidates
    end)
  end

  # Answers the oldest waiting open of `source_id`; other cameras keep waiting.
  defp answer_open(source_id, opts \\ []), do: source_id |> await_open() |> answer(opts)

  defp await_open(source_id) do
    assert_receive {:open_requested, ^source_id, opener}, 5_000
    opener
  end

  defp answer(opener, opts \\ []) do
    session = Keyword.get_lazy(opts, :session, &Ecto.UUID.generate/0)
    send(opener, {:answer, {:ok, %RelaySession{id: session, status: :opening}}})
    session
  end

  defp shown_once?(view, source_id, session_id) do
    html = view |> render() |> LazyHTML.from_fragment()

    Enum.count(slots(view), &(&1 == session_id)) == 1 and
      Enum.all?([player(session_id), "#camera-multiview-tile-link-#{source_id}"], fn selector ->
        html |> LazyHTML.query(selector) |> Enum.count() == 1
      end)
  end

  defp still(source_id), do: "#camera-multiview-still-#{source_id}"

  defp cell_stills(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-testid=camera-multiview] .sr-camera-cell")
    |> Enum.map(fn cell ->
      case cell |> LazyHTML.query("figure[id]") |> LazyHTML.attribute("id") do
        [id | _] -> "#" <> id
        [] -> nil
      end
    end)
  end

  defp player(session_id), do: "#camera-multiview-relay-#{session_id}"

  defp slots(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-testid=camera-multiview] .sr-camera-cell")
    |> Enum.map(fn cell ->
      case cell |> LazyHTML.query("[data-relay-session-id]") |> LazyHTML.attribute("data-relay-session-id") do
        [session_id | _] -> session_id
        [] -> nil
      end
    end)
  end

  defp eventually(check, attempts \\ 40) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(25)
        eventually(check, attempts - 1)
    end
  end

  defp create_source!(system, opts \\ []) do
    device = AshTestHelpers.device_fixture()
    agent = if Keyword.get(opts, :relay?, false), do: %{assigned_agent_id: "agent-invented"}, else: %{}

    source =
      Source.create_source!(
        Map.merge(
          %{
            device_uid: device.uid,
            vendor: "synthetic-nvr",
            vendor_camera_id: Ecto.UUID.generate(),
            display_name: "Gate camera #{System.unique_integer([:positive])}"
          },
          agent
        ),
        actor: system
      )

    if agent != %{} do
      StreamProfile.create_profile!(
        %{camera_source_id: source.id, profile_name: "Invented stream", relay_eligible: true},
        actor: system
      )
    end

    source
  end
end
