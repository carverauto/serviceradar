defmodule ServiceRadarWebNGWeb.SRQL.ResultPresenter do
  @moduledoc """
  Shared pure presentation engine for SRQL query results across `/explore` and
  domain views.

  Handles:
  - Automatic omission of empty and `"unknown"` placeholder columns while
    preserving numeric `0`, `0.0`, and boolean `false`.
  - Recursive decoding and humanization of JSON-encoded strings, maps, and
    lists so zero raw JSON appears in table cells or primary detail panels.
  - View-family compact column presets (`:metric`, `:virtualization`,
    `:software_vuln`, `:horizon`, `:audit_identity`, `:security`, `:sweep`,
    `:graph`, `:stats`, `:generic`).
  - Automatic top-level summary visualizations derived from already-fetched
    rows (KPI stat cards, bar charts, downsample line charts, and metric summary
    cards with auto-selected Gauge / Bar / Line charts).
  - Metric detail modal stats, chart building, and scoped series history query
    construction.
  """

  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  @metric_entities ~w(
    timeseries_metrics
    timeseries_metric_interface_hourly
    timeseries_metric_disk_hourly
    snmp_metrics
    gnmi_metrics
    gnmi
    cpu_metrics
    memory_metrics
    disk_metrics
    process_metrics
    otel_metrics
    otel_metric_points
    netperf_metrics
    rum
    slo_evaluations
    capacity_forecasts
  )

  @optional_identifier_columns ~w(
    gateway_id
    agent_id
    collector_id
    partition
    source_ip
    target_device_ip
    hostname
    if_name
    interface
    interface_name
    if_index
  )

  @timestamp_keys ~w(
    timestamp
    observed_at
    created_at
    updated_at
    event_timestamp
    time
    last_seen
    last_seen_at
    first_seen
    changed_at
    evaluated_at
    bucket
    bucket_hour
    occurred_at
    reported_at
    revived_at
    last_detected_at
    last_decided_at
    started_at
    inserted_at
  )
  @device_id_keys ~w(device_id device_uid uid host_device_uid)
  @interface_keys ~w(if_name interface_name interface port ifName)

  @generic_priority_keys ~w(
    timestamp
    time
    observed_at
    created_at
    event_timestamp
    changed_at
    evaluated_at
    occurred_at
    id
    uid
    device_id
    device_uid
    hostname
    name
    title
    metric_name
    series
    type
    kind
    metric_type
    status
    severity
    level
    value
    count
    total
  )

  @family_priority_keys %{
    "virtualization" =>
      ~w(name status guest_type health ceph_health host_name node cluster_name storage_type used_percent vmid memory_used_bytes memory_total_bytes disk_used_bytes size_bytes observed_at),
    "software_vuln" =>
      ~w(cve_id name package_name severity kev exploit_available cvss_score installed_version version fixed_version ecosystem package_manager status freshness device_uid device_id updated_at),
    "horizon" =>
      ~w(time bucket_hour outage_id event_id episode_id kind level severity status prefix covering_prefix origin_asn asn as_org target_id first_blame_tier pathsense_band pathsense_score avg_forwarding_loss_pct avg_rtt_ms),
    "audit_identity" =>
      ~w(created_at revived_at changed_at last_detected_at last_decided_at started_at action decision_kind from_state to_state status device_id device_uid from_device_id to_device_id fact_key reason source confidence_score conflict),
    "security" =>
      ~w(occurred_at evaluated_at time severity kind activity_name message indicator observed_ip source status route actor_id),
    "sweep" =>
      ~w(inserted_at day started_at ip hostname status relationship declared observed sweep_group_id agent_id name schedule_type enabled),
    "graph" => ~w(id name type label source target device_id dgraph.type uid),
    "stats" => ~w(count total avg sum min max)
  }

  @family_max_columns %{
    "virtualization" => 6,
    "software_vuln" => 6,
    "horizon" => 6,
    "audit_identity" => 6,
    "security" => 6,
    "sweep" => 6,
    "graph" => 6,
    "stats" => 8,
    "generic" => 10
  }

  @generic_low_priority_keys ~w(metadata tags raw_data unmapped payload attributes properties)

  @acronyms %{
    "id" => "ID",
    "uid" => "UID",
    "ip" => "IP",
    "if" => "IF",
    "mac" => "MAC",
    "cpu" => "CPU",
    "gpu" => "GPU",
    "mtu" => "MTU",
    "snmp" => "SNMP",
    "gnmi" => "gNMI",
    "icmp" => "ICMP",
    "bgp" => "BGP",
    "asn" => "ASN",
    "rpki" => "RPKI",
    "os" => "OS",
    "oid" => "OID",
    "url" => "URL",
    "uri" => "URI",
    "tcp" => "TCP",
    "udp" => "UDP",
    "dns" => "DNS",
    "http" => "HTTP",
    "https" => "HTTPS",
    "tls" => "TLS",
    "ssh" => "SSH",
    "bps" => "bps",
    "pps" => "pps",
    "fcs" => "FCS",
    "vlan" => "VLAN",
    "vrf" => "VRF",
    "ttl" => "TTL",
    "cve" => "CVE",
    "kev" => "KEV",
    "cvss" => "CVSS",
    "epss" => "EPSS",
    "cpe" => "CPE",
    "rum" => "RUM",
    "slo" => "SLO",
    "lcp" => "LCP",
    "inp" => "INP",
    "cls" => "CLS",
    "ttfb" => "TTFB",
    "rtt" => "RTT",
    "vmid" => "VMID",
    "dql" => "DQL"
  }

  @metric_overview_skip_meta ~w(schema kind temporality counter_width is_delta unit if_index)
  @metric_reserved_row_keys ~w(
    timestamp
    observed_at
    created_at
    time
    bucket
    metric_name
    series
    metric_type
    kind
    unit
    value
    device_id
    device_uid
    uid
    hostname
    target_device_ip
    if_name
    interface_name
    interface
    if_index
    agent_id
    gateway_id
    counter_width
    is_delta
    temporality
    metadata
    tags
  )

  @chart_modes ~w(auto line bar gauge)

  @doc "Allowed chart mode strings for the Metric Details toggle."
  @spec chart_modes() :: [String.t()]
  def chart_modes, do: @chart_modes

  @doc "Normalizes a chart mode string to one of `auto`, `line`, `bar`, or `gauge`."
  @spec normalize_chart_mode(term()) :: String.t()
  def normalize_chart_mode(mode) when mode in @chart_modes, do: mode
  def normalize_chart_mode(_), do: "auto"

  @doc "Returns the canonical SRQL entity extracted from the query or srql map."
  @spec entity(map()) :: String.t() | nil
  def entity(%{query: query}) when is_binary(query) do
    raw = SRQLPage.entity_from_query(query)
    if is_binary(raw), do: Catalog.entity(raw).id
  end

  def entity(%{"query" => query}) when is_binary(query) do
    raw = SRQLPage.entity_from_query(query)
    if is_binary(raw), do: Catalog.entity(raw).id
  end

  def entity(%{entity: entity}) when is_binary(entity) and entity != "", do: Catalog.entity(entity).id
  def entity(_), do: nil

  @doc "Returns the query shape (`:rows`, `:stats`, or `:downsample`) for an srql assign map."
  @spec query_shape(map()) :: :rows | :stats | :downsample
  def query_shape(%{query: query}) when is_binary(query), do: SRQLPage.query_shape(query)
  def query_shape(%{"query" => query}) when is_binary(query), do: SRQLPage.query_shape(query)
  def query_shape(_), do: :rows

  @doc "Returns the presentation view family string for the srql map and rows."
  @spec view_family(map(), [map()]) :: String.t()
  def view_family(srql, rows \\ []) do
    cond do
      query_shape(srql) == :stats -> "stats"
      metric_rows?(srql, rows) -> "metric"
      ent = entity(srql) -> Catalog.view_family(ent)
      true -> "generic"
    end
  end

  @doc "Returns true when the query entity or rows represent metric telemetry."
  @spec metric_rows?(map(), [map()]) :: boolean()
  def metric_rows?(srql, rows) when is_list(rows) do
    if query_shape(srql) == :stats do
      false
    else
      ent = entity(srql)

      if is_binary(ent) and ent in @metric_entities do
        rows == [] or Enum.any?(rows, &has_metric_shape?/1)
      else
        Enum.any?(rows, &has_metric_name_and_value?/1)
      end
    end
  end

  def metric_rows?(_srql, _rows), do: false

  defp has_metric_shape?(%{} = row) do
    has_metric_name_and_value?(row) or
      (present_value?(Map.get(row, "series")) and has_key_value?(row, "value")) or
      (present_value?(Map.get(row, "bucket")) and has_key_value?(row, "value"))
  end

  defp has_metric_shape?(_), do: false

  defp has_metric_name_and_value?(%{} = row) do
    present_value?(Map.get(row, "metric_name")) and has_key_value?(row, "value")
  end

  defp has_metric_name_and_value?(_), do: false

  defp has_key_value?(map, key) do
    Map.has_key?(map, key) and not is_nil(Map.get(map, key))
  end

  @doc "Returns true when a single row should open the Metric Details modal."
  @spec metric_row?(map(), map()) :: boolean()
  def metric_row?(srql, %{} = row) do
    query_shape(srql) != :stats and
      (has_metric_shape?(row) or (entity(srql) in @metric_entities and has_key_value?(row, "value")))
  end

  def metric_row?(_srql, _row), do: false

  @doc """
  Builds an automatic top-level summary visualization derived directly from the
  already-fetched rows (zero extra DB queries).
  """
  @spec build_summary_visual(map(), [map()], keyword()) :: map() | nil
  def build_summary_visual(srql, rows, opts \\ [])

  def build_summary_visual(_srql, [], _opts), do: nil

  def build_summary_visual(srql, rows, opts) when is_list(rows) do
    shape = query_shape(srql)

    cond do
      shape == :stats ->
        build_stats_summary_visual(rows)

      shape == :downsample ->
        build_downsample_summary_visual(srql, rows)

      metric_rows?(srql, rows) ->
        cards = build_metric_summary_cards(rows, opts)
        if cards == [], do: nil, else: %{kind: :metric_cards, cards: cards}

      true ->
        nil
    end
  end

  def build_summary_visual(_srql, _rows, _opts), do: nil

  defp build_stats_summary_visual([single_row]) when is_map(single_row) do
    numeric_entries =
      single_row
      |> Enum.flat_map(fn {k, v} ->
        case parse_number(v) do
          {:ok, num} -> [{to_string(k), num}]
          :error -> []
        end
      end)
      |> Enum.sort_by(fn {k, _} -> k end)

    case numeric_entries do
      [] ->
        nil

      entries ->
        cards =
          Enum.map(entries, fn {key, num} ->
            %{
              label: humanize_key(key),
              value: format_number(num),
              raw_value: num
            }
          end)

        %{kind: :stat_cards, cards: cards}
    end
  end

  defp build_stats_summary_visual(rows) when is_list(rows) and length(rows) >= 2 do
    keys = row_keys(rows)

    case pick_dimension_and_metric(keys, rows) do
      {dim_key, metric_key} ->
        points =
          rows
          |> Enum.flat_map(fn row ->
            case parse_number(Map.get(row, metric_key)) do
              {:ok, num} ->
                raw_label = Map.get(row, dim_key)
                label = if meaningful_value?(dim_key, raw_label), do: to_string(raw_label), else: "(none)"

                [
                  %{
                    name: label,
                    value: num,
                    value_text: format_number(num),
                    severity: nil
                  }
                ]

              :error ->
                []
            end
          end)
          |> Enum.take(24)

        if points == [] do
          nil
        else
          %{
            kind: :bar,
            title: "#{humanize_key(metric_key)} by #{humanize_key(dim_key)}",
            chart: %{
              type: :axis,
              style: "bar",
              name: humanize_key(metric_key),
              name_type: :string,
              unit: infer_unit_from_name(metric_key),
              points: points,
              thresholds: [],
              time_axis?: false,
              truncated?: length(rows) > length(points)
            }
          }
        end

      nil ->
        nil
    end
  end

  defp build_stats_summary_visual(_), do: nil

  defp build_downsample_summary_visual(srql, rows) do
    keys = row_keys(rows)
    time_key = Enum.find(keys, &timestamp_column?(String.downcase(&1)))
    value_key = pick_numeric_key(keys -- List.wrap(time_key), rows)

    if is_binary(time_key) and is_binary(value_key) do
      unit = infer_unit_from_name(value_key)

      points =
        rows
        |> Enum.flat_map(fn row ->
          ts = Map.get(row, time_key)

          case parse_number(Map.get(row, value_key)) do
            {:ok, num} when not is_nil(ts) ->
              [%{timestamp: ts, value: num}]

            _ ->
              []
          end
        end)
        |> Enum.sort_by(&timestamp_sort_key(&1.timestamp))

      if points == [] do
        nil
      else
        ent = entity(srql) || "series"
        chart = build_chart(:line, %{"metric_name" => "#{ent} · #{value_key}"}, points, unit)

        %{
          kind: :line,
          title: "#{humanize_key(value_key)} over time",
          chart: chart
        }
      end
    end
  end

  defp pick_dimension_and_metric(keys, rows) do
    numeric_keys = Enum.filter(keys, &column_numeric?(&1, rows))
    metric_key = Enum.find(~w(count total value avg sum max min), &(&1 in numeric_keys)) || List.first(numeric_keys)
    dim_keys = keys -- numeric_keys
    dim_key = List.first(dim_keys)

    if is_binary(dim_key) and is_binary(metric_key), do: {dim_key, metric_key}
  end

  defp pick_numeric_key(keys, rows) do
    Enum.find(~w(value avg count total sum max min), &(&1 in keys and column_numeric?(&1, rows))) ||
      Enum.find(keys, &column_numeric?(&1, rows))
  end

  defp column_numeric?(key, rows) do
    values =
      rows
      |> Enum.map(&Map.get(&1, key))
      |> Enum.reject(&is_nil/1)

    values != [] and Enum.all?(values, &match?({:ok, _}, parse_number(&1)))
  end

  defp row_keys(rows) do
    rows
    |> Enum.flat_map(fn
      %{} = row -> Enum.map(Map.keys(row), &to_string/1)
      _ -> []
    end)
    |> Enum.uniq()
  end

  @doc """
  Recursively decodes JSON-encoded object/array strings inside maps and lists
  so raw JSON strings never leak into rendered tables or modals.
  """
  @spec decode_structured(term()) :: term()
  def decode_structured(value) when is_map(value) and not is_struct(value) do
    Map.new(value, fn {k, v} -> {to_string(k), decode_structured(v)} end)
  end

  def decode_structured(value) when is_list(value) do
    Enum.map(value, &decode_structured/1)
  end

  def decode_structured(value) when is_binary(value) do
    trimmed = String.trim(value)

    if json_container_string?(trimmed) do
      case Jason.decode(trimmed) do
        {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
          decode_structured(decoded)

        _ ->
          value
      end
    else
      value
    end
  end

  def decode_structured(value), do: value

  defp json_container_string?(str) do
    (String.starts_with?(str, "{") and String.ends_with?(str, "}")) or
      (String.starts_with?(str, "[") and String.ends_with?(str, "]"))
  end

  @doc """
  Returns true when a cell value carries meaningful data for display.
  Preserves numeric `0`, `0.0`, and boolean `false`.
  Omits `nil`, empty strings, empty maps/lists, `"{}"`, `"[]"`, and
  `"unknown"` for optional identifier columns.
  """
  @spec meaningful_value?(String.t() | atom(), term()) :: boolean()
  def meaningful_value?(_col, nil), do: false
  def meaningful_value?(_col, value) when is_number(value), do: true
  def meaningful_value?(_col, value) when is_boolean(value), do: true
  def meaningful_value?(_col, value) when is_map(value) and not is_struct(value), do: map_size(value) > 0
  def meaningful_value?(_col, value) when is_list(value), do: value != []

  def meaningful_value?(col, value) when is_binary(value) do
    trimmed = String.trim(value)
    col_key = col |> to_string() |> String.trim() |> String.downcase()

    cond do
      trimmed == "" ->
        false

      col_key in @optional_identifier_columns and String.downcase(trimmed) == "unknown" ->
        false

      json_container_string?(trimmed) ->
        case decode_structured(trimmed) do
          %{} = decoded -> map_size(decoded) > 0
          [] -> false
          [_ | _] -> true
          _ -> true
        end

      true ->
        true
    end
  end

  def meaningful_value?(_col, _value), do: true

  @doc "Filters `columns` down to those with at least one meaningful value in `rows`."
  @spec drop_empty_columns([String.t()], [map()]) :: [String.t()]
  def drop_empty_columns(columns, []), do: columns

  def drop_empty_columns(columns, rows) when is_list(columns) and is_list(rows) do
    Enum.filter(columns, fn col ->
      Enum.any?(rows, fn
        %{} = row -> meaningful_value?(col, Map.get(row, col))
        _ -> false
      end)
    end)
  end

  @doc "Humanizes a snake_case or camelCase attribute key with common acronym casing."
  @spec humanize_key(term()) :: String.t()
  def humanize_key(key) do
    key
    |> to_string()
    |> String.trim()
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.replace([".", "-", "/"], "_")
    |> String.split("_", trim: true)
    |> Enum.map_join(" ", fn word ->
      down = String.downcase(word)
      Map.get(@acronyms, down, String.capitalize(down))
    end)
  end

  @doc "Builds compact metric table presentation rows and visible column keys."
  @spec build_metric_table([map()]) :: %{columns: [atom()], rows: [map()]}
  def build_metric_table(rows) when is_list(rows) do
    presented =
      rows
      |> Enum.with_index()
      |> Enum.map(fn {row, idx} -> present_metric_row(row, idx) end)

    columns =
      Enum.filter([:timestamp, :metric, :value, :target, :context], fn col ->
        Enum.any?(presented, &metric_col_present?(&1, col))
      end)

    columns = if columns == [], do: [:metric, :value], else: columns
    %{columns: columns, rows: presented}
  end

  defp metric_col_present?(row, :timestamp), do: not is_nil(row.timestamp)
  defp metric_col_present?(row, :metric), do: present_value?(row.metric_name)
  defp metric_col_present?(row, :value), do: not is_nil(row.value)

  defp metric_col_present?(row, :target) do
    present_value?(row.target_label) or present_value?(row.interface_label) or
      present_value?(row.worker_label) or row.collector_target?
  end

  defp metric_col_present?(row, :context), do: row.context_chips != []

  defp present_metric_row(row, idx) when is_map(row) do
    meta = decoded_map(Map.get(row, "metadata"))
    tags = decoded_map(Map.get(row, "tags"))
    metric_name = first_meaningful(row, ~w(metric_name series name)) || "metric"
    metric_type = optional_id_value(Map.get(row, "metric_type"))
    kind = format_kind(Map.get(meta, "kind") || Map.get(row, "kind"))
    unit = infer_unit(to_string(metric_name), row, meta, tags)
    value = Map.get(row, "value")
    formatted = format_metric_value(value, unit)
    device_id = first_meaningful_id(row, @device_id_keys)
    device_link? = canonical_device_uid?(device_id)
    collector_target? = collector_target?(device_id, tags, meta)
    collector_site = extract_collector_site(device_id)
    worker_label = extract_worker_label(row, meta, tags)
    target_label = device_id || first_meaningful_id(row, ~w(hostname target_device_ip source_ip host_name node))
    interface_label = extract_interface_label(row, meta, tags)

    %{
      index: idx,
      raw: row,
      timestamp: first_meaningful(row, @timestamp_keys),
      metric_name: to_string(metric_name),
      metric_type: metric_type,
      kind: kind,
      unit: unit,
      value: value,
      formatted_value: formatted.text,
      device_id: device_id,
      device_link?: device_link?,
      collector_target?: collector_target?,
      collector_label: collector_badge_label(device_id, metric_type),
      collector_site: collector_site,
      worker_label: worker_label,
      target_label: target_label,
      interface_label: interface_label,
      context_chips: extract_context_chips(row, meta, tags, interface_label, worker_label, collector_target?)
    }
  end

  defp present_metric_row(_row, idx) do
    %{
      index: idx,
      raw: %{},
      timestamp: nil,
      metric_name: "—",
      metric_type: nil,
      kind: nil,
      unit: nil,
      value: nil,
      formatted_value: "—",
      device_id: nil,
      device_link?: false,
      collector_target?: false,
      collector_label: nil,
      collector_site: nil,
      worker_label: nil,
      target_label: nil,
      interface_label: nil,
      context_chips: []
    }
  end

  defp extract_context_chips(row, meta, tags, interface_label, worker_label, collector_target?) do
    row_chips =
      []
      |> maybe_append_chip(chip_for_temporality(Map.get(row, "temporality") || Map.get(meta, "temporality")))
      |> maybe_append_chip(chip_for_counter_width(Map.get(row, "counter_width") || Map.get(meta, "counter_width")))
      |> maybe_append_chip(chip_for_delta(Map.get(row, "is_delta") || Map.get(meta, "is_delta")))

    tag_chips =
      tags
      |> flatten_scalar_entries()
      |> Enum.reject(fn {k, _v} -> redundant_context_key?(k, interface_label, worker_label, collector_target?) end)
      |> Enum.map(fn {k, v} -> "#{k}: #{v}" end)

    meta_chips =
      meta
      |> flatten_scalar_entries()
      |> Enum.reject(fn {k, _v} ->
        down = String.downcase(k)

        down in [
          "schema",
          "kind",
          "temporality",
          "counter width",
          "delta",
          "is delta",
          "unit",
          "if index"
        ] or redundant_context_key?(k, interface_label, worker_label, collector_target?)
      end)
      |> Enum.map(fn {k, v} -> "#{k}: #{v}" end)

    (row_chips ++ tag_chips ++ meta_chips)
    |> Enum.uniq()
    |> Enum.take(3)
  end

  defp maybe_append_chip(list, nil), do: list
  defp maybe_append_chip(list, chip), do: list ++ [chip]

  defp chip_for_temporality(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: "Temporality: #{String.downcase(trimmed)}"
  end

  defp chip_for_temporality(_), do: nil

  defp chip_for_counter_width(val) when is_integer(val) and val > 0, do: "#{val}-bit"
  defp chip_for_counter_width(val) when is_binary(val) and val != "", do: "#{String.trim(val)}-bit"
  defp chip_for_counter_width(_), do: nil

  defp chip_for_delta(true), do: "Delta"
  defp chip_for_delta("true"), do: "Delta"
  defp chip_for_delta(_), do: nil

  defp redundant_context_key?(human_key, interface_label, worker_label, collector_target?) do
    down = String.downcase(human_key)

    (is_binary(interface_label) and down in ["interface", "if name", "interface name", "port", "if index"]) or
      (is_binary(worker_label) and down == "worker") or
      (collector_target? and down in ["producer kind"]) or
      down in ["device id", "device uid", "uid", "metric name", "metric type"]
  end

  @doc """
  Builds generic / domain-family compact table columns and cell descriptors with
  empty columns removed and all maps/lists/JSON strings decoded into readable
  chips or text.
  """
  @spec build_generic_table(map(), [map()], keyword()) :: %{columns: [String.t()], rows: [map()]}
  def build_generic_table(srql, rows, opts \\ []) when is_list(rows) do
    family = Keyword.get_lazy(opts, :view_family, fn -> view_family(srql, rows) end)
    default_max = Map.get(@family_max_columns, family, 6)
    max_columns = Keyword.get(opts, :max_columns, default_max)
    columns = generic_columns(srql, rows, family, max_columns)

    presented_rows =
      rows
      |> Enum.with_index()
      |> Enum.map(fn {row, idx} ->
        %{
          index: idx,
          raw: row,
          cells: Map.new(columns, fn col -> {col, format_generic_cell(col, Map.get(row, col))} end)
        }
      end)

    %{columns: columns, rows: presented_rows}
  end

  defp generic_columns(_srql, [], _family, _max_columns), do: []

  defp generic_columns(srql, rows, family, max_columns) do
    keys = row_keys(rows)
    row_key_set = MapSet.new(keys)

    candidates =
      with false <- MapSet.size(row_key_set) == 0,
           columns when is_list(columns) <- viz_columns(srql),
           true <- MapSet.subset?(row_key_set, MapSet.new(columns)) do
        Enum.filter(columns, &MapSet.member?(row_key_set, &1))
      else
        _ ->
          keys
          |> prioritize_columns(family)
          |> drop_empty_columns(rows)
          |> Enum.take(max_columns)
      end

    drop_empty_columns(candidates, rows)
  end

  defp prioritize_columns(keys, family) do
    family_priority = Map.get(@family_priority_keys, family, [])

    priority_list =
      if family_priority == [], do: @generic_priority_keys, else: family_priority ++ @generic_priority_keys

    Enum.sort_by(keys, fn key ->
      down = String.downcase(key)
      priority_idx = Enum.find_index(priority_list, &(&1 == down))

      cond do
        not is_nil(priority_idx) -> {0, priority_idx, down}
        down in @generic_low_priority_keys -> {2, 0, down}
        true -> {1, 0, down}
      end
    end)
  end

  defp viz_columns(%{viz: %{"columns" => cols}}) when is_list(cols), do: normalize_viz_columns(cols)
  defp viz_columns(%{"viz" => %{"columns" => cols}}) when is_list(cols), do: normalize_viz_columns(cols)
  defp viz_columns(_), do: nil

  defp normalize_viz_columns(columns) do
    normalized =
      columns
      |> Enum.map(fn
        %{"name" => value} when is_binary(value) ->
          trimmed = String.trim(value)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if normalized == [], do: nil, else: normalized
  end

  @doc "Formats a single generic cell value with zero raw JSON output."
  @spec format_generic_cell(String.t(), term()) ::
          {:empty}
          | {:time, term()}
          | {:boolean, boolean()}
          | {:badge, String.t(), String.t()}
          | {:device_link, String.t()}
          | {:chips, [String.t()], non_neg_integer()}
          | {:text, String.t()}
  def format_generic_cell(col, value) do
    if meaningful_value?(col, value) do
      decoded = decode_structured(value)
      col_key = col |> to_string() |> String.trim() |> String.downcase()
      format_decoded_generic_cell(col_key, decoded)
    else
      {:empty}
    end
  end

  defp format_decoded_generic_cell(_col_key, val) when is_boolean(val), do: {:boolean, val}

  defp format_decoded_generic_cell(col_key, val) when is_map(val) and not is_struct(val) do
    format_structured_summary(val)
  rescue
    _ -> {:text, humanize_key(col_key)}
  end

  defp format_decoded_generic_cell(_col_key, val) when is_list(val) do
    format_list_summary(val)
  end

  defp format_decoded_generic_cell(col_key, val) do
    cond do
      timestamp_column?(col_key) and iso_or_datetime?(val) ->
        {:time, val}

      col_key in @device_id_keys and is_binary(val) ->
        trimmed = String.trim(val)

        if canonical_device_uid?(trimmed) do
          {:device_link, trimmed}
        else
          {:text, trimmed}
        end

      col_key == "pathsense_band" and is_binary(val) ->
        {:badge, String.trim(val), pathsense_band_variant(val)}

      col_key in ~w(severity severity_text level service_status status health ceph_health from_state to_state first_blame_tier) and
          is_binary(val) ->
        {:badge, String.trim(val), status_variant(val)}

      is_number(val) and byte_column?(col_key) ->
        {:text, format_metric_value(val, "B").text}

      is_number(val) and percent_column?(col_key) ->
        {:text, format_metric_value(val, "%").text}

      is_number(val) ->
        {:text, format_number(val)}

      true ->
        {:text, to_string(val)}
    end
  end

  defp byte_column?(col_key), do: Regex.match?(~r/(^|_)(bytes?|octets?)(_|$)/, col_key)
  defp percent_column?(col_key), do: Regex.match?(~r/(^|_)(pct|percent|percentage)(_|$)/, col_key)

  defp format_structured_summary(map) when is_map(map) do
    entries =
      map
      |> flatten_scalar_entries()
      |> Enum.map(fn {k, v} -> "#{k}: #{truncate_text(v, 36)}" end)

    case entries do
      [] -> {:empty}
      items -> {:chips, Enum.take(items, 2), max(length(items) - 2, 0)}
    end
  end

  defp format_list_summary([]), do: {:empty}

  defp format_list_summary(list) when is_list(list) do
    items =
      list
      |> Enum.flat_map(fn
        %{} = item ->
          item
          |> flatten_scalar_entries()
          |> Enum.take(1)
          |> Enum.map(fn {k, v} -> "#{k}: #{truncate_text(v, 24)}" end)

        scalar when is_binary(scalar) or is_number(scalar) or is_boolean(scalar) ->
          [format_scalar(scalar)]

        _ ->
          []
      end)
      |> Enum.reject(&(&1 == ""))

    case items do
      [] -> {:empty}
      list_items -> {:chips, Enum.take(list_items, 3), max(length(list_items) - 3, 0)}
    end
  end

  @doc "Infers the metric unit from explicit fields, metadata, tags, or metric name."
  @spec infer_unit(String.t(), map(), map(), map()) :: String.t() | nil
  def infer_unit(metric_name, row \\ %{}, meta \\ %{}, tags \\ %{}) do
    explicit =
      first_meaningful(row, ~w(unit)) ||
        first_meaningful(meta, ~w(unit)) ||
        first_meaningful(tags, ~w(unit))

    if is_binary(explicit) and String.trim(explicit) != "" do
      normalize_unit(String.trim(explicit))
    else
      infer_unit_from_name(metric_name)
    end
  end

  defp normalize_unit(unit) do
    case String.downcase(unit) do
      u when u in ["%", "percent", "pct"] -> "%"
      u when u in ["by", "b", "byte", "bytes", "octet", "octets"] -> "B"
      u when u in ["bit/s", "bits/s", "bps"] -> "bps"
      u when u in ["packet/s", "packets/s", "pps"] -> "pps"
      "ns" -> "ns"
      u when u in ["us", "µs", "usec"] -> "µs"
      u when u in ["ms", "msec"] -> "ms"
      u when u in ["s", "sec", "second", "seconds"] -> "s"
      u when u in ["cel", "celsius", "°c"] -> "°C"
      "ratio" -> "ratio"
      "1" -> nil
      _ -> unit
    end
  end

  defp infer_unit_from_name(name) when is_binary(name) do
    down = String.downcase(name)

    cond do
      Regex.match?(~r/(^|_)(pct|percent|percentage|utilization|util|usage|availability)(_|$)/, down) -> "%"
      Regex.match?(~r/(^|_)(ratio)(_|$)/, down) -> "ratio"
      Regex.match?(~r/(^|_)(bps|bits_per_sec|bandwidth)(_|$)/, down) -> "bps"
      Regex.match?(~r/(^|_)(pps|packets_per_sec)(_|$)/, down) -> "pps"
      Regex.match?(~r/(^|_)(bytes?|octets?|mtu)(_|$)/, down) -> "B"
      String.ends_with?(down, "_ns") -> "ns"
      String.ends_with?(down, "_us") -> "µs"
      String.ends_with?(down, "_ms") -> "ms"
      Regex.match?(~r/(^|_)(seconds?|sec|uptime)(_|$)/, down) -> "s"
      Regex.match?(~r/(^|_)(celsius|temp|temperature)(_|$)/, down) -> "°C"
      true -> nil
    end
  end

  defp infer_unit_from_name(_), do: nil

  @doc "Formats a metric value according to its unit."
  @spec format_metric_value(term(), String.t() | nil) :: %{
          text: String.t(),
          number_text: String.t(),
          unit_text: String.t()
        }
  def format_metric_value(nil, _unit), do: %{text: "—", number_text: "—", unit_text: ""}
  def format_metric_value(value, unit) when is_number(value), do: format_numeric_with_unit(value, unit)

  def format_metric_value(value, unit) when is_binary(value) do
    case parse_number(value) do
      {:ok, num} -> format_numeric_with_unit(num, unit)
      :error -> %{text: String.trim(value), number_text: String.trim(value), unit_text: ""}
    end
  end

  def format_metric_value(value, _unit) do
    text = format_scalar(value)
    %{text: text, number_text: text, unit_text: ""}
  end

  defp format_numeric_with_unit(value, "B") do
    format_scaled_binary(
      value,
      [
        {1_125_899_906_842_624, " PiB"},
        {1_099_511_627_776, " TiB"},
        {1_073_741_824, " GiB"},
        {1_048_576, " MiB"},
        {1024, " KiB"}
      ],
      " B"
    )
  end

  defp format_numeric_with_unit(value, "bps") do
    format_scaled_binary(
      value,
      [
        {1_000_000_000_000, " Tbps"},
        {1_000_000_000, " Gbps"},
        {1_000_000, " Mbps"},
        {1_000, " Kbps"}
      ],
      " bps"
    )
  end

  defp format_numeric_with_unit(value, "pps") do
    format_scaled_binary(
      value,
      [
        {1_000_000_000, " Gpps"},
        {1_000_000, " Mpps"},
        {1_000, " Kpps"}
      ],
      " pps"
    )
  end

  defp format_numeric_with_unit(value, "%") do
    num = format_decimal(value * 1.0, 2)
    %{text: "#{num}%", number_text: num, unit_text: "%"}
  end

  defp format_numeric_with_unit(value, "ratio") do
    if value >= 0 and value <= 1 do
      num = format_decimal(value * 100.0, 1)
      %{text: "#{num}%", number_text: num, unit_text: "%"}
    else
      num = format_number(value)
      %{text: num, number_text: num, unit_text: ""}
    end
  end

  defp format_numeric_with_unit(value, "ns") do
    abs_val = abs(value)

    cond do
      abs_val >= 1_000_000_000 ->
        num = format_decimal(value / 1_000_000_000, 2)
        %{text: "#{num} s", number_text: num, unit_text: " s"}

      abs_val >= 1_000_000 ->
        num = format_decimal(value / 1_000_000, 2)
        %{text: "#{num} ms", number_text: num, unit_text: " ms"}

      abs_val >= 1_000 ->
        num = format_decimal(value / 1_000, 1)
        %{text: "#{num} µs", number_text: num, unit_text: " µs"}

      true ->
        num = format_number(value)
        %{text: "#{num} ns", number_text: num, unit_text: " ns"}
    end
  end

  defp format_numeric_with_unit(value, "µs") do
    abs_val = abs(value)

    cond do
      abs_val >= 1_000_000 ->
        num = format_decimal(value / 1_000_000, 2)
        %{text: "#{num} s", number_text: num, unit_text: " s"}

      abs_val >= 1_000 ->
        num = format_decimal(value / 1_000, 2)
        %{text: "#{num} ms", number_text: num, unit_text: " ms"}

      true ->
        num = format_number(value)
        %{text: "#{num} µs", number_text: num, unit_text: " µs"}
    end
  end

  defp format_numeric_with_unit(value, "ms") do
    if abs(value) >= 1_000 do
      num = format_decimal(value / 1_000, 2)
      %{text: "#{num} s", number_text: num, unit_text: " s"}
    else
      num = format_number(value)
      %{text: "#{num} ms", number_text: num, unit_text: " ms"}
    end
  end

  defp format_numeric_with_unit(value, "s") do
    num = format_number(value)
    %{text: "#{num} s", number_text: num, unit_text: " s"}
  end

  defp format_numeric_with_unit(value, "°C") do
    num = format_decimal(value * 1.0, 1)
    %{text: "#{num} °C", number_text: num, unit_text: " °C"}
  end

  defp format_numeric_with_unit(value, unit) when is_binary(unit) and unit != "" do
    num = format_number(value)
    unit_text = " #{unit}"
    %{text: "#{num}#{unit_text}", number_text: num, unit_text: unit_text}
  end

  defp format_numeric_with_unit(value, _unit) do
    num = format_number(value)
    %{text: num, number_text: num, unit_text: ""}
  end

  defp format_scaled_binary(value, thresholds, base_unit) do
    abs_val = abs(value)

    case Enum.find(thresholds, fn {limit, _unit} -> abs_val >= limit end) do
      {limit, unit_label} ->
        num = format_decimal(value / limit, 2)
        %{text: "#{num}#{unit_label}", number_text: num, unit_text: unit_label}

      nil ->
        num = format_number(value)
        %{text: "#{num}#{base_unit}", number_text: num, unit_text: base_unit}
    end
  end

  @doc "Automatically picks `:gauge`, `:bar`, or `:line` from metric semantics and sample count."
  @spec suggest_visual_type(map(), [map()]) :: :gauge | :bar | :line
  def suggest_visual_type(row, series_points \\ []) when is_map(row) do
    meta = decoded_map(Map.get(row, "metadata"))
    tags = decoded_map(Map.get(row, "tags"))
    metric_name = to_string(first_meaningful(row, ~w(metric_name series name)) || "")
    down_name = String.downcase(metric_name)
    unit = infer_unit(metric_name, row, meta, tags)
    kind = (Map.get(meta, "kind") || Map.get(row, "kind") || "") |> to_string() |> String.trim() |> String.downcase()

    temporality =
      (Map.get(row, "temporality") || Map.get(meta, "temporality") || "")
      |> to_string()
      |> String.trim()
      |> String.downcase()

    is_delta = truthy_flag?(Map.get(row, "is_delta") || Map.get(meta, "is_delta"))

    bounded_percent? =
      unit in ["%", "ratio"] or
        Regex.match?(~r/(pct|percent|utilization|util|usage|ratio|availability)/, down_name)

    gauge_metric? =
      kind == "gauge" or
        Regex.match?(~r/(active_sessions|publish_queue_depth|queue_depth|(^|[._])sessions$)/, down_name)

    discrete_bar? =
      is_delta or temporality == "delta" or kind == "delta" or
        Regex.match?(
          ~r/(error|errors|discard|discards|drop|drops|dropped_points|reconnects|gap_events|fcs_errors|collision|collisions|retransmit|loss_count|_count$)/,
          down_name
        )

    cond do
      bounded_percent? -> :gauge
      gauge_metric? and length(series_points) <= 1 -> :gauge
      discrete_bar? -> :bar
      true -> :line
    end
  end

  defp truthy_flag?(true), do: true
  defp truthy_flag?("true"), do: true
  defp truthy_flag?(1), do: true
  defp truthy_flag?(_), do: false

  @doc "Resolves the effective visual type atom (`:line`, `:bar`, `:gauge`)."
  @spec resolve_visual_type(String.t(), map(), [map()]) :: :line | :bar | :gauge
  def resolve_visual_type("line", _row, _points), do: :line
  def resolve_visual_type("bar", _row, _points), do: :bar
  def resolve_visual_type("gauge", _row, _points), do: :gauge
  def resolve_visual_type(_auto, row, points), do: suggest_visual_type(row, points)

  @doc "Extracts chronologically sorted numeric series points matching `target_row`."
  @spec build_series_points([map()], map()) :: [map()]
  def build_series_points(rows, %{} = target_row) when is_list(rows) do
    target_series_key = optional_id_value(Map.get(target_row, "series_key"))

    matching_rows =
      if is_binary(target_series_key) and Enum.any?(rows, &row_has_series_key?/1) do
        Enum.filter(rows, fn
          %{} = row -> optional_id_value(Map.get(row, "series_key")) == target_series_key
          _ -> false
        end)
      else
        filter_series_rows_by_dimensions(rows, target_row)
      end

    matching_rows
    |> Enum.flat_map(fn row ->
      case parse_number(Map.get(row, "value")) do
        {:ok, num} ->
          ts = first_meaningful(row, @timestamp_keys)
          [%{timestamp: ts, value: num}]

        :error ->
          []
      end
    end)
    |> Enum.sort_by(&timestamp_sort_key(&1.timestamp))
    |> Enum.uniq_by(fn pt -> {pt.timestamp, pt.value} end)
  end

  def build_series_points(_rows, _target_row), do: []

  defp row_has_series_key?(%{} = row), do: is_binary(optional_id_value(Map.get(row, "series_key")))
  defp row_has_series_key?(_), do: false

  defp filter_series_rows_by_dimensions(rows, target_row) do
    target_meta = decoded_map(Map.get(target_row, "metadata"))
    target_tags = decoded_map(Map.get(target_row, "tags"))
    target_name = first_meaningful(target_row, ~w(metric_name series name))
    target_type = optional_id_value(Map.get(target_row, "metric_type"))
    target_device = first_meaningful_id(target_row, @device_id_keys)
    target_interface = extract_raw_interface(target_row, target_meta, target_tags)
    target_worker = extract_worker_label(target_row, target_meta, target_tags)
    target_if = extract_if_index(target_row)

    Enum.filter(rows, fn
      %{} = row ->
        row_meta = decoded_map(Map.get(row, "metadata"))
        row_tags = decoded_map(Map.get(row, "tags"))

        (is_nil(target_name) or first_meaningful(row, ~w(metric_name series name)) == target_name) and
          (is_nil(target_type) or optional_id_value(Map.get(row, "metric_type")) == target_type) and
          (is_nil(target_device) or first_meaningful_id(row, @device_id_keys) == target_device) and
          (is_nil(target_interface) or extract_raw_interface(row, row_meta, row_tags) == target_interface) and
          (is_nil(target_worker) or extract_worker_label(row, row_meta, row_tags) == target_worker) and
          (is_nil(target_if) or extract_if_index(row) == target_if)

      _ ->
        false
    end)
  end

  @doc "Builds up to `max_cards` (default 6) summary chart cards from returned metric rows."
  @spec build_metric_summary_cards([map()], keyword()) :: [map()]
  def build_metric_summary_cards(rows, opts \\ [])

  def build_metric_summary_cards(rows, opts) when is_list(rows) do
    max_cards = Keyword.get(opts, :max_cards, 6)
    id_prefix = Keyword.get(opts, :id_prefix, "srql-result")

    rows
    |> Enum.with_index()
    |> Enum.reduce({[], %{}}, fn {row, row_idx}, {order, groups} ->
      if is_map(row) and match?({:ok, _}, parse_number(Map.get(row, "value"))) do
        key = summary_group_key(row)

        case Map.get(groups, key) do
          nil ->
            entry = %{first_index: row_idx, target_row: row, rows: [row]}
            {order ++ [key], Map.put(groups, key, entry)}

          entry ->
            updated = %{entry | rows: [row | entry.rows]}
            {order, Map.put(groups, key, updated)}
        end
      else
        {order, groups}
      end
    end)
    |> then(fn {order, groups} ->
      order
      |> Enum.take(max_cards)
      |> Enum.with_index()
      |> Enum.flat_map(fn {key, card_idx} ->
        entry = Map.fetch!(groups, key)
        build_summary_card(entry.target_row, Enum.reverse(entry.rows), entry.first_index, card_idx, id_prefix)
      end)
    end)
  end

  def build_metric_summary_cards(_rows, _opts), do: []

  defp summary_group_key(row) do
    case optional_id_value(Map.get(row, "series_key")) do
      series_key when is_binary(series_key) ->
        {:series_key, series_key}

      nil ->
        meta = decoded_map(Map.get(row, "metadata"))
        tags = decoded_map(Map.get(row, "tags"))
        metric_name = to_string(first_meaningful(row, ~w(metric_name series name)) || "metric")
        device_id = first_meaningful_id(row, @device_id_keys)
        interface_label = extract_raw_interface(row, meta, tags)
        worker_label = extract_worker_label(row, meta, tags)
        {:tuple, metric_name, device_id, interface_label, worker_label}
    end
  end

  defp build_summary_card(target_row, group_rows, row_index, card_idx, id_prefix) do
    meta = decoded_map(Map.get(target_row, "metadata"))
    tags = decoded_map(Map.get(target_row, "tags"))
    metric_name = to_string(first_meaningful(target_row, ~w(metric_name series name)) || "Metric")
    metric_type = optional_id_value(Map.get(target_row, "metric_type"))
    unit = infer_unit(metric_name, target_row, meta, tags)
    points = build_series_points(group_rows, target_row)

    case points do
      [] ->
        []

      _ ->
        visual_type = suggest_visual_type(target_row, points)
        chart = build_chart(visual_type, target_row, points, unit)
        latest = List.last(points)
        formatted_latest = format_metric_value(latest.value, unit).text
        device_id = first_meaningful_id(target_row, @device_id_keys)
        collector? = collector_target?(device_id, tags, meta)
        interface_label = extract_interface_label(target_row, meta, tags)
        worker_label = extract_worker_label(target_row, meta, tags)

        target_label =
          cond do
            collector? -> collector_badge_label(device_id, metric_type)
            is_binary(device_id) -> device_id
            true -> first_meaningful_id(target_row, ~w(hostname target_device_ip source_ip))
          end

        [
          %{
            index: row_index,
            dom_id: "#{id_prefix}-summary-card-#{card_idx}",
            chart_id: "#{id_prefix}-summary-chart-#{card_idx}",
            metric_name: metric_name,
            metric_type: metric_type,
            visual_type: visual_type,
            formatted_latest: formatted_latest,
            sample_count: length(points),
            target_label: target_label,
            collector_target?: collector?,
            scope_chip: interface_label || worker_label,
            chart: chart
          }
        ]
    end
  end

  defp extract_if_index(row) do
    meta = decoded_map(Map.get(row, "metadata"))
    tags = decoded_map(Map.get(row, "tags"))

    case Map.get(row, "if_index") || Map.get(meta, "if_index") || Map.get(tags, "if_index") do
      nil -> nil
      "" -> nil
      val -> to_string(val)
    end
  end

  defp timestamp_sort_key(%DateTime{} = dt), do: {0, DateTime.to_unix(dt, :microsecond), ""}

  defp timestamp_sort_key(%NaiveDateTime{} = ndt),
    do: {0, ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond), ""}

  defp timestamp_sort_key(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> {0, DateTime.to_unix(dt, :microsecond), value}
      _ -> {1, 0, value}
    end
  end

  defp timestamp_sort_key(other), do: {2, 0, to_string(other || "")}

  @doc "Computes summary KPI stats (`latest`, `min`, `avg`, `max`, `count`) for series points."
  @spec build_stats([map()], String.t() | nil) :: map()
  def build_stats([], _unit), do: %{latest: "—", min: "—", avg: "—", max: "—", count: 0}

  def build_stats(points, unit) when is_list(points) do
    values = Enum.map(points, & &1.value)
    latest = List.last(values)
    min_val = Enum.min(values)
    max_val = Enum.max(values)
    avg_val = Enum.sum(values) / length(values)

    %{
      latest: format_metric_value(latest, unit).text,
      min: format_metric_value(min_val, unit).text,
      avg: format_metric_value(avg_val, unit).text,
      max: format_metric_value(max_val, unit).text,
      count: length(values)
    }
  end

  @doc "Builds the map shape expected by `<.dashboard_panel_chart>`."
  @spec build_chart(:gauge | :line | :area | :bar, map(), [map()], String.t() | nil) :: map()
  def build_chart(:gauge, row, points, unit) do
    metric_name = to_string(first_meaningful(row, ~w(metric_name series name)) || "Metric")

    latest =
      case List.last(points) do
        %{value: val} -> val
        _ -> nil
      end

    formatted = format_metric_value(latest, unit)
    {percent, range_text} = gauge_percent_and_range(latest, points, unit)
    tone = gauge_tone(percent, unit, metric_name)

    %{
      type: :gauge,
      label: humanize_key(metric_name),
      percent: percent,
      text: formatted.number_text,
      unit: formatted.unit_text,
      tone: tone,
      context: gauge_context(length(points)),
      numerator_text: "Latest: #{formatted.text}",
      denominator_text: range_text
    }
  end

  def build_chart(style, row, points, unit) when style in [:line, :area, :bar] do
    metric_name = to_string(first_meaningful(row, ~w(metric_name series name)) || "Metric")
    time_axis? = points != [] and Enum.all?(points, &iso_or_datetime?(&1.timestamp))

    chart_points =
      points
      |> Enum.with_index(1)
      |> Enum.map(fn {pt, idx} ->
        name =
          if is_nil(pt.timestamp) or pt.timestamp == "" do
            "Sample #{idx}"
          else
            pt.timestamp
          end

        %{
          name: name,
          value: pt.value,
          value_text: format_metric_value(pt.value, unit).text,
          severity: nil
        }
      end)

    %{
      type: :axis,
      style: to_string(style),
      name: metric_name,
      name_type: if(time_axis?, do: :datetime, else: :string),
      unit: unit,
      points: chart_points,
      thresholds: [],
      time_axis?: time_axis?,
      truncated?: false
    }
  end

  defp gauge_percent_and_range(nil, _points, _unit), do: {nil, "No samples"}

  defp gauge_percent_and_range(latest, points, "%") do
    clamped = latest |> max(0.0) |> min(100.0) |> Float.round(1)
    {clamped, range_label(points, "%", "Scale: 0–100%")}
  end

  defp gauge_percent_and_range(latest, points, "ratio") do
    scaled = if latest >= 0 and latest <= 1, do: latest * 100.0, else: latest
    clamped = scaled |> max(0.0) |> min(100.0) |> Float.round(1)
    {clamped, range_label(points, "ratio", "Scale: 0–100%")}
  end

  defp gauge_percent_and_range(latest, points, unit) do
    values = Enum.map(points, & &1.value)
    max_val = Enum.max([latest | values])
    min_val = Enum.min([latest | values])

    scale_max =
      cond do
        max_val <= 0 -> 100.0
        length(values) > 1 and max_val > min_val -> max_val * 1.15
        true -> max_val * 1.25
      end

    percent = (latest / scale_max * 100.0) |> max(0.0) |> min(100.0) |> Float.round(1)
    fallback_range = "Scale max: #{format_metric_value(scale_max, unit).text}"
    {percent, range_label(points, unit, fallback_range)}
  end

  defp range_label(points, unit, _single_fallback) when length(points) > 1 do
    values = Enum.map(points, & &1.value)
    min_text = format_metric_value(Enum.min(values), unit).text
    max_text = format_metric_value(Enum.max(values), unit).text
    "Range: #{min_text} – #{max_text}"
  end

  defp range_label(_points, _unit, single_fallback), do: single_fallback

  defp gauge_tone(nil, _unit, _name), do: "primary"

  defp gauge_tone(percent, unit, name) when unit in ["%", "ratio"] do
    down = String.downcase(name)

    if String.contains?(down, "availability") do
      cond do
        percent >= 99.0 -> "success"
        percent >= 95.0 -> "warning"
        true -> "error"
      end
    else
      cond do
        percent >= 90.0 -> "error"
        percent >= 75.0 -> "warning"
        true -> "success"
      end
    end
  end

  defp gauge_tone(_percent, _unit, _name), do: "info"

  defp gauge_context(0), do: "No chartable samples"
  defp gauge_context(1), do: "Single-sample snapshot"
  defp gauge_context(count), do: "Latest of #{count} samples"

  @doc "Builds a scoped SRQL query string to fetch full series history for a clicked metric row."
  @spec build_series_query(map(), map()) :: String.t() | nil
  def build_series_query(srql, %{} = row) do
    parent_entity = entity(srql)

    target_entity =
      if parent_entity in @metric_entities and parent_entity not in ~w(rum slo_evaluations capacity_forecasts) do
        parent_entity
      else
        "timeseries_metrics"
      end

    allowed = allowed_filter_fields(target_entity)
    meta = decoded_map(Map.get(row, "metadata"))
    tags = decoded_map(Map.get(row, "tags"))
    metric_name = first_meaningful(row, ~w(metric_name))
    metric_type = optional_id_value(Map.get(row, "metric_type"))
    device_id = first_meaningful_id(row, @device_id_keys)
    if_index = extract_if_index(row)
    tag_interface = optional_id_value(Map.get(tags, "interface"))
    tag_worker = optional_id_value(Map.get(tags, "worker"))
    interface_name = extract_interface_label(row, meta, tags)

    time_token = extract_time_token(Map.get(srql, :query) || Map.get(srql, "query")) || "time:last_1h"

    tokens =
      ["in:#{target_entity}"]
      |> maybe_add_filter("metric_name", metric_name, allowed)
      |> maybe_add_filter("metric_type", metric_type, allowed)
      |> maybe_add_device_filter(device_id, allowed)
      |> maybe_add_filter("if_index", if_index, allowed)
      |> maybe_add_interface_filter(if_index, tag_interface, interface_name, allowed)
      |> maybe_add_raw_filter("tags.worker", tag_worker)
      |> Kernel.++([time_token, "sort:timestamp:asc", "limit:200"])

    if length(tokens) > 4 do
      Enum.join(tokens, " ")
    end
  end

  def build_series_query(_srql, _row), do: nil

  defp maybe_add_device_filter(tokens, device_id, allowed) do
    if "device_id" in allowed do
      maybe_add_filter(tokens, "device_id", device_id, allowed)
    else
      maybe_add_filter(tokens, "uid", device_id, allowed)
    end
  end

  defp maybe_add_raw_filter(tokens, _field, nil), do: tokens
  defp maybe_add_raw_filter(tokens, _field, ""), do: tokens

  defp maybe_add_raw_filter(tokens, field, value) do
    tokens ++ [~s(#{field}:"#{escape_srql_value(value)}")]
  end

  defp allowed_filter_fields(entity) do
    config = Catalog.entity(entity)
    Map.get(config, :filter_fields, []) || []
  rescue
    _ -> []
  end

  defp maybe_add_filter(tokens, _field, nil, _allowed), do: tokens
  defp maybe_add_filter(tokens, _field, "", _allowed), do: tokens

  defp maybe_add_filter(tokens, field, value, allowed) do
    if field in allowed do
      tokens ++ [~s(#{field}:"#{escape_srql_value(value)}")]
    else
      tokens
    end
  end

  defp maybe_add_interface_filter(tokens, nil, tag_interface, _interface_name, _allowed) when is_binary(tag_interface) do
    maybe_add_raw_filter(tokens, "tags.interface", tag_interface)
  end

  defp maybe_add_interface_filter(tokens, nil, _tag_interface, interface_name, allowed) when is_binary(interface_name) do
    if String.starts_with?(interface_name, "ifIndex ") do
      tokens
    else
      maybe_add_filter(tokens, "interface", interface_name, allowed)
    end
  end

  defp maybe_add_interface_filter(tokens, _if_index, _tag_interface, _interface_name, _allowed), do: tokens

  defp extract_time_token(query) when is_binary(query) do
    case Regex.run(~r/(?:^|\s)(time:\S+)/, query) do
      [_, token] -> token
      _ -> nil
    end
  end

  defp extract_time_token(_), do: nil

  defp escape_srql_value(value) do
    value
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  @doc "Builds clean, humanized detail sections with zero raw JSON strings."
  @spec build_detail_sections(map(), map()) :: [%{title: String.t(), fields: [map()]}]
  def build_detail_sections(srql, %{} = row) do
    if metric_row?(srql, row) do
      build_metric_detail_sections(row)
    else
      build_generic_detail_sections(row)
    end
  end

  def build_detail_sections(_srql, _row), do: []

  defp build_metric_detail_sections(row) do
    meta = decoded_map(Map.get(row, "metadata"))
    tags = decoded_map(Map.get(row, "tags"))
    metric_name = first_meaningful(row, ~w(metric_name series name))
    metric_type = optional_id_value(Map.get(row, "metric_type"))
    kind = format_kind(Map.get(meta, "kind") || Map.get(row, "kind"))
    temporality = first_meaningful(row, ~w(temporality)) || first_meaningful(meta, ~w(temporality))
    counter_width = Map.get(row, "counter_width") || Map.get(meta, "counter_width")
    is_delta = Map.get(row, "is_delta")
    is_delta = if is_nil(is_delta), do: Map.get(meta, "is_delta"), else: is_delta
    schema = first_meaningful(meta, ~w(schema)) || first_meaningful(row, ~w(schema))
    unit = infer_unit(to_string(metric_name || ""), row, meta, tags)
    timestamp = first_meaningful(row, @timestamp_keys)

    overview_fields =
      []
      |> maybe_add_field("Metric Name", metric_name, :text)
      |> maybe_add_field("Metric Type", metric_type, :badge)
      |> maybe_add_field("Kind", kind, :badge)
      |> maybe_add_field("Unit", unit, :text)
      |> maybe_add_field("Temporality", temporality && String.capitalize(to_string(temporality)), :text)
      |> maybe_add_field("Counter Width", format_counter_width(counter_width), :text)
      |> maybe_add_field("Delta", if(is_boolean(is_delta), do: is_delta), :boolean)
      |> maybe_add_field("Schema", schema, :text)
      |> maybe_add_field("Timestamp", timestamp, :time)

    device_id = first_meaningful_id(row, @device_id_keys)
    collector? = collector_target?(device_id, tags, meta)
    collector_site = extract_collector_site(device_id)
    worker_label = extract_worker_label(row, meta, tags)
    producer_id = optional_id_value(Map.get(tags, "producer_id") || Map.get(meta, "producer_id"))
    target_ip = optional_id_value(Map.get(row, "target_device_ip"))
    hostname = optional_id_value(Map.get(row, "hostname"))
    interface_label = extract_interface_label(row, meta, tags)
    agent_id = optional_id_value(Map.get(row, "agent_id"))
    gateway_id = optional_id_value(Map.get(row, "gateway_id"))

    base_device_fields =
      cond do
        canonical_device_uid?(device_id) ->
          maybe_add_field([], "Device", device_id, :device_link)

        collector? ->
          []
          |> maybe_add_field("Producer", collector_badge_label(device_id, metric_type), :badge)
          |> maybe_add_field("Collector ID", producer_id || device_id, :text)
          |> maybe_add_field("Site", collector_site, :text)

        true ->
          maybe_add_field([], "Device", device_id, :text)
      end

    device_fields =
      base_device_fields
      |> maybe_add_field("Worker", worker_label, :text)
      |> maybe_add_field("Hostname", hostname, :text)
      |> maybe_add_field("Target IP", target_ip, :text)
      |> maybe_add_field("Interface", interface_label, :text)
      |> maybe_add_field("Agent ID", agent_id, :text)
      |> maybe_add_field("Gateway ID", gateway_id, :text)

    tag_fields = structured_map_to_fields(tags)

    meta_fields =
      meta
      |> Map.drop(@metric_overview_skip_meta)
      |> structured_map_to_fields()

    extra_fields =
      row
      |> Map.drop(@metric_reserved_row_keys)
      |> structured_map_to_fields()

    Enum.reject(
      [
        %{title: "Overview", fields: overview_fields},
        %{title: "Device & Target", fields: device_fields},
        %{title: "Tags", fields: tag_fields},
        %{title: "Metadata", fields: meta_fields},
        %{title: "Additional Fields", fields: extra_fields}
      ],
      &(&1.fields == [])
    )
  end

  defp build_generic_detail_sections(row) do
    decoded_entries =
      row
      |> Enum.map(fn {k, v} -> {to_string(k), decode_structured(v)} end)
      |> Enum.filter(fn {k, v} -> meaningful_value?(k, v) end)

    {structured, scalars} =
      Enum.split_with(decoded_entries, fn {_k, v} ->
        (is_map(v) and not is_struct(v)) or is_list(v)
      end)

    {identity, attributes} =
      Enum.split_with(scalars, fn {k, _v} ->
        String.downcase(k) in @generic_priority_keys
      end)

    identity_fields = Enum.map(identity, fn {k, v} -> scalar_field(k, v) end)
    attribute_fields = Enum.map(attributes, fn {k, v} -> scalar_field(k, v) end)

    structured_fields =
      Enum.flat_map(structured, fn {k, v} ->
        flatten_to_fields(v, humanize_key(k))
      end)

    Enum.reject(
      [
        %{title: "Overview", fields: identity_fields},
        %{title: "Attributes", fields: attribute_fields},
        %{title: "Details", fields: structured_fields}
      ],
      &(&1.fields == [])
    )
  end

  defp scalar_field(key, value) do
    label = humanize_key(key)
    down = String.downcase(key)

    cond do
      is_boolean(value) ->
        %{label: label, value: value, kind: :boolean}

      timestamp_column?(down) and iso_or_datetime?(value) ->
        %{label: label, value: value, kind: :time}

      down in @device_id_keys and is_binary(value) ->
        trimmed = String.trim(value)

        if canonical_device_uid?(trimmed) do
          %{label: label, value: trimmed, kind: :device_link}
        else
          %{label: label, value: trimmed, kind: :text}
        end

      down in ~w(severity severity_text level service_status status health ceph_health pathsense_band from_state to_state first_blame_tier) and
          is_binary(value) ->
        %{label: label, value: String.trim(value), kind: :badge}

      is_number(value) and byte_column?(down) ->
        %{label: label, value: format_metric_value(value, "B").text, kind: :text}

      is_number(value) and percent_column?(down) ->
        %{label: label, value: format_metric_value(value, "%").text, kind: :text}

      is_number(value) ->
        %{label: label, value: format_number(value), kind: :text}

      true ->
        %{label: label, value: to_string(value), kind: :text}
    end
  end

  defp structured_map_to_fields(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.flat_map(fn {k, v} -> flatten_to_fields(v, humanize_key(k)) end)
  end

  defp structured_map_to_fields(_), do: []

  defp flatten_to_fields(value, label) when is_map(value) and not is_struct(value) do
    value
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.flat_map(fn {k, v} -> flatten_to_fields(v, "#{label} · #{humanize_key(k)}") end)
  end

  defp flatten_to_fields([], _label), do: []

  defp flatten_to_fields(value, label) when is_list(value) do
    if Enum.all?(value, &(is_binary(&1) or is_number(&1) or is_boolean(&1))) do
      items = value |> Enum.map(&format_scalar/1) |> Enum.reject(&(&1 == ""))
      if items == [], do: [], else: [%{label: label, value: items, kind: :badges}]
    else
      value
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {item, idx} -> flatten_to_fields(item, "#{label} ##{idx}") end)
    end
  end

  defp flatten_to_fields(value, label) when is_boolean(value) do
    [%{label: label, value: value, kind: :boolean}]
  end

  defp flatten_to_fields(value, label) do
    if meaningful_value?(label, value) do
      cond do
        iso_or_datetime?(value) and timestamp_label?(label) ->
          [%{label: label, value: value, kind: :time}]

        is_number(value) ->
          [%{label: label, value: format_number(value), kind: :text}]

        true ->
          [%{label: label, value: to_string(value), kind: :text}]
      end
    else
      []
    end
  end

  defp flatten_scalar_entries(value, prefix \\ nil)

  defp flatten_scalar_entries(value, prefix) when is_map(value) and not is_struct(value) do
    value
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.flat_map(fn {k, v} ->
      label = if prefix, do: "#{prefix} · #{humanize_key(k)}", else: humanize_key(k)
      flatten_scalar_entries(v, label)
    end)
  end

  defp flatten_scalar_entries(value, prefix) when is_list(value) and is_binary(prefix) do
    items =
      value
      |> Enum.flat_map(fn
        item when is_binary(item) or is_number(item) or is_boolean(item) -> [format_scalar(item)]
        _ -> []
      end)
      |> Enum.reject(&(&1 == ""))

    if items == [], do: [], else: [{prefix, Enum.join(items, ", ")}]
  end

  defp flatten_scalar_entries(value, prefix) when is_binary(prefix) do
    if meaningful_value?(prefix, value) do
      [{prefix, format_scalar(value)}]
    else
      []
    end
  end

  defp flatten_scalar_entries(_, _), do: []

  defp maybe_add_field(fields, _label, nil, _kind), do: fields
  defp maybe_add_field(fields, _label, "", _kind), do: fields
  defp maybe_add_field(fields, label, value, kind), do: fields ++ [%{label: label, value: value, kind: kind}]

  defp format_counter_width(val) when is_integer(val) and val > 0, do: "#{val}-bit"
  defp format_counter_width(val) when is_binary(val) and val != "", do: "#{String.trim(val)}-bit"
  defp format_counter_width(_), do: nil

  defp format_kind(nil), do: nil
  defp format_kind(""), do: nil

  defp format_kind(value) do
    trimmed = value |> to_string() |> String.trim()

    if trimmed == "" or String.downcase(trimmed) == "unknown" do
      nil
    else
      trimmed |> String.replace("_", " ") |> String.capitalize()
    end
  end

  defp decoded_map(value) do
    case decode_structured(value) do
      %{} = map when not is_struct(map) -> map
      _ -> %{}
    end
  end

  defp canonical_device_uid?(value) when is_binary(value), do: String.starts_with?(String.trim(value), "sr:")
  defp canonical_device_uid?(_), do: false

  defp collector_target?(device_id, tags, meta) do
    (is_binary(device_id) and String.starts_with?(device_id, "gnmi-collector:")) or
      optional_id_value(Map.get(tags, "producer_kind")) == "collector" or
      optional_id_value(Map.get(meta, "producer_kind")) == "collector"
  end

  defp collector_badge_label(device_id, metric_type) do
    if (is_binary(device_id) and String.starts_with?(device_id, "gnmi-collector:")) or metric_type == "gnmi" do
      "gNMI Collector"
    else
      "Collector"
    end
  end

  defp extract_collector_site("gnmi-collector:" <> rest) do
    case String.split(rest, ":", parts: 2) do
      [site, _collector_id] -> optional_id_value(site)
      _ -> nil
    end
  end

  defp extract_collector_site(_), do: nil

  defp extract_worker_label(row, meta, tags) do
    first_meaningful_id(tags, ~w(worker)) ||
      first_meaningful_id(meta, ~w(worker)) ||
      first_meaningful_id(row, ~w(worker))
  end

  defp extract_raw_interface(row, meta, tags) do
    first_meaningful_id(row, @interface_keys) ||
      first_meaningful_id(tags, @interface_keys) ||
      first_meaningful_id(meta, @interface_keys)
  end

  defp extract_interface_label(row, meta, tags) do
    name = extract_raw_interface(row, meta, tags)

    if is_binary(name) do
      name
    else
      case Map.get(row, "if_index") || Map.get(meta, "if_index") || Map.get(tags, "if_index") do
        idx when is_integer(idx) ->
          "ifIndex #{idx}"

        idx when is_binary(idx) ->
          trimmed = String.trim(idx)
          if trimmed == "", do: nil, else: "ifIndex #{trimmed}"

        _ ->
          nil
      end
    end
  end

  defp first_meaningful(map, keys) when is_map(map) do
    Enum.find_value(keys, fn key ->
      val = Map.get(map, key)
      if meaningful_value?(key, val), do: val
    end)
  end

  defp first_meaningful_id(map, keys) when is_map(map) do
    Enum.find_value(keys, fn key -> optional_id_value(Map.get(map, key)) end)
  end

  defp optional_id_value(nil), do: nil

  defp optional_id_value(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "" or String.downcase(trimmed) == "unknown", do: nil, else: trimmed
  end

  defp optional_id_value(value), do: to_string(value)

  defp present_value?(nil), do: false
  defp present_value?(""), do: false
  defp present_value?(val) when is_binary(val), do: String.trim(val) != ""
  defp present_value?(_), do: true

  defp timestamp_column?(col_key) do
    String.ends_with?(col_key, "_at") or String.ends_with?(col_key, "_time") or
      String.ends_with?(col_key, "_timestamp") or col_key in @timestamp_keys
  end

  defp timestamp_label?(label) do
    down = String.downcase(label)
    String.contains?(down, "time") or String.ends_with?(down, " at") or String.contains?(down, "seen")
  end

  defp iso_or_datetime?(%DateTime{}), do: true
  defp iso_or_datetime?(%NaiveDateTime{}), do: true

  defp iso_or_datetime?(value) when is_binary(value) do
    match?({:ok, _, _}, DateTime.from_iso8601(String.trim(value)))
  end

  defp iso_or_datetime?(_), do: false

  defp parse_number(value) when is_number(value), do: {:ok, value}

  defp parse_number(value) when is_binary(value) do
    trimmed = String.trim(value)

    case Float.parse(trimmed) do
      {num, ""} ->
        if trunc(num) == num and not String.contains?(trimmed, [".", "e", "E"]) do
          {:ok, trunc(num)}
        else
          {:ok, num}
        end

      _ ->
        :error
    end
  end

  defp parse_number(_), do: :error

  defp format_scalar(true), do: "Yes"
  defp format_scalar(false), do: "No"
  defp format_scalar(value) when is_number(value), do: format_number(value)
  defp format_scalar(value), do: to_string(value)

  defp format_number(value) when is_integer(value), do: delimit_integer(value)

  defp format_number(value) when is_float(value) and abs(value) >= 1.0e15 do
    :erlang.float_to_binary(value, [:short])
  end

  defp format_number(value) when is_float(value) do
    decimals =
      cond do
        abs(value) >= 100 -> 2
        abs(value) >= 1 -> 3
        true -> 4
      end

    format_decimal(value, decimals)
  end

  defp format_decimal(value, decimals) when is_float(value) do
    value
    |> :erlang.float_to_binary(decimals: decimals)
    |> String.trim_trailing("0")
    |> String.trim_trailing(".")
    |> delimit_decimal()
  end

  defp delimit_decimal("-" <> rest), do: "-" <> delimit_decimal(rest)

  defp delimit_decimal(str) do
    case String.split(str, ".", parts: 2) do
      [int_part, frac_part] -> delimit_integer_string(int_part) <> "." <> frac_part
      [int_part] -> delimit_integer_string(int_part)
    end
  end

  defp delimit_integer(value) when value < 0, do: "-" <> delimit_integer(abs(value))
  defp delimit_integer(value), do: value |> Integer.to_string() |> delimit_integer_string()

  defp delimit_integer_string(str) do
    str
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp truncate_text(text, max_len) do
    if String.length(text) > max_len do
      String.slice(text, 0, max_len - 1) <> "…"
    else
      text
    end
  end

  defp pathsense_band_variant(value) do
    case value |> String.trim() |> String.downcase() do
      "unusual" -> "warning"
      "typical" -> "info"
      "reference" -> "success"
      "uncalibrated" -> "outline"
      _ -> "ghost"
    end
  end

  defp status_variant(value) do
    case value |> String.trim() |> String.downcase() do
      v when v in ~w(critical fatal error failed down offline unavailable health_err bgp_hijack bgp_route_leak) ->
        "error"

      v when v in ~w(warn warning high degraded pending health_warn stopped paused active_outage pmtud_blackhole) ->
        "warning"

      v when v in ~w(ok healthy up online available success low resolved passed running health_ok) ->
        "success"

      v when v in ~w(info medium active) ->
        "info"

      _ ->
        "ghost"
    end
  end
end
