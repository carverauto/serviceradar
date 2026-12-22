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
    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, fn source_id, _profile, _opts ->
      send(parent, {:open_requested, source_id, self()})

      receive do
        {:answer, result} -> result
      end
    end)

    %{conn: log_in_user(conn, AshTestHelpers.admin_user_fixture()), system: AshTestHelpers.system_actor()}
  end

  test "a quality chosen while a layout opens drops the old layout's later viewports and result", %{conn: conn} do
    put_cameras(["camera-a", "camera-b"])
    {:ok, view, _html} = live(conn, ~p"/cameras")

    old_a = answer_open("camera-a")
    assert eventually(fn -> has_element?(view, player(old_a)) end)

    view |> element("#camera-multiview-quality-high") |> render_click()
    old_b = answer_open("camera-b")

    new_a = answer_open("camera-a")
    new_b = answer_open("camera-b")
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
    assert eventually(fn -> has_element?(view, player(shown_session)) end)

    view |> element("#camera-multiview-remove-#{removed.id}") |> render_click()
    waiting_session = answer_open(waiting.id)
    render_async(view)

    refute has_element?(view, player(removed_session))
    assert has_element?(view, player(waiting_session))
    assert has_element?(view, player(shown_session))
    assert slots(view) == [nil, waiting_session, shown_session, nil]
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

    Application.put_env(:serviceradar_web_ng, :camera_relay_candidate_loader, fn _scope, _limit, _opts -> candidates end)
  end

  # Answers the oldest waiting open of `source_id`; other cameras keep waiting.
  defp answer_open(source_id, opts \\ []) do
    session = Keyword.get_lazy(opts, :session, &Ecto.UUID.generate/0)
    assert_receive {:open_requested, ^source_id, opener}, 5_000
    send(opener, {:answer, {:ok, %RelaySession{id: session, status: :opening}}})
    session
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

  defp create_source!(system) do
    device = AshTestHelpers.device_fixture()

    Source.create_source!(
      %{
        device_uid: device.uid,
        vendor: "synthetic-nvr",
        vendor_camera_id: Ecto.UUID.generate(),
        display_name: "Gate camera #{System.unique_integer([:positive])}"
      },
      actor: system
    )
  end
end
