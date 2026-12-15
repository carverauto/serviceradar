defmodule ServiceRadarWebNGWeb.AnomalyLive.Index do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityComponents, as: Display
  alias ServiceRadarWebNGWeb.DeviceLive.QueryData
  alias ServiceRadarWebNGWeb.SRQL.Page

  @path "/observability/anomalies"
  @limits [default_limit: 50, max_limit: 100]

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :page_title, "Anomaly history")}
  end

  @impl true
  def handle_params(params, uri, socket) do
    entity =
      case params["q"] do
        q when is_binary(q) and q != "" -> EntityAccess.extract_entity(q)
        _ -> "anomaly_episodes"
      end

    if entity in ~w(anomaly_episodes anomaly_transitions) do
      {:noreply,
       socket
       |> Page.init(entity, @limits)
       |> Page.load_list(params, uri, :rows, @limits)
       |> load_names()}
    else
      {:noreply, socket |> put_flash(:error, "Choose an anomaly query.") |> push_navigate(to: @path)}
    end
  end

  @impl true
  def handle_event("srql_" <> _rest = event, params, socket) do
    opts = [entity: socket.assigns.srql.entity, fallback_path: @path] ++ @limits
    updated = Page.handle_event(socket, event, params, opts)
    {:noreply, if(socket.assigns.rows == updated.assigns.rows, do: updated, else: load_names(updated))}
  end

  defp load_names(socket) do
    ids = socket.assigns.rows |> Enum.map(& &1["device_uid"]) |> Enum.filter(&is_binary/1) |> Enum.uniq()
    assign(socket, :names, device_names(ids, socket.assigns.current_scope))
  end

  defp device_names([], _scope), do: %{}

  defp device_names(ids, scope) do
    module = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
    values = Enum.map_join(ids, ",", fn id -> ~s|"#{QueryData.escape_value(id)}"| end)
    query = "in:devices uid:(#{values}) limit:#{length(ids)}"
    {devices, _, _} = QueryData.execute(module, query, scope)

    Map.new(devices, fn device ->
      name = Enum.find([device["name"], device["hostname"], device["ip"]], &(&1 not in [nil, "", device["uid"]]))
      {device["uid"], name}
    end)
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :history?, assigns.srql.entity == "anomaly_transitions")

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="mx-auto max-w-7xl space-y-4 p-6">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <h1 class="text-xl font-semibold text-sr-ink">
            {if @history?, do: "Anomaly transitions", else: "Anomaly episodes"}
          </h1>
          <.ui_button :if={@history?} patch={~p"/observability/anomalies"} variant="outline" size="sm">
            All episodes
          </.ui_button>
          <.ui_button
            :if={!@history?}
            navigate={~p"/observability/health"}
            variant="outline"
            size="sm"
          >
            Fleet health
          </.ui_button>
        </div>
        <.ui_panel>
          <p :if={@srql.loading} class="text-sm text-sr-muted">Loading anomaly history...</p>
          <p :if={@srql.error} role="alert" class="text-sm text-error">{@srql.error}</p>
          <p :if={!@srql.loading && !@srql.error && @rows == []} class="text-sm text-sr-muted">
            {if @history?,
              do:
                "No recorded transitions match this query. Older episodes may lack opening evidence.",
              else: "No episodes match this query."}
          </p>
          <div :if={@rows != []} class="sr-ui-table-shell">
            <table class={ui_table_class(size: "sm")}>
              <thead>
                <tr>
                  <th>{if @history?, do: "Observed", else: "Last seen"}</th>
                  <th>Device and metric</th>
                  <th>Pattern</th>
                  <th>{if @history?, do: "What happened", else: "Status"}</th>
                  <th>{if @history?, do: "Reading", else: "History"}</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={{row, index} <- Enum.with_index(@rows)}>
                  <td class="whitespace-nowrap tabular-nums">
                    <.user_time
                      id={"anomaly-result-#{index}"}
                      value={row["observed_at"] || row["last_seen_at"]}
                      timezone={@current_scope.user.timezone || "Etc/UTC"}
                      style={:compact}
                    />
                  </td>
                  <td>
                    <.link
                      :if={row["device_uid"]}
                      navigate={~p"/devices/#{row["device_uid"]}"}
                      class="font-semibold text-sr-brand hover:underline [overflow-wrap:anywhere]"
                    >
                      {@names[row["device_uid"]] || "View device"}
                    </.link>
                    <div class="mt-1 text-xs text-sr-muted [overflow-wrap:anywhere]">
                      {Display.traffic_name(row["metric_name"]) || row["metric_name"]}<span :if={
                        row["if_index"]
                      }> · Interface {row["if_index"]}</span>
                    </div>
                  </td>
                  <td>{pattern(row["detector"])}</td>
                  <td>
                    <span class="font-medium">{status(row["transition"] || row["status"])}</span>
                    <div
                      :if={@history? && row["reason"]}
                      class="mt-1 max-w-xs text-xs text-sr-muted [overflow-wrap:anywhere]"
                    >
                      {reason(row["reason"])}
                    </div>
                  </td>
                  <td :if={@history?} class="tabular-nums">
                    <span class="whitespace-nowrap">{Display.format_metric_value(
                      row["sample_value"],
                      row
                    )}</span>
                    <details
                      :if={
                        is_number(row["score"]) || is_number(row["drift_target"]) ||
                          is_number(row["drift_level"])
                      }
                      class="mt-1 text-xs text-sr-muted"
                    >
                      <summary class="cursor-pointer">Technical details</summary>
                      <div :for={{label, key} <- evidence_fields()} :if={is_number(row[key])}>
                        {label} {if key == "score",
                          do: number(row[key]),
                          else: Display.format_metric_value(row[key], row)}
                      </div>
                    </details>
                  </td>
                  <td :if={!@history?}>
                    <.link
                      :if={row["episode_uid"]}
                      class="whitespace-nowrap font-medium text-sr-brand hover:underline"
                      patch={history_path(row["episode_uid"])}
                    >
                      View history
                    </.link>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <.ui_pagination
            prev_cursor={@srql.pagination["prev_cursor"]}
            next_cursor={@srql.pagination["next_cursor"]}
            limit={@limit}
            current_page={@pagination_page}
            result_count={length(@rows)}
          />
        </.ui_panel>
      </div>
    </Layouts.app>
    """
  end

  defp pattern("spike"), do: "Sudden change"
  defp pattern("drift"), do: "Sustained change"
  defp pattern(other), do: other

  defp status("open"), do: "Open"
  defp status("update"), do: "Updated"
  defp status("clear"), do: "Closed"
  defp status("cleared"), do: "Closed"
  defp status("stale_closed"), do: "Updates stopped"
  defp status(other), do: other

  defp reason("recovered"), do: "Several readings in a row passed the check"
  defp reason("still open"), do: "Still open at the last check"
  defp reason("flap merged"), do: "The problem briefly returned"
  defp reason(other), do: Display.plain_reason(other)

  defp history_path(uid) do
    query = ~s(in:anomaly_transitions episode_uid:"#{QueryData.escape_value(uid)}" sort:observed_at:asc limit:50)
    ~p"/observability/anomalies?#{%{q: query}}"
  end

  defp evidence_fields do
    [{"Score", "score"}, {"Drift target", "drift_target"}, {"Drift level", "drift_level"}]
  end

  defp number(n) when is_float(n), do: Float.round(n, 3)
  defp number(n), do: n || "Unavailable"
end
