defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraGridFieldsTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.TestSupport.CameraCatalogSRQLStub, only: [camera_id: 1, cameras: 1, install: 1]

  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraGridParams
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelParams

  @moduletag :db_free
  @endpoint ServiceRadarWebNGWeb.Endpoint

  defmodule Editor do
    @moduledoc false
    use Phoenix.LiveView

    alias ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraGridFields

    def mount(_params, %{"params" => params, "test" => test}, socket),
      do: {:ok, assign(socket, form: Phoenix.Component.to_form(params, as: :panel), test: test)}

    def handle_event("save", %{"panel" => params}, socket) do
      send(socket.assigns.test, {:saved, params})
      {:noreply, socket}
    end

    def render(assigns) do
      ~H"""
      <form id="editor" phx-submit="save">
        <CameraGridFields.camera_grid_fields form={@form} panel_id="wall" scope={:editor} />
      </form>
      """
    end
  end

  setup_all do
    {:ok, _apps} = Application.ensure_all_started([:phoenix_pubsub, :phoenix_live_view])
    :ok
  end

  setup do
    srql_module = Application.get_env(:serviceradar_web_ng, :srql_module)

    on_exit(fn ->
      Application.delete_env(:serviceradar_web_ng, :camera_catalog_srql_stub)

      if srql_module,
        do: Application.put_env(:serviceradar_web_ng, :srql_module, srql_module),
        else: Application.delete_env(:serviceradar_web_ng, :srql_module)
    end)
  end

  test "pins are found by name, ordered, and saved with the other options" do
    install(cameras(3))
    # This pin is a camera the editor may not view: it is kept, by its id.
    hidden = camera_id(900)

    config = %{"page_size" => 9, "pinned_camera_ids" => [camera_id(1), hidden], "tour_interval_seconds" => 30}
    params = Map.put(PanelParams.default(), "visual_type", "camera_grid")
    params = Map.merge(params, CameraGridParams.from_config(config))

    {:ok, view, html} = live_isolated(build_conn(), Editor, session: %{"params" => params, "test" => self()})
    assert html =~ "1. Camera 1"
    assert html =~ "2. #{hidden}"

    view |> element("input[type=search]") |> render_change(%{"camera_pin_search" => ~s|Camera" in:devices|})
    assert_received {:srql, ~s|in:cameras name:"%Camera\\" in:devices%"|, %{scope: :editor, limit: 10}}

    pin = "#camera-pins-wall-pin-"
    view |> element("#camera-pins-wall-add-#{camera_id(3)}") |> render_click()
    view |> element("#{pin}#{camera_id(3)} button", "Move up") |> render_click()
    view |> element("#{pin}#{camera_id(1)} button", "Unpin") |> render_click()

    view |> element("#editor") |> render_submit()
    assert_received {:saved, saved}

    assert PanelParams.attrs(Map.merge(params, saved)).visual_config == %{
             "page_size" => 9,
             "pinned_camera_ids" => [camera_id(3), hidden],
             "tour_interval_seconds" => 30,
             "show_offline" => true
           }
  end

  test "a radar is labelled in the search results and as a pin, a camera in neither" do
    [radar, camera] = cameras(2)
    install([Map.put(radar, "sensor_kind", "radar"), Map.put(camera, "sensor_kind", "camera")])
    params = Map.put(PanelParams.default(), "visual_type", "camera_grid")

    {:ok, view, _html} = live_isolated(build_conn(), Editor, session: %{"params" => params, "test" => self()})
    view |> element("input[type=search]") |> render_change(%{"camera_pin_search" => "Camera"})
    assert radar_labels(view, "li") == 1

    for id <- [camera["id"], radar["id"]], do: view |> element("#camera-pins-wall-add-#{id}") |> render_click()
    assert radar_labels(view, "#camera-pins-wall-pin-#{radar["id"]}") == 1
    assert radar_labels(view, "li") == 1

    # Reopened, the editor reads its saved pins again.
    saved = Map.merge(params, CameraGridParams.from_config(%{"pinned_camera_ids" => [camera["id"], radar["id"]]}))
    {:ok, view, _html} = live_isolated(build_conn(), Editor, session: %{"params" => saved, "test" => self()})
    assert radar_labels(view, "#camera-pins-wall-pin-#{radar["id"]}") == 1
    assert radar_labels(view, "li") == 1
  end

  defp radar_labels(view, within) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{within} [data-role='camera-radar-badge']")
    |> Enum.count()
  end
end
