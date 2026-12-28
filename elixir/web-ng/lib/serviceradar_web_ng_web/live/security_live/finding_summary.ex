defmodule ServiceRadarWebNGWeb.SecurityLive.FindingSummary do
  @moduledoc """
  Extracts and renders operator-facing context for security findings returned by SRQL.

  StarRocks may return nested OCSF columns (`device`, `metadata`, `unmapped`, `raw_data`)
  as JSON strings rather than decoded maps. Decoding them here lets the `/security`
  overview show the real finding title, target device, interface, metric/resource,
  reason/score, and specific provider.
  """
  use ServiceRadarWebNGWeb, :html

  @critical_severities MapSet.new(["critical", "fatal", "high"])
  @known_atom_keys %{
    "anomaly" => :anomaly,
    "collector" => :collector,
    "device" => :device,
    "device_uid" => :device_uid,
    "dimensions" => :dimensions,
    "effect_size" => :effect_size,
    "event_timestamp" => :event_timestamp,
    "finding_info" => :finding_info,
    "finding_title" => :finding_title,
    "finding_uid" => :finding_uid,
    "host_id" => :host_id,
    "host_ip" => :host_ip,
    "hostname" => :hostname,
    "id" => :id,
    "if_index" => :if_index,
    "interface" => :interface,
    "interface_name" => :interface_name,
    "interface_uid" => :interface_uid,
    "ip" => :ip,
    "log_provider" => :log_provider,
    "message" => :message,
    "metadata" => :metadata,
    "metric_class" => :metric_class,
    "metric_name" => :metric_name,
    "name" => :name,
    "namespace" => :namespace,
    "opening_reason" => :opening_reason,
    "owner_ref" => :owner_ref,
    "provider" => :provider,
    "raw_data" => :raw_data,
    "reason" => :reason,
    "resource_name" => :resource_name,
    "score" => :score,
    "service_radar" => :service_radar,
    "severity" => :severity,
    "short_message" => :short_message,
    "source" => :source,
    "source_identity" => :source_identity,
    "source_type" => :source_type,
    "tags" => :tags,
    "target_device_ip" => :target_device_ip,
    "time" => :time,
    "title" => :title,
    "uid" => :uid,
    "unmapped" => :unmapped,
    "z_score" => :z_score
  }

  def build_overview(rows, query) when is_list(rows) do
    critical_high_rows = Enum.filter(rows, &(normalize_string(value(&1, "severity")) in @critical_severities))

    recent =
      critical_high_rows
      |> Enum.map(&finding_row/1)
      |> Enum.sort_by(&severity_rank(&1.severity))
      |> Enum.take(5)

    %{
      status: :ready,
      query: query,
      total: length(rows),
      critical_high: length(critical_high_rows),
      severity_counts: count_rows(rows, &(&1 |> value("severity") |> severity_label())),
      source_counts: count_rows(rows, &source_label/1),
      recent: recent
    }
  end

  def finding_row(row) when is_map(row) do
    device_map = decode_json_map(value(row, "device"))
    metadata_map = decode_json_map(value(row, "metadata"))
    unmapped_map = decode_json_map(value(row, "unmapped"))
    raw_map = decode_json_map(value(row, "raw_data"))
    title = extract_title(row, metadata_map, unmapped_map, raw_map)
    device = extract_device(device_map, unmapped_map)

    %{
      event_id: value(row, "id"),
      title: title,
      detail: extract_detail(row, metadata_map, unmapped_map, title),
      severity: row |> value("severity") |> severity_label(),
      source: source_label(row, metadata_map, unmapped_map),
      device: device,
      device_ip: extract_device_ip(device_map, metadata_map, unmapped_map, device),
      interface: extract_interface(metadata_map, unmapped_map),
      metric: extract_metric(metadata_map, unmapped_map),
      resource: extract_resource(metadata_map),
      time: value(row, "time") || value(row, "event_timestamp")
    }
  end

  def finding_row(_row) do
    %{
      event_id: nil,
      title: "Security finding",
      detail: nil,
      severity: "Unknown",
      source: "unknown",
      device: nil,
      device_ip: nil,
      interface: nil,
      metric: nil,
      resource: nil,
      time: nil
    }
  end

  attr :finding, :map, required: true
  attr :timezone, :string, required: true

  def finding_card(assigns) do
    f = assigns.finding
    has_context = Enum.any?([f.device, f.interface, f.metric, f.resource], &present?/1)
    assigns = assign(assigns, :has_context, has_context)

    ~H"""
    <.link
      navigate={~p"/events/#{@finding.event_id}"}
      class={[
        "block min-w-0 px-4 py-3 transition hover:bg-sr-subtle",
        "focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-sr-focus"
      ]}
      aria-label={"View event details for #{@finding.title}"}
    >
      <div class="flex items-start justify-between gap-3">
        <div class="min-w-0 truncate text-sm font-semibold tracking-tight text-sr-ink">
          {@finding.title}
        </div>
        <span class={[
          "shrink-0 px-1.5 py-0.5 text-[0.65rem]",
          severity_badge_class(@finding.severity)
        ]}>
          {@finding.severity || "Unknown"}
        </span>
      </div>

      <div :if={@has_context} class="mt-1.5 flex flex-wrap items-center gap-1.5">
        <.context_pill
          :if={present?(@finding.device)}
          icon="hero-server"
          label={device_pill(@finding)}
          ink
        />
        <.context_pill
          :if={present?(@finding.interface)}
          icon="hero-arrows-right-left"
          label={@finding.interface}
          ink
        />
        <.context_pill :if={present?(@finding.metric)} icon="hero-chart-bar" label={@finding.metric} />
        <.context_pill
          :if={present?(@finding.resource)}
          icon="hero-cube"
          label={@finding.resource}
          ink
        />
      </div>

      <div class="mt-1.5 flex flex-wrap items-center gap-x-2.5 gap-y-0.5 text-[11px] text-sr-muted">
        <span :if={present?(@finding.detail)} class="min-w-0 truncate">{@finding.detail}</span>
        <span class="font-mono">{@finding.source}</span>
        <ServiceRadarWebNGWeb.SecurityLive.Index.security_finding_time
          :if={@finding.time}
          id={"security-recent-finding-#{@finding.event_id || :erlang.phash2(@finding)}-time"}
          value={@finding.time}
          timezone={@timezone}
        />
      </div>
    </.link>
    """
  end

  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :ink, :boolean, default: false

  defp context_pill(assigns) do
    ~H"""
    <span class={[
      "inline-flex max-w-full items-center gap-1 rounded-sr-small border border-sr-line",
      "bg-sr-surface px-1.5 py-0.5 font-mono text-[11px]",
      if(@ink, do: "text-sr-ink", else: "text-sr-muted")
    ]}>
      <.icon name={@icon} class="size-3 shrink-0 text-sr-muted" />
      <span class="truncate">{@label}</span>
    </span>
    """
  end

  def decode_json_map(%{} = map), do: map

  def decode_json_map(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  def decode_json_map(_), do: %{}

  def source_label(row) when is_map(row) do
    source_label(row, decode_json_map(value(row, "metadata")), decode_json_map(value(row, "unmapped")))
  end

  def source_label(row, metadata_map, unmapped_map) do
    candidates = [
      value(row, "log_provider"),
      value(row, "source"),
      nested(unmapped_map, ["provider"]),
      nested(unmapped_map, ["collector"]),
      nested(metadata_map, ["service_radar", "source_type"])
    ]

    non_generic =
      candidates
      |> Enum.map(&text_value/1)
      |> Enum.find(&(present?(&1) and normalize_string(&1) != "serviceradar"))

    non_generic || first_text(candidates) || "unknown"
  end

  def severity_badge_class(value), do: value |> severity_label() |> severity_tone()

  def severity_label(value) do
    case normalize_string(value) do
      s when s in ["critical", "fatal"] -> "Critical"
      "high" -> "High"
      "medium" -> "Medium"
      "low" -> "Low"
      s when s in ["informational", "info"] -> "Informational"
      _ -> "Unknown"
    end
  end

  def severity_rank("Critical"), do: 0
  def severity_rank("Fatal"), do: 0
  def severity_rank("High"), do: 1
  def severity_rank("Medium"), do: 2
  def severity_rank("Low"), do: 3
  def severity_rank(_), do: 4

  defp device_pill(%{device: device, device_ip: ip}) when is_binary(ip) and ip != "", do: "#{device} (#{ip})"
  defp device_pill(%{device: device}), do: device

  defp extract_title(row, metadata_map, unmapped_map, raw_map) do
    finding_title = text_value(value(row, "finding_title"))
    message = text_value(value(row, "message"))

    nested_title =
      first_text([
        nested(unmapped_map, ["finding_info", "title"]),
        nested(metadata_map, ["finding_info", "title"]),
        nested(raw_map, ["finding_info", "title"])
      ])

    preferred =
      if present?(finding_title) and normalize_string(finding_title) != normalize_string(message),
        do: finding_title

    first_text([
      preferred,
      nested_title,
      finding_title,
      message,
      value(row, "short_message"),
      value(row, "finding_uid"),
      value(row, "id")
    ]) || "Security finding"
  end

  defp extract_detail(row, metadata_map, unmapped_map, title) do
    norm_title = normalize_string(title)

    reason =
      [
        nested(unmapped_map, ["anomaly", "reason"]),
        nested(metadata_map, ["finding_info", "dimensions", "opening_reason"]),
        value(row, "message"),
        value(row, "short_message")
      ]
      |> Enum.map(&text_value/1)
      |> Enum.find(&(present?(&1) and normalize_string(&1) != norm_title))

    case Enum.filter([reason, extract_score_label(metadata_map, unmapped_map)], &present?/1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp extract_score_label(metadata_map, unmapped_map) do
    z_score =
      first_number([
        nested(unmapped_map, ["anomaly", "z_score"]),
        nested(metadata_map, ["finding_info", "dimensions", "z_score"])
      ])

    score =
      first_number([
        nested(unmapped_map, ["anomaly", "score"]),
        nested(metadata_map, ["finding_info", "dimensions", "score"]),
        nested(unmapped_map, ["anomaly", "effect_size"])
      ])

    cond do
      is_number(z_score) -> "z-score #{format_score(z_score)}"
      is_number(score) -> "score #{format_score(score)}"
      true -> nil
    end
  end

  defp extract_device(device_map, unmapped_map) do
    first_text([
      value(device_map, "name"),
      value(device_map, "hostname"),
      nested(unmapped_map, ["source_identity", "host_id"]),
      value(unmapped_map, "device_uid"),
      value(device_map, "uid")
    ])
  end

  defp extract_device_ip(device_map, metadata_map, unmapped_map, device) do
    ip =
      first_text([
        value(device_map, "ip"),
        nested(unmapped_map, ["source_identity", "host_ip"]),
        value(unmapped_map, "target_device_ip"),
        nested(metadata_map, ["service_radar", "host_ip"])
      ])

    if present?(ip) and normalize_string(ip) != normalize_string(device), do: ip
  end

  defp extract_interface(metadata_map, unmapped_map) do
    name =
      first_text([
        nested(unmapped_map, ["source_identity", "tags", "interface"]),
        nested(unmapped_map, ["source_identity", "interface_name"]),
        nested(unmapped_map, ["source_identity", "interface_uid"])
      ])

    if_index =
      first_scalar([
        nested(unmapped_map, ["source_identity", "if_index"]),
        nested(unmapped_map, ["anomaly", "if_index"]),
        nested(metadata_map, ["finding_info", "dimensions", "if_index"])
      ])

    cond do
      present?(name) and present?(if_index) and not String.contains?(name, "ifIndex") ->
        "#{name} (ifIndex #{if_index})"

      present?(name) ->
        name

      present?(if_index) ->
        "ifIndex #{if_index}"

      true ->
        nil
    end
  end

  defp extract_metric(metadata_map, unmapped_map) do
    first_text([
      nested(unmapped_map, ["source_identity", "metric_name"]),
      nested(unmapped_map, ["anomaly", "metric_class"]),
      nested(metadata_map, ["finding_info", "dimensions", "metric_name"])
    ])
  end

  defp extract_resource(metadata_map) do
    first_text([
      nested(metadata_map, ["service_radar", "resource_name"]),
      nested(metadata_map, ["service_radar", "owner_ref"]),
      nested(metadata_map, ["service_radar", "namespace"])
    ])
  end

  defp count_rows(rows, label_fun) do
    rows
    |> Enum.map(label_fun)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.frequencies()
    |> Enum.map(fn {label, count} -> %{label: label, count: count} end)
    |> Enum.sort_by(&{-&1.count, &1.label})
    |> Enum.take(5)
  end

  defp severity_tone("Critical"), do: "sr-sev-critical"
  defp severity_tone("High"), do: "sr-sev-high"
  defp severity_tone("Medium"), do: "sr-sev-medium"
  defp severity_tone("Low"), do: "sr-sev-low"
  defp severity_tone(_), do: "sr-sev-unknown"

  defp value(%{} = map, key), do: Map.get(map, key) || Map.get(map, Map.get(@known_atom_keys, key))
  defp value(_, _key), do: nil

  defp nested(%{} = map, [key]), do: value(map, key)
  defp nested(%{} = map, [key | rest]), do: map |> value(key) |> decode_json_map() |> nested(rest)
  defp nested(_, _path), do: nil

  defp first_text(values), do: values |> Enum.map(&text_value/1) |> Enum.find(&present?/1)
  defp first_scalar(values), do: values |> Enum.map(&scalar_value/1) |> Enum.find(&present?/1)
  defp first_number(values), do: values |> Enum.map(&parse_number/1) |> Enum.find(&is_number/1)

  defp text_value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text_value(_), do: nil

  defp scalar_value(value) when is_integer(value), do: Integer.to_string(value)
  defp scalar_value(value), do: text_value(value)

  defp parse_number(value) when is_number(value), do: value

  defp parse_number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp parse_number(_), do: nil

  defp format_score(value) when is_float(value), do: :erlang.float_to_binary(value, decimals: 2)
  defp format_score(value) when is_integer(value), do: Integer.to_string(value)

  defp normalize_string(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize_string(_), do: ""

  defp present?(value), do: is_binary(value) and value != ""
end
