defmodule ServiceRadarWebNGWeb.EventLive.Show.Anomaly do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.AnomalySeriesKey
  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityComponents
  alias ServiceRadarWebNGWeb.EventLive.Show.Data
  alias ServiceRadarWebNGWeb.EventLive.Show.Payload
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation
  alias ServiceRadarWebNGWeb.Observability.AnomalyChart
  alias ServiceRadarWebNGWeb.Observability.AnomalyMetricQueries

  def build_anomaly_context(event, device_ref) when is_map(event) do
    if Payload.anomaly_finding?(event) do
      finding = Payload.anomaly_detection_payload(event)
      dimensions = anomaly_dimensions(event, finding)

      series_key =
        blank_to_nil(
          first_present([
            Payload.map_value(finding, "series_key"),
            Payload.map_value(dimensions, "series_key"),
            Payload.nested_value(event, ["metadata", "service_radar", "series_key"]),
            Payload.nested_value(event, ["metadata", "security_signal", "series_key"])
          ])
        )

      decoded = AnomalySeriesKey.decode(series_key)

      device_uid =
        blank_to_nil(
          first_present([
            is_map(device_ref) && Map.get(device_ref, :uid),
            Payload.map_value(finding, "device_id"),
            Payload.map_value(finding, "device_uid"),
            Payload.map_value(dimensions, "device_id"),
            Payload.map_value(dimensions, "device_uid"),
            Payload.nested_value(event, ["metadata", "service_radar", "device_uid"]),
            Payload.nested_value(event, ["metadata", "service_radar", "device_id"]),
            Payload.nested_value(event, ["metadata", "security_signal", "device_id"]),
            AnomalySeriesKey.component(decoded, "identity")
          ])
        )

      if_index =
        AnomalyMetricQueries.parse_if_index(
          first_present([
            Payload.map_value(finding, "if_index"),
            Payload.map_value(dimensions, "if_index"),
            Payload.nested_value(event, ["metadata", "service_radar", "if_index"]),
            Payload.nested_value(event, ["metadata", "security_signal", "if_index"]),
            AnomalySeriesKey.component(decoded, "if_index"),
            Payload.nested_value(finding, ["source_identity", "if_index"]),
            Payload.nested_value(event, ["unmapped", "if_index"])
          ])
        )

      metric_name =
        blank_to_nil(
          first_present([
            Payload.map_value(finding, "metric_name"),
            Payload.map_value(dimensions, "metric_name"),
            Payload.nested_value(event, ["metadata", "service_radar", "metric_name"]),
            Payload.nested_value(event, ["metadata", "security_signal", "metric_name"]),
            AnomalySeriesKey.component(decoded, "metric")
          ])
        )

      metric_class =
        blank_to_nil(
          first_present([
            Payload.map_value(finding, "metric_class"),
            Payload.map_value(dimensions, "metric_class"),
            Payload.nested_value(event, ["metadata", "service_radar", "metric_class"]),
            Payload.nested_value(event, ["metadata", "security_signal", "metric_class"]),
            AnomalyMetricQueries.anomaly_metric_class(decoded)
          ])
        )

      interface_label = anomaly_interface_label(decoded, finding, dimensions, if_index)
      snmp? = AnomalyMetricQueries.snmp_like_anomaly?(metric_class, metric_name, if_index, series_key, interface_label)
      event_time = Data.event_time_from_event(event)

      base = %{
        tags:
          Map.merge(Payload.nested_map(event, ["unmapped", "source_identity", "tags"]), AnomalySeriesKey.tags(decoded)),
        reporting_agent: Payload.nested_value(event, ["unmapped", "source_identity", "agent_id"]),
        device_uid: device_uid,
        if_index: if_index,
        metric_name: metric_name,
        metric_class: metric_class,
        interface_label: interface_label,
        series_key: series_key,
        snmp?: snmp?,
        event_time: event_time,
        device_href: nil,
        interfaces_href: nil,
        snmp_metrics_href: nil,
        severity: event["severity"] || event["severity_id"]
      }

      if is_binary(device_uid) and device_uid != "" do
        device_href = ~p"/devices/#{device_uid}"
        interfaces_href = ~p"/devices/#{device_uid}?tab=interfaces"

        %{
          base
          | device_href: device_href,
            interfaces_href: if(snmp?, do: interfaces_href),
            snmp_metrics_href: if(snmp?, do: interfaces_href)
        }
      else
        base
      end
    end
  end

  def build_anomaly_context(_event, _device_ref), do: nil

  def resolve_metric_host(%{device_uid: host, snmp?: false} = ctx, scope) when is_binary(host) and not is_nil(scope) do
    case AnomalyMetricQueries.resolve_device(Data.srql_module(), ctx, scope) do
      %{device_uid: nil} ->
        %{ctx | device_uid: nil, device_href: nil, interfaces_href: nil}

      %{device_uid: uid} ->
        %{
          ctx
          | device_uid: uid,
            device_href: ~p"/devices/#{uid}",
            interfaces_href: if(is_integer(ctx.if_index), do: ~p"/devices/#{uid}?tab=interfaces")
        }
    end
  end

  def resolve_metric_host(%{device_uid: host, snmp?: false} = ctx, nil) when is_binary(host),
    do: %{ctx | device_href: nil, interfaces_href: nil}

  def resolve_metric_host(ctx, _scope), do: ctx

  defp anomaly_dimensions(event, finding) when is_map(event) do
    event
    |> Payload.nested_map(["metadata", "finding_info", "dimensions"])
    |> then(fn dims ->
      if map_size(dims) > 0, do: dims, else: Payload.nested_map(finding, ["dimensions"])
    end)
  end

  defp recent_average(finding) do
    Enum.find_value(List.wrap(finding["signals"]), fn
      %{"name" => "rolling", "ready" => true, "mean" => mean} when is_number(mean) -> mean
      _ -> nil
    end)
  end

  defp event_value(value, ctx) do
    unit =
      case AnomalyMetricQueries.measurement_unit(ctx, nil) do
        {:bytes_per_sec, _} -> "B/s"
        {:count_per_sec, _} -> if String.contains?(ctx.metric_name, ["Pkts", "packets"]), do: "packets/s", else: "/s"
        {:hz, _} -> "Hz"
        _ -> nil
      end

    AnomalyCapacityComponents.format_metric_value(value, %{"metric_name" => ctx.metric_name, "unit" => unit})
  end

  defp anomaly_interface_label(decoded, finding, dimensions, if_index) do
    label =
      first_present([
        AnomalySeriesKey.tag(decoded, "label"),
        AnomalySeriesKey.tag(decoded, "if_name"),
        AnomalySeriesKey.tag(decoded, "interface_name"),
        AnomalySeriesKey.tag(decoded, "interface"),
        Payload.map_value(finding, "interface_name"),
        Payload.map_value(finding, "if_name"),
        Payload.map_value(dimensions, "resource_label"),
        Payload.nested_value(finding, ["source_identity", "label"]),
        Payload.nested_value(finding, ["source_identity", "if_name"])
      ])

    cond do
      is_binary(label) and is_integer(if_index) and not String.contains?(label, "ifIndex") ->
        "#{label} / ifIndex #{if_index}"

      is_binary(label) ->
        label

      is_integer(if_index) ->
        "ifIndex #{if_index}"

      true ->
        nil
    end
  end

  defp first_present(values) when is_list(values) do
    Enum.find_value(values, fn
      nil -> nil
      false -> nil
      value when is_binary(value) -> if String.trim(value) == "", do: nil, else: value
      value -> value
    end)
  end

  def blank_to_nil(nil), do: nil
  def blank_to_nil(""), do: nil
  def blank_to_nil(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)
  def blank_to_nil(value), do: value

  attr(:event, :map, required: true)
  attr(:anomaly_context, :map, default: nil)
  attr(:measurement, :any, required: true)
  attr(:timezone, :string, required: true)

  def anomaly_detection_summary(assigns) do
    finding =
      Map.merge(
        Payload.nested_map(assigns.event, ["unmapped", "anomaly"]),
        Payload.anomaly_detection_payload(assigns.event)
      )

    finding_info = Payload.nested_map(assigns.event, ["metadata", "finding_info"])
    series_key = Payload.map_value(finding, "series_key")
    ctx = assigns.anomaly_context || %{}

    assigns =
      assigns
      |> assign(:finding, finding)
      |> assign(:finding_info, finding_info)
      |> assign(:series_key, series_key)
      |> assign(:series_display, AnomalySeriesKey.display(series_key) || series_key)
      |> assign(:ctx, ctx)

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-amber-500/25 bg-amber-500/5 shadow-sr-surface">
      <div class="flex items-start justify-between gap-4 border-b border-amber-500/15 px-4 py-3 sm:px-5">
        <div class="min-w-0">
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-amber-600 dark:text-amber-400 block mb-1">
            Anomaly detection finding
          </span>
          <h2 class="text-base font-semibold leading-tight text-sr-ink sm:text-lg">
            {AnomalyCapacityComponents.plain_reason(
              Payload.map_value(@finding_info, "title") || Presentation.event_message(@event)
            )}
          </h2>
        </div>
        <Presentation.severity_badge value={Map.get(@event, "severity")} />
      </div>

      <p :if={@ctx[:metric_name]} class="px-5 py-2 text-sm">
        <strong>{AnomalyMetricQueries.measurement_name(@ctx)}</strong>
        <span :if={is_number(@finding["sample_value"])}>
          · At this check {event_value(@finding["sample_value"], @ctx)}
          <span :if={is_number(recent_average(@finding))}>
            · Recent average {event_value(recent_average(@finding), @ctx)}
          </span>
        </span>
      </p>
      <details class="px-5 py-2 text-sm">
        <summary class="cursor-pointer">Technical details</summary>
        <div class="grid grid-cols-1 gap-4 p-4 sm:grid-cols-2 sm:p-5">
          <.finding_fact label="Series" value={@series_display} title={@series_key} />
          <.finding_fact
            label="Metric"
            value={Map.get(@ctx, :metric_name) || Payload.map_value(@finding, "metric_name")}
            mono
          />
          <.finding_fact
            label="Metric class"
            value={Payload.map_value(@finding, "metric_class") || Map.get(@ctx, :metric_class)}
          />
          <.finding_fact label="Interface" value={Map.get(@ctx, :interface_label)} mono />
          <.finding_fact label="State" value={Payload.map_value(@finding, "state")} />
          <.finding_fact label="Score" value={Payload.map_value(@finding, "score")} mono />
          <.finding_fact label="Reason" value={Payload.map_value(@finding, "reason")} />
          <.finding_fact label="Finding UID" value={Payload.map_value(@finding_info, "uid")} mono />
        </div>
      </details>

      <div
        :if={
          Map.get(@ctx, :device_href) || Map.get(@ctx, :interfaces_href) ||
            Map.get(@ctx, :snmp_metrics_href)
        }
        class="flex flex-wrap gap-2 border-t border-amber-500/15 px-4 py-3 sm:px-5"
      >
        <.ui_button
          :if={Map.get(@ctx, :device_href)}
          navigate={Map.get(@ctx, :device_href)}
          size="sm"
          variant="primary"
        >
          Open device
        </.ui_button>
        <.ui_button
          :if={Map.get(@ctx, :interfaces_href)}
          navigate={Map.get(@ctx, :interfaces_href)}
          size="sm"
          variant="outline"
        >
          Device interfaces
        </.ui_button>
        <.ui_button
          :if={Map.get(@ctx, :snmp_metrics_href)}
          navigate={Map.get(@ctx, :snmp_metrics_href)}
          size="sm"
          variant="outline"
        >
          SNMP metrics for interface
        </.ui_button>
      </div>

      <div class="border-t border-amber-500/15 px-4 py-4 sm:px-5">
        <AnomalyChart.chart
          :if={@measurement}
          measurement={@measurement}
          ctx={@ctx}
          timezone={@timezone}
          source={:event}
        />
      </div>
    </div>
    """
  end

  attr(:event, :map, required: true)
  attr(:timezone, :string, required: true)

  def capacity_forecast_summary(assigns) do
    forecast = Payload.capacity_forecast_payload(assigns.event)

    assigns =
      assigns
      |> assign(:forecast, forecast)
      |> assign(:resource, Payload.map_value(forecast, "resource_label") || Payload.map_value(forecast, "resource_key"))

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-rose-500/25 bg-rose-500/5 shadow-sr-surface">
      <div class="flex items-start justify-between gap-4 border-b border-rose-500/15 px-4 py-3 sm:px-5">
        <div class="min-w-0">
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-rose-600 dark:text-rose-400 block mb-1">
            Capacity forecast
          </span>
          <h2 class="text-base font-semibold leading-tight text-sr-ink sm:text-lg">
            {Map.get(@event, "message") || "Resource projected to cross capacity threshold"}
          </h2>
        </div>
        <Presentation.severity_badge value={Map.get(@event, "severity")} />
      </div>

      <div class="grid grid-cols-1 gap-4 p-4 sm:grid-cols-2 sm:p-5">
        <.finding_fact label="Resource" value={@resource} mono />
        <.finding_fact label="Metric" value={Payload.map_value(@forecast, "metric_name")} />
        <.finding_fact label="Status" value={Payload.map_value(@forecast, "status")} />
        <.finding_fact label="Current" value={Payload.map_value(@forecast, "current_value")} mono />
        <.finding_fact label="Projected" value={Payload.map_value(@forecast, "projected_value")} mono />
        <.finding_fact
          label="Threshold"
          value={Payload.map_value(@forecast, "exhaustion_threshold")}
          mono
        />
        <.finding_time_fact
          id="event-projected-exhaustion-time"
          label="Projected Exhaustion"
          value={Payload.map_value(@forecast, "projected_exhaustion_at")}
          timezone={@timezone}
        />
        <.finding_fact label="Confidence" value={Payload.map_value(@forecast, "confidence")} mono />
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:title, :any, default: nil)
  attr(:mono, :boolean, default: false)

  def finding_fact(assigns) do
    assigns = assign(assigns, :title_value, Presentation.display_value(assigns.title || assigns.value))

    ~H"""
    <div class="min-w-0">
      <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted block mb-1">
        {@label}
      </span>
      <span
        class={[
          "text-sm break-words text-sr-ink",
          if(@mono, do: "font-mono break-all", else: nil),
          if(Presentation.blank?(@value), do: "text-sr-muted", else: nil)
        ]}
        title={@title_value}
      >
        {Presentation.display_value(@value)}
      </span>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:timezone, :string, required: true)

  defp finding_time_fact(assigns) do
    ~H"""
    <div :if={not Presentation.blank?(@value)} class="min-w-0">
      <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted block mb-1">
        {@label}
      </span>
      <.user_time
        id={@id}
        value={@value}
        timezone={@timezone}
        style={:full}
        fallback="—"
        class="break-all font-mono text-sm text-sr-ink"
      />
    </div>
    """
  end
end
