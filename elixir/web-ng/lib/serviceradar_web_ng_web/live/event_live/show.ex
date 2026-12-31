defmodule ServiceRadarWebNGWeb.EventLive.Show do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.Observability.SignalDisplayComponents

  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadarWebNGWeb.EventLive.Show.Anomaly
  alias ServiceRadarWebNGWeb.EventLive.Show.Bgp
  alias ServiceRadarWebNGWeb.EventLive.Show.Context
  alias ServiceRadarWebNGWeb.EventLive.Show.Data
  alias ServiceRadarWebNGWeb.EventLive.Show.Details
  alias ServiceRadarWebNGWeb.EventLive.Show.Header
  alias ServiceRadarWebNGWeb.EventLive.Show.Payload
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation
  alias ServiceRadarWebNGWeb.EventLive.Show.RuleEditor
  alias ServiceRadarWebNGWeb.EventLive.Show.Security
  alias ServiceRadarWebNGWeb.EventLive.Show.SignalLinks
  alias ServiceRadarWebNGWeb.EventLive.TrivyReportPanel
  alias ServiceRadarWebNGWeb.Observability.AnomalyChart
  alias ServiceRadarWebNGWeb.Observability.DetailStreamComponents
  alias ServiceRadarWebNGWeb.Observability.ResourceDetail
  alias ServiceRadarWebNGWeb.Observability.StreamQueryModalComponent
  alias ServiceRadarWebNGWeb.SnmpDisplay
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  # Matches Observability events tab / SRQL bar defaults when running a query from detail.
  @srql_default_limit 20

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Event Details")
     |> assign(:event_id, nil)
     |> assign(:event, nil)
     |> assign(:resource_context, nil)
     |> assign(:signal_display, nil)
     |> assign(:device_ref, nil)
     |> assign(:related, %{log_id: nil, alert: nil, triggering_event_id: nil})
     |> assign(:error, nil)
     |> assign(:show_alert_rule_builder, false)
     |> assign(:alert_rule_form, %{})
     |> assign(:alert_rule_error, nil)
     |> assign(:stream_entries, [])
     |> assign(:stream_severity, "all")
     |> assign(:stream_query, nil)
     |> assign(:stream_query_modal_open, false)
     |> assign(:stream_cursor, nil)
     |> assign(:stream_next_cursor, nil)
     |> assign(:stream_prev_cursor, nil)
     |> assign(:stream_page, 1)
     |> assign(:stream_page_size, Data.page_size())
     |> assign(:show_raw_json, false)
     |> assign(:anomaly_context, nil)
     |> assign(:limit, @srql_default_limit)
     |> SRQLPage.init("events", default_limit: @srql_default_limit)}
  end

  @impl true
  def handle_params(%{"event_id" => event_id}, uri, socket) do
    if connected?(socket), do: show_detail(event_id, uri, socket), else: {:noreply, socket}
  end

  defp show_detail(event_id, uri, socket) do
    detail_query = Data.detail_query_for_event(event_id)
    {result, context} = Data.read_detail(detail_query, event_id, socket.assigns.current_scope)

    {event, error} = Data.load_event(result)
    stream_query = Data.stream_query_for_event(event)

    {stream, next_cursor, prev_cursor} =
      Data.load_stream_page(stream_query, event, event_id, nil, socket.assigns.current_scope)

    related = Data.build_related(event, socket.assigns.current_scope, context)

    device_lookup_scope = if ResourceDetail.inventory?(socket.assigns.current_scope), do: socket.assigns.current_scope

    signal_display = SignalLinks.build_signal_display(event, device_lookup_scope)
    device_ref = if is_nil(context) && device_lookup_scope, do: Context.legacy_ref(event, device_lookup_scope)
    affected_ref = if device_ref && is_nil(device_ref.guest), do: device_ref

    anomaly_context =
      event |> Anomaly.build_anomaly_context(affected_ref) |> Anomaly.resolve_metric_host(device_lookup_scope)

    socket =
      socket
      |> assign(:event_id, event_id)
      |> assign(:event, event)
      |> assign(:resource_context, context)
      |> assign(:signal_display, signal_display)
      |> assign(:device_ref, device_ref)
      |> assign(:related, related)
      |> assign(:error, error)
      |> assign(:stream_entries, stream)
      |> assign(:stream_query, stream_query)
      |> assign(:stream_cursor, nil)
      |> assign(:stream_next_cursor, next_cursor)
      |> assign(:stream_prev_cursor, prev_cursor)
      |> assign(:stream_page, 1)
      |> assign(:stream_severity, "all")
      |> assign(:show_raw_json, false)
      |> assign(:anomaly_context, anomaly_context)
      |> assign(:page_title, Data.page_title_for(event, event_id))
      |> Data.prefill_srql_bar(detail_query, uri, event_id)

    {:noreply, AnomalyChart.assign_chart(socket, anomaly_context, Data.srql_module())}
  end

  @impl true
  def handle_event("open_alert_rule_builder", _params, socket) do
    if Presentation.can_create_rules?(socket.assigns.current_scope) and is_map(socket.assigns.event) do
      {:noreply,
       socket
       |> assign(:show_alert_rule_builder, true)
       |> assign(:alert_rule_error, nil)
       |> assign(:alert_rule_form, RuleEditor.alert_rule_form_from_event(socket.assigns.event))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_alert_rule_builder", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_alert_rule_builder, false)
     |> assign(:alert_rule_error, nil)}
  end

  def handle_event("change_alert_rule", %{"alert_rule" => params}, socket) do
    form = Map.merge(socket.assigns.alert_rule_form, params)
    {:noreply, assign(socket, :alert_rule_form, form)}
  end

  def handle_event("save_alert_rule", %{"alert_rule" => params}, socket) do
    scope = socket.assigns.current_scope
    form = Map.merge(socket.assigns.alert_rule_form, params)

    with true <- Presentation.can_create_rules?(scope),
         {:ok, attrs} <- RuleEditor.build_alert_rule_attrs(form, socket.assigns.event_id),
         {:ok, rule} <-
           StatefulAlertRule
           |> Ash.Changeset.for_create(:create, attrs, scope: scope)
           |> Ash.create() do
      {:noreply,
       socket
       |> assign(:show_alert_rule_builder, false)
       |> put_flash(:info, "Alert rule \"#{rule.name}\" created successfully.")
       |> push_navigate(to: ~p"/settings/rules?#{%{tab: "alerts"}}")}
    else
      false ->
        {:noreply, socket}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:alert_rule_form, form)
         |> assign(:alert_rule_error, Presentation.format_error(reason))}
    end
  end

  def handle_event("set_stream_severity", %{"severity" => severity}, socket)
      when severity in ~w(all critical high medium low info) do
    {:noreply, assign(socket, :stream_severity, severity)}
  end

  def handle_event("open_stream_query_modal", _params, socket) do
    {:noreply, assign(socket, :stream_query_modal_open, true)}
  end

  def handle_event("stream_next", _params, socket) do
    cursor = socket.assigns.stream_next_cursor

    if is_binary(cursor) and cursor != "" do
      {:noreply, Data.load_stream_into_socket(socket, cursor, socket.assigns.stream_page + 1)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("stream_prev", _params, socket) do
    cursor = socket.assigns.stream_prev_cursor
    page = max(socket.assigns.stream_page - 1, 1)

    cond do
      page <= 1 ->
        {:noreply, Data.load_stream_into_socket(socket, nil, 1)}

      is_binary(cursor) and cursor != "" ->
        {:noreply, Data.load_stream_into_socket(socket, cursor, page)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("copy_id", _params, socket) do
    {:noreply, push_event(socket, "clipboard", %{text: socket.assigns.event_id || ""})}
  end

  def handle_event("copy_json", _params, socket) do
    text =
      case socket.assigns.event do
        %{} = event -> Jason.encode!(event, pretty: true)
        _ -> ""
      end

    {:noreply, push_event(socket, "clipboard", %{text: text})}
  end

  def handle_event("copy_message", _params, socket) do
    text =
      case socket.assigns.event do
        %{} = event -> event |> SnmpDisplay.event() |> Presentation.event_message()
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
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_toggle", %{}, entity: "events")}
  end

  def handle_event("srql_builder_change", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_change", params)}
  end

  def handle_event("srql_builder_apply", _params, socket) do
    socket = SRQLPage.handle_event(socket, "srql_builder_apply", %{})
    {:noreply, Data.refresh_stream_from_srql(socket)}
  end

  def handle_event("srql_builder_run", _params, socket) do
    {:noreply,
     SRQLPage.handle_event(socket, "srql_builder_run", %{},
       fallback_path: "/observability",
       extra_params: %{}
     )}
  end

  def handle_event("srql_builder_add_filter", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_add_filter", params, entity: "events")}
  end

  def handle_event("srql_builder_remove_filter", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_remove_filter", params, entity: "events")}
  end

  @impl true
  def handle_info(:stream_query_modal_closed, socket) do
    {:noreply, assign(socket, :stream_query_modal_open, false)}
  end

  def handle_info({:stream_query_applied, query}, socket) when is_binary(query) do
    {:noreply,
     socket
     |> assign(:stream_query_modal_open, false)
     |> Data.apply_stream_query(query)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :shown_event, SnmpDisplay.event(assigns.event))

    assigns =
      assign(
        assigns,
        :visible_stream,
        DetailStreamComponents.filter_stream_entries(
          assigns.stream_entries,
          assigns.stream_severity,
          :events
        )
      )

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="sr-event-viewer flex min-w-0 max-w-full flex-col pt-2 sm:pt-3 lg:h-[calc(100dvh-7.5rem)] lg:max-h-[calc(100dvh-7.5rem)] lg:overflow-hidden">
        <div :if={@error} class="shrink-0 border-b border-sr-line px-1 py-3 sm:px-2">
          <div class={ui_alert_class(variant: "error")}>
            <.icon name="hero-exclamation-circle" class="size-5 shrink-0" />
            <p>{@error}</p>
          </div>
        </div>

        <div
          :if={is_map(@event)}
          class="grid min-h-0 min-w-0 max-w-full flex-1 grid-cols-1 overflow-hidden border-t border-sr-line lg:grid-cols-[15.5rem_minmax(0,1fr)] xl:grid-cols-[16.5rem_minmax(0,1fr)]"
        >
          <%!-- Desktop-only stream; mobile is detail-only --%>
          <.detail_stream_pane
            id="event-stream"
            title="Event stream"
            class="sr-event-stream"
            entries={@visible_stream}
            timezone={@current_scope.user.timezone}
            page_count={length(@visible_stream)}
            page={@stream_page}
            selected_id={@event_id}
            stream_severity={@stream_severity}
            severity_filters={~w(all critical high medium low info)}
            context_label={Data.stream_context_label(@event)}
            stream_query={@stream_query || Map.get(@srql, :query)}
            editable_query={true}
            has_prev={@stream_page > 1}
            has_next={is_binary(@stream_next_cursor) and @stream_next_cursor != ""}
            empty_label="No matching events"
          />

          <section class="flex min-h-0 min-w-0 flex-col overflow-hidden lg:border-l lg:border-sr-line">
            <Header.event_detail_header
              event={@shown_event}
              event_id={@event_id}
              can_create_rules?={Presentation.can_create_rules?(@current_scope)}
            />
            <Header.event_meta_strip event={@event} timezone={@current_scope.user.timezone} />

            <div class="min-h-0 min-w-0 flex-1 space-y-5 overflow-x-hidden overflow-y-auto px-3 py-5 sm:px-5">
              <Header.event_message_hero event={@shown_event} stored={Map.get(@event, "message")} />
              <ResourceDetail.panel
                :if={@resource_context}
                context={@resource_context}
                timezone={@current_scope.user.timezone}
              />
              <TrivyReportPanel.panel
                :if={TrivyReportPanel.trivy_report?(@event)}
                event={@event}
              />
              <Context.event_context_panel event={@event} timezone={@current_scope.user.timezone} />
              <Context.affected_device
                :if={is_map(@device_ref)}
                device_ref={@device_ref}
                anomaly_context={@anomaly_context}
              />
              <.signal_display_panel
                :if={is_list(@signal_display)}
                id="event-signal-display"
                widgets={@signal_display}
                timezone={@current_scope.user.timezone}
              />
              <Anomaly.anomaly_detection_summary
                :if={Payload.anomaly_finding?(@event)}
                event={@event}
                anomaly_context={@anomaly_context}
                measurement={@measurement}
                timezone={@current_scope.user.timezone}
              />
              <Anomaly.capacity_forecast_summary
                :if={Payload.capacity_forecast_event?(@event)}
                event={@event}
                timezone={@current_scope.user.timezone}
              />
              <Security.waf_finding_summary :if={Payload.waf_event?(@event)} event={@event} />
              <Security.falco_runtime_summary :if={Payload.falco_event?(@event)} event={@event} />
              <Bgp.horizon_bgp_summary :if={Bgp.horizon_bgp_event?(@event)} event={@event} />
              <Context.related_links related={@related} />
              <Details.event_details event={@shown_event} timezone={@current_scope.user.timezone} />
              <Details.event_raw_toggle event={@event} open?={@show_raw_json} />
            </div>
          </section>
        </div>
      </div>

      <.live_component
        :if={@stream_query_modal_open}
        module={StreamQueryModalComponent}
        id="event-stream-query-modal"
        title="Event stream query"
        entity="events"
        query={@stream_query || Map.get(@srql, :query)}
        current_scope={@current_scope}
      />

      <RuleEditor.alert_rule_builder
        :if={@show_alert_rule_builder}
        form={@alert_rule_form}
        error={@alert_rule_error}
      />
    </Layouts.app>
    """
  end

  defdelegate horizon_bgp_summary(assigns), to: Bgp
  defdelegate horizon_bgp_event?(event), to: Bgp
  defdelegate horizon_bgp_facts(event), to: Bgp
end
