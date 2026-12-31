defmodule ServiceRadarWebNG.Devices.OpticalAndHardware do
  @moduledoc """
  Shared domain service for Optical Transceiver DOM health triage, hardware
  environmental sensors, chassis/FRU entities, TCAM/forwarding resources,
  bounded optical/CPU/memory history, and backend-aware 365-day device
  availability heatmaps.

  Used by both the authenticated HTTP/JSON API controllers and LiveView pages
  so authorization (`devices.view`), filtering, margin summaries, and backend
  routing stay identical across surfaces.
  """

  import Ecto.Query, only: [from: 2]

  alias Ash.Page.Keyset
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Inventory.AvailabilityHeatmap
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSensor
  alias ServiceRadar.Inventory.EndpointVulnerabilityAssessment
  alias ServiceRadar.Inventory.HardwareEntity
  alias ServiceRadar.Inventory.HardwareResource
  alias ServiceRadar.Inventory.OpticalHealth
  alias ServiceRadar.Inventory.Transceiver
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Repo

  require Ash.Query

  @default_triage_limit 200
  @max_triage_limit 500
  @availability_page_size 1_000
  @max_availability_pages 100
  @epoch_start ~U[1970-01-01 00:00:00Z]
  @severity_rank %{"critical" => 4, "high" => 3, "medium" => 2, "low" => 1}

  @doc "Authorizes `devices.view` on `scope`."
  @spec authorize_view(term()) :: {:ok, term()} | {:error, :forbidden}
  def authorize_view(scope) do
    held = permission_set(scope)

    if CoreRBAC.Catalog.holds?(held, "devices.view") do
      {:ok, scope}
    else
      {:error, :forbidden}
    end
  end

  @doc "Lists fleet optical transceivers with DB-pushed triage filters, bounded results, 24h sparklines, and DB summary counts."
  @spec list_transceivers(term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_transceivers(scope, params \\ %{}, opts \\ []) do
    triage_args = build_triage_args(params)
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    include_sparklines? = Keyword.get(opts, :include_sparklines, true)

    with {:ok, scope} <- authorize_view(scope),
         {:ok, summary} <- query_fleet_summary(),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:triage, triage_args, scope: scope)
           |> read_list(scope) do
      sparklines =
        if include_sparklines? and rows != [] do
          load_rx_sparklines_24h(srql_module, scope, rows)
        else
          %{}
        end

      items =
        Enum.map(rows, fn row ->
          points = Map.get(sparklines, {row.device_uid, row.if_name}, [])
          serialize_transceiver(row, points)
        end)

      grouped = %{
        alert: Enum.filter(items, &(&1.health == "alert")),
        warning: Enum.filter(items, &(&1.health == "warning")),
        no_readings: Enum.filter(items, &(&1.health == "no_readings")),
        ok: Enum.filter(items, &(&1.health == "ok"))
      }

      {:ok,
       %{
         summary: summary,
         items: items,
         grouped: grouped
       }}
    end
  end

  @doc "Fetches one optical transceiver by ID along with its bounded multi-month attenuation history."
  @spec get_transceiver(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_transceiver(scope, id, opts \\ []) when is_binary(id) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    history_days = opts |> Keyword.get(:history_days, 90) |> parse_days(90)

    with {:ok, scope} <- authorize_view(scope),
         {:ok, %Transceiver{} = row} <- Ash.get(Transceiver, id, scope: scope) do
      history =
        case transceiver_history(scope, row.device_uid, row.if_name,
               days: history_days,
               srql_module: srql_module
             ) do
          {:ok, data} -> data
          {:error, _} -> %{days: history_days, points: [], series: []}
        end

      {:ok,
       row
       |> serialize_transceiver([])
       |> Map.put(:history, history)}
    end
  end

  @doc "Returns optical transceivers, health summary, and bounded 24h/multi-month history for one device."
  @spec device_optical_health(term(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def device_optical_health(scope, device_uid, params \\ %{}, opts \\ [])
      when is_binary(device_uid) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    history_days = (params["history_days"] || params[:history_days] || 90) |> parse_days(90)
    include_history? = parse_bool_param(params["include_history"], true)

    with {:ok, scope} <- authorize_view(scope),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> read_list(scope) do
      filtered = filter_device_transceivers(rows, params)

      sparklines =
        if include_history? and filtered != [] do
          load_rx_sparklines_24h(srql_module, scope, filtered)
        else
          %{}
        end

      history_by_if =
        if include_history? and filtered != [] do
          load_device_rx_history(srql_module, scope, device_uid, history_days)
        else
          %{}
        end

      items =
        Enum.map(filtered, fn row ->
          pts_24h = Map.get(sparklines, {row.device_uid, row.if_name}, [])
          hist = Map.get(history_by_if, row.if_name, [])

          row
          |> serialize_transceiver(pts_24h)
          |> Map.put(:rx_history, hist)
          |> Map.put(:rx_history_points, Enum.map(hist, & &1.value))
        end)

      {:ok,
       %{
         device_uid: device_uid,
         history_days: history_days,
         summary: summarize_transceivers(rows),
         items: items
       }}
    end
  end

  @doc "Returns current transceivers indexed by `if_name` and `if_index` for attaching onto interface rows."
  @spec transceivers_by_interface(term(), String.t()) :: %{
          by_name: %{optional(String.t()) => map()},
          by_index: %{optional(integer()) => map()}
        }
  def transceivers_by_interface(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> read_list(scope) do
      serialized = Enum.map(rows, &serialize_transceiver_string_keys/1)

      by_name =
        Map.new(serialized, fn t -> {t["if_name"], t} end)

      by_index =
        serialized
        |> Enum.filter(&is_integer(&1["if_index"]))
        |> Map.new(fn t -> {t["if_index"], t} end)

      %{by_name: by_name, by_index: by_index}
    else
      _ -> %{by_name: %{}, by_index: %{}}
    end
  end

  def transceivers_by_interface(_scope, _device_uid), do: %{by_name: %{}, by_index: %{}}

  @doc "Returns bounded multi-month optical RX attenuation trend history from the active telemetry reader."
  @spec transceiver_history(term(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def transceiver_history(scope, device_uid, if_name, opts \\ [])
      when is_binary(device_uid) and is_binary(if_name) do
    with {:ok, scope} <- authorize_view(scope) do
      days = opts |> Keyword.get(:days, 90) |> parse_days(90)
      srql_module = Keyword.get(opts, :srql_module, default_srql_module())
      as_of = Keyword.get_lazy(opts, :as_of, &DateTime.utc_now/0)
      start_dt = DateTime.shift(as_of, second: -(days * 86_400))

      with {:ok, series} <-
             fetch_optical_series(
               srql_module,
               scope,
               device_uid,
               if_name,
               start_dt,
               as_of,
               "1d",
               min(days + 2, 366)
             ) do
        {:ok,
         %{
           device_uid: device_uid,
           if_name: if_name,
           days: days,
           series: series,
           points: Enum.map(series, & &1.value)
         }}
      end
    end
  end

  @doc "Returns hardware sensors for one device."
  @spec device_sensors(term(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def device_sensors(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope),
         {:ok, rows} <-
           DeviceSensor
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> read_list(scope) do
      {:ok, Enum.map(rows, &serialize_sensor/1)}
    end
  end

  @doc "Returns ENTITY-MIB chassis/module/FRU inventory for one device."
  @spec device_hardware_entities(term(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def device_hardware_entities(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope),
         {:ok, rows} <-
           HardwareEntity
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> read_list(scope) do
      {:ok, Enum.map(rows, &serialize_entity/1)}
    end
  end

  @doc "Returns TCAM/forwarding/QoS hardware resources for one device."
  @spec device_hardware_resources(term(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def device_hardware_resources(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope),
         {:ok, rows} <-
           HardwareResource
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> read_list(scope) do
      {:ok, Enum.map(rows, &serialize_resource/1)}
    end
  end

  @doc "Returns combined hardware health overview (sensors, entities, resources, uptime, deduplicated CVEs/EPSS, alerts, CPU & memory trends)."
  @spec device_hardware_health(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def device_hardware_health(scope, device_uid, opts \\ []) when is_binary(device_uid) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())

    with {:ok, scope} <- authorize_view(scope),
         {:ok, sensors} <- device_sensors(scope, device_uid),
         {:ok, entities} <- device_hardware_entities(scope, device_uid),
         {:ok, resources} <- device_hardware_resources(scope, device_uid) do
      {uptime_seconds, last_reboot_at} = load_device_uptime(scope, device_uid)

      {cve_summary, cve_summary_available} =
        case load_cve_summary(scope, device_uid) do
          {:ok, summary} -> {summary, true}
          {:error, _} -> {nil, false}
        end

      {open_alerts_count, open_alerts_available} =
        case count_open_alerts(scope, device_uid) do
          {:ok, count} -> {count, true}
          {:error, _} -> {nil, false}
        end

      cpu_trends = load_cpu_trends(srql_module, scope, device_uid, resources)
      memory_breakdown = load_memory_breakdown(srql_module, scope, device_uid, resources)

      {:ok,
       %{
         device_uid: device_uid,
         uptime_seconds: uptime_seconds,
         last_reboot_at: format_dt(last_reboot_at),
         cve_summary: cve_summary,
         cve_summary_available: cve_summary_available,
         open_alerts_count: open_alerts_count,
         open_alerts_available: open_alerts_available,
         cpu_trends: cpu_trends,
         memory_breakdown: memory_breakdown,
         sensors: sensors,
         sensor_summary: summarize_statuses(sensors),
         entities: entities,
         resources: resources
       }}
    end
  end

  @doc """
  Returns the 365-day UTC availability heatmap reconstructed through the active
  availability-history reader (StarRocks when enabled, CNPG otherwise) via SRQL
  `in:device_availability_history`, including the latest transition preceding
  the window and full in-window pagination. Propagates reader failures.
  """
  @spec device_availability_heatmap(term(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def device_availability_heatmap(scope, device_uid, opts \\ []) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope) do
      days = opts |> Keyword.get(:days, 365) |> parse_days(365)
      as_of = Keyword.get_lazy(opts, :as_of, &DateTime.utc_now/0)
      srql_module = Keyword.get(opts, :srql_module, default_srql_module())
      end_date = DateTime.to_date(as_of)
      start_date = Date.add(end_date, -(days - 1))
      window_start = DateTime.new!(start_date, ~T[00:00:00], "Etc/UTC")

      with {:ok, transitions} <-
             fetch_availability_transitions(srql_module, scope, device_uid, window_start, as_of) do
        heatmap =
          AvailabilityHeatmap.build(transitions,
            days: days,
            as_of: as_of,
            device_uid: device_uid
          )

        {:ok, heatmap}
      end
    end
  end

  @doc "Pure filter helper for transceiver triage lists using canonical parameters only."
  @spec filter_transceivers([map()], map()) :: [map()]
  def filter_transceivers(rows, params) when is_list(rows) and is_map(params) do
    health = blank_to_nil(params["health"] || params[:health])
    device_uid = blank_to_nil(params["device_uid"] || params[:device_uid])
    vendor = blank_to_nil(params["vendor"] || params[:vendor])
    part = blank_to_nil(params["part_number"] || params[:part_number])
    serial = blank_to_nil(params["serial_number"] || params[:serial_number])
    form_factor = blank_to_nil(params["form_factor"] || params[:form_factor])
    margin_flag = blank_to_nil(params["margin_flag"] || params[:margin_flag])

    Enum.filter(rows, fn row ->
      matches_exact?(field(row, :health), health) and
        matches_contains?(field(row, :device_uid), device_uid) and
        matches_contains?(field(row, :vendor), vendor) and
        matches_contains?(field(row, :part_number), part) and
        matches_contains?(field(row, :serial_number), serial) and
        matches_contains?(field(row, :form_factor), form_factor) and
        matches_margin_flag?(row, margin_flag)
    end)
  end

  @doc "Pure summary chip counts for transceiver lists."
  @spec summarize_transceivers([map()]) :: map()
  def summarize_transceivers(rows) when is_list(rows) do
    %{
      total: length(rows),
      alert: Enum.count(rows, &(field(&1, :health) == "alert")),
      warning: Enum.count(rows, &(field(&1, :health) == "warning")),
      no_readings: Enum.count(rows, &(field(&1, :health) == "no_readings")),
      ok: Enum.count(rows, &(field(&1, :health) == "ok")),
      rx_low_margin: Enum.count(rows, &(field(&1, :rx_low_margin) == true)),
      rx_high_margin: Enum.count(rows, &(field(&1, :rx_high_margin) == true)),
      tx_low_margin: Enum.count(rows, &(field(&1, :tx_low_margin) == true)),
      tx_high_margin: Enum.count(rows, &(field(&1, :tx_high_margin) == true))
    }
  end

  @doc "Pure deduplicated CVE summary helper (deduplicates by `cve_id` and computes max EPSS)."
  @spec summarize_cve_assessments([map()]) :: map()
  def summarize_cve_assessments(assessments) when is_list(assessments) do
    deduped =
      assessments
      |> Enum.reduce(%{}, fn row, acc ->
        key = normalize_cve_key(row)
        sev = row |> field(:severity) |> to_string() |> String.downcase()
        kev? = field(row, :kev) == true
        epss = extract_epss_score(row)

        entry = %{severity: sev, kev: kev?, epss_score: epss}

        Map.update(acc, key, entry, fn prev ->
          %{
            severity: stronger_severity(prev.severity, entry.severity),
            kev: prev.kev or entry.kev,
            epss_score: max_number(prev.epss_score, entry.epss_score)
          }
        end)
      end)
      |> Map.values()

    epss_scores =
      deduped
      |> Enum.map(& &1.epss_score)
      |> Enum.filter(&is_number/1)

    max_epss =
      case epss_scores do
        [] -> nil
        scores -> scores |> Enum.max() |> Float.round(4)
      end

    %{
      total: length(deduped),
      critical: Enum.count(deduped, &(&1.severity == "critical")),
      high: Enum.count(deduped, &(&1.severity == "high")),
      medium: Enum.count(deduped, &(&1.severity == "medium")),
      low: Enum.count(deduped, &(&1.severity == "low")),
      kev: Enum.count(deduped, &(&1.kev == true)),
      max_epss_score: max_epss,
      high_epss: Enum.count(epss_scores, &(&1 >= 0.5))
    }
  end

  # ---------------------------------------------------------------------------
  # DB queries & telemetry history loaders
  # ---------------------------------------------------------------------------

  defp query_fleet_summary do
    query =
      from(t in Transceiver,
        select: %{
          total: count(t.id),
          alert: filter(count(t.id), t.health == "alert"),
          warning: filter(count(t.id), t.health == "warning"),
          no_readings: filter(count(t.id), t.health == "no_readings"),
          ok: filter(count(t.id), t.health == "ok"),
          rx_low_margin: filter(count(t.id), t.rx_low_margin == true),
          rx_high_margin: filter(count(t.id), t.rx_high_margin == true),
          tx_low_margin: filter(count(t.id), t.tx_low_margin == true),
          tx_high_margin: filter(count(t.id), t.tx_high_margin == true)
        }
      )

    case Repo.one(query) do
      %{} = counts -> {:ok, counts}
      nil -> {:ok, empty_summary()}
    end
  rescue
    error -> {:error, error}
  end

  defp empty_summary do
    %{
      total: 0,
      alert: 0,
      warning: 0,
      no_readings: 0,
      ok: 0,
      rx_low_margin: 0,
      rx_high_margin: 0,
      tx_low_margin: 0,
      tx_high_margin: 0
    }
  end

  defp build_triage_args(params) when is_map(params) do
    %{
      health: blank_to_nil(params["health"] || params[:health]),
      device_uid: blank_to_nil(params["device_uid"] || params[:device_uid]),
      vendor: blank_to_nil(params["vendor"] || params[:vendor]),
      part_number: blank_to_nil(params["part_number"] || params[:part_number]),
      serial_number: blank_to_nil(params["serial_number"] || params[:serial_number]),
      form_factor: blank_to_nil(params["form_factor"] || params[:form_factor]),
      margin_flag: blank_to_nil(params["margin_flag"] || params[:margin_flag]),
      limit: parse_limit(params["limit"] || params[:limit])
    }
  end

  defp build_triage_args(_), do: %{limit: @default_triage_limit}

  defp filter_device_transceivers(rows, params) when is_map(params) do
    if_name = blank_to_nil(params["if_name"] || params[:if_name])

    rows
    |> filter_transceivers(Map.drop(params, ["device_uid", :device_uid]))
    |> Enum.filter(&matches_contains?(field(&1, :if_name), if_name))
  end

  defp filter_device_transceivers(rows, _), do: rows

  defp load_rx_sparklines_24h(srql_module, scope, rows) do
    rows
    |> Enum.group_by(& &1.device_uid)
    |> Enum.reduce(%{}, fn {device_uid, dev_rows}, acc ->
      if_names = MapSet.new(dev_rows, & &1.if_name)
      by_if = query_device_optical_sparklines(srql_module, scope, device_uid, if_names)

      Enum.reduce(by_if, acc, fn {if_name, points}, inner ->
        Map.put(inner, {device_uid, if_name}, points)
      end)
    end)
  end

  defp query_device_optical_sparklines(srql_module, scope, device_uid, allowed_if_names) do
    escaped = escape_srql(device_uid)

    query =
      ~s(in:timeseries_metrics device_id:"#{escaped}" ) <>
        "metric_name:(transceiver.rx_power_dbm,gnmi.transceiver.rx_power) " <>
        "time:last_24h bucket:1h agg:avg sort:timestamp:asc limit:1000"

    case safe_srql_query(srql_module, query, scope) do
      {:ok, %{"results" => results}} when is_list(results) ->
        results
        |> group_optical_points_by_interface()
        |> Enum.filter(fn {if_name, _} -> MapSet.member?(allowed_if_names, if_name) end)
        |> Map.new(fn {if_name, series} -> {if_name, Enum.map(series, & &1.value)} end)

      _ ->
        %{}
    end
  end

  defp load_device_rx_history(srql_module, scope, device_uid, days) do
    as_of = DateTime.utc_now()
    start_dt = DateTime.shift(as_of, second: -(days * 86_400))
    escaped = escape_srql(device_uid)

    query =
      ~s(in:timeseries_metrics device_id:"#{escaped}" ) <>
        "metric_name:(transceiver.rx_power_dbm,gnmi.transceiver.rx_power) " <>
        "time:[#{iso8601(start_dt)},#{iso8601(as_of)}] bucket:1d agg:avg sort:timestamp:asc limit:2000"

    case safe_srql_query(srql_module, query, scope) do
      {:ok, %{"results" => results}} when is_list(results) ->
        group_optical_points_by_interface(results)

      _ ->
        %{}
    end
  end

  defp fetch_optical_series(srql_module, scope, device_uid, if_name, start_dt, end_dt, bucket, limit) do
    escaped = escape_srql(device_uid)

    query =
      ~s(in:timeseries_metrics device_id:"#{escaped}" ) <>
        "metric_name:(transceiver.rx_power_dbm,gnmi.transceiver.rx_power) " <>
        "time:[#{iso8601(start_dt)},#{iso8601(end_dt)}] bucket:#{bucket} agg:avg sort:timestamp:asc limit:#{limit}"

    case safe_srql_query(srql_module, query, scope) do
      {:ok, %{"results" => results}} when is_list(results) ->
        by_if = group_optical_points_by_interface(results)
        {:ok, Map.get(by_if, if_name, [])}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_srql_response, other}}
    end
  end

  defp group_optical_points_by_interface(results) do
    results
    |> Enum.reduce(%{}, fn row, acc ->
      if_name = extract_optical_if_name(row)
      val = numeric_value(row["value"] || row["avg"] || row[:value])
      ts = row["timestamp"] || row["bucket"] || row[:timestamp]

      if is_binary(if_name) and if_name != "" and is_number(val) do
        point = %{timestamp: ts, value: val * 1.0}
        Map.update(acc, if_name, [point], &[point | &1])
      else
        acc
      end
    end)
    |> Map.new(fn {if_name, pts} -> {if_name, Enum.reverse(pts)} end)
  end

  defp extract_optical_if_name(row) when is_map(row) do
    tags = row["tags"] || row[:tags] || %{}
    meta = row["metadata"] || row[:metadata] || %{}

    blank_to_nil(
      row["if_name"] ||
        tags["if_name"] ||
        tags["interface"] ||
        tags["component"] ||
        meta["if_name"] ||
        if_index_fallback(row["if_index"] || tags["if_index"])
    )
  end

  defp extract_optical_if_name(_), do: nil

  defp if_index_fallback(idx) when is_integer(idx) and idx > 0, do: "ifindex:#{idx}"

  defp if_index_fallback(idx) when is_binary(idx) do
    case Integer.parse(String.trim(idx)) do
      {n, ""} when n > 0 -> "ifindex:#{n}"
      _ -> nil
    end
  end

  defp if_index_fallback(_), do: nil

  defp load_cpu_trends(srql_module, scope, device_uid, resources) do
    escaped = escape_srql(device_uid)

    query =
      ~s(in:timeseries_metrics metric_type:sysmon.cpu metric_name:cpu.usage_percent device_id:"#{escaped}" ) <>
        "time:last_24h bucket:1h agg:avg sort:timestamp:asc limit:1000"

    sysmon_cores =
      case safe_srql_query(srql_module, query, scope) do
        {:ok, %{"results" => results}} when is_list(results) and results != [] ->
          build_cpu_core_cards(results)

        _ ->
          []
      end

    if sysmon_cores != [] do
      sysmon_cores
    else
      resources
      |> Enum.filter(&(&1.category == "cpu"))
      |> Enum.map(fn r ->
        pct = if is_number(r.utilization_pct), do: Float.round(r.utilization_pct * 1.0, 1), else: 0.0
        %{label: r.name, current_pct: pct, series: [pct]}
      end)
    end
  end

  defp build_cpu_core_cards(results) do
    results
    |> Enum.reduce(%{}, fn row, acc ->
      tags = row["tags"] || %{}
      core = row["core_id"] || tags["core_id"] || tags["cpu"] || "CPU"
      val = numeric_value(row["value"] || row["avg"])

      if is_number(val) do
        label =
          case to_string(core) do
            "CPU" -> "CPU"
            "core" <> _ = l -> l
            other -> "Core #{other}"
          end

        Map.update(acc, label, [val * 1.0], &[val * 1.0 | &1])
      else
        acc
      end
    end)
    |> Enum.map(fn {label, rev_series} ->
      series = rev_series |> Enum.reverse() |> Enum.take(-24)
      current = series |> List.last() |> then(&if(is_number(&1), do: Float.round(&1, 1), else: 0.0))
      %{label: label, current_pct: current, series: series}
    end)
    |> Enum.sort_by(& &1.label)
  end

  defp load_memory_breakdown(srql_module, scope, device_uid, resources) do
    escaped = escape_srql(device_uid)

    query =
      ~s(in:memory_metrics device_id:"#{escaped}" time:last_1h sort:timestamp:desc limit:1)

    case safe_srql_query(srql_module, query, scope) do
      {:ok, %{"results" => [row | _]}} when is_map(row) ->
        extract_memory_breakdown(row)

      _ ->
        memory_breakdown_from_resources(resources)
    end
  end

  defp extract_memory_breakdown(row) do
    total = numeric_value(row["total_bytes"])
    used_pct = numeric_value(row["usage_percent"] || row["used_percent"])

    cond do
      is_number(total) and total > 0 ->
        used = numeric_value(row["used_bytes"]) || 0.0
        buffers = numeric_value(row["buffers_bytes"]) || 0.0
        cached = numeric_value(row["cached_bytes"]) || 0.0
        free = numeric_value(row["free_bytes"] || row["available_bytes"]) || max(0.0, total - used - buffers - cached)
        swap_total = numeric_value(row["swap_total_bytes"]) || 0.0
        swap_used = numeric_value(row["swap_used_bytes"]) || 0.0

        %{
          used_pct: pct_of(used, total),
          buffers_pct: pct_of(buffers, total),
          cached_pct: pct_of(cached, total),
          free_pct: pct_of(free, total),
          swap_pct: if(swap_total > 0, do: pct_of(swap_used, swap_total), else: 0.0)
        }

      is_number(used_pct) ->
        clamped = used_pct |> max(0.0) |> min(100.0) |> Float.round(1)

        %{
          used_pct: clamped,
          buffers_pct: 0.0,
          cached_pct: 0.0,
          free_pct: Float.round(100.0 - clamped, 1),
          swap_pct: 0.0
        }

      true ->
        nil
    end
  end

  defp memory_breakdown_from_resources(resources) do
    case Enum.find(resources, &(&1.category == "memory" and is_number(&1.utilization_pct))) do
      nil ->
        nil

      res ->
        used = res.utilization_pct |> max(0.0) |> min(100.0) |> Float.round(1)

        %{
          used_pct: used,
          buffers_pct: 0.0,
          cached_pct: 0.0,
          free_pct: Float.round(100.0 - used, 1),
          swap_pct: 0.0
        }
    end
  end

  defp pct_of(part, total) when is_number(part) and is_number(total) and total > 0 do
    (part / total * 100.0) |> max(0.0) |> min(100.0) |> Float.round(1)
  end

  defp pct_of(_, _), do: 0.0

  defp fetch_availability_transitions(srql_module, scope, device_uid, window_start, end_dt) do
    escaped = escape_srql(device_uid)

    prior_query =
      ~s(in:device_availability_history uid:"#{escaped}" ) <>
        "time:[#{iso8601(@epoch_start)},#{iso8601(window_start)}] " <>
        "sort:changed_at:desc limit:1"

    with {:ok, %{"results" => prior_rows}} when is_list(prior_rows) <-
           safe_srql_query(srql_module, prior_query, scope),
         {:ok, in_window_rows} <-
           paginate_availability_window(
             srql_module,
             scope,
             escaped,
             window_start,
             end_dt,
             nil,
             [],
             MapSet.new(),
             0
           ) do
      {:ok, prior_rows ++ in_window_rows}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_srql_response, other}}
    end
  end

  defp paginate_availability_window(
         _srql_module,
         _scope,
         _escaped,
         _start_dt,
         _end_dt,
         _cursor,
         acc,
         _seen,
         page
       )
       when page >= @max_availability_pages do
    {:ok, Enum.reverse(acc)}
  end

  defp paginate_availability_window(
         srql_module,
         scope,
         escaped,
         start_dt,
         end_dt,
         cursor,
         acc,
         seen,
         page
       ) do
    query =
      ~s(in:device_availability_history uid:"#{escaped}" ) <>
        "time:[#{iso8601(start_dt)},#{iso8601(end_dt)}] " <>
        "sort:changed_at:asc limit:#{@availability_page_size}"

    opts =
      if is_binary(cursor) and cursor != "",
        do: %{scope: scope, cursor: cursor, direction: "next"},
        else: %{scope: scope}

    case safe_srql_query_opts(srql_module, query, opts) do
      {:ok, %{"results" => rows} = resp} when is_list(rows) ->
        {new_acc, new_seen, added_count} =
          Enum.reduce(rows, {acc, seen, 0}, fn row, {a, s, n} ->
            key = availability_row_key(row)

            if MapSet.member?(s, key) do
              {a, s, n}
            else
              {[row | a], MapSet.put(s, key), n + 1}
            end
          end)

        next_cursor = get_in(resp, ["pagination", "next_cursor"])

        cond do
          is_binary(next_cursor) and next_cursor != "" and added_count > 0 ->
            paginate_availability_window(
              srql_module,
              scope,
              escaped,
              start_dt,
              end_dt,
              next_cursor,
              new_acc,
              new_seen,
              page + 1
            )

          length(rows) >= @availability_page_size and added_count > 0 ->
            case next_window_start(List.last(rows), start_dt, end_dt) do
              {:ok, next_start} ->
                paginate_availability_window(
                  srql_module,
                  scope,
                  escaped,
                  next_start,
                  end_dt,
                  nil,
                  new_acc,
                  new_seen,
                  page + 1
                )

              :done ->
                {:ok, Enum.reverse(new_acc)}
            end

          true ->
            {:ok, Enum.reverse(new_acc)}
        end

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_srql_response, other}}
    end
  end

  defp availability_row_key(row) when is_map(row) do
    {
      row["changed_at"] || row[:changed_at],
      row["to_state"] || row[:to_state],
      row["from_state"] || row[:from_state]
    }
  end

  defp next_window_start(last_row, current_start, end_dt) when is_map(last_row) do
    with {:ok, last_dt} <- parse_dt(last_row["changed_at"] || last_row[:changed_at]),
         true <- DateTime.compare(last_dt, end_dt) == :lt do
      advanced =
        if DateTime.compare(last_dt, current_start) == :gt,
          do: last_dt,
          else: DateTime.add(last_dt, 1, :microsecond)

      if DateTime.compare(advanced, end_dt) in [:lt, :eq], do: {:ok, advanced}, else: :done
    else
      _ -> :done
    end
  end

  defp next_window_start(_, _, _), do: :done

  defp safe_srql_query(srql_module, query, scope) do
    safe_srql_query_opts(srql_module, query, %{scope: scope})
  end

  defp safe_srql_query_opts(srql_module, query, opts) do
    srql_module.query(query, opts)
  rescue
    error -> {:error, error}
  end

  # ---------------------------------------------------------------------------
  # Serialization & domain helpers
  # ---------------------------------------------------------------------------

  defp serialize_transceiver(t, sparkline_points) do
    %{
      id: t.id,
      device_uid: t.device_uid,
      if_index: t.if_index,
      if_name: t.if_name,
      component_name: t.component_name,
      form_factor: t.form_factor,
      vendor: t.vendor,
      part_number: t.part_number,
      serial_number: t.serial_number,
      wavelength_nm: t.wavelength_nm,
      health: t.health,
      rx_power_dbm: t.rx_power_dbm,
      rx_power_mw: OpticalHealth.dbm_to_mw(t.rx_power_dbm),
      tx_power_dbm: t.tx_power_dbm,
      tx_power_mw: OpticalHealth.dbm_to_mw(t.tx_power_dbm),
      bias_ma: t.bias_ma,
      temp_c: t.temp_c,
      voltage_v: t.voltage_v,
      pre_fec_ber: t.pre_fec_ber,
      post_fec_uncorrectable: t.post_fec_uncorrectable,
      rx_low_alarm_dbm: t.rx_low_alarm_dbm,
      rx_low_warn_dbm: t.rx_low_warn_dbm,
      rx_high_warn_dbm: t.rx_high_warn_dbm,
      rx_high_alarm_dbm: t.rx_high_alarm_dbm,
      tx_low_alarm_dbm: t.tx_low_alarm_dbm,
      tx_low_warn_dbm: t.tx_low_warn_dbm,
      tx_high_warn_dbm: t.tx_high_warn_dbm,
      tx_high_alarm_dbm: t.tx_high_alarm_dbm,
      rx_margin_db: t.rx_margin_db,
      tx_margin_db: t.tx_margin_db,
      rx_low_margin: t.rx_low_margin,
      rx_high_margin: t.rx_high_margin,
      tx_low_margin: t.tx_low_margin,
      tx_high_margin: t.tx_high_margin,
      margin_flags: t.margin_flags || [],
      lane_readings: t.lane_readings || %{},
      rx_sparkline_24h: sparkline_points,
      source: t.source,
      last_observed_at: format_dt(t.last_observed_at)
    }
  end

  defp serialize_transceiver_string_keys(t) do
    t
    |> serialize_transceiver([])
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
  end

  defp serialize_sensor(s) do
    %{
      id: s.id,
      device_uid: s.device_uid,
      sensor_index: s.sensor_index,
      entity_index: s.entity_index,
      name: s.name,
      sensor_class: s.sensor_class,
      value: s.value,
      unit: s.unit,
      status: s.status,
      low_warn: s.low_warn,
      low_alarm: s.low_alarm,
      high_warn: s.high_warn,
      high_alarm: s.high_alarm,
      source: s.source,
      last_observed_at: format_dt(s.last_observed_at)
    }
  end

  defp serialize_entity(e) do
    %{
      id: e.id,
      device_uid: e.device_uid,
      entity_index: e.entity_index,
      parent_index: e.parent_index,
      name: e.name,
      description: e.description,
      entity_class: e.entity_class,
      vendor: e.vendor,
      model_name: e.model_name,
      serial_number: e.serial_number,
      hardware_rev: e.hardware_rev,
      firmware_rev: e.firmware_rev,
      software_rev: e.software_rev,
      is_fru: e.is_fru,
      status: e.status,
      metadata: e.metadata || %{},
      last_observed_at: format_dt(e.last_observed_at)
    }
  end

  defp serialize_resource(r) do
    %{
      id: r.id,
      device_uid: r.device_uid,
      resource_key: r.resource_key,
      name: r.name,
      category: r.category,
      used: r.used,
      limit_value: r.limit_value,
      utilization_pct: r.utilization_pct,
      unit: r.unit,
      status: r.status,
      metadata: r.metadata || %{},
      source: r.source,
      last_observed_at: format_dt(r.last_observed_at)
    }
  end

  defp summarize_statuses(items) do
    %{
      total: length(items),
      ok: Enum.count(items, &(&1.status == "ok")),
      warning: Enum.count(items, &(&1.status == "warning")),
      alert: Enum.count(items, &(&1.status == "alert")),
      unknown: Enum.count(items, &(&1.status == "unknown"))
    }
  end

  defp load_device_uptime(scope, device_uid) do
    Device
    |> Ash.Query.filter(uid == ^device_uid)
    |> Ash.Query.select([:uid, :uptime_seconds, :last_reboot_at, :last_seen_time])
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, %Device{} = device} ->
        reboot =
          cond do
            device.last_reboot_at ->
              device.last_reboot_at

            is_number(device.uptime_seconds) and match?(%DateTime{}, device.last_seen_time) ->
              OpticalHealth.compute_last_reboot_at(device.uptime_seconds, device.last_seen_time)

            true ->
              nil
          end

        {device.uptime_seconds, reboot}

      _ ->
        {nil, nil}
    end
  end

  defp load_cve_summary(scope, device_uid) do
    EndpointVulnerabilityAssessment
    |> Ash.Query.for_read(:actionable_by_device, %{device_uid: device_uid}, scope: scope)
    |> read_list(scope)
    |> case do
      {:ok, assessments} -> {:ok, summarize_cve_assessments(assessments)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  defp count_open_alerts(scope, device_uid) do
    Alert
    |> Ash.Query.filter(device_uid == ^device_uid and status in [:pending, :acknowledged, :escalated])
    |> Ash.count(scope: scope)
  rescue
    error -> {:error, error}
  end

  defp normalize_cve_key(row) do
    case blank_to_nil(field(row, :cve_id)) do
      nil -> {:row_id, field(row, :id)}
      cve_id -> String.upcase(cve_id)
    end
  end

  defp stronger_severity(a, b) do
    if Map.get(@severity_rank, b, 0) > Map.get(@severity_rank, a, 0), do: b, else: a
  end

  defp extract_epss_score(row) do
    meta = field(row, :metadata) || %{}
    evidence = field(row, :evidence) || %{}

    numeric_value(
      field(row, :epss_score) ||
        meta["epss_score"] ||
        meta["epss"] ||
        evidence["epss_score"] ||
        evidence["epss"]
    )
  end

  defp max_number(nil, b), do: b
  defp max_number(a, nil), do: a
  defp max_number(a, b), do: max(a, b)

  defp numeric_value(v) when is_float(v), do: v
  defp numeric_value(v) when is_integer(v), do: v * 1.0

  defp numeric_value(v) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp numeric_value(_), do: nil

  defp default_srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp permission_set(%{permissions: %MapSet{} = permissions}), do: permissions
  defp permission_set(%{user: user}) when not is_nil(user), do: CoreRBAC.permissions_for_user(user)
  defp permission_set(_), do: MapSet.new()

  defp read_list(query, scope) do
    case Ash.read(query, scope: scope) do
      {:ok, %Keyset{results: results}} -> {:ok, results}
      {:ok, list} when is_list(list) -> {:ok, list}
      {:error, reason} -> {:error, reason}
    end
  end

  defp matches_exact?(_actual, nil), do: true
  defp matches_exact?(actual, expected), do: to_string(actual) == expected

  defp matches_contains?(_actual, nil), do: true

  defp matches_contains?(actual, needle) do
    actual
    |> to_string()
    |> String.downcase()
    |> String.contains?(String.downcase(needle))
  end

  defp matches_margin_flag?(_row, nil), do: true
  defp matches_margin_flag?(row, "rx_low"), do: field(row, :rx_low_margin) == true
  defp matches_margin_flag?(row, "rx_high"), do: field(row, :rx_high_margin) == true
  defp matches_margin_flag?(row, "tx_low"), do: field(row, :tx_low_margin) == true
  defp matches_margin_flag?(row, "tx_high"), do: field(row, :tx_high_margin) == true
  defp matches_margin_flag?(_row, _unknown), do: false

  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(val), do: val

  defp parse_days(days, _default) when is_integer(days), do: days |> max(1) |> min(366)

  defp parse_days(days, default) when is_binary(days) do
    case Integer.parse(String.trim(days)) do
      {n, ""} -> parse_days(n, default)
      _ -> default
    end
  end

  defp parse_days(_, default), do: default

  defp parse_limit(n) when is_integer(n), do: n |> max(1) |> min(@max_triage_limit)

  defp parse_limit(n) when is_binary(n) do
    case Integer.parse(String.trim(n)) do
      {parsed, ""} -> parse_limit(parsed)
      _ -> @default_triage_limit
    end
  end

  defp parse_limit(_), do: @default_triage_limit

  defp parse_bool_param(false, _default), do: false
  defp parse_bool_param("false", _default), do: false
  defp parse_bool_param("0", _default), do: false
  defp parse_bool_param(true, _default), do: true
  defp parse_bool_param("true", _default), do: true
  defp parse_bool_param(_, default), do: default

  defp parse_dt(%DateTime{} = dt), do: {:ok, dt}

  defp parse_dt(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_dt(_), do: :error

  defp escape_srql(val) do
    val |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
  end

  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp format_dt(%DateTime{} = dt), do: iso8601(dt)
  defp format_dt(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt) <> "Z"
  defp format_dt(other), do: other
end
