defmodule ServiceRadarWebNGWeb.AuthoredDashboardPanelRefreshTest do
  @moduledoc """
  The reload of dashboard panels, without a database: the test answers every
  load, and sends the timer messages itself.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelFormComponents
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelParams
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelRefresh
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelRefreshComponents
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelSchedule

  @moduletag :db_free
  @endpoint ServiceRadarWebNGWeb.Endpoint

  defmodule Dashboard do
    @moduledoc false
    use Phoenix.LiveView

    import ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelComponents

    def mount(_params, %{"panels" => panels, "test" => test}, socket) do
      load = fn scope, _dashboard, panel, values ->
        case Process.delete(:answer) do
          nil ->
            send(test, {:load, self(), panel.id, {scope, values}})

            receive do
              {:answer, answer} -> answer
              {:crash, reason} -> exit(reason)
            end

          answer ->
            answer
        end
      end

      {:ok,
       socket
       |> assign(
         test: test,
         current_scope: :viewer,
         dashboard: %{panels: panels},
         editing_panel_id: nil,
         variable_values: %{"site" => "SITE01"},
         panel_results: Map.new(panels, &{&1.id, {:ok, table("first #{&1.id}")}}),
         trend_results: %{}
       )
       |> PanelRefresh.attach(load)
       |> PanelRefresh.start()}
    end

    def handle_event("edit", %{"id" => id}, socket), do: {:noreply, assign(socket, :editing_panel_id, id)}
    def handle_event("restart", _params, socket), do: {:noreply, PanelRefresh.start(socket)}

    # A refresh the viewer asked for, answered at once.
    def handle_event("run_now", %{"id" => id, "answer" => answer}, socket) do
      Process.put(:answer, run_now_answer(answer))
      panel = Enum.find(socket.assigns.dashboard.panels, &(&1.id == id))
      {:noreply, PanelRefresh.run_now(socket, panel)}
    end

    def terminate(_reason, socket) do
      send(socket.assigns.test, {:stopped_with_timers, Map.keys(socket.private[PanelRefresh].panels)})
    end

    defp run_now_answer("access_lost"), do: {:error, :access_lost}
    defp run_now_answer("trend_failed"), do: {:ok, {:ok, table("now")}, {:error, "The trend is unavailable."}}

    def render(assigns) do
      ~H"""
      <.panel_result
        :for={panel <- @dashboard.panels}
        panel={panel}
        result={@panel_results[panel.id]}
        trend={@trend_results[panel.id]}
      />
      """
    end

    def table(message), do: %{rows: [%{"message" => message}], fields: [%{name: "message", type: :string}]}
  end

  setup_all do
    {:ok, _apps} = Application.ensure_all_started([:phoenix_pubsub, :phoenix_live_view])
    :ok
  end

  test "a panel shows its new rows, loaded with the viewer's scope and variables" do
    view = open([panel("events", 5)])
    due(view, "events")

    assert_receive {:load, load, "events", {:viewer, %{"site" => "SITE01"}}}
    assert render(view) =~ "first events"

    html = answer(view, load, rows("second events"))
    assert html =~ "second events"
    refute html =~ "first events"
  end

  test "a panel is not loaded again while a load of it runs, and other panels are" do
    view = open([panel("events", 5), panel("alerts", 5)])
    due(view, "events")
    assert_receive {:load, load, "events", _}

    due(view, "events")
    refute_received {:load, _, "events", _}

    due(view, "alerts")
    assert_receive {:load, other, "alerts", _}
    send(other, {:answer, rows("second alerts")})

    answer(view, load, rows("second events"))
    due(view, "events")
    assert_receive {:load, _load, "events", _}
  end

  test "nothing reloads while the tab is hidden, and it resumes when the tab is shown" do
    view = open([panel("events", 5), panel("static", 0)], visible: false)
    assert timers(view) == %{}
    due(view, "events")
    refute_received {:load, _, _, _}

    show_tab(view, true)
    assert %{"events" => remaining_ms} = timers(view)
    assert remaining_ms <= 5_000

    show_tab(view, false)
    assert timers(view) == %{}
    due(view, "events")
    refute_received {:load, _, _, _}
  end

  test "a load that ends after its tab was hidden shows its rows and sets no timer" do
    view = open([panel("events", 5)])
    due(view, "events")
    assert_receive {:load, load, "events", _}

    show_tab(view, false)
    assert answer(view, load, rows("second events")) =~ "second events"
    assert timers(view) == %{}
  end

  test "the next reload is a whole interval after the last one ended, at least 5 seconds" do
    view = open([panel("events", 60), panel("low", 1)])

    for {id, interval_ms} <- [{"events", 60_000}, {"low", 5_000}] do
      due(view, id)
      assert_receive {:load, load, ^id, _}
      before = System.monotonic_time(:millisecond)
      answer(view, load, rows("second"))
      remaining_ms = Map.fetch!(timers(view), id)
      passed_ms = System.monotonic_time(:millisecond) - before
      assert remaining_ms in (interval_ms - passed_ms - 1)..interval_ms
    end
  end

  test "a failed reload keeps the last rows and says so, until one succeeds" do
    view = open([panel("events", 5)])

    failed = reload(view, "events", {:ok, {:error, "The warehouse is unavailable."}, nil})
    assert failed =~ "first events"
    assert has_element?(view, "[data-role=panel-refresh-error]", "The warehouse is unavailable.")

    assert reload(view, "events", {:error, "The database is unavailable."}) =~ "first events"
    assert has_element?(view, "[data-role=panel-refresh-error]", "The database is unavailable.")

    assert reload(view, "events", rows("second events")) =~ "second events"
    refute has_element?(view, "[data-role=panel-refresh-error]")
  end

  test "a reload task crash keeps the last rows, shows the error, and reschedules" do
    view = open([panel("events", 5)])
    due(view, "events")
    assert_receive {:load, load, "events", _}
    send(load, {:crash, :boom})

    html = render_async(view)
    assert html =~ "first events"
    assert has_element?(view, "[data-role=panel-refresh-error]", "The query stopped unexpectedly.")
    assert Map.has_key?(timers(view), "events")
  end

  test "a failed trend reload keeps the last trend and shows the refresh error banner" do
    view = open([panel("events", 5)])
    assert reload(view, "events", {:ok, {:ok, Dashboard.table("first events")}, {:ok, Dashboard.table("prior trend")}})

    html = reload(view, "events", {:ok, {:ok, Dashboard.table("second events")}, {:error, "The trend is unavailable."}})
    assert html =~ "second events"
    assert has_element?(view, "[data-role=panel-refresh-error]", "The trend is unavailable.")
  end

  test "a viewer who may no longer run the query loses its rows" do
    view = open([panel("events", 5)])
    html = reload(view, "events", {:ok, {:error, :forbidden}, nil})

    refute html =~ "first events"
    assert html =~ "Could not preview this query"
  end

  test "a viewer who may no longer open the dashboard leaves it" do
    view = open([panel("events", 5)])
    due(view, "events")
    assert_receive {:load, load, "events", _}
    send(load, {:answer, {:error, :access_lost}})

    assert_redirect(view, "/analytics")
    assert_receive {:stopped_with_timers, []}
  end

  test "a viewer who may no longer open the dashboard leaves it when refreshing a panel by hand" do
    view = open([panel("events", 5), panel("alerts", 5)])
    render_hook(view, "run_now", %{"id" => "events", "answer" => "access_lost"})

    assert_redirect(view, "/analytics")
    assert_receive {:stopped_with_timers, []}
  end

  test "a refresh by hand whose trend failed says that it failed" do
    view = open([panel("events", 5)])
    render_hook(view, "run_now", %{"id" => "events", "answer" => "trend_failed"})

    assert :sys.get_state(view.pid).socket.assigns.flash == %{"error" => "Panel could not be refreshed"}
    assert Map.has_key?(timers(view), "events")
  end

  test "the panel being edited waits until its editor is closed" do
    view = open([panel("events", 5)])
    render_hook(view, "edit", %{"id" => "events"})
    due(view, "events")
    refute_received {:load, _, _, _}
    assert Map.has_key?(timers(view), "events")

    render_hook(view, "edit", %{"id" => nil})
    due(view, "events")
    assert_receive {:load, _load, "events", _}
  end

  test "a load that runs when the panels change is ended, and its answer is not shown" do
    view = open([panel("events", 5)])
    due(view, "events")
    assert_receive {:load, load, "events", _}
    ended = Process.monitor(load)

    render_hook(view, "restart", %{})
    assert_receive {:DOWN, ^ended, :process, ^load, _reason}

    assert render_async(view) =~ "first events"
    refute has_element?(view, "[data-role=panel-refresh-error]")
    assert reload(view, "events", rows("second events")) =~ "second events"
  end

  test "first reloads are spread, never later than the interval" do
    delays = for _panel <- 1..200, do: PanelSchedule.first_delay_ms(5_000)
    assert Enum.all?(delays, &(&1 in 2_500..4_999))
    assert length(Enum.uniq(delays)) > 100

    assert Enum.all?(1..200, fn _panel -> PanelSchedule.first_delay_ms(3_600_000) in 3_570_000..3_599_999 end)
  end

  test "after hours in a hidden tab the overdue panels follow one another, and the others keep their time" do
    now = 10_000_000
    due = [{"a", now - 9_000_000}, {"later", now + 40}, {"b", now - 1}, {"c", now}]

    assert PanelSchedule.catch_up(due, now) == [{"a", now}, {"later", now + 40}, {"b", now + 250}, {"c", now + 500}]
  end

  test "the refresh badge abbreviates whole minutes and hours only" do
    badge = fn seconds ->
      render_component(&PanelRefreshComponents.refresh_badge/1, panel: panel("events", seconds))
    end

    labels = [{5, "5s"}, {60, "1m"}, {90, "90s"}, {120, "2m"}, {3_600, "1h"}, {5_400, "90m"}, {5_430, "5430s"}]

    for {seconds, label} <- labels do
      assert badge.(seconds) =~ ~r/Refresh #{label}\b/
    end

    refute badge.(0) =~ "Refresh"

    camera_badge =
      render_component(&PanelRefreshComponents.refresh_badge/1,
        panel: %{panel("wall", 30) | visual_type: :camera_grid}
      )

    refute camera_badge =~ "Refresh"
  end

  test "the panel form shows the refresh interval for tables and hides it for camera grids" do
    table_form =
      render_component(&PanelFormComponents.panel_form_fields/1,
        form: Phoenix.Component.to_form(PanelParams.default(), as: :panel),
        current_scope: nil
      )

    assert table_form =~ "Refresh interval seconds"
    assert table_form =~ "The shortest is 5 seconds."

    camera_form =
      render_component(&PanelFormComponents.panel_form_fields/1,
        form: Phoenix.Component.to_form(Map.put(PanelParams.default(), "visual_type", "camera_grid"), as: :panel),
        current_scope: nil
      )

    refute camera_form =~ "Refresh interval seconds"
  end

  defp panel(id, seconds) do
    %{
      id: id,
      title: "Panel #{id}",
      srql_query: "in:#{id}",
      visual_type: :table,
      data_binding: %{},
      display_config: %{},
      visual_config: %{},
      refresh_interval_seconds: seconds
    }
  end

  defp rows(message), do: {:ok, {:ok, Dashboard.table(message)}, nil}

  defp open(panels, opts \\ []) do
    session = %{"panels" => panels, "test" => self()}
    {:ok, view, _html} = live_isolated(build_conn(), Dashboard, session: session)
    if Keyword.get(opts, :visible, true), do: show_tab(view, true)
    view
  end

  # What the DashboardPanels hook reports.
  defp show_tab(view, visible?), do: render_hook(view, "dashboard_tab_visibility", %{"visible" => visible?})

  # Fires a panel's timer now, and returns once the dashboard handled it.
  defp due(view, id) do
    send(view.pid, {PanelRefresh, {:due, id}})
    render(view)
  end

  defp reload(view, id, answer) do
    due(view, id)
    assert_receive {:load, load, ^id, _}
    answer(view, load, answer)
  end

  defp answer(view, load, answer) do
    send(load, {:answer, answer})
    render_async(view)
  end

  # The milliseconds left on each armed timer.
  defp timers(view) do
    for {id, %{timer: timer}} when is_reference(timer) <- :sys.get_state(view.pid).socket.private[PanelRefresh].panels,
        into: %{},
        do: {id, Process.read_timer(timer)}
  end
end
