defmodule ServiceRadarWebNGWeb.LogLive.TracesSummary do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index, only: [obs_stat: 1]

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  attr(:stats, :map, required: true)
  attr(:latency, :map, required: true)
  attr(:service_scope, :any, default: nil)
  attr(:time_window, :string, required: true)

  def traces_summary(assigns) do
    total = Map.get(assigns.stats, :total, 0)
    error_traces = Map.get(assigns.stats, :error_traces, 0)
    slow_traces = Map.get(assigns.stats, :slow_traces, 0)
    counted? = is_integer(total) and is_integer(error_traces)
    error_rate = if counted? and total > 0, do: Float.round(error_traces / total * 100.0, 1), else: 0.0
    successful = if counted?, do: max(total - error_traces, 0)

    avg_duration_ms = Map.get(assigns.latency, :avg_duration_ms, 0.0)
    p95_duration_ms = Map.get(assigns.latency, :p95_duration_ms, 0.0)
    services_count = Map.get(assigns.latency, :service_count, 0)
    sample_size = Map.get(assigns.latency, :sample_size, 0)

    assigns =
      assigns
      |> assign(:total, total)
      |> assign(:successful, successful)
      |> assign(:error_traces, error_traces)
      |> assign(:slow_traces, slow_traces)
      |> assign(:error_rate, error_rate)
      |> assign(:avg_duration_ms, avg_duration_ms)
      |> assign(:p95_duration_ms, p95_duration_ms)
      |> assign(:services_count, services_count)
      |> assign(:sample_size, sample_size)
      |> assign(:counted?, counted?)
      |> assign(:latency_all_services?, Map.get(assigns.latency, :all_services?, false))

    ~H"""
    <div id="traces-summary-cards" class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-6 gap-3">
      <.obs_stat
        id="traces-card-total"
        title="Total Traces"
        value={trace_count_value(@total)}
        icon="hero-clock"
        href={
          Panel.traces_card_href(
            @service_scope,
            @time_window,
            "in:otel_trace_summaries sort:timestamp:desc"
          )
        }
      />
      <.obs_stat
        id="traces-card-successful"
        title="Successful"
        value={trace_count_value(@successful)}
        icon="hero-check-circle"
        tone="success"
        href={
          Panel.traces_card_href(
            @service_scope,
            @time_window,
            "in:otel_trace_summaries error_count:0 sort:timestamp:desc"
          )
        }
      />
      <.obs_stat
        id="traces-card-errors"
        title="Errors"
        value={trace_count_value(@error_traces)}
        icon="hero-x-circle"
        tone={if @counted? and @error_traces > 0, do: "error", else: "success"}
        href={
          Panel.traces_card_href(
            @service_scope,
            @time_window,
            "in:otel_trace_summaries error_count:>0 sort:timestamp:desc"
          )
        }
      />
      <.obs_stat
        id="traces-card-error-rate"
        title="Error Rate"
        value={if @counted?, do: "#{Panel.format_pct(@error_rate)}%", else: "—"}
        icon="hero-trending-up"
        tone={if @error_rate > 1.0, do: "error", else: "success"}
        href={
          Panel.traces_card_href(
            @service_scope,
            @time_window,
            "in:otel_trace_summaries error_count:>0 sort:timestamp:desc"
          )
        }
      />
      <.obs_stat
        id="traces-card-avg-duration"
        title="Avg Duration"
        value={Panel.format_duration_ms(@avg_duration_ms)}
        subtitle={if @sample_size > 0, do: "sample (#{@sample_size})", else: "sample"}
        icon="hero-chart-bar"
        tone="info"
        all_services?={@latency_all_services?}
      />
      <.obs_stat
        id="traces-card-p95-duration"
        title="P95 Duration"
        value={Panel.format_duration_ms(@p95_duration_ms)}
        subtitle={if @services_count > 0, do: "#{@services_count} services", else: "sample"}
        icon="hero-bolt"
        tone="warning"
        all_services?={@latency_all_services?}
      />
    </div>
    """
  end

  defp trace_count_value(count) when is_integer(count), do: Panel.format_compact_int(count)
  defp trace_count_value(_count), do: "—"
end
