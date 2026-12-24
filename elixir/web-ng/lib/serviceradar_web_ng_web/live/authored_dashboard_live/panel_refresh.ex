defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelRefresh do
  @moduledoc """
  Reloads the panels of an open dashboard on their stored intervals.

  Each panel has its own timer, armed only while the browser reports the tab as
  visible (the `DashboardPanels` hook). A reload runs outside the LiveView
  process, and the next interval starts when it has finished, so a panel never
  has two loads at once and a slow query is not asked for more often than it can
  answer. The timers and loads end with the LiveView.

  Loads are spread (`PanelSchedule`), also when a tab is shown again after its
  panels' time passed.

  A reload only replaces the panel's rows, never the panel, its layout or the
  editor's form. The panel being edited waits until its editor is closed.
  """

  use Phoenix.VerifiedRoutes,
    endpoint: ServiceRadarWebNGWeb.Endpoint,
    router: ServiceRadarWebNGWeb.Router,
    statics: ServiceRadarWebNGWeb.static_paths()

  import Phoenix.Component, only: [update: 3]

  import Phoenix.LiveView,
    only: [attach_hook: 4, cancel_async: 2, push_navigate: 2, put_flash: 3, put_private: 3, start_async: 3]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Dashboards.PanelRefreshInterval
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelSchedule

  require Logger

  @typedoc """
  Loads a panel for a scope: `(scope, dashboard, panel, variable_values)`.
  `{:error, :access_lost}` means that the viewer may no longer open the dashboard.
  """
  @type load ::
          (term(), map(), map(), map() -> {:ok, result :: term(), trend :: term()} | {:error, term()})

  @doc "Adds the refresh to a dashboard LiveView. Nothing reloads before `start/1`."
  @spec attach(Socket.t(), load()) :: Socket.t()
  def attach(socket, load) when is_function(load, 4) do
    socket
    |> put_private(__MODULE__, %{load: load, visible?: false, panels: %{}})
    |> attach_hook(__MODULE__, :handle_event, &handle_event/3)
    |> attach_hook(__MODULE__, :handle_info, &handle_info/2)
    |> attach_hook(__MODULE__, :handle_async, &handle_async/3)
  end

  @doc "Starts over with the panels the dashboard has now. Call it when they were just loaded."
  @spec start(Socket.t()) :: Socket.t()
  def start(socket) do
    socket = stop(socket)

    Enum.reduce(panels(socket), socket, fn panel, socket ->
      case interval_ms(panel) do
        0 -> socket
        interval_ms -> schedule(socket, panel, PanelSchedule.first_delay_ms(interval_ms))
      end
    end)
  end

  @doc "Ends every timer and running reload, as before the page loads the panels itself."
  @spec stop(Socket.t()) :: Socket.t()
  def stop(socket), do: socket |> state() |> Map.fetch!(:panels) |> Map.keys() |> Enum.reduce(socket, &stop(&2, &1))

  @doc "Reloads one panel at the viewer's request, in place of a reload that is running."
  @spec run_now(Socket.t(), map()) :: Socket.t()
  def run_now(socket, panel) do
    %{current_scope: scope, dashboard: dashboard, variable_values: values} = socket.assigns
    socket = stop(socket, panel.id)
    result = state(socket).load.(scope, dashboard, panel, values)

    socket = show(socket, panel.id, result)

    case result do
      {:error, :access_lost} -> socket
      {:ok, {:error, _reason}, _trend} -> refreshed(socket, panel, :error, "Panel could not be refreshed")
      {:ok, _result, {:error, _reason}} -> refreshed(socket, panel, :error, "Panel could not be refreshed")
      {:ok, _result, _trend} -> refreshed(socket, panel, :info, "Panel refreshed")
      {:error, _reason} -> refreshed(socket, panel, :error, "Panel could not be refreshed")
    end
  end

  defp refreshed(socket, panel, kind, message),
    do: socket |> schedule(panel, interval_ms(panel)) |> put_flash(kind, message)

  defp handle_event("dashboard_tab_visibility", %{"visible" => visible?}, socket) when is_boolean(visible?),
    do: {:halt, set_visible(socket, visible?)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_info({__MODULE__, {:due, panel_id}}, socket) do
    %{visible?: visible?, panels: entries} = state(socket)
    panel = Enum.find(panels(socket), &(&1.id == panel_id))

    socket =
      case entries[panel_id] do
        %{load: nil} when visible? and not is_nil(panel) -> reload(socket, panel)
        _hidden_loading_or_gone -> socket
      end

    {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp handle_async({__MODULE__, panel_id, _ref} = load, result, socket) do
    socket =
      case state(socket).panels[panel_id] do
        %{load: ^load} -> finish(socket, panel_id, result)
        # Stopped, or replaced by a later load.
        _entry -> socket
      end

    {:halt, socket}
  end

  defp handle_async(_name, _result, socket), do: {:cont, socket}

  defp set_visible(socket, visible?) do
    case state(socket) do
      %{visible?: ^visible?} -> socket
      _ when visible? -> socket |> put_state(visible?: true) |> catch_up()
      %{panels: entries} -> put_state(socket, visible?: false, panels: Map.new(entries, &disarm/1))
    end
  end

  # In the dashboard's order, so that the panels at the top are current first.
  defp catch_up(socket) do
    entries = state(socket).panels
    due = for %{id: id} <- panels(socket), %{load: nil, due_at: due_at} <- [entries[id]], do: {id, due_at}

    due
    |> PanelSchedule.catch_up(now())
    |> Enum.reduce(socket, fn {id, due_at}, socket -> arm(socket, id, due_at) end)
  end

  defp reload(%{assigns: %{editing_panel_id: id}} = socket, %{id: id} = panel) do
    socket |> stop(id) |> schedule(panel, interval_ms(panel))
  end

  defp reload(socket, panel) do
    %{current_scope: scope, dashboard: dashboard, variable_values: values} = socket.assigns
    run = state(socket).load
    load = {__MODULE__, panel.id, make_ref()}

    socket
    |> stop(panel.id)
    |> put_entry(panel.id, %{timer: nil, due_at: nil, load: load})
    |> start_async(load, fn -> run.(scope, dashboard, panel, values) end)
  end

  defp finish(socket, panel_id, result) do
    result =
      case result do
        {:ok, result} ->
          result

        {:exit, reason} ->
          Logger.warning("Dashboard panel reload stopped: #{inspect(reason, limit: 20, printable_limit: 200)}")
          {:error, "The query stopped unexpectedly."}
      end

    panel = Enum.find(panels(socket), &(&1.id == panel_id))
    socket = socket |> stop(panel_id) |> show(panel_id, result)
    if panel && result != {:error, :access_lost}, do: schedule(socket, panel, interval_ms(panel)), else: socket
  end

  defp show(socket, _panel_id, {:error, :access_lost}) do
    socket
    |> stop()
    |> put_flash(:error, "Dashboard not found")
    |> push_navigate(to: ~p"/analytics")
  end

  defp show(socket, panel_id, {:error, reason}),
    do: update(socket, :panel_results, &Map.put(&1, panel_id, keep_rows({:error, reason}, &1[panel_id])))

  defp show(socket, panel_id, {:ok, result, trend}) do
    last_trend = socket.assigns.trend_results[panel_id]

    socket
    |> update(:panel_results, &Map.put(&1, panel_id, keep_rows(result, &1[panel_id])))
    |> update(:trend_results, &Map.put(&1, panel_id, keep_rows(trend, last_trend)))
  end

  # A viewer who may no longer run the query does not keep its rows either.
  defp keep_rows({:error, reason}, {:ok, last}) when reason != :forbidden,
    do: {:ok, Map.put(last, :refresh_error, reason)}

  defp keep_rows(result, _last), do: result

  defp schedule(socket, _panel, 0), do: socket

  defp schedule(socket, panel, delay_ms) do
    due_at = now() + delay_ms
    socket = put_entry(socket, panel.id, %{timer: nil, due_at: due_at, load: nil})
    if state(socket).visible?, do: arm(socket, panel.id, due_at), else: socket
  end

  defp arm(socket, panel_id, due_at) do
    timer = Process.send_after(self(), {__MODULE__, {:due, panel_id}}, max(due_at - now(), 0))
    put_entry(socket, panel_id, %{timer: timer, due_at: due_at, load: nil})
  end

  defp stop(socket, panel_id) do
    case Map.pop(state(socket).panels, panel_id) do
      {nil, _entries} ->
        socket

      {entry, entries} ->
        disarm({panel_id, entry})
        socket = put_state(socket, panels: entries)
        if entry.load, do: cancel_async(socket, entry.load), else: socket
    end
  end

  defp disarm({panel_id, %{timer: timer} = entry}) do
    if timer && Process.cancel_timer(timer) == false do
      # The timer fired; its message may still be waiting.
      receive do
        {__MODULE__, {:due, ^panel_id}} -> :ok
      after
        0 -> :ok
      end
    end

    {panel_id, %{entry | timer: nil}}
  end

  defp panels(%{assigns: %{dashboard: %{panels: panels}}}) when is_list(panels), do: panels
  defp panels(_socket), do: []

  defp interval_ms(panel), do: PanelRefreshInterval.for_panel(panel) * 1000

  defp now, do: System.monotonic_time(:millisecond)

  defp state(socket), do: Map.fetch!(socket.private, __MODULE__)
  defp put_state(socket, changes), do: put_private(socket, __MODULE__, Map.merge(state(socket), Map.new(changes)))

  defp put_entry(socket, panel_id, entry), do: put_state(socket, panels: Map.put(state(socket).panels, panel_id, entry))
end
