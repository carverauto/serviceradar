defmodule ServiceRadarWebNG.Devices.OpticalAndHardware.HardwareQueries do
  @moduledoc false

  alias ServiceRadar.Inventory.AvailabilityHeatmap
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSensor
  alias ServiceRadar.Inventory.EndpointVulnerabilityAssessment
  alias ServiceRadar.Inventory.HardwareEntity
  alias ServiceRadar.Inventory.HardwareResource
  alias ServiceRadar.Inventory.OpticalHealth
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadarWebNG.Devices.OpticalAndHardware.Support
  alias ServiceRadarWebNG.Devices.OpticalAndHardware.TelemetryTrends

  require Ash.Query

  @availability_page_size 1_000
  @max_availability_pages 100
  @severity_rank %{"critical" => 4, "high" => 3, "medium" => 2, "low" => 1}

  def device_sensors(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- Support.authorize_view(scope),
         {:ok, rows} <-
           DeviceSensor
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> Support.read_list(scope) do
      {:ok, Enum.map(rows, &Support.serialize_sensor/1)}
    end
  end

  def device_hardware_entities(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- Support.authorize_view(scope),
         {:ok, rows} <-
           HardwareEntity
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> Support.read_list(scope) do
      {:ok, Enum.map(rows, &Support.serialize_entity/1)}
    end
  end

  def device_hardware_resources(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- Support.authorize_view(scope),
         {:ok, rows} <-
           HardwareResource
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> Support.read_list(scope) do
      {:ok, Enum.map(rows, &Support.serialize_resource/1)}
    end
  end

  def device_hardware_health(scope, device_uid, opts \\ []) when is_binary(device_uid) do
    srql_module = Keyword.get(opts, :srql_module, Support.default_srql_module())

    with {:ok, scope} <- Support.authorize_view(scope),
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

      {:ok,
       %{
         device_uid: device_uid,
         uptime_seconds: uptime_seconds,
         last_reboot_at: Support.format_dt(last_reboot_at),
         cve_summary: cve_summary,
         cve_summary_available: cve_summary_available,
         open_alerts_count: open_alerts_count,
         open_alerts_available: open_alerts_available,
         cpu_trends: TelemetryTrends.load_cpu_trends(srql_module, scope, device_uid, resources),
         memory_trends: TelemetryTrends.load_memory_trends(srql_module, scope, device_uid, resources),
         memory_breakdown: TelemetryTrends.load_memory_breakdown(srql_module, scope, device_uid, resources),
         sensors: sensors,
         sensor_summary: Support.summarize_statuses(sensors),
         entities: entities,
         resources: resources
       }}
    end
  end

  def device_availability_heatmap(scope, device_uid, opts \\ []) when is_binary(device_uid) do
    with {:ok, scope} <- Support.authorize_view(scope) do
      days = opts |> Keyword.get(:days, 365) |> Support.parse_days(365)
      as_of = Keyword.get_lazy(opts, :as_of, &DateTime.utc_now/0)
      srql_module = Keyword.get(opts, :srql_module, Support.default_srql_module())
      end_date = DateTime.to_date(as_of)
      start_date = Date.add(end_date, -(days - 1))
      window_start = DateTime.new!(start_date, ~T[00:00:00], "Etc/UTC")

      with {:ok, transitions} <-
             fetch_availability_transitions(srql_module, scope, device_uid, window_start) do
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

  def summarize_cve_assessments(assessments) when is_list(assessments) do
    deduped =
      assessments
      |> Enum.reduce(%{}, fn row, acc ->
        key = normalize_cve_key(row)
        sev = row |> Support.field(:severity) |> to_string() |> String.downcase()
        kev? = Support.field(row, :kev) == true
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

  # Explicit SRQL time ranges are capped at 90 days. Page the device's
  # transitions newest first until we have the state at the window boundary.
  # AvailabilityHeatmap clips the resulting intervals to the requested dates.
  defp fetch_availability_transitions(srql_module, scope, device_uid, window_start) do
    query =
      ~s(in:device_availability_history uid:"#{Support.escape_srql(device_uid)}" ) <>
        "sort:changed_at:desc sort:to_state:desc limit:#{@availability_page_size}"

    paginate_availability_window(
      srql_module,
      query,
      %{scope: scope},
      window_start,
      [],
      @max_availability_pages
    )
  end

  defp paginate_availability_window(_, _, _, _, _, 0), do: {:error, :availability_page_limit}

  defp paginate_availability_window(srql_module, query, opts, window_start, acc, remaining) do
    case Support.safe_srql_query_opts(srql_module, query, opts) do
      {:ok, %{"results" => rows} = resp} when is_list(rows) ->
        transitions = Enum.reverse(rows, acc)
        cursor = get_in(resp, ["pagination", "next_cursor"])

        if is_binary(cursor) and cursor != "" and rows != [] and
             not reached_window_start?(hd(transitions), window_start) do
          next_opts = Map.merge(opts, %{cursor: cursor, direction: "next"})

          paginate_availability_window(
            srql_module,
            query,
            next_opts,
            window_start,
            transitions,
            remaining - 1
          )
        else
          {:ok, transitions}
        end

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_srql_response, other}}
    end
  end

  defp reached_window_start?(row, window_start) do
    case Support.parse_dt(row["changed_at"] || row[:changed_at]) do
      {:ok, changed_at} -> DateTime.compare(changed_at, window_start) != :gt
      :error -> false
    end
  end

  @doc "Resolves `uptime_seconds` and `last_reboot_at` from a device record, falling back to `metadata[\"uptime\"]`."
  @spec resolve_device_uptime(map()) :: {number() | nil, DateTime.t() | nil}
  def resolve_device_uptime(device) when is_map(device) do
    metadata = Map.get(device, :metadata) || %{}

    {uptime_seconds, observed_at} =
      case Map.get(device, :uptime_seconds) do
        seconds when is_number(seconds) and seconds >= 0 ->
          {seconds, Map.get(device, :last_seen_time)}

        _ ->
          fallback_observed_at =
            case Support.parse_dt(metadata["discovery_time"] || metadata[:discovery_time]) do
              {:ok, dt} -> dt
              :error -> Map.get(device, :last_seen_time)
            end

          {OpticalHealth.uptime_seconds_from_metadata(metadata), fallback_observed_at}
      end

    reboot =
      cond do
        match?(%DateTime{}, Map.get(device, :last_reboot_at)) ->
          device.last_reboot_at

        is_number(uptime_seconds) and match?(%DateTime{}, observed_at) ->
          OpticalHealth.compute_last_reboot_at(uptime_seconds, observed_at)

        true ->
          nil
      end

    {uptime_seconds, reboot}
  end

  defp load_device_uptime(scope, device_uid) do
    Device
    |> Ash.Query.filter(uid == ^device_uid)
    |> Ash.Query.select([:uid, :uptime_seconds, :last_reboot_at, :last_seen_time, :metadata])
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, %Device{} = device} ->
        resolve_device_uptime(device)

      _ ->
        {nil, nil}
    end
  end

  defp load_cve_summary(scope, device_uid) do
    EndpointVulnerabilityAssessment
    |> Ash.Query.for_read(:actionable_by_device, %{device_uid: device_uid}, scope: scope)
    |> Support.read_list(scope)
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
    case Support.blank_to_nil(Support.field(row, :cve_id)) do
      nil -> {:row_id, Support.field(row, :id)}
      cve_id -> String.upcase(cve_id)
    end
  end

  defp stronger_severity(a, b) do
    if Map.get(@severity_rank, b, 0) > Map.get(@severity_rank, a, 0), do: b, else: a
  end

  defp extract_epss_score(row) do
    meta = Support.field(row, :metadata) || %{}
    evidence = Support.field(row, :evidence) || %{}

    Support.numeric_value(
      Support.field(row, :epss_score) ||
        meta["epss_score"] ||
        meta["epss"] ||
        evidence["epss_score"] ||
        evidence["epss"]
    )
  end

  defp max_number(nil, b), do: b
  defp max_number(a, nil), do: a
  defp max_number(a, b), do: max(a, b)
end
