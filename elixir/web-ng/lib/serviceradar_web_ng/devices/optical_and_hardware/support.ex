defmodule ServiceRadarWebNG.Devices.OpticalAndHardware.Support do
  @moduledoc false

  alias Ash.Page.Keyset
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Inventory.OpticalHealth

  @default_triage_limit 200
  @max_triage_limit 500
  @optical_history_page_size 1_000
  @max_optical_history_pages 100

  def optical_history_page_size, do: @optical_history_page_size
  def max_optical_history_pages, do: @max_optical_history_pages

  @spec authorize_view(term()) :: {:ok, term()} | {:error, :forbidden}
  def authorize_view(scope) do
    held = permission_set(scope)

    if CoreRBAC.Catalog.holds?(held, "devices.view") do
      {:ok, scope}
    else
      {:error, :forbidden}
    end
  end

  def read_list(query, scope) do
    case Ash.read(query, scope: scope) do
      {:ok, %Keyset{results: results}} -> {:ok, results}
      {:ok, list} when is_list(list) -> {:ok, list}
      {:error, reason} -> {:error, reason}
    end
  end

  def default_srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  def safe_srql_query(srql_module, query, scope) do
    safe_srql_query_opts(srql_module, query, %{scope: scope})
  end

  def safe_srql_query_opts(srql_module, query, opts) do
    srql_module.query(query, opts)
  rescue
    error -> {:error, error}
  end

  def paginate_optical_series(_, _, _, _, 0), do: {:error, :optical_history_page_limit}

  def paginate_optical_series(srql_module, query, opts, acc, remaining) do
    case safe_srql_query_opts(srql_module, query, opts) do
      {:ok, %{"results" => rows} = resp} when is_list(rows) ->
        merged = Enum.reverse(rows, acc)
        cursor = get_in(resp, ["pagination", "next_cursor"])

        if is_binary(cursor) and cursor != "" and rows != [] do
          next_opts = Map.merge(opts, %{cursor: cursor, direction: "next"})
          paginate_optical_series(srql_module, query, next_opts, merged, remaining - 1)
        else
          {:ok, Enum.reverse(merged)}
        end

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_srql_response, other}}
    end
  end

  def serialize_transceiver(t, sparkline_points) do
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

  def serialize_transceiver_string_keys(t) do
    t
    |> serialize_transceiver([])
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
  end

  def serialize_sensor(s) do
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

  def serialize_entity(e) do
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

  def serialize_resource(r) do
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

  def summarize_statuses(items) do
    %{
      total: length(items),
      ok: Enum.count(items, &(&1.status == "ok")),
      warning: Enum.count(items, &(&1.status == "warning")),
      alert: Enum.count(items, &(&1.status == "alert")),
      unknown: Enum.count(items, &(&1.status == "unknown"))
    }
  end

  def numeric_value(v) when is_float(v), do: v
  def numeric_value(v) when is_integer(v), do: v * 1.0

  def numeric_value(v) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def numeric_value(_), do: nil

  def matches_exact?(_actual, nil), do: true
  def matches_exact?(actual, expected), do: to_string(actual) == expected

  def matches_contains?(_actual, nil), do: true

  def matches_contains?(actual, needle) do
    actual
    |> to_string()
    |> String.downcase()
    |> String.contains?(String.downcase(needle))
  end

  def matches_margin_flag?(_row, nil), do: true
  def matches_margin_flag?(row, "rx_low"), do: field(row, :rx_low_margin) == true
  def matches_margin_flag?(row, "rx_high"), do: field(row, :rx_high_margin) == true
  def matches_margin_flag?(row, "tx_low"), do: field(row, :tx_low_margin) == true
  def matches_margin_flag?(row, "tx_high"), do: field(row, :tx_high_margin) == true
  def matches_margin_flag?(_row, _unknown), do: false

  def field(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  def blank_to_nil(nil), do: nil

  def blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def blank_to_nil(val), do: val

  def parse_days(days, _default) when is_integer(days), do: days |> max(1) |> min(366)

  def parse_days(days, default) when is_binary(days) do
    case Integer.parse(String.trim(days)) do
      {n, ""} -> parse_days(n, default)
      _ -> default
    end
  end

  def parse_days(_, default), do: default

  def parse_limit(n) when is_integer(n), do: n |> max(1) |> min(@max_triage_limit)

  def parse_limit(n) when is_binary(n) do
    case Integer.parse(String.trim(n)) do
      {parsed, ""} -> parse_limit(parsed)
      _ -> @default_triage_limit
    end
  end

  def parse_limit(_), do: @default_triage_limit

  def default_triage_limit, do: @default_triage_limit

  def parse_bool_param(false, _default), do: false
  def parse_bool_param("false", _default), do: false
  def parse_bool_param("0", _default), do: false
  def parse_bool_param(true, _default), do: true
  def parse_bool_param("true", _default), do: true
  def parse_bool_param(_, default), do: default

  def parse_dt(%DateTime{} = dt), do: {:ok, dt}

  def parse_dt(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  def parse_dt(_), do: :error

  def escape_srql(val) do
    val |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
  end

  def iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  def format_dt(%DateTime{} = dt), do: iso8601(dt)
  def format_dt(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt) <> "Z"
  def format_dt(other), do: other

  defp permission_set(%{permissions: %MapSet{} = permissions}), do: permissions
  defp permission_set(%{user: user}) when not is_nil(user), do: CoreRBAC.permissions_for_user(user)
  defp permission_set(_), do: MapSet.new()
end
