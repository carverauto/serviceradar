defmodule ServiceRadarWebNGWeb.AlertLive.Show do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.AlertActions
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.AlertLive.Show.Actions
  alias ServiceRadarWebNGWeb.AlertLive.Show.Context
  alias ServiceRadarWebNGWeb.AlertLive.Show.Groups
  alias ServiceRadarWebNGWeb.AlertLive.Show.Header
  alias ServiceRadarWebNGWeb.AlertLive.Show.Incident
  alias ServiceRadarWebNGWeb.AlertLive.Show.Lifecycle
  alias ServiceRadarWebNGWeb.AlertLive.Show.StreamData
  alias ServiceRadarWebNGWeb.Observability.AnomalyChart
  alias ServiceRadarWebNGWeb.Observability.DetailStreamComponents
  alias ServiceRadarWebNGWeb.Observability.ResourceDetail
  alias ServiceRadarWebNGWeb.Observability.StreamQueryModalComponent
  alias ServiceRadarWebNGWeb.SnmpDisplay
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  @srql_default_limit 25

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]

    {:ok,
     socket
     |> assign(:page_title, "Alert Details")
     |> assign(:alert_id, nil)
     |> assign(:alert, nil)
     |> assign(:resource_context, nil)
     |> assign(:source_device_links?, false)
     |> assign(:error, nil)
     |> assign(:alert_record, nil)
     |> assign(:action_states, AlertActions.action_states(nil))
     |> assign(:alert_snoozed?, false)
     |> assign(:deliveries, [])
     |> assign(:delivery_counts, AlertActions.delivery_counts([]))
     |> assign(:deliveries_error, nil)
     |> assign(:snooze_duration, AlertActions.default_snooze_value())
     |> assign(:snooze_custom_minutes, "")
     |> assign(:can_manage_alerts?, RBAC.can?(scope, AlertActions.permission()))
     |> assign(:can_view_deliveries?, RBAC.can?(scope, AlertActions.deliveries_permission()))
     |> assign(:stream_entries, [])
     |> assign(:stream_severity, "all")
     |> assign(:stream_query, nil)
     |> assign(:stream_query_modal_open, false)
     |> assign(:stream_cursor, nil)
     |> assign(:stream_next_cursor, nil)
     |> assign(:stream_prev_cursor, nil)
     |> assign(:stream_page, 1)
     |> assign(:stream_page_size, StreamData.page_size())
     |> assign(:show_raw_json, false)
     |> assign(:limit, @srql_default_limit)
     |> SRQLPage.init("alerts", default_limit: @srql_default_limit)}
  end

  @impl true
  def handle_params(%{"alert_id" => alert_id}, uri, socket) do
    if connected?(socket), do: show_detail(alert_id, uri, socket), else: {:noreply, socket}
  end

  defp show_detail(alert_id, uri, socket) do
    detail_query = StreamData.detail_query_for_alert(alert_id)

    {result, context} =
      ResourceDetail.read(
        "alerts",
        detail_query <> " limit:1",
        socket.assigns.current_scope,
        &Actions.srql_module().query(&1, &2)
      )

    {alert, error} = Actions.load_alert(result, alert_id, socket.assigns.current_scope)
    chart = Groups.alert_chart_context(alert)
    stream_query = StreamData.stream_query_for_alert(alert)

    {stream, next_cursor, prev_cursor} =
      StreamData.load_stream_page(stream_query, alert, alert_id, nil, socket.assigns.current_scope)

    {:noreply,
     socket
     |> assign(:alert_id, alert_id)
     |> assign(:alert, alert)
     |> assign(:resource_context, context)
     |> assign(:source_device_links?, is_nil(context) and ResourceDetail.inventory?(socket.assigns.current_scope))
     |> assign(:chart_context, chart)
     |> AnomalyChart.assign_chart(chart, Actions.srql_module())
     |> assign(:error, error)
     |> assign(:stream_entries, stream)
     |> assign(:stream_query, stream_query)
     |> assign(:stream_cursor, nil)
     |> assign(:stream_next_cursor, next_cursor)
     |> assign(:stream_prev_cursor, prev_cursor)
     |> assign(:stream_page, 1)
     |> assign(:stream_severity, "all")
     |> assign(:show_raw_json, false)
     |> assign(:page_title, StreamData.page_title_for(alert, alert_id))
     |> StreamData.prefill_srql_bar(detail_query, uri, alert_id)
     |> Actions.load_lifecycle_state(alert_id)}
  end

  @impl true
  def handle_event("set_stream_severity", %{"severity" => severity}, socket)
      when severity in ~w(all critical warning info) do
    {:noreply, assign(socket, :stream_severity, severity)}
  end

  def handle_event("open_stream_query_modal", _params, socket) do
    {:noreply, assign(socket, :stream_query_modal_open, true)}
  end

  def handle_event("stream_next", _params, socket) do
    cursor = socket.assigns.stream_next_cursor

    if is_binary(cursor) and cursor != "" do
      {:noreply, StreamData.load_stream_into_socket(socket, cursor, socket.assigns.stream_page + 1)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("stream_prev", _params, socket) do
    cursor = socket.assigns.stream_prev_cursor
    page = max(socket.assigns.stream_page - 1, 1)

    cond do
      page <= 1 ->
        {:noreply, StreamData.load_stream_into_socket(socket, nil, 1)}

      is_binary(cursor) and cursor != "" ->
        {:noreply, StreamData.load_stream_into_socket(socket, cursor, page)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("copy_id", _params, socket) do
    {:noreply, push_event(socket, "clipboard", %{text: socket.assigns.alert_id || ""})}
  end

  def handle_event("copy_json", _params, socket) do
    text =
      case socket.assigns.alert do
        %{} = alert -> Jason.encode!(alert, pretty: true)
        _ -> ""
      end

    {:noreply, push_event(socket, "clipboard", %{text: text})}
  end

  def handle_event("toggle_raw_json", _params, socket) do
    {:noreply, assign(socket, :show_raw_json, not socket.assigns.show_raw_json)}
  end

  def handle_event("srql_change", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_change", params)}
  end

  def handle_event("srql_submit", params, socket) do
    {:noreply,
     SRQLPage.handle_event(socket, "srql_submit", params,
       fallback_path: "/observability",
       extra_params: %{}
     )}
  end

  def handle_event("srql_reset", params, socket) do
    {:noreply,
     SRQLPage.handle_event(socket, "srql_reset", params,
       fallback_path: "/observability",
       extra_params: %{}
     )}
  end

  def handle_event("srql_builder_toggle", _params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_toggle", %{}, entity: "alerts")}
  end

  def handle_event("srql_builder_change", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_change", params)}
  end

  def handle_event("srql_builder_apply", _params, socket) do
    socket = SRQLPage.handle_event(socket, "srql_builder_apply", %{})
    {:noreply, StreamData.refresh_stream_from_srql(socket)}
  end

  def handle_event("srql_builder_run", _params, socket) do
    {:noreply,
     SRQLPage.handle_event(socket, "srql_builder_run", %{},
       fallback_path: "/observability",
       extra_params: %{}
     )}
  end

  def handle_event("srql_builder_add_filter", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_add_filter", params, entity: "alerts")}
  end

  def handle_event("srql_builder_remove_filter", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_remove_filter", params, entity: "alerts")}
  end

  def handle_event("alert_snooze_duration", %{"duration" => duration} = params, socket) when is_binary(duration) do
    {:noreply,
     socket
     |> assign(:snooze_duration, Actions.whitelisted_duration(duration))
     |> assign(:snooze_custom_minutes, Actions.custom_minutes_value(Map.get(params, "custom_minutes")))}
  end

  def handle_event("alert_snooze_duration", _params, socket), do: {:noreply, socket}

  # Every clause below re-authorizes before it does anything. A hidden button is
  # not authorization: these events are reachable by anyone who can open a
  # socket to this LiveView, so `Actions.authorized_to_manage?/1` runs first and
  # `AlertActions` re-derives the caller's authority from persistence again
  # before it touches the engine.
  def handle_event("alert_acknowledge", _params, socket) do
    Actions.with_authorized_alert(socket, fn scope, alert_id ->
      AlertActions.acknowledge(scope, alert_id)
    end)
  end

  def handle_event("alert_resolve", _params, socket) do
    Actions.with_authorized_alert(socket, fn scope, alert_id ->
      AlertActions.resolve(scope, alert_id)
    end)
  end

  def handle_event("alert_unsnooze", _params, socket) do
    Actions.with_authorized_alert(socket, fn scope, alert_id ->
      AlertActions.unsnooze(scope, alert_id)
    end)
  end

  def handle_event("alert_snooze", params, socket) do
    params = if is_map(params), do: params, else: %{}

    if Actions.authorized_to_manage?(socket) do
      socket =
        socket
        |> assign(:snooze_duration, Actions.whitelisted_duration(Map.get(params, "duration")))
        |> assign(:snooze_custom_minutes, Actions.custom_minutes_value(Map.get(params, "custom_minutes")))

      case AlertActions.snooze_seconds(params) do
        {:ok, seconds} ->
          Actions.with_authorized_alert(socket, fn scope, alert_id ->
            AlertActions.snooze(scope, alert_id, seconds)
          end)

        :error ->
          {:noreply, put_flash(socket, :error, AlertActions.describe_error(:invalid_duration))}
      end
    else
      {:noreply, put_flash(socket, :error, AlertActions.describe_error(:not_authorized))}
    end
  end

  @impl true
  def handle_info(:stream_query_modal_closed, socket) do
    {:noreply, assign(socket, :stream_query_modal_open, false)}
  end

  def handle_info({:stream_query_applied, query}, socket) when is_binary(query) do
    {:noreply,
     socket
     |> assign(:stream_query_modal_open, false)
     |> StreamData.apply_stream_query(query)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :shown_alert, SnmpDisplay.alert(assigns.alert))

    assigns =
      assign(
        assigns,
        :visible_stream,
        DetailStreamComponents.filter_stream_entries(
          assigns.stream_entries,
          assigns.stream_severity,
          :alerts
        )
      )

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="sr-alert-viewer flex min-w-0 max-w-full flex-col pt-2 sm:pt-3 lg:h-[calc(100dvh-7.5rem)] lg:max-h-[calc(100dvh-7.5rem)] lg:overflow-hidden">
        <div :if={@error} class="shrink-0 border-b border-sr-line px-1 py-3 sm:px-2">
          <div class={ui_alert_class(variant: "error")}>
            <.icon name="hero-exclamation-circle" class="size-5 shrink-0" />
            <p>{@error}</p>
          </div>
        </div>

        <div
          :if={is_map(@alert)}
          class="grid min-h-0 min-w-0 max-w-full flex-1 grid-cols-1 overflow-hidden border-t border-sr-line lg:grid-cols-[15.5rem_minmax(0,1fr)] xl:grid-cols-[16.5rem_minmax(0,1fr)]"
        >
          <.detail_stream_pane
            id="alert-stream"
            title="Alert stream"
            class="sr-alert-stream"
            entries={@visible_stream}
            timezone={@current_scope.user.timezone}
            page_count={length(@visible_stream)}
            page={@stream_page}
            selected_id={@alert_id}
            stream_severity={@stream_severity}
            severity_filters={~w(all critical warning info)}
            context_label={StreamData.stream_context_label(@alert)}
            stream_query={@stream_query || Map.get(@srql, :query)}
            editable_query={true}
            has_prev={@stream_page > 1}
            has_next={is_binary(@stream_next_cursor) and @stream_next_cursor != ""}
            empty_label="No matching alerts"
          />

          <section class="flex min-h-0 min-w-0 flex-col overflow-hidden lg:border-l lg:border-sr-line">
            <Header.alert_detail_header stored={@alert} alert={@shown_alert} alert_id={@alert_id} />
            <Lifecycle.alert_lifecycle_bar
              alert_record={@alert_record}
              action_states={@action_states}
              snoozed?={@alert_snoozed?}
              snooze_duration={@snooze_duration}
              snooze_custom_minutes={@snooze_custom_minutes}
              can_manage?={@can_manage_alerts?}
              timezone={@current_scope.user.timezone}
            />
            <Header.alert_meta_strip
              source_links?={@source_device_links?}
              alert={@alert}
              timezone={@current_scope.user.timezone}
            />

            <div class="min-h-0 min-w-0 flex-1 space-y-5 overflow-x-hidden overflow-y-auto px-3 py-5 sm:px-5">
              <Incident.alert_message_hero
                alert={@shown_alert}
                stored={Map.get(@alert, "description")}
              />
              <ResourceDetail.panel
                :if={@resource_context}
                context={@resource_context}
                timezone={@current_scope.user.timezone}
              />
              <AnomalyChart.chart
                :if={@chart_context}
                ctx={@chart_context}
                measurement={@measurement}
                timezone={@current_scope.user.timezone}
                source={:alert}
              />
              <Incident.stateful_incident_summary
                :if={Groups.stateful_incident?(@alert)}
                source_links?={@source_device_links?}
                alert={@shown_alert}
                timezone={@current_scope.user.timezone}
              />
              <Context.alert_context_panel alert={@alert} timezone={@current_scope.user.timezone} />
              <Lifecycle.notification_history
                :if={@can_view_deliveries?}
                alert_id={@alert_id}
                deliveries={@deliveries}
                counts={@delivery_counts}
                error={@deliveries_error}
                timezone={@current_scope.user.timezone}
              />
              <Context.related_links source_links?={@source_device_links?} alert={@alert} />
              <Context.alert_raw_toggle alert={@alert} open?={@show_raw_json} />
            </div>
          </section>
        </div>
      </div>

      <.live_component
        :if={@stream_query_modal_open}
        module={StreamQueryModalComponent}
        id="alert-stream-query-modal"
        title="Alert stream query"
        entity="alerts"
        query={@stream_query || Map.get(@srql, :query)}
        current_scope={@current_scope}
      />
    </Layouts.app>
    """
  end
end
