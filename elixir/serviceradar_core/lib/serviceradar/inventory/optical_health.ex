defmodule ServiceRadar.Inventory.OpticalHealth do
  @moduledoc """
  Evaluates optical transceiver DOM health, directional dB margins, and
  independent `<3 dB` low-margin flags strictly from device-reported
  SFF-8472 / SFF-8636 / OpenConfig alarm and warning thresholds.

  Health states are mutually exclusive:
    * `"alert"` - any RX/TX/temperature reading breaches an alarm threshold
    * `"warning"` - no alarm breach, but any reading breaches a warning threshold
    * `"ok"` - readings are present and within warning/alarm thresholds
      (an optic within `3 dB` of a warning threshold remains `"ok"` while its
      independent directional margin flag is set)
    * `"no_readings"` - neither RX nor TX readings are present
  """

  @low_margin_threshold_db 3.0
  @health_rank %{"no_readings" => 0, "ok" => 1, "warning" => 2, "alert" => 3}

  @type health_state :: String.t()

  @type evaluation :: %{
          health: health_state(),
          rx_margin_db: float() | nil,
          tx_margin_db: float() | nil,
          rx_low_margin: boolean(),
          rx_high_margin: boolean(),
          tx_low_margin: boolean(),
          tx_high_margin: boolean(),
          margin_flags: [String.t()],
          rx_power_dbm: float() | nil,
          tx_power_dbm: float() | nil,
          bias_ma: float() | nil,
          lane_readings: [map()]
        }

  @doc "Returns the low-margin headroom threshold in dB (3.0 dB)."
  @spec low_margin_threshold_db() :: float()
  def low_margin_threshold_db, do: @low_margin_threshold_db

  @doc "Converts milliwatts to dBm; returns `nil` for non-positive or non-numeric input."
  @spec mw_to_dbm(number() | nil) :: float() | nil
  def mw_to_dbm(mw) when is_number(mw) and mw > 0, do: Float.round(10.0 * :math.log10(mw), 2)
  def mw_to_dbm(_), do: nil

  @doc "Converts dBm to milliwatts; returns `nil` for non-numeric input."
  @spec dbm_to_mw(number() | nil) :: float() | nil
  def dbm_to_mw(dbm) when is_number(dbm), do: Float.round(:math.pow(10.0, dbm / 10.0), 4)
  def dbm_to_mw(_), do: nil

  @doc "Computes `last_reboot_at` from `uptime_seconds` and observation timestamp."
  @spec compute_last_reboot_at(number() | nil, DateTime.t() | nil) :: DateTime.t() | nil
  def compute_last_reboot_at(uptime_seconds, observed_at \\ nil)

  def compute_last_reboot_at(uptime_seconds, observed_at)
      when is_number(uptime_seconds) and uptime_seconds >= 0 do
    base = observed_at || DateTime.utc_now()
    DateTime.shift(base, second: -trunc(uptime_seconds))
  end

  def compute_last_reboot_at(_, _), do: nil

  @doc """
  Evaluates a single transceiver attribute map (with optional multi-lane
  `lane_readings`) and returns canonical `health`, `rx_margin_db`,
  `tx_margin_db`, independent directional `<3 dB` flags, and per-lane rollups.
  """
  @spec evaluate(map()) :: evaluation()
  def evaluate(attrs) when is_map(attrs) do
    thresholds = extract_thresholds(attrs)
    lanes = extract_lanes(attrs)

    if lanes == [] do
      evaluate_single(attrs, thresholds)
    else
      evaluate_multi_lane(attrs, lanes, thresholds)
    end
  end

  @doc "Returns `true` if `value` is a valid mutually exclusive health state."
  @spec valid_health?(term()) :: boolean()
  def valid_health?(value), do: value in ["ok", "warning", "alert", "no_readings"]

  defp evaluate_single(attrs, thresholds) do
    rx = to_float(get_field(attrs, :rx_power_dbm))
    tx = to_float(get_field(attrs, :tx_power_dbm))
    bias = to_float(get_field(attrs, :bias_ma))
    temp = to_float(get_field(attrs, :temp_c))

    {rx_health, rx_margin, rx_low_flag, rx_high_flag} =
      eval_optical_direction(
        rx,
        thresholds.rx_low_alarm,
        thresholds.rx_low_warn,
        thresholds.rx_high_warn,
        thresholds.rx_high_alarm
      )

    {tx_health, tx_margin, tx_low_flag, tx_high_flag} =
      eval_optical_direction(
        tx,
        thresholds.tx_low_alarm,
        thresholds.tx_low_warn,
        thresholds.tx_high_warn,
        thresholds.tx_high_alarm
      )

    temp_health = eval_temp(temp, thresholds.temp_high_warn, thresholds.temp_high_alarm)

    health =
      if is_nil(rx) and is_nil(tx) do
        "no_readings"
      else
        worst_health([rx_health, tx_health, temp_health])
      end

    flags = build_margin_flags(rx_low_flag, rx_high_flag, tx_low_flag, tx_high_flag)

    %{
      health: health,
      rx_margin_db: rx_margin,
      tx_margin_db: tx_margin,
      rx_low_margin: rx_low_flag,
      rx_high_margin: rx_high_flag,
      tx_low_margin: tx_low_flag,
      tx_high_margin: tx_high_flag,
      margin_flags: flags,
      rx_power_dbm: rx,
      tx_power_dbm: tx,
      bias_ma: bias,
      lane_readings: []
    }
  end

  defp evaluate_multi_lane(attrs, lanes, thresholds) do
    evaluated_lanes =
      lanes
      |> Enum.with_index(1)
      |> Enum.map(fn {lane, idx} ->
        lane_num = get_field(lane, :lane) || idx
        rx = to_float(get_field(lane, :rx_power_dbm))
        tx = to_float(get_field(lane, :tx_power_dbm))
        bias = to_float(get_field(lane, :bias_ma))

        {rx_h, rx_m, rx_lo, rx_hi} =
          eval_optical_direction(
            rx,
            thresholds.rx_low_alarm,
            thresholds.rx_low_warn,
            thresholds.rx_high_warn,
            thresholds.rx_high_alarm
          )

        {tx_h, tx_m, tx_lo, tx_hi} =
          eval_optical_direction(
            tx,
            thresholds.tx_low_alarm,
            thresholds.tx_low_warn,
            thresholds.tx_high_warn,
            thresholds.tx_high_alarm
          )

        lane_health =
          if is_nil(rx) and is_nil(tx), do: "no_readings", else: worst_health([rx_h, tx_h])

        %{
          "lane" => lane_num,
          "rx_power_dbm" => rx,
          "tx_power_dbm" => tx,
          "bias_ma" => bias,
          "rx_margin_db" => rx_m,
          "tx_margin_db" => tx_m,
          "rx_low_margin" => rx_lo,
          "rx_high_margin" => rx_hi,
          "tx_low_margin" => tx_lo,
          "tx_high_margin" => tx_hi,
          "margin_flags" => build_margin_flags(rx_lo, rx_hi, tx_lo, tx_hi),
          "health" => lane_health
        }
      end)

    temp = to_float(get_field(attrs, :temp_c))
    temp_health = eval_temp(temp, thresholds.temp_high_warn, thresholds.temp_high_alarm)

    rx_margin = min_present(Enum.map(evaluated_lanes, & &1["rx_margin_db"]))
    tx_margin = min_present(Enum.map(evaluated_lanes, & &1["tx_margin_db"]))

    rx_low_flag = Enum.any?(evaluated_lanes, & &1["rx_low_margin"])
    rx_high_flag = Enum.any?(evaluated_lanes, & &1["rx_high_margin"])
    tx_low_flag = Enum.any?(evaluated_lanes, & &1["tx_low_margin"])
    tx_high_flag = Enum.any?(evaluated_lanes, & &1["tx_high_margin"])

    lane_healths = Enum.map(evaluated_lanes, & &1["health"])

    health =
      if Enum.all?(lane_healths, &(&1 == "no_readings")) do
        "no_readings"
      else
        worst_health([temp_health | lane_healths])
      end

    worst_rx =
      to_float(get_field(attrs, :rx_power_dbm)) ||
        min_present(Enum.map(evaluated_lanes, & &1["rx_power_dbm"]))

    worst_tx =
      to_float(get_field(attrs, :tx_power_dbm)) ||
        min_present(Enum.map(evaluated_lanes, & &1["tx_power_dbm"]))

    max_bias =
      to_float(get_field(attrs, :bias_ma)) ||
        max_present(Enum.map(evaluated_lanes, & &1["bias_ma"]))

    %{
      health: health,
      rx_margin_db: rx_margin,
      tx_margin_db: tx_margin,
      rx_low_margin: rx_low_flag,
      rx_high_margin: rx_high_flag,
      tx_low_margin: tx_low_flag,
      tx_high_margin: tx_high_flag,
      margin_flags: build_margin_flags(rx_low_flag, rx_high_flag, tx_low_flag, tx_high_flag),
      rx_power_dbm: worst_rx,
      tx_power_dbm: worst_tx,
      bias_ma: max_bias,
      lane_readings: evaluated_lanes
    }
  end

  defp eval_optical_direction(nil, _la, _lw, _hw, _ha), do: {"no_readings", nil, false, false}

  defp eval_optical_direction(val, la, lw, hw, ha) do
    low_alarm_hit? = is_number(la) and val <= la
    high_alarm_hit? = is_number(ha) and val >= ha
    low_warn_hit? = is_number(lw) and val <= lw
    high_warn_hit? = is_number(hw) and val >= hw

    health =
      cond do
        low_alarm_hit? or high_alarm_hit? -> "alert"
        low_warn_hit? or high_warn_hit? -> "warning"
        true -> "ok"
      end

    {low_margin, low_ref_is_alarm?} =
      cond do
        low_alarm_hit? -> {round_db(val - la), true}
        is_number(lw) -> {round_db(val - lw), false}
        is_number(la) -> {round_db(val - la), true}
        true -> {nil, false}
      end

    {high_margin, _high_ref_is_alarm?} =
      cond do
        high_alarm_hit? -> {round_db(ha - val), true}
        is_number(hw) -> {round_db(hw - val), false}
        is_number(ha) -> {round_db(ha - val), true}
        true -> {nil, false}
      end

    _ = low_ref_is_alarm?

    margin =
      case {low_margin, high_margin} do
        {nil, nil} -> nil
        {l, nil} -> l
        {nil, h} -> h
        {l, h} -> min(l, h)
      end

    low_flag =
      low_alarm_hit? or low_warn_hit? or
        (is_number(low_margin) and low_margin < @low_margin_threshold_db)

    high_flag =
      high_alarm_hit? or high_warn_hit? or
        (is_number(high_margin) and high_margin < @low_margin_threshold_db)

    {health, margin, low_flag, high_flag}
  end

  defp eval_temp(nil, _hw, _ha), do: "ok"
  defp eval_temp(temp, _hw, ha) when is_number(ha) and temp >= ha, do: "alert"
  defp eval_temp(temp, hw, _ha) when is_number(hw) and temp >= hw, do: "warning"
  defp eval_temp(_temp, _hw, _ha), do: "ok"

  defp build_margin_flags(rx_lo, rx_hi, tx_lo, tx_hi) do
    []
    |> maybe_prepend(rx_lo, "RX low")
    |> maybe_prepend(rx_hi, "RX high")
    |> maybe_prepend(tx_lo, "TX low")
    |> maybe_prepend(tx_hi, "TX high")
    |> Enum.reverse()
  end

  defp maybe_prepend(list, true, label), do: [label | list]
  defp maybe_prepend(list, _false, _label), do: list

  defp worst_health(states) do
    Enum.max_by(states, &Map.get(@health_rank, &1, 0), fn -> "no_readings" end)
  end

  defp extract_thresholds(attrs) do
    %{
      rx_low_alarm: to_float(get_field(attrs, :rx_low_alarm_dbm)),
      rx_low_warn: to_float(get_field(attrs, :rx_low_warn_dbm)),
      rx_high_warn: to_float(get_field(attrs, :rx_high_warn_dbm)),
      rx_high_alarm: to_float(get_field(attrs, :rx_high_alarm_dbm)),
      tx_low_alarm: to_float(get_field(attrs, :tx_low_alarm_dbm)),
      tx_low_warn: to_float(get_field(attrs, :tx_low_warn_dbm)),
      tx_high_warn: to_float(get_field(attrs, :tx_high_warn_dbm)),
      tx_high_alarm: to_float(get_field(attrs, :tx_high_alarm_dbm)),
      temp_high_warn: to_float(get_field(attrs, :temp_high_warn_c)),
      temp_high_alarm: to_float(get_field(attrs, :temp_high_alarm_c))
    }
  end

  defp extract_lanes(attrs) do
    case get_field(attrs, :lane_readings) do
      lanes when is_list(lanes) -> Enum.filter(lanes, &is_map/1)
      %{"lanes" => lanes} when is_list(lanes) -> Enum.filter(lanes, &is_map/1)
      %{lanes: lanes} when is_list(lanes) -> Enum.filter(lanes, &is_map/1)
      _ -> []
    end
  end

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp to_float(val) when is_float(val), do: Float.round(val, 4)
  defp to_float(val) when is_integer(val), do: val * 1.0
  defp to_float(_), do: nil

  defp round_db(val) when is_number(val), do: Float.round(val * 1.0, 2)

  defp min_present(values) do
    values |> Enum.filter(&is_number/1) |> Enum.min(fn -> nil end)
  end

  defp max_present(values) do
    values |> Enum.filter(&is_number/1) |> Enum.max(fn -> nil end)
  end
end
