import React, {useEffect, useMemo, useRef, useState} from "react"
import {
  Area,
  AreaChart,
  Bar,
  BarChart,
  CartesianGrid,
  ComposedChart,
  Legend,
  Line,
  LineChart,
  PolarAngleAxis,
  RadialBar,
  RadialBarChart,
  ReferenceLine,
  Tooltip,
  XAxis,
  YAxis,
} from "recharts"

import {canonicalUtcInstant, formatUserTime} from "../../js/utils/user_time"

const CHART_COLORS = ["#38bdf8", "#22c55e", "#f59e0b", "#ef4444", "#a78bfa"]
const GRID_STROKE = "#1e293b"
const TICK_STROKE = "#94a3b8"
const DEFAULT_TIME_ZONE = "Etc/UTC"
const STATUS_COLORS = {
  success: "#22c55e",
  warning: "#f59e0b",
  error: "#ef4444",
  info: "#38bdf8",
  primary: "#38bdf8",
}
const FORECAST_VALUES = ["current", "projected", "lower", "upper", "threshold"]

// A missing sample is drawn at zero.
function zeroMissing(row, keys) {
  return keys.reduce(
    (drawn, key) => (drawn[key] === null ? {...drawn, [key]: 0, [`${key}_text`]: "0"} : drawn),
    row,
  )
}

function formatPercent(value) {
  const number = value ?? 0
  const prefix = number > 0 ? "+" : ""
  return `${prefix}${number.toFixed(1)}%`
}

function displayTimeZone(timeZone) {
  return typeof timeZone === "string" && timeZone.trim() !== ""
    ? timeZone
    : DEFAULT_TIME_ZONE
}

export function dashboardPanelTimeLabel(
  value,
  {timeZone = DEFAULT_TIME_ZONE, style = "tooltip", locale, intl = globalThis.Intl} = {},
) {
  return dashboardPanelTimePresentation(value, {timeZone, style, locale, intl}).text
}

export function dashboardPanelTimePresentation(
  value,
  {timeZone = DEFAULT_TIME_ZONE, style = "tooltip", locale, intl = globalThis.Intl} = {},
) {
  if (value === null || value === undefined || value === "") {
    return {
      canonical: null,
      text: style === "axis" ? "" : "—",
      timeZone: displayTimeZone(timeZone),
      style,
    }
  }

  const canonical = canonicalUtcInstant(value)
  const zone = displayTimeZone(timeZone)
  if (!canonical) return {canonical: null, text: String(value), timeZone: zone, style}

  const text =
    formatUserTime(canonical, {
      timeZone: zone,
      style,
      locale,
      intl,
    })?.text || canonical

  return {canonical, text, timeZone: zone, style}
}

function DashboardPanelUserTime({value, timezone, style = "tooltip"}) {
  const presentation = dashboardPanelTimePresentation(value, {timeZone: timezone, style})

  if (!presentation.canonical) return presentation.text

  const accessibleLabel = `${presentation.text}; display zone ${presentation.timeZone}; canonical UTC ${presentation.canonical}`
  const title = `${presentation.canonical} UTC; display zone ${presentation.timeZone}`

  return (
    <time
      dateTime={presentation.canonical}
      data-user-time-zone={presentation.timeZone}
      data-user-time-style={presentation.style}
      title={title}
      aria-label={accessibleLabel}
    >
      {presentation.text}
    </time>
  )
}

export function dashboardPanelCategoryLabel(
  value,
  {fieldType: categoryFieldType, timeZone, style = "axis"} = {},
) {
  const canonical = categoryCanonicalInstant(value, categoryFieldType)

  return canonical ? dashboardPanelTimeLabel(canonical, {timeZone, style}) : String(value)
}

function categoryCanonicalInstant(value, categoryFieldType) {
  if (String(categoryFieldType || "").toLowerCase() === "datetime") {
    return canonicalUtcInstant(value)
  }

  return typeof value === "string" ? canonicalUtcInstant(value) : null
}

function timeAxisMetadata(values, timeZone) {
  const canonicalValues = values.map(canonicalUtcInstant).filter(Boolean)
  if (canonicalValues.length === 0) return {}

  const zone = displayTimeZone(timeZone)
  const start = canonicalValues[0]
  const end = canonicalValues[canonicalValues.length - 1]
  const startLabel = dashboardPanelTimeLabel(start, {timeZone: zone, style: "tooltip"})
  const endLabel = dashboardPanelTimeLabel(end, {timeZone: zone, style: "tooltip"})

  return {
    "data-time-axis-start": start,
    "data-time-axis-end": end,
    "data-time-axis-zone": zone,
    "aria-label": `Time axis from ${startLabel} to ${endLabel}; display zone ${zone}; canonical UTC range ${start} to ${end}`,
  }
}

function EmptyChart({message = "No chartable data"}) {
  return (
    <div className="flex h-full min-h-0 items-center justify-center rounded-lg border border-dashed border-slate-800 text-sm text-slate-500">
      {message}
    </div>
  )
}

function ResponsiveChart({children}) {
  const ref = useRef(null)
  const [size, setSize] = useState({width: 0, height: 0})

  useEffect(() => {
    const node = ref.current
    if (!node) return undefined

    const updateSize = () => {
      const rect = node.getBoundingClientRect()
      setSize({
        width: Math.max(0, Math.floor(rect.width)),
        height: Math.max(0, Math.floor(rect.height)),
      })
    }

    updateSize()

    if (typeof ResizeObserver === "undefined") {
      const frame = window.requestAnimationFrame(updateSize)
      return () => window.cancelAnimationFrame(frame)
    }

    const observer = new ResizeObserver(updateSize)
    observer.observe(node)

    return () => observer.disconnect()
  }, [])

  const ready = size.width > 0 && size.height > 0

  return (
    <div ref={ref} className="h-full min-h-0 w-full min-w-0">
      {ready ? React.cloneElement(children, {width: size.width, height: size.height}) : null}
    </div>
  )
}

function ChartTooltip({active, payload, label, timezone, categoryFieldType}) {
  if (!active || !payload?.length) return null
  const item = payload[0]
  const canonical = categoryCanonicalInstant(label, categoryFieldType)

  return (
    <div className="rounded-md border border-slate-700 bg-slate-950/95 px-3 py-2 text-xs shadow-xl shadow-cyan-950/30">
      <div className="font-medium text-slate-100">
        {canonical ? (
          <DashboardPanelUserTime value={canonical} timezone={timezone} />
        ) : (
          dashboardPanelCategoryLabel(label, {
            fieldType: categoryFieldType,
            timeZone: timezone,
            style: "tooltip",
          })
        )}
      </div>
      <div className="mt-1 font-mono text-slate-300">{item.payload.value_text}</div>
    </div>
  )
}

function CapacityForecastTooltip({active, payload, label, timezone}) {
  if (!active || !payload?.length) return null

  const data = payload.find(item => item?.payload)?.payload || {}

  return (
    <div className="max-w-72 rounded-md border border-slate-700 bg-slate-950/95 px-3 py-2 text-xs shadow-xl shadow-cyan-950/30">
      <div className="font-medium text-slate-100">{data.label || label}</div>
      <div className="mt-1 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1 font-mono text-slate-300">
        {data.forecasted_at ? (
          <>
            <span className="text-slate-500">Forecasted</span>
            <span><DashboardPanelUserTime value={data.forecasted_at} timezone={timezone} /></span>
          </>
        ) : null}
        <span className="text-slate-500">Current</span>
        <span>{data.current_text}</span>
        <span className="text-slate-500">Projected</span>
        <span>{data.projected_text}</span>
        {data.threshold !== null && data.threshold !== undefined ? (
          <>
            <span className="text-slate-500">Threshold</span>
            <span>{data.threshold_text}</span>
          </>
        ) : null}
        {data.exhaustion_at ? (
          <>
            <span className="text-slate-500">ETA</span>
            <span><DashboardPanelUserTime value={data.exhaustion_at} timezone={timezone} /></span>
          </>
        ) : null}
      </div>
    </div>
  )
}

function AxisChart({visual, rows, categoryFieldType, timezone}) {
  if (rows.length === 0) return <EmptyChart />

  const common = {
    data: rows,
    margin: {top: 10, right: 18, bottom: 8, left: 0},
  }

  const axis = (
    <>
      <CartesianGrid stroke={GRID_STROKE} strokeOpacity={0.95} vertical={false} />
      <XAxis
        dataKey="name"
        tickFormatter={value =>
          dashboardPanelCategoryLabel(value, {
            fieldType: categoryFieldType,
            timeZone: timezone,
            style: "axis",
          })
        }
        minTickGap={24}
        tick={{fontSize: 11, fill: TICK_STROKE}}
        tickLine={false}
        axisLine={false}
      />
      <YAxis
        width={44}
        tick={{fontSize: 11, fill: TICK_STROKE}}
        tickLine={false}
        axisLine={false}
      />
      <Tooltip
        content={
          <ChartTooltip
            timezone={timezone}
            categoryFieldType={categoryFieldType}
          />
        }
      />
    </>
  )

  if (visual === "bar" || visual === "category") {
    return (
      <ResponsiveChart>
        <BarChart {...common}>
          {axis}
          <Bar dataKey="value" fill={CHART_COLORS[0]} radius={[5, 5, 0, 0]} maxBarSize={42} />
        </BarChart>
      </ResponsiveChart>
    )
  }

  if (visual === "area") {
    return (
      <ResponsiveChart>
        <AreaChart {...common}>
          {axis}
          <Area
            dataKey="value"
            type="monotone"
            stroke={CHART_COLORS[0]}
            fill={CHART_COLORS[0]}
            fillOpacity={0.18}
            strokeWidth={2}
            dot={false}
            activeDot={{r: 4}}
          />
        </AreaChart>
      </ResponsiveChart>
    )
  }

  return (
    <ResponsiveChart>
      <LineChart {...common}>
        {axis}
        <Line
          dataKey="value"
          type="monotone"
          stroke={CHART_COLORS[0]}
          strokeWidth={2}
          dot={false}
          activeDot={{r: 4}}
        />
      </LineChart>
    </ResponsiveChart>
  )
}

function latestCapacityForecast(rows) {
  return rows[rows.length - 1] || null
}

function firstForecastThreshold(rows) {
  return rows.find(row => row.threshold !== null && row.threshold !== undefined)?.threshold ?? null
}

function forecastStatusTone(status, exhaustionAt) {
  const normalized = String(status || "").toLowerCase()
  if (["skipped", "unknown"].includes(normalized)) return "text-slate-400"
  return exhaustionAt ? "text-amber-300" : "text-emerald-300"
}

function CapacityForecastChart({chart, timezone}) {
  const chartRows = useMemo(
    () => chart.rows.map(row => zeroMissing(row, FORECAST_VALUES)),
    [chart],
  )
  if (chartRows.length === 0) return <EmptyChart message="No capacity forecast data" />

  const latest = latestCapacityForecast(chartRows)
  const threshold = firstForecastThreshold(chartRows)
  const unit = chart.unit || ""
  const axisMetadata = timeAxisMetadata(chartRows.map(row => row.forecasted_at), timezone)

  return (
    <div
      className="flex h-full min-h-0 flex-col gap-3 overflow-hidden text-slate-400"
      {...axisMetadata}
    >
      <div className="grid shrink-0 grid-cols-1 gap-2 text-xs sm:grid-cols-3">
        <div className="rounded-md border border-slate-800 bg-slate-950/50 px-3 py-2">
          <div className="text-slate-500">Current</div>
          <div className="mt-1 font-mono text-sm text-slate-100">
            {latest.current_text}
            {unit}
          </div>
        </div>
        <div className="rounded-md border border-slate-800 bg-slate-950/50 px-3 py-2">
          <div className="text-slate-500">Projected</div>
          <div className="mt-1 font-mono text-sm text-cyan-200">
            {latest.projected_text}
            {unit}
          </div>
        </div>
        <div className="rounded-md border border-slate-800 bg-slate-950/50 px-3 py-2">
          <div className="text-slate-500">Exhaustion ETA</div>
          <div
            className={`mt-1 truncate font-mono text-sm ${forecastStatusTone(latest.status, latest.exhaustion_at)}`}
          >
            {latest.exhaustion_at ? (
              <DashboardPanelUserTime value={latest.exhaustion_at} timezone={timezone} />
            ) : (
              "Outside horizon"
            )}
          </div>
        </div>
      </div>
      <div className="min-h-0 flex-1">
        <ResponsiveChart>
          <ComposedChart data={chartRows} margin={{top: 10, right: 18, bottom: 8, left: 0}}>
            <CartesianGrid stroke={GRID_STROKE} strokeOpacity={0.95} vertical={false} />
            <XAxis
              dataKey="forecasted_at"
              tickFormatter={value =>
                dashboardPanelTimeLabel(value, {timeZone: timezone, style: "axis"})
              }
              minTickGap={24}
              tick={{fontSize: 11, fill: TICK_STROKE}}
              tickLine={false}
              axisLine={false}
            />
            <YAxis
              width={44}
              tick={{fontSize: 11, fill: TICK_STROKE}}
              tickLine={false}
              axisLine={false}
            />
            <Tooltip content={<CapacityForecastTooltip timezone={timezone} />} />
            <Legend wrapperStyle={{fontSize: "11px", color: TICK_STROKE}} />
            {threshold !== null ? (
              <ReferenceLine
                y={threshold}
                stroke="#f59e0b"
                strokeDasharray="4 4"
                label={{value: "threshold", fill: "#f59e0b", fontSize: 11, position: "insideTopRight"}}
              />
            ) : null}
            <Line
              name="Current"
              dataKey="current"
              type="monotone"
              stroke={CHART_COLORS[0]}
              strokeWidth={2}
              dot={false}
              activeDot={{r: 4}}
            />
            <Line
              name="Projected"
              dataKey="projected"
              type="monotone"
              stroke={CHART_COLORS[2]}
              strokeDasharray="6 4"
              strokeWidth={2}
              dot={false}
              activeDot={{r: 4}}
            />
            <Line
              name="Upper"
              dataKey="upper"
              type="monotone"
              stroke="#94a3b8"
              strokeDasharray="2 4"
              strokeWidth={1}
              dot={false}
            />
            <Line
              name="Lower"
              dataKey="lower"
              type="monotone"
              stroke="#64748b"
              strokeDasharray="2 4"
              strokeWidth={1}
              dot={false}
            />
          </ComposedChart>
        </ResponsiveChart>
      </div>
    </div>
  )
}

function trendTone(trend) {
  if (trend?.direction === "up") return "text-emerald-300"
  if (trend?.direction === "down") return "text-rose-300"
  return "text-slate-400"
}

function trendArrow(trend) {
  if (trend?.direction === "up") return "Up"
  if (trend?.direction === "down") return "Down"
  return "Flat"
}

function TrendBadge({trend}) {
  if (!trend) return null


  return (
    <div className="mt-2 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-xs leading-5">
      <span className={`font-semibold ${trendTone(trend)}`}>
        {trendArrow(trend)} {formatPercent(trend.percent_delta)}
      </span>
      {trend.label ? <span className="text-slate-500">{trend.label}</span> : null}
    </div>
  )
}

function GaugeChart({gauge, trend}) {
  return (
    <div className="grid h-full min-h-0 grid-cols-1 items-center gap-2 overflow-hidden sm:grid-cols-[minmax(104px,34%)_minmax(0,1fr)] sm:gap-3">
      <div className="h-24 min-h-0 sm:h-full">
        <ResponsiveChart>
          <RadialBarChart
            innerRadius="68%"
            outerRadius="96%"
            data={[{name: gauge.label, value: gauge.percent, fill: STATUS_COLORS[gauge.tone]}]}
            startAngle={210}
            endAngle={-30}
          >
            <PolarAngleAxis type="number" domain={[0, 100]} tick={false} />
            <RadialBar dataKey="value" cornerRadius={8} background={{fill: "rgba(148, 163, 184, 0.18)"}} />
          </RadialBarChart>
        </ResponsiveChart>
      </div>
      <div className="min-w-0 overflow-hidden">
        <div className="line-clamp-2 text-sm font-medium leading-5 text-slate-300">{gauge.label}</div>
        <div className="mt-1 text-3xl font-semibold tracking-normal text-slate-100 sm:text-4xl">
          {gauge.text}<span className="text-xl text-slate-400">{gauge.unit}</span>
        </div>
        <div className="mt-2 line-clamp-2 text-xs leading-5 text-slate-400">{gauge.context}</div>
        <TrendBadge trend={trend} />
        <div className="mt-3 flex flex-wrap gap-2 text-xs leading-5 text-slate-400">
          <span className="max-w-full rounded border border-slate-700 px-2 py-0.5">
            {gauge.numerator_text}
          </span>
          <span className="max-w-full rounded border border-slate-700 px-2 py-0.5">
            {gauge.denominator_text}
          </span>
        </div>
      </div>
    </div>
  )
}

// `chart` comes from ServiceRadarWebNG.Dashboards.PanelData, which decides what the panel shows.
export function Component({chart = {}, trend = null, timezone = DEFAULT_TIME_ZONE}) {
  if (chart.type === "gauge") return <GaugeChart gauge={chart} trend={trend} />
  if (chart.type === "forecast") return <CapacityForecastChart chart={chart} timezone={timezone} />

  const rows = (chart.points || []).map(point => zeroMissing(point, ["value"]))
  const axisMetadata = timeAxisMetadata(
    rows.map(row => row.name).filter(name => categoryCanonicalInstant(name, chart.name_type)),
    timezone,
  )

  return (
    <div className="h-full min-h-0 overflow-hidden text-slate-400" {...axisMetadata}>
      <AxisChart
        visual={chart.style}
        rows={rows}
        categoryFieldType={chart.name_type}
        timezone={timezone}
      />
    </div>
  )
}

export default Component
