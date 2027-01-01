defmodule ServiceRadarWebNGWeb.OpticalHealthLive.Components do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Inventory.OpticalHealth

  @min_dbm -30.0
  @max_dbm 10.0

  attr(:value, :any, default: nil)
  attr(:low_alarm, :any, default: nil)
  attr(:low_warn, :any, default: nil)
  attr(:high_warn, :any, default: nil)
  attr(:high_alarm, :any, default: nil)
  attr(:margin_db, :any, default: nil)
  attr(:low_margin, :boolean, default: false)
  attr(:high_margin, :boolean, default: false)
  attr(:label, :string, default: "RX")
  attr(:health, :string, default: "ok")

  def power_margin_bar(assigns) do
    pct = dbm_to_pct(assigns.value)
    low_alarm_pct = dbm_to_pct(assigns.low_alarm)
    low_warn_pct = dbm_to_pct(assigns.low_warn)
    high_warn_pct = dbm_to_pct(assigns.high_warn)
    high_alarm_pct = dbm_to_pct(assigns.high_alarm)

    bar_color =
      case assigns.health do
        "alert" -> "bg-rose-500"
        "warning" -> "bg-amber-400"
        "ok" -> "bg-emerald-500"
        _ -> "bg-sr-muted/40"
      end

    assigns =
      assigns
      |> assign(:pct, pct)
      |> assign(:low_alarm_pct, low_alarm_pct)
      |> assign(:low_warn_pct, low_warn_pct)
      |> assign(:high_warn_pct, high_warn_pct)
      |> assign(:high_alarm_pct, high_alarm_pct)
      |> assign(:bar_color, bar_color)

    ~H"""
    <div class="w-44 space-y-1">
      <div class="flex items-center justify-between text-[11px] font-mono tabular-nums">
        <span class="text-sr-ink">{format_dbm(@value)}</span>
        <span class={[
          "font-medium",
          margin_text_class(@margin_db)
        ]}>
          {format_margin(
            @margin_db,
            @value,
            @low_warn,
            @low_alarm,
            @high_warn,
            @high_alarm,
            @low_margin,
            @high_margin
          )}
        </span>
      </div>
      <div class="relative h-2 w-full rounded-full bg-sr-subtle overflow-hidden border border-sr-line/60">
        <div
          :if={not is_nil(@pct)}
          class={["h-full rounded-full transition-all", @bar_color]}
          style={"width: #{@pct}%"}
        />
        <span
          :if={not is_nil(@low_alarm_pct)}
          class="absolute inset-y-0 w-px bg-rose-600/80"
          style={"left: #{@low_alarm_pct}%"}
          title={"#{@label} low alarm"}
        />
        <span
          :if={not is_nil(@low_warn_pct)}
          class="absolute inset-y-0 w-px bg-amber-500/80"
          style={"left: #{@low_warn_pct}%"}
          title={"#{@label} low warn"}
        />
        <span
          :if={not is_nil(@high_warn_pct)}
          class="absolute inset-y-0 w-px bg-amber-500/80"
          style={"left: #{@high_warn_pct}%"}
          title={"#{@label} high warn"}
        />
        <span
          :if={not is_nil(@high_alarm_pct)}
          class="absolute inset-y-0 w-px bg-rose-600/80"
          style={"left: #{@high_alarm_pct}%"}
          title={"#{@label} high alarm"}
        />
      </div>
      <div class="flex justify-between text-[9px] text-sr-muted font-mono">
        <span>-30</span>
        <span>0</span>
        <span>+10 dBm</span>
      </div>
    </div>
    """
  end

  attr(:points, :list, default: [])
  attr(:stroke_class, :string, default: "stroke-emerald-500")
  attr(:width, :integer, default: 96)
  attr(:height, :integer, default: 24)
  attr(:label, :string, default: "24h RX sparkline")

  def sparkline(assigns) do
    polyline = build_polyline(assigns.points, assigns.width, assigns.height)
    assigns = assign(assigns, :polyline, polyline)

    ~H"""
    <svg
      viewBox={"0 0 #{@width} #{@height}"}
      class="h-6 w-24 overflow-visible"
      role="img"
      aria-label={@label}
    >
      <polyline
        :if={@polyline != ""}
        fill="none"
        class={[@stroke_class, "stroke-[1.5]"]}
        stroke-linecap="round"
        stroke-linejoin="round"
        points={@polyline}
      />
      <line
        :if={@polyline == ""}
        x1="0"
        y1={div(@height, 2)}
        x2={@width}
        y2={div(@height, 2)}
        class="stroke-sr-line stroke-[1]"
        stroke-dasharray="2 2"
      />
    </svg>
    """
  end

  attr(:transceiver, :map, default: nil)

  def inline_dom_cell(assigns) do
    lanes = extract_lanes(assigns.transceiver)
    assigns = assign(assigns, :lanes, lanes)

    ~H"""
    <div :if={is_map(@transceiver)} class="space-y-0.5 text-[11px] font-mono tabular-nums">
      <div class="flex items-center gap-1.5">
        <span class={[
          "inline-flex items-center rounded px-1.5 py-0.5 text-[10px] font-semibold uppercase tracking-wide",
          health_pill_class(Map.get(@transceiver, "health") || Map.get(@transceiver, :health))
        ]}>
          {Map.get(@transceiver, "form_factor") || Map.get(@transceiver, :form_factor) || "Optic"}
        </span>
        <span class="text-sr-muted truncate max-w-[110px]">
          {Map.get(@transceiver, "part_number") || Map.get(@transceiver, :part_number) || ""}
        </span>
      </div>
      <div class="text-sr-ink flex flex-wrap gap-x-2">
        <span>RX {format_dbm(dom_val(@transceiver, :rx_power_dbm))} ({format_mw(
          dom_val(@transceiver, :rx_power_dbm)
        )})</span>
        <span>TX {format_dbm(dom_val(@transceiver, :tx_power_dbm))} ({format_mw(
          dom_val(@transceiver, :tx_power_dbm)
        )})</span>
      </div>
      <div class="text-sr-muted flex flex-wrap gap-x-2">
        <span :if={is_number(dom_val(@transceiver, :temp_c))}>
          {Float.round(dom_val(@transceiver, :temp_c) * 1.0, 1)}C
        </span>
        <span :if={is_number(dom_val(@transceiver, :voltage_v))}>
          {Float.round(dom_val(@transceiver, :voltage_v) * 1.0, 2)}V
        </span>
        <span :if={is_number(dom_val(@transceiver, :bias_ma))}>
          {Float.round(dom_val(@transceiver, :bias_ma) * 1.0, 1)}mA
        </span>
      </div>
      <div :if={@lanes != []} class="flex flex-wrap gap-1 pt-0.5">
        <span
          :for={lane <- @lanes}
          class={[
            "rounded px-1 py-0.5 text-[9px] font-mono",
            health_pill_class(dom_val(lane, :health))
          ]}
          title={"Lane #{dom_val(lane, :lane)}: RX #{format_dbm(dom_val(lane, :rx_power_dbm))}, TX #{format_dbm(dom_val(lane, :tx_power_dbm))}"}
        >
          L{dom_val(lane, :lane)} {format_short_dbm(dom_val(lane, :rx_power_dbm))}/{format_short_dbm(
            dom_val(lane, :tx_power_dbm)
          )}
        </span>
      </div>
    </div>
    <span :if={not is_map(@transceiver)} class="text-xs text-sr-muted">-</span>
    """
  end

  def health_pill_class("alert"), do: "bg-rose-500/15 text-rose-400 border border-rose-500/30"
  def health_pill_class("warning"), do: "bg-amber-500/15 text-amber-300 border border-amber-500/30"
  def health_pill_class("ok"), do: "bg-emerald-500/15 text-emerald-400 border border-emerald-500/30"
  def health_pill_class(_), do: "bg-sr-subtle text-sr-muted border border-sr-line"

  def chip_class(active?, tone) do
    base =
      "inline-flex items-center rounded-full border px-2.5 py-1 text-xs font-medium transition-colors"

    cond do
      active? and tone == :rose -> "#{base} border-rose-500 bg-rose-500/20 text-rose-200"
      active? and tone == :amber -> "#{base} border-amber-500 bg-amber-500/20 text-amber-200"
      active? and tone == :emerald -> "#{base} border-emerald-500 bg-emerald-500/20 text-emerald-200"
      active? -> "#{base} border-sr-brand bg-sr-brand/20 text-sr-ink"
      true -> "#{base} border-sr-line bg-sr-surface text-sr-muted hover:text-sr-ink"
    end
  end

  attr(:stream_id, :string, required: true)
  attr(:rows, :any, required: true)

  def optic_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table class={ui_table_class(size: "xs", class: "w-full")}>
        <thead>
          <tr class="border-b border-sr-line text-left text-[11px] uppercase tracking-wider text-sr-muted">
            <th class="px-4 py-2">Device / Port</th>
            <th class="px-3 py-2">Optic</th>
            <th class="px-3 py-2">Flags</th>
            <th class="px-3 py-2">RX Power Margin</th>
            <th class="px-3 py-2">TX Power Margin</th>
            <th class="px-3 py-2">Temp / Bias</th>
            <th class="px-3 py-2">24h RX</th>
          </tr>
        </thead>
        <tbody id={@stream_id} phx-update="stream" class="divide-y divide-sr-line/60">
          <tr
            :for={{dom_id, optic} <- @rows}
            id={dom_id}
            class="hover:bg-sr-subtle/40 cursor-pointer"
            phx-click="select_optic"
            phx-value-id={optic.id}
          >
            <td class="px-4 py-2.5">
              <div class="font-medium text-xs text-sr-ink">{optic.device_uid}</div>
              <div class="font-mono text-[11px] text-sr-muted">{optic.if_name}</div>
            </td>
            <td class="px-3 py-2.5 text-xs">
              <div class="font-medium text-sr-ink">
                {optic.part_number || optic.form_factor || "n/a"}
              </div>
              <div class="text-[11px] text-sr-muted">
                {optic.vendor || ""} {optic.serial_number || ""}
              </div>
            </td>
            <td class="px-3 py-2.5">
              <div class="flex flex-wrap gap-1">
                <span class={[
                  "rounded px-1.5 py-0.5 text-[10px] font-semibold uppercase",
                  health_pill_class(optic.health)
                ]}>
                  {optic.health}
                </span>
                <span
                  :for={flag <- optic.margin_flags}
                  class="rounded border border-amber-500/30 bg-amber-500/15 px-1.5 py-0.5 text-[10px] font-medium text-amber-300"
                >
                  {flag}
                </span>
              </div>
            </td>
            <td class="px-3 py-2.5">
              <.power_margin_bar
                value={optic.rx_power_dbm}
                low_alarm={optic.rx_low_alarm_dbm}
                low_warn={optic.rx_low_warn_dbm}
                high_warn={optic.rx_high_warn_dbm}
                high_alarm={optic.rx_high_alarm_dbm}
                margin_db={optic.rx_margin_db}
                low_margin={optic.rx_low_margin}
                high_margin={optic.rx_high_margin}
                label="RX"
                health={optic.health}
              />
            </td>
            <td class="px-3 py-2.5">
              <.power_margin_bar
                value={optic.tx_power_dbm}
                low_alarm={optic.tx_low_alarm_dbm}
                low_warn={optic.tx_low_warn_dbm}
                high_warn={optic.tx_high_warn_dbm}
                high_alarm={optic.tx_high_alarm_dbm}
                margin_db={optic.tx_margin_db}
                low_margin={optic.tx_low_margin}
                high_margin={optic.tx_high_margin}
                label="TX"
                health={optic.health}
              />
            </td>
            <td class="px-3 py-2.5 font-mono text-[11px] text-sr-ink tabular-nums">
              <div>
                {if is_number(optic.temp_c), do: "#{Float.round(optic.temp_c * 1.0, 1)} C", else: "--"}
              </div>
              <div class="text-sr-muted">
                {if is_number(optic.bias_ma),
                  do: "#{Float.round(optic.bias_ma * 1.0, 1)} mA",
                  else: "--"}
              </div>
            </td>
            <td class="px-3 py-2.5">
              <.sparkline
                points={optic.rx_sparkline_24h || []}
                stroke_class={
                  if optic.health == "alert", do: "stroke-rose-400", else: "stroke-emerald-400"
                }
                label={"24h RX sparkline for #{optic.if_name}"}
              />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp dom_val(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp dbm_to_pct(val) when is_number(val) do
    clamped = val |> max(@min_dbm) |> min(@max_dbm)
    Float.round((clamped - @min_dbm) / (@max_dbm - @min_dbm) * 100.0, 1)
  end

  defp dbm_to_pct(_), do: nil

  defp format_dbm(val) when is_number(val), do: "#{Float.round(val * 1.0, 1)} dBm"
  defp format_dbm(_), do: "--"

  defp format_short_dbm(val) when is_number(val), do: "#{Float.round(val * 1.0, 1)}"
  defp format_short_dbm(_), do: "--"

  defp format_mw(val) when is_number(val) do
    "#{Float.round(OpticalHealth.dbm_to_mw(val), 3)} mW"
  end

  defp format_mw(_), do: "--"

  defp format_margin(margin, value, _low_warn, _low_alarm, high_warn, high_alarm, low_margin, high_margin)
       when is_number(margin) and margin < 0 do
    high_breach? =
      (is_number(value) and
         ((is_number(high_alarm) and value >= high_alarm) or
            (is_number(high_warn) and value >= high_warn))) or
        (high_margin == true and low_margin != true)

    dir = if high_breach?, do: "high", else: "low"
    "#{Float.round(margin * 1.0, 1)} dB #{dir}"
  end

  defp format_margin(margin, _value, _lw, _la, _hw, _ha, _lm, _hm) when is_number(margin) do
    "+#{Float.round(margin * 1.0, 1)} dB"
  end

  defp format_margin(_, _, _, _, _, _, _, _), do: "n/a"

  defp margin_text_class(margin) when is_number(margin) and margin < 0, do: "text-rose-400"
  defp margin_text_class(margin) when is_number(margin) and margin < 3.0, do: "text-amber-400"
  defp margin_text_class(margin) when is_number(margin), do: "text-emerald-400"
  defp margin_text_class(_), do: "text-sr-muted"

  defp extract_lanes(tx) when is_map(tx) do
    case dom_val(tx, :lane_readings) do
      %{"lanes" => lanes} when is_list(lanes) -> Enum.filter(lanes, &is_map/1)
      %{lanes: lanes} when is_list(lanes) -> Enum.filter(lanes, &is_map/1)
      lanes when is_list(lanes) -> Enum.filter(lanes, &is_map/1)
      _ -> []
    end
  end

  defp extract_lanes(_), do: []

  defp build_polyline([], _w, _h), do: ""
  defp build_polyline([_single], _w, _h), do: ""

  defp build_polyline(points, width, height) do
    nums = Enum.filter(points, &is_number/1)

    case nums do
      [] ->
        ""

      [_] ->
        ""

      _ ->
        min_v = Enum.min(nums)
        max_v = Enum.max(nums)
        span = max(max_v - min_v, 0.5)
        count = length(nums) - 1

        nums
        |> Enum.with_index()
        |> Enum.map_join(" ", fn {v, idx} ->
          x = Float.round(idx / count * width, 1)
          y = Float.round(height - 2 - (v - min_v) / span * (height - 4), 1)
          "#{x},#{y}"
        end)
    end
  end
end
