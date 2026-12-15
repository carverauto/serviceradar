defmodule ServiceRadarWebNGWeb.AnomalyLive.Index do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.SRQL.EntityAccess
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
       |> Page.load_list(params, uri, :rows, @limits)}
    else
      {:noreply, socket |> put_flash(:error, "Choose an anomaly query.") |> push_navigate(to: @path)}
    end
  end

  @impl true
  def handle_event("srql_" <> _rest = event, params, socket) do
    opts = [entity: socket.assigns.srql.entity, fallback_path: @path] ++ @limits
    {:noreply, Page.handle_event(socket, event, params, opts)}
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
          <div :if={@rows != []} class="overflow-x-auto">
            <table class="table table-sm">
              <thead>
                <tr>
                  <th>{if @history?, do: "Observed", else: "Last seen"}</th>
                  <th>Device and metric</th>
                  <th>Detector</th>
                  <th>{if @history?, do: "Transition", else: "Status"}</th>
                  <th>{if @history?, do: "Evidence", else: "Peak score"}</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={{row, index} <- Enum.with_index(@rows)}>
                  <td>
                    <.user_time
                      id={"anomaly-result-#{index}"}
                      value={row["observed_at"] || row["last_seen_at"]}
                      timezone={@current_scope.user.timezone || "Etc/UTC"}
                      style={:compact}
                    />
                  </td>
                  <td>
                    <.link navigate={~p"/devices/#{row["device_uid"]}"} class="link link-primary">
                      {row["device_uid"]}
                    </.link>
                    <div class="text-xs text-sr-muted">
                      {row["metric_name"]}<span :if={row["if_index"]}> / Interface {row["if_index"]}</span>
                    </div>
                  </td>
                  <td>{row["detector"]}</td>
                  <td>
                    {row["transition"] || row["status"]}
                    <div :if={@history?}>{row["reason"]}</div>
                  </td>
                  <td :if={@history?}>
                    <div :for={{label, key} <- evidence_fields()} :if={is_number(row[key])}>
                      {label} {number(row[key])}
                    </div>
                  </td>
                  <td :if={!@history?}>
                    {number(row["peak_score"])}
                    <.link class="link link-primary ml-2" patch={history_path(row["episode_uid"])}>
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

  defp history_path(uid) do
    query = ~s(in:anomaly_transitions episode_uid:"#{QueryData.escape_value(uid)}" sort:observed_at:asc limit:50)
    ~p"/observability/anomalies?#{%{q: query}}"
  end

  defp evidence_fields do
    [{"Sample", "sample_value"}, {"Score", "score"}, {"Drift target", "drift_target"}, {"Drift level", "drift_level"}]
  end

  defp number(n) when is_float(n), do: Float.round(n, 3)
  defp number(n), do: n || "Unavailable"
end
