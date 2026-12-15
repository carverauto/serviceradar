defmodule ServiceRadarWebNGWeb.ObservabilityHealthLive.Index do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Infrastructure.HealthEvent
  alias ServiceRadar.Observability.AnomalyEpisode
  alias ServiceRadar.Observability.SeasonalDisposition.EdgeBaselineProducer
  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityComponents
  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityData
  alias ServiceRadarWebNGWeb.SRQL.Builder
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  require Logger

  @anomaly_query "in:events event_type:(anomaly,anomaly_detection) time:last_24h sort:time:desc,id:desc limit:25"
  @health_query "in:events rollup_stats:anomaly_findings time:last_24h limit:1"
  # Read projections and skips together. A later skip retires an earlier
  # projection for the same resource, even when both are in the recent window.
  @capacity_query "in:capacity_forecasts time:last_24h sort:forecasted_at:desc limit:500"
  @capacity_visible_rows 25
  @capacity_skipped_top_reasons 3
  @capacity_skipped_visible_max 4
  @srql_default_limit 25

  @doc "The anomaly-findings rollup the overview's summary counts read."
  @spec health_query() :: String.t()
  def health_query, do: @health_query

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Observability Health")
     |> assign(:loading?, connected?(socket))
     |> assign(:overview, empty_overview(:loading))
     |> assign(:capacity_query, @capacity_query)
     |> assign(:sections, [])
     |> assign(:selected_capacity, nil)
     |> assign(:limit, @srql_default_limit)
     |> SRQLPage.init("capacity_forecasts", default_limit: @srql_default_limit)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    capacity_query = capacity_query_from_params(params)
    socket = prefill_srql_bar(socket, capacity_query, uri)

    if connected?(socket) do
      scope = socket.assigns.current_scope

      {:noreply,
       socket
       |> assign(:capacity_query, capacity_query)
       |> assign(:selected_capacity, nil)
       |> assign(:loading?, true)
       |> start_async(:observability_health_overview, fn ->
         load_overview(scope, capacity_query)
       end)}
    else
      {:noreply, assign(socket, :capacity_query, capacity_query)}
    end
  end

  @impl true
  def handle_async(:observability_health_overview, {:ok, overview}, socket) do
    {:noreply, socket |> assign(:loading?, false) |> assign(:overview, overview)}
  end

  def handle_async(:observability_health_overview, {:exit, reason}, socket) do
    Logger.warning("Failed to load observability health overview: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:loading?, false)
     |> assign(:overview, empty_overview(:error))}
  end

  @impl true
  def handle_event("open_capacity_row", %{"index" => index}, socket) do
    overview = socket.assigns.overview

    with i when i >= 0 <- parse_index(index), %{} = row <- Enum.at(overview.capacity_rows, i) do
      sections = AnomalyCapacityData.forecast_history(srql_module(), row, socket.assigns.current_scope)

      {:noreply, assign(socket, selected_capacity: row, sections: sections)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_anomaly_capacity_detail", _params, socket) do
    {:noreply, assign(socket, selected_capacity: nil, sections: [])}
  end

  def handle_event("findings_page", %{"direction" => direction}, socket) do
    page = socket.assigns.overview.findings

    case page_cursors(page, direction) do
      [cursor | _] = cursors ->
        case findings_page(socket.assigns.current_scope, cursor, cursors) do
          {:ok, updated} -> {:noreply, update(socket, :overview, &%{&1 | findings: updated})}
          _ -> {:noreply, put_flash(socket, :error, "Could not load this page of findings.")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("srql_change", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_change", params)}
  end

  def handle_event("srql_submit", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_submit", params, fallback_path: "/observability/health")}
  end

  def handle_event("srql_reset", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_reset", params, fallback_path: "/observability/health")}
  end

  def handle_event("srql_builder_toggle", _params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_toggle", %{}, entity: "capacity_forecasts")}
  end

  def handle_event("srql_builder_change", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_change", params)}
  end

  def handle_event("srql_builder_apply", _params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_apply", %{})}
  end

  def handle_event("srql_builder_run", _params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_run", %{}, fallback_path: "/observability/health")}
  end

  def handle_event("srql_builder_add_filter", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_add_filter", params, entity: "capacity_forecasts")}
  end

  def handle_event("srql_builder_remove_filter", params, socket) do
    {:noreply, SRQLPage.handle_event(socket, "srql_builder_remove_filter", params, entity: "capacity_forecasts")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="sr-observability-page mx-auto max-w-7xl space-y-5 p-6 font-sans">
        <.observability_chrome
          active_pane="health"
          title="Observability Health"
          subtitle="Anomaly findings, capacity runway, and causal-health signals in one fleet view."
        />

        <div
          :if={@overview.status in [:error, :partial]}
          class="rounded-lg border border-warning/30 bg-warning/10 p-4 text-sm text-warning"
        >
          Some observability health queries did not complete. Showing the data that is currently available.
        </div>

        <div :if={@loading?} class="rounded-lg border border-sr-line bg-sr-surface p-4">
          <div class="flex items-center gap-3 text-sm text-sr-muted">
            <.ui_spinner size="sm" />
            <span>Loading observability health...</span>
          </div>
        </div>

        <section class="grid gap-3 md:grid-cols-3">
          <.health_stat
            label="Anomaly findings"
            value={@overview.anomaly_count}
            detail="Events, including updates and recoveries"
            href={observability_href(@overview.anomaly_query)}
            tone="warning"
          />
          <.health_stat
            label="At-risk capacity"
            value={@overview.capacity_count}
            detail="Resources at or approaching a warning level"
            href={~p"/observability/health?#{%{q: @overview.capacity_query}}"}
            tone="error"
          />
          <.health_stat
            label="Health findings"
            value={@overview.health_count}
            detail="Anomaly and capacity event stream"
            href={observability_href(@overview.health_query)}
            tone="info"
          />
        </section>

        <AnomalyCapacityComponents.seasonal_coverage
          :if={!@loading?}
          coverage={@overview.seasonal_coverage}
          delivery={Map.get(@overview, :delivery)}
          timezone={@current_scope.user.timezone || "Etc/UTC"}
        />

        <section class="grid gap-5 min-w-0 grid-cols-1">
          <div class="rounded-lg border border-sr-line bg-sr-surface">
            <div class="flex flex-wrap items-center justify-between gap-3 border-b border-sr-line px-5 py-4">
              <div>
                <h2 class="text-base font-semibold">Capacity Runway</h2>
                <p class="text-xs text-sr-muted">
                  Select a resource to see how usage has changed and when it could reach the warning level.
                </p>
              </div>
              <.ui_button
                navigate={~p"/observability/health?#{%{q: @capacity_query}}"}
                size="xs"
                variant="outline"
              >
                Refresh query
              </.ui_button>
            </div>

            <div class="divide-y divide-sr-line">
              <p :if={@overview.capacity_rows == []} class="p-5 text-sm text-sr-muted">
                No projected capacity risks found.
              </p>
              <button
                :for={{row, index} <- Enum.with_index(@overview.capacity_rows)}
                id={"capacity-row-#{index}"}
                type="button"
                phx-click="open_capacity_row"
                phx-value-index={index}
                class="grid w-full min-w-0 grid-cols-2 items-center gap-3 px-5 py-4 text-left text-sm hover:bg-sr-subtle/60 md:grid-cols-5"
              >
                <span class="col-span-2 min-w-0 [overflow-wrap:anywhere]">
                  <strong class="block">{resource_label(row)}</strong>
                  <span class="text-xs text-sr-muted">{metric_label(row)}</span>
                </span>
                <span><span class="block text-xs text-sr-muted">Usage</span>{AnomalyCapacityComponents.format_metric_value(
                  row["current_value"],
                  row
                )}</span>
                <span><span class="block text-xs text-sr-muted">Warning level</span>{AnomalyCapacityComponents.format_metric_value(
                  row["exhaustion_threshold"],
                  row
                )}</span>
                <span class="col-span-2 md:col-span-1">
                  <%= if capacity_status(row) == "Threshold reached" do %>
                    <.ui_badge size="sm" variant="warning">Threshold reached</.ui_badge>
                  <% else %>
                    <span class="block text-xs text-sr-muted">Projected warning date</span>
                    <.user_time
                      id={"observability-capacity-#{capacity_time_key(row, index)}-projected-exhaustion-at"}
                      value={value(row, "projected_exhaustion_at")}
                      timezone={@current_scope.user.timezone || "Etc/UTC"}
                      style={:compact}
                    />
                  <% end %>
                </span>
              </button>
            </div>

            <div
              :if={show_capacity_skipped?(@overview)}
              class="border-t border-sr-line px-5 py-3 text-xs text-sr-muted"
            >
              {capacity_skipped_summary(@overview.capacity_skipped)}
            </div>
          </div>
        </section>

        <section class="rounded-lg border border-sr-line bg-sr-surface">
          <div class="flex flex-wrap items-center justify-between gap-3 border-b border-sr-line px-5 py-4">
            <div>
              <h2 class="text-base font-semibold">Recent Anomaly Findings</h2>
              <p class="text-xs text-sr-muted">
                Simultaneous CPU reports for a host are grouped within each page. Each reading opens its own event.
              </p>
            </div>
            <.ui_button
              navigate={"/observability/anomalies?" <> URI.encode_query(%{q: "in:anomaly_episodes time:last_7d limit:50"})}
              size="xs"
              variant="neutral"
            >
              Browse episodes
            </.ui_button>
            <.ui_button
              navigate={observability_href(@overview.anomaly_query)}
              size="xs"
              variant="outline"
            >
              Open events
            </.ui_button>
          </div>

          <div class="divide-y divide-sr-line">
            <div :if={@overview.findings.rows == []} class="p-6 text-sm text-sr-muted">
              No anomaly findings found in the last 24 hours.
            </div>
            <.finding_group
              :for={group <- finding_groups(@overview.findings.rows)}
              group={group}
              timezone={@current_scope.user.timezone || "Etc/UTC"}
            />
          </div>
          <div class="flex flex-wrap items-center justify-end gap-3 border-t border-sr-line px-5 py-3 text-sm">
            <.ui_button
              id="findings-prev"
              size="sm"
              variant="outline"
              disabled={length(@overview.findings.cursors) == 1}
              phx-click="findings_page"
              phx-value-direction="prev"
            >Previous</.ui_button>
            Page {length(@overview.findings.cursors)}
            <.ui_button
              id="findings-next"
              size="sm"
              variant="outline"
              disabled={!@overview.findings.next}
              phx-click="findings_page"
              phx-value-direction="next"
            >Next</.ui_button>
          </div>
        </section>
      </div>

      <AnomalyCapacityComponents.anomaly_capacity_detail_modal
        :if={is_map(@selected_capacity)}
        detail={%{kind: "capacity", row: @selected_capacity}}
        metric_sections={@sections}
        timezone={@current_scope.user.timezone || "Etc/UTC"}
      >
        <:actions>
          <div class="mt-4 flex flex-wrap gap-2">
            <.ui_button
              :if={capacity_device_uid(@selected_capacity)}
              navigate={~p"/devices/#{capacity_device_uid(@selected_capacity)}"}
              size="sm"
              variant="outline"
            >View device</.ui_button>
            <.ui_button
              navigate={~p"/observability/health?#{%{q: capacity_row_query(@selected_capacity)}}"}
              size="sm"
              variant="outline"
            >Filter runway</.ui_button>
          </div>
        </:actions>
      </AnomalyCapacityComponents.anomaly_capacity_detail_modal>
    </Layouts.app>
    """
  end

  attr :label, :string, required: true
  attr :value, :integer, required: true
  attr :detail, :string, required: true
  attr :href, :string, required: true
  attr :tone, :string, default: "base"

  defp health_stat(assigns) do
    ~H"""
    <.link
      navigate={@href}
      class="block rounded-lg border border-sr-line bg-sr-surface p-4 hover:border-sr-brand/40"
    >
      <div class="text-xs font-semibold uppercase tracking-normal text-sr-muted">{@label}</div>
      <div class={["mt-2 text-3xl font-semibold", stat_tone_class(@tone)]}>{@value}</div>
      <div class="mt-1 text-xs text-sr-muted">{@detail}</div>
    </.link>
    """
  end

  defp capacity_query_from_params(params) when is_map(params) do
    case Map.get(params, "q") do
      q when is_binary(q) ->
        q = String.trim(q)

        if q != "" and String.contains?(q, "in:capacity_forecasts") do
          q
        else
          @capacity_query
        end

      _ ->
        @capacity_query
    end
  end

  defp capacity_query_from_params(_), do: @capacity_query

  defp prefill_srql_bar(socket, query, uri) when is_binary(query) do
    page_path =
      case uri do
        path when is_binary(path) and path != "" -> URI.parse(uri).path || "/observability/health"
        _ -> "/observability/health"
      end

    srql =
      (socket.assigns[:srql] || %{})
      |> Map.merge(%{
        enabled: true,
        entity: "capacity_forecasts",
        query: query,
        draft: query,
        page_path: page_path,
        error: nil,
        loading: false,
        builder_available: true,
        builder_open: false
      })
      |> sync_builder_state(query)

    assign(socket, :srql, srql)
  end

  defp sync_builder_state(srql, query) do
    case Builder.parse(query) do
      {:ok, builder} ->
        Map.merge(srql, %{
          builder: builder,
          builder_available: true,
          builder_supported: true,
          builder_sync: true
        })

      {:error, _} ->
        Map.merge(srql, %{
          builder_available: true,
          builder_supported: false,
          builder_sync: false
        })
    end
  end

  defp parse_index(index) when is_binary(index) do
    case Integer.parse(index) do
      {i, _} -> i
      :error -> -1
    end
  end

  defp parse_index(index) when is_integer(index), do: index
  defp parse_index(_), do: -1

  defp latest_delivery(scope) do
    query =
      Ash.Query.for_read(
        HealthEvent,
        :current_status,
        %{
          entity_type: :core,
          entity_id: EdgeBaselineProducer.heartbeat_check_id()
        },
        scope: scope
      )

    case Ash.read_one(query, scope: scope) do
      {:ok, event} -> event
      {:error, _} -> nil
    end
  end

  defp load_overview(scope, capacity_query) do
    summary_result = query_rows(health_query(), scope)
    summary = summary_counts(summary_result)

    capacity_result = query_rows(capacity_query, scope)

    {skipped, projections} =
      capacity_result
      |> result_rows()
      |> collapse_default_runway(capacity_query)
      |> Enum.split_with(&(value(&1, "status") == "skipped"))

    valid = Enum.reject(projections, &invalid_capacity_runway_row?/1)
    capacity_rows = if capacity_query == @capacity_query, do: Enum.take(valid, @capacity_visible_rows), else: valid
    capacity_skipped = summarize_skipped_series(skipped)

    anomaly_result = if summary.anomaly_count > 0, do: findings_page(scope, nil, [nil]), else: {:ok, empty_findings()}

    findings =
      case anomaly_result do
        {:ok, page} -> page
        _ -> empty_findings()
      end

    status = overview_status([summary_result, capacity_result, anomaly_result])

    %{
      status: status,
      anomaly_query: @anomaly_query,
      health_query: @health_query,
      capacity_query: capacity_query,
      findings: findings,
      health_rows: [],
      capacity_rows: named_resources(capacity_rows, scope),
      capacity_skipped: capacity_skipped,
      anomaly_count: summary.anomaly_count,
      health_count: summary.health_count,
      seasonal_coverage: AnomalyEpisode.seasonal_coverage(scope),
      delivery: latest_delivery(scope),
      capacity_count: length(valid)
    }
  end

  defp empty_findings, do: %{rows: [], next: nil, cursors: [nil]}

  defp page_cursors(%{cursors: [_, previous | rest]}, "prev"), do: [previous | rest]
  defp page_cursors(%{next: next, cursors: cursors}, "next") when is_binary(next) and next != "", do: [next | cursors]
  defp page_cursors(_, _), do: []

  defp findings_page(scope, cursor, cursors) do
    with {:ok, response} <- srql_module().query(@anomaly_query, %{scope: scope, cursor: cursor, limit: 25}) do
      {:ok, %{rows: rows(response), next: get_in(response, ["pagination", "next_cursor"]), cursors: cursors}}
    end
  end

  defp named_resources(rows, scope) do
    names =
      rows
      |> Enum.map(&capacity_device_uid/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.chunk_every(100)
      |> Enum.reduce(%{}, fn ids, acc -> Map.merge(acc, AnomalyCapacityData.device_names(ids, scope)) end)

    Enum.map(rows, fn row ->
      case capacity_device_uid(row) do
        nil ->
          row

        id ->
          name = names[id] || "Device"
          label = String.replace_prefix(resource_label(row), id, name)
          Map.put(row, "resource_label", label)
      end
    end)
  end

  defp metric_label(%{"metric_class" => "disk"}), do: "Disk usage"
  defp metric_label(%{"metric_class" => "memory"}), do: "Memory usage"
  defp metric_label(row), do: value(row, "metric_name") || "Usage"

  defp query_rows(query, scope) do
    case srql_module().query(query, %{scope: scope}) do
      {:ok, response} ->
        {:ok, rows(response)}

      {:error, reason} = error ->
        Logger.warning("Observability health SRQL query failed query=#{inspect(query)} reason=#{inspect(reason)}")
        error
    end
  end

  defp result_rows({:ok, rows}) when is_list(rows), do: rows
  defp result_rows(_result), do: []

  defp summary_counts({:ok, [row | _rest]}) do
    %{
      anomaly_count: integer_value(row, "anomalies"),
      capacity_count: integer_value(row, "at_risk"),
      health_count: integer_value(row, "total")
    }
  end

  defp summary_counts(_result) do
    %{anomaly_count: 0, capacity_count: 0, health_count: 0}
  end

  defp integer_value(row, key) do
    case value(row, key) do
      value when is_integer(value) ->
        value

      value when is_float(value) ->
        trunc(value)

      value when is_binary(value) ->
        case Integer.parse(value) do
          {integer, _rest} -> integer
          :error -> 0
        end

      _ ->
        0
    end
  end

  defp overview_status(results) do
    cond do
      Enum.all?(results, &match?({:ok, _rows}, &1)) -> :ok
      Enum.any?(results, &match?({:ok, _rows}, &1)) -> :partial
      true -> :error
    end
  end

  defp empty_overview(status) do
    %{
      status: status,
      anomaly_query: @anomaly_query,
      health_query: @health_query,
      capacity_query: @capacity_query,
      findings: empty_findings(),
      health_rows: [],
      capacity_rows: [],
      capacity_skipped: %{count: 0, top_reasons: []},
      anomaly_count: 0,
      health_count: 0,
      seasonal_coverage: [],
      capacity_count: 0
    }
  end

  # The default runway query returns every forecast from the last 24 h (one row
  # per hourly run per resource): keep the newest row per resource, order by
  # projected exhaustion, and show the nearest risks. An operator-typed query is
  # shown exactly as SRQL returned it.
  defp collapse_default_runway(rows, @capacity_query) do
    rows
    |> Enum.filter(&is_map/1)
    |> Enum.group_by(&runway_row_identity/1)
    |> Enum.map(fn {_identity, group} -> Enum.max_by(group, &forecasted_at_unix/1) end)
    |> Enum.sort_by(&exhaustion_sort_key/1)
  end

  defp collapse_default_runway(rows, _query), do: rows

  defp runway_row_identity(row) do
    {value(row, "resource_id"), value(row, "resource_key"), value(row, "metric_name")}
  end

  defp forecasted_at_unix(row), do: row |> value("forecasted_at") |> unix_seconds() || 0

  defp exhaustion_sort_key(row) do
    case row |> value("projected_exhaustion_at") |> unix_seconds() do
      nil -> {1, 0}
      unix -> {0, unix}
    end
  end

  defp unix_seconds(%DateTime{} = datetime), do: DateTime.to_unix(datetime)

  defp unix_seconds(%NaiveDateTime{} = datetime), do: datetime |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()

  defp unix_seconds(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime)
      _ -> nil
    end
  end

  defp unix_seconds(_value), do: nil

  defp summarize_skipped_series(rows) do
    series =
      rows
      |> Enum.filter(&is_map/1)
      |> Enum.uniq_by(&{value(&1, "resource_id"), value(&1, "resource_key"), value(&1, "metric_name")})

    top_reasons =
      series
      |> Enum.frequencies_by(&(value(&1, "skip_reason") || "unknown"))
      |> Enum.sort_by(fn {reason, count} -> {-count, reason} end)
      |> Enum.take(@capacity_skipped_top_reasons)

    %{count: length(series), top_reasons: top_reasons}
  end

  defp show_capacity_skipped?(%{capacity_skipped: %{count: count}, capacity_rows: rows}) do
    count > 0 and length(rows) <= @capacity_skipped_visible_max
  end

  defp show_capacity_skipped?(_overview), do: false

  defp capacity_skipped_summary(%{count: count, top_reasons: []}) do
    "#{count} series skipped in last 24h"
  end

  defp capacity_skipped_summary(%{count: count, top_reasons: reasons}) do
    reasons_text = Enum.map_join(reasons, ", ", fn {reason, n} -> "#{reason} #{n}" end)
    "#{count} series skipped in last 24h (top: #{reasons_text})"
  end

  defp rows(%{"results" => rows}) when is_list(rows), do: rows
  defp rows(%{results: rows}) when is_list(rows), do: rows
  defp rows(_response), do: []

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp observability_href(query) do
    "/observability/events?" <> URI.encode_query(%{q: query})
  end

  defp value(%{} = row, key), do: Map.get(row, key) || Map.get(row, known_atom_key(key))
  defp value(_row, _key), do: nil

  defp nested_value(value, []), do: value

  defp nested_value(%{} = row, [key | rest]) do
    row
    |> value(key)
    |> nested_value(rest)
  end

  defp nested_value(_row, _path), do: nil

  defp known_atom_key("device"), do: :device
  defp known_atom_key("finding_title"), do: :finding_title
  defp known_atom_key("finding_uid"), do: :finding_uid
  defp known_atom_key("log_provider"), do: :log_provider
  defp known_atom_key("message"), do: :message
  defp known_atom_key("metadata"), do: :metadata
  defp known_atom_key("metric_name"), do: :metric_name
  defp known_atom_key("name"), do: :name
  defp known_atom_key("anomalies"), do: :anomalies
  defp known_atom_key("at_risk"), do: :at_risk
  defp known_atom_key("current_value"), do: :current_value
  defp known_atom_key("exhaustion_threshold"), do: :exhaustion_threshold
  defp known_atom_key("projected_value"), do: :projected_value
  defp known_atom_key("projected_exhaustion_at"), do: :projected_exhaustion_at
  defp known_atom_key("forecasted_at"), do: :forecasted_at
  defp known_atom_key("raw_data"), do: :raw_data
  defp known_atom_key("resource_id"), do: :resource_id
  defp known_atom_key("resource_key"), do: :resource_key
  defp known_atom_key("resource_label"), do: :resource_label
  defp known_atom_key("severity"), do: :severity
  defp known_atom_key("skip_reason"), do: :skip_reason
  defp known_atom_key("short_message"), do: :short_message
  defp known_atom_key("source_type"), do: :source_type
  defp known_atom_key("status"), do: :status
  defp known_atom_key("time"), do: :time
  defp known_atom_key("total"), do: :total
  defp known_atom_key("uid"), do: :uid
  defp known_atom_key("unit"), do: :unit
  defp known_atom_key("value_unit"), do: :value_unit
  defp known_atom_key("forecast_value_unit"), do: :forecast_value_unit
  defp known_atom_key("raw_value_unit"), do: :raw_value_unit
  defp known_atom_key(_), do: nil

  defp invalid_capacity_runway_row?(row) do
    crossing = row |> value("projected_exhaustion_at") |> unix_seconds()
    is_nil(crossing) or crossing < forecasted_at_unix(row) or invalid_percent_capacity_row?(row)
  end

  defp capacity_status(row) do
    current = number_value(row, "current_value")
    threshold = number_value(row, "exhaustion_threshold")

    if is_number(current) and is_number(threshold) and current >= threshold do
      "Threshold reached"
    else
      value(row, "status") || "unknown"
    end
  end

  defp invalid_percent_capacity_row?(row) do
    projected = number_value(row, "projected_value")
    percent_capacity_row?(row) and is_number(projected) and (projected < 0.0 or projected > 100.0)
  end

  defp percent_capacity_row?(row) do
    row
    |> capacity_value_unit()
    |> percent_unit?()
  end

  defp capacity_value_unit(row) do
    first_present(row, [
      ["value_unit"],
      ["unit"],
      ["metadata", "forecast_value_unit"],
      ["metadata", "raw_value_unit"],
      ["metadata", "unit"]
    ]) || inferred_capacity_value_unit(row)
  end

  defp inferred_capacity_value_unit(row) do
    row
    |> value("metric_name")
    |> case do
      metric when is_binary(metric) and metric in ["usage_percent", "utilization_percent"] ->
        "percent"

      metric when is_binary(metric) ->
        if String.ends_with?(metric, ["usage_percent", "used_percent", "utilization_percent"]) do
          "percent"
        end

      _ ->
        nil
    end
  end

  defp percent_unit?(unit) when is_binary(unit) do
    unit
    |> String.downcase()
    |> case do
      "%" -> true
      "percent" -> true
      "percentage" -> true
      _ -> false
    end
  end

  defp percent_unit?(_unit), do: false

  defp first_present(row, paths) do
    Enum.find_value(paths, fn path ->
      case nested_value(row, path) do
        nil -> nil
        "" -> nil
        value -> value
      end
    end)
  end

  defp resource_label(row) do
    value(row, "resource_label") || value(row, "resource_key") || value(row, "resource_id") ||
      "Unknown resource"
  end

  defp capacity_device_uid(row) do
    id = value(row, "resource_id")

    if is_binary(id) and String.starts_with?(id, "sr:"), do: id
  end

  defp capacity_row_query(row) do
    resource = value(row, "resource_key") || value(row, "resource_id") || value(row, "resource_label")
    metric = value(row, "metric_name")

    resource_token =
      if is_binary(resource) and resource != "" do
        ~s|resource_key:"#{escape_srql(resource)}"|
      end

    metric_token =
      if is_binary(metric) and metric != "" do
        ~s|metric_name:"#{escape_srql(metric)}"|
      end

    ["in:capacity_forecasts", resource_token, metric_token, "sort:projected_exhaustion_at:asc", "limit:25"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp escape_srql(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  defp escape_srql(other), do: escape_srql(to_string(other))

  # Keep SRQL's cursor and event order. An exact collection time can span pages.
  defp finding_groups(rows) do
    indexed = Enum.with_index(rows)
    groups = Enum.group_by(indexed, &group_key/1)
    indexed |> Enum.uniq_by(&group_key/1) |> Enum.map(&Map.fetch!(groups, group_key(&1)))
  end

  defp group_key({row, index}) do
    case cpu_source(row) do
      {agent, host, time, transition, _core} -> {agent, host, time, transition}
      nil -> {:single, index}
    end
  end

  defp cpu_source(%{
         "time" => time,
         "unmapped" => %{
           "transition" => transition,
           "source_identity" => %{
             "metric_name" => "cpu.usage_percent",
             "agent_id" => agent,
             "host_id" => host,
             "tags" => tags
           }
         }
       })
       when is_binary(time) and time != "" and is_binary(agent) and agent != "" and is_binary(host) and host != "" and
              is_map(tags) and transition in ["open", "clear", "update"] do
    {agent, host, time, transition, tags["core_id"]}
  end

  defp cpu_source(_), do: nil

  defp cpu_status("open"), do: "Alert opened"
  defp cpu_status("clear"), do: "Alert closed"
  defp cpu_status("update"), do: "Alert updated"

  defp reading_title(row) do
    case cpu_source(row) do
      {_, _, _, transition, core} ->
        label = if core, do: "Core #{core}", else: "Host average"
        sample = nested_value(row, ~w(unmapped anomaly sample_value))
        reading = if is_number(sample), do: " · #{Float.round(sample * 1.0, 1)}%", else: ""
        "CPU · #{label}#{reading} · #{cpu_status(transition)}"

      nil ->
        AnomalyCapacityComponents.plain_reason(finding_title(row))
    end
  end

  defp finding_group(%{group: [{row, index}]} = assigns) do
    assigns = assign(assigns, row: row, index: index)

    ~H"""
    <.finding_link row={@row} index={@index} timezone={@timezone} />
    """
  end

  defp finding_group(%{group: [{row, index} | _]} = assigns) do
    {_, host, time, transition, _} = cpu_source(row)
    readings = Enum.sort_by(assigns.group, fn {event, _} -> elem(cpu_source(event), 4) != nil end)

    levels = Enum.map(readings, fn {event, _} -> String.downcase(value(event, "severity") || "") end)
    highest = Enum.find(~w(critical fatal high warning medium low info), &(&1 in levels))

    assigns =
      assign(assigns,
        highest: highest,
        host: host,
        time: time,
        status: cpu_status(transition),
        readings: readings,
        key: anomaly_time_key(row, index)
      )

    ~H"""
    <details id={"cpu-reports-#{@key}"} class="group">
      <summary class="cursor-pointer px-5 py-4 text-sm hover:bg-sr-subtle/50">
        <strong class="break-all">CPU · {@host}</strong>
        · {@status}
        <.ui_badge :if={@highest} size="sm" variant={severity_badge_variant(@highest)}>
          Highest severity · {String.capitalize(@highest)}
        </.ui_badge>
        <span class="ml-2 text-sr-muted">{length(@readings)} reports on this page</span>
        <.user_time
          id={"cpu-reports-#{@key}-time"}
          value={@time}
          timezone={@timezone}
          style={:compact}
        />
      </summary>
      <div class="ml-5 divide-y divide-sr-line border-l border-sr-line">
        <.finding_link
          :for={{event, index} <- @readings}
          row={event}
          index={index}
          timezone={@timezone}
        />
      </div>
    </details>
    """
  end

  defp finding_link(assigns) do
    ~H"""
    <.link
      navigate={anomaly_event_href(@row)}
      class="block px-5 py-4 transition-colors hover:bg-sr-subtle/50"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0">
          <div class="break-words text-sm font-semibold text-sr-ink">
            {reading_title(@row)}
          </div>
          <div class="mt-1 flex flex-wrap gap-x-3 gap-y-1 text-xs text-sr-muted">
            <span :if={device_label(@row)}>{device_label(@row)}</span>
            <.user_time
              id={"observability-anomaly-#{anomaly_time_key(@row, @index)}-time"}
              value={value(@row, "time")}
              timezone={@timezone}
              style={:compact}
            />
          </div>
        </div>
        <.ui_badge size="sm" variant={severity_badge_variant(value(@row, "severity"))}>
          {value(@row, "severity") || "Unknown"}
        </.ui_badge>
      </div>
    </.link>
    """
  end

  defp finding_title(row) do
    value(row, "finding_title") ||
      nested_value(row, ["metadata", "finding_info", "title"]) ||
      value(row, "message") ||
      value(row, "short_message") ||
      "Anomaly finding"
  end

  defp anomaly_event_href(row) do
    case value(row, "id") || nested_value(row, ["metadata", "finding_info", "uid"]) do
      id when is_binary(id) and id != "" -> ~p"/events/#{id}"
      _ -> observability_href(@anomaly_query)
    end
  end

  defp device_label(row) do
    nested_value(row, ["device", "name"]) || nested_value(row, ["device", "uid"])
  end

  defp number_value(row, key) do
    case value(row, key) do
      value when is_number(value) -> value * 1.0
      value when is_binary(value) -> parse_float(value)
      _ -> nil
    end
  end

  defp parse_float(value) do
    case Float.parse(value) do
      {float, _rest} -> float
      :error -> nil
    end
  end

  defp capacity_time_key(row, index) do
    stable_time_key(
      [
        value(row, "id"),
        value(row, "forecast_id"),
        value(row, "resource_key"),
        value(row, "resource_id"),
        value(row, "metric_name")
      ],
      index
    )
  end

  defp anomaly_time_key(row, index) do
    stable_time_key([value(row, "id"), value(row, "uid"), value(row, "event_id")], index)
  end

  defp stable_time_key(candidates, index) do
    Enum.find_value(candidates, &observability_id_fragment/1) || Integer.to_string(index)
  end

  defp observability_id_fragment(value) when value in [nil, ""], do: nil

  defp observability_id_fragment(value) do
    case value |> to_string() |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-") |> String.trim("-") do
      "" -> nil
      fragment -> fragment
    end
  end

  defp stat_tone_class("warning"), do: "text-warning"
  defp stat_tone_class("error"), do: "text-error"
  defp stat_tone_class("info"), do: "text-info"
  defp stat_tone_class(_tone), do: "text-sr-ink"

  defp severity_badge_variant(severity) when severity in ["Critical", "critical", "Fatal", "fatal"], do: "error"

  defp severity_badge_variant(severity) when severity in ["High", "high", "Warning", "warning"], do: "warning"

  defp severity_badge_variant(severity) when severity in ["Medium", "medium", "Info", "info"], do: "info"

  defp severity_badge_variant(_severity), do: "ghost"
end
