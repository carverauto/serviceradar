defmodule ServiceRadarWebNG.Devices.OpticalAndHardware do
  @moduledoc """
  Shared domain service for Optical Transceiver DOM health triage, hardware
  environmental sensors, chassis/FRU entities, TCAM/forwarding resources, and
  backend-aware 365-day device availability heatmaps.

  Used by both the authenticated HTTP/JSON API controllers and LiveView pages
  so authorization (`devices.view`), filtering, margin summaries, and backend
  routing stay identical across surfaces.
  """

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

  require Ash.Query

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

  @doc "Lists fleet optical transceivers with triage filters and summary counts."
  @spec list_transceivers(term(), map()) :: {:ok, map()} | {:error, term()}
  def list_transceivers(scope, params \\ %{}) do
    with {:ok, scope} <- authorize_view(scope),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:triage, %{}, scope: scope)
           |> read_list(scope) do
      filtered = filter_transceivers(rows, params)
      summary = summarize_transceivers(rows)

      grouped = %{
        alert: filtered |> Enum.filter(&(&1.health == "alert")) |> Enum.map(&serialize_transceiver/1),
        warning: filtered |> Enum.filter(&(&1.health == "warning")) |> Enum.map(&serialize_transceiver/1),
        no_readings: filtered |> Enum.filter(&(&1.health == "no_readings")) |> Enum.map(&serialize_transceiver/1),
        ok: filtered |> Enum.filter(&(&1.health == "ok")) |> Enum.map(&serialize_transceiver/1)
      }

      {:ok,
       %{
         summary: summary,
         items: Enum.map(filtered, &serialize_transceiver/1),
         grouped: grouped
       }}
    end
  end

  @doc "Returns optical transceivers and health summary for one device."
  @spec device_optical_health(term(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def device_optical_health(scope, device_uid, _params \\ %{}) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> read_list(scope) do
      {:ok,
       %{
         device_uid: device_uid,
         summary: summarize_transceivers(rows),
         items: Enum.map(rows, &serialize_transceiver/1)
       }}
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

  @doc "Returns combined hardware health overview (sensors, entities, resources, uptime, CVEs, alerts)."
  @spec device_hardware_health(term(), String.t()) :: {:ok, map()} | {:error, term()}
  def device_hardware_health(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope),
         {:ok, sensors} <- device_sensors(scope, device_uid),
         {:ok, entities} <- device_hardware_entities(scope, device_uid),
         {:ok, resources} <- device_hardware_resources(scope, device_uid) do
      device = load_device(scope, device_uid)
      uptime_seconds = if device, do: device.uptime_seconds

      last_reboot_at =
        cond do
          device && device.last_reboot_at -> device.last_reboot_at
          is_number(uptime_seconds) -> OpticalHealth.compute_last_reboot_at(uptime_seconds)
          true -> nil
        end

      {:ok,
       %{
         device_uid: device_uid,
         uptime_seconds: uptime_seconds,
         last_reboot_at: format_dt(last_reboot_at),
         cve_summary: load_cve_summary(scope, device_uid),
         open_alerts_count: count_open_alerts(scope, device_uid),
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
  `in:device_availability_history`.
  """
  @spec device_availability_heatmap(term(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def device_availability_heatmap(scope, device_uid, opts \\ []) when is_binary(device_uid) do
    with {:ok, scope} <- authorize_view(scope) do
      days = opts |> Keyword.get(:days, 365) |> parse_days()
      as_of = Keyword.get_lazy(opts, :as_of, &DateTime.utc_now/0)
      srql_module = Keyword.get(opts, :srql_module, default_srql_module())
      start_dt = DateTime.shift(as_of, second: -(days * 86_400))

      transitions = fetch_availability_transitions(srql_module, scope, device_uid, start_dt, as_of)

      heatmap =
        AvailabilityHeatmap.build(transitions,
          days: days,
          as_of: as_of,
          device_uid: device_uid
        )

      {:ok, heatmap}
    end
  end

  @doc "Pure filter helper for transceiver triage lists."
  @spec filter_transceivers([map()], map()) :: [map()]
  def filter_transceivers(rows, params) when is_list(rows) and is_map(params) do
    health = blank_to_nil(params["health"] || params[:health])
    device_uid = blank_to_nil(params["device_uid"] || params[:device_uid] || params["device"])
    vendor = blank_to_nil(params["vendor"] || params[:vendor])
    part = blank_to_nil(params["part_number"] || params[:part_number])
    serial = blank_to_nil(params["serial_number"] || params[:serial_number])
    form_factor = blank_to_nil(params["form_factor"] || params[:form_factor] || params["type"])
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

  defp serialize_transceiver(t) do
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
      source: t.source,
      last_observed_at: format_dt(t.last_observed_at)
    }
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

  defp load_device(scope, device_uid) do
    Device
    |> Ash.Query.filter(uid == ^device_uid)
    |> Ash.Query.select([:uid, :uptime_seconds, :last_reboot_at])
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, device} -> device
      _ -> nil
    end
  end

  defp load_cve_summary(scope, device_uid) do
    assessments =
      EndpointVulnerabilityAssessment
      |> Ash.Query.for_read(:actionable_by_device, %{device_uid: device_uid}, scope: scope)
      |> Ash.read(scope: scope)
      |> unwrap_list()

    %{
      total: length(assessments),
      critical: Enum.count(assessments, &(String.downcase(to_string(&1.severity || "")) == "critical")),
      high: Enum.count(assessments, &(String.downcase(to_string(&1.severity || "")) == "high")),
      medium: Enum.count(assessments, &(String.downcase(to_string(&1.severity || "")) == "medium")),
      low: Enum.count(assessments, &(String.downcase(to_string(&1.severity || "")) == "low")),
      kev: Enum.count(assessments, &(&1.kev == true))
    }
  end

  defp count_open_alerts(scope, device_uid) do
    Alert
    |> Ash.Query.filter(device_uid == ^device_uid and status in [:pending, :acknowledged, :escalated])
    |> Ash.count(scope: scope)
    |> case do
      {:ok, n} -> n
      _ -> 0
    end
  rescue
    _ -> 0
  end

  defp fetch_availability_transitions(srql_module, scope, device_uid, start_dt, end_dt) do
    escaped = device_uid |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")

    query =
      ~s(in:device_availability_history uid:"#{escaped}" ) <>
        "time:[#{DateTime.to_iso8601(start_dt)},#{DateTime.to_iso8601(end_dt)}] " <>
        "sort:changed_at:asc limit:5000"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => rows}} when is_list(rows) -> rows
      _ -> []
    end
  rescue
    _ -> []
  end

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

  defp unwrap_list({:ok, %Keyset{results: results}}), do: results
  defp unwrap_list({:ok, list}) when is_list(list), do: list
  defp unwrap_list(_), do: []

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
  defp matches_margin_flag?(row, flag), do: flag in (field(row, :margin_flags) || [])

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

  defp parse_days(days) when is_integer(days), do: days |> max(1) |> min(366)

  defp parse_days(days) when is_binary(days) do
    case Integer.parse(days) do
      {n, ""} -> parse_days(n)
      _ -> 365
    end
  end

  defp parse_days(_), do: 365

  defp format_dt(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_dt(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt) <> "Z"
  defp format_dt(other), do: other
end
