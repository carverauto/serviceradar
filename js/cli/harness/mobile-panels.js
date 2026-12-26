// Simple renderers for the panels of a mobile view that are not maps. They show
// the author which rows and fields a panel uses; the phone draws them better.

import {fieldValue, readableName, readableValue, toNumber} from "./mobile-data.js"
import {sheetFor} from "./mobile-map.js"

export const MAX_ROWS = 50
const STATUS_FIELDS = ["status", "state", "health", "result", "severity", "severity_label"]

/** What to draw for a panel: a value, a table, a list, bars or a line. */
export function panelContent(panel, rows) {
  if (rows.length === 0) return {kind: "empty"}
  const binding = panel.data_binding || {}
  const unit = panel.display_config?.unit
  const withUnit = (value) => [readableValue(value), unit].filter(Boolean).join(" ")
  const names = Object.keys(rows[0])
  const valueField = binding.value_field || names.find((name) => toNumber(rows[0][name]) !== null)
  const labelField = binding.label_field || names.find((name) => name !== valueField)
  const thresholds = panel.display_config?.thresholds

  switch (panel.visual_type) {
    case "stat":
    case "count": {
      const value = aggregate(panel, rows, valueField)
      return {kind: "value", text: withUnit(value), severity: severityOf(value, thresholds)}
    }
    case "gauge":
    case "availability":
      return {kind: "value", text: withUnit(aggregate(panel, rows, valueField))}
    case "kpi_grid":
      return {
        kind: "kpi_grid",
        items: (panel.display_config?.kpi_items || []).map((item) => {
          const val = aggregateField(rows, item.field, item.aggregate || "sum")
          return {
            label: item.label || readableName(item.field),
            text: [readableValue(val), item.unit].filter(Boolean).join(" "),
            caption: item.caption || null,
            severity: severityOf(val, item.thresholds),
          }
        }),
      }
    case "bar":
    case "category":
      return {
        kind: "bars",
        items: rows.slice(0, MAX_ROWS).map((row) => {
          const value = toNumber(fieldValue(row, valueField))
          return {
            label: readableValue(fieldValue(row, labelField)),
            value: value ?? 0,
            text: withUnit(fieldValue(row, valueField)),
            severity: severityOf(value, thresholds),
          }
        }),
        thresholds: thresholdLines(thresholds),
      }
    case "line":
    case "area": {
      const seriesFields = Array.isArray(binding.series_fields) ? binding.series_fields : []
      if (seriesFields.length > 0) {
        const timed = rows
          .map((row) => ({row, at: Date.parse(fieldValue(row, binding.time_field))}))
          .filter((entry) => !Number.isNaN(entry.at))
          .sort((a, b) => a.at - b.at)
          .map((entry) => entry.row)
        const series = seriesFields.map((entry) => ({
          name: entry.label || readableName(entry.field),
          points: timed.map((row) => toNumber(fieldValue(row, entry.field))),
        }))
        return series.some((entry) => entry.points.some(isFinitePoint))
          ? {kind: "line", unit, series, thresholds: thresholdLines(thresholds)}
          : {kind: "empty"}
      }
      const points = rows.map((row) => toNumber(fieldValue(row, valueField))).filter((value) => value !== null)
      return points.length > 0 ? {kind: "line", unit, points, thresholds: thresholdLines(thresholds)} : {kind: "empty"}
    }
    case "status_list": {
      const status = binding.status_field || STATUS_FIELDS.find((name) => names.includes(name))
      const label = binding.label_field || names.find((name) => name !== status)
      return {
        kind: "list",
        items: rows.slice(0, MAX_ROWS).map((row) => ({label: readableValue(fieldValue(row, label)), text: readableValue(fieldValue(row, status))})),
      }
    }
    default: {
      const configured = (panel.display_config?.table_columns || []).filter((column) => column.field)
      const columns = configured.length > 0 ? configured : names.map((field) => ({field}))
      return {
        kind: "table",
        columns: columns.map((column) => column.label || readableName(column.field)),
        rows: rows.slice(0, MAX_ROWS).map((row) => ({
          cells: columns.map((column) => ({
            text: [readableValue(fieldValue(row, column.field)), column.unit].filter(Boolean).join(" "),
            severity: severityOf(toNumber(fieldValue(row, column.field)), column.thresholds),
          })),
          sheet: panel.sheet ? sheetFor({sheet: panel.sheet}, {row}) : null,
        })),
      }
    }
  }
}

export function severityOf(value, thresholds) {
  if (value === null || value === undefined || !thresholds) return null
  if (Array.isArray(thresholds)) {
    const matched = thresholds
      .filter((rule) => typeof rule?.value === "number" && value >= rule.value)
      .sort((a, b) => a.value - b.value)
      .at(-1)
    return matched ? TONE_SEVERITY[matched.tone] ?? null : null
  }
  const {warning, critical} = thresholds
  if (typeof warning !== "number" || typeof critical !== "number") return null
  const direction = thresholds.direction || (warning <= critical ? "lower_is_better" : "higher_is_better")
  if (direction === "higher_is_better") {
    return value <= critical ? "critical" : value <= warning ? "warning" : "ok"
  }
  return value >= critical ? "critical" : value >= warning ? "warning" : "ok"
}

export function thresholdLines(thresholds) {
  if (Array.isArray(thresholds)) {
    return thresholds
      .filter((rule) => typeof rule?.value === "number")
      .map((rule) => ({value: rule.value, severity: TONE_SEVERITY[rule.tone] ?? null, label: rule.label || null}))
  }
  if (thresholds && typeof thresholds.warning === "number" && typeof thresholds.critical === "number") {
    return [
      {value: thresholds.warning, severity: "warning", label: "Warning"},
      {value: thresholds.critical, severity: "critical", label: "Critical"},
    ]
  }
  return []
}

const TONE_SEVERITY = {success: "ok", warning: "warning", error: "critical"}

function aggregate(panel, rows, field) {
  const how = panel.data_binding?.aggregate || (panel.visual_type === "count" ? "count" : "sum")
  return aggregateField(rows, field, how)
}

function aggregateField(rows, field, how) {
  if (how === "count") return rows.length
  const values = rows.map((row) => toNumber(fieldValue(row, field))).filter((value) => value !== null)
  if (values.length === 0) return null
  const sum = values.reduce((total, value) => total + value, 0)
  switch (how) {
    case "avg": return sum / values.length
    case "min": return values.reduce((a, b) => Math.min(a, b))
    case "max": return values.reduce((a, b) => Math.max(a, b))
    default: return sum
  }
}

const toned = (attributes, severity) => severity ? {...attributes, style: `color: var(--${severity})`} : attributes

export function drawContent(content, {onSheet} = {}) {
  switch (content.kind) {
    case "value": return element("p", toned({class: "value"}, content.severity), content.text)
    case "kpi_grid":
      return element("div", {class: "kpi-grid"}, ...content.items.map(({label, text, caption, severity}) =>
        element("div", {class: "kpi-card"},
          element("span", {class: "kpi-label"}, label),
          element("strong", toned({class: "kpi-value"}, severity), text),
          ...(caption ? [element("span", {class: "note"}, caption)] : []))))
    case "bars": return drawBars(content)
    case "line": return drawLine(content)
    case "list":
      return element("ul", {class: "list"}, ...content.items.map(({label, text}) =>
        element("li", {}, element("span", {}, label), element("strong", {}, text))))
    case "table":
      return element("div", {class: "scroll"}, element("table", {},
        element("tr", {}, ...content.columns.map((column) => element("th", {}, column))),
        ...content.rows.map(({cells, sheet}) => {
          const tr = element("tr", sheet ? {class: "opens-sheet"} : {},
            ...cells.map(({text, severity}) => element("td", toned({}, severity), text)))
          if (sheet && onSheet) tr.addEventListener("click", () => onSheet(sheet))
          return tr
        })))
    default: return element("p", {class: "note"}, "No data")
  }
}

function drawBars({items, thresholds = []}) {
  const largest = Math.max(...items.map((item) => Math.abs(item.value)), ...thresholds.map((line) => Math.abs(line.value)), 1e-9)
  const list = element("ul", {class: "bars"}, ...items.map(({label, value, text, severity}) => {
    const bar = element("i", {})
    bar.style.width = `${(Math.abs(value) / largest) * 100}%`
    if (severity) bar.style.background = `var(--${severity})`
    return element("li", {}, element("span", {}, label), element("strong", {}, text), bar)
  }))
  return thresholds.length > 0 ? element("div", {}, list, thresholdLegend(thresholds)) : list
}

function thresholdLegend(thresholds) {
  return element("ul", {class: "legend thresholds"}, ...thresholds.map(({value, severity, label}) =>
    element("li", {},
      element("i", {style: `background: var(--${severity || "muted"})`}),
      [label, readableValue(value)].filter(Boolean).join(" "))))
}

const SERIES_COLORS = ["var(--brand)", "#0ea5e9", "#f59e0b", "#ef4444", "#8b5cf6", "#10b981"]
const isFinitePoint = (value) => typeof value === "number" && Number.isFinite(value)

function drawLine({points, series, unit, thresholds = []}) {
  const lines = Array.isArray(series) && series.length > 0 ? series : [{name: null, points: points || []}]
  const allPoints = [...lines.flatMap((entry) => entry.points), ...thresholds.map((line) => line.value)].filter(isFinitePoint)
  const low = Math.min(...allPoints, 0)
  const high = Math.max(...allPoints, low + 1e-9)
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg")
  svg.setAttribute("viewBox", "0 0 100 40")
  svg.setAttribute("preserveAspectRatio", "none")
  lines.forEach((entry, lineIndex) => {
    const color = SERIES_COLORS[lineIndex % SERIES_COLORS.length]
    const segments = [[]]
    entry.points.forEach((value, index) => {
      if (!isFinitePoint(value)) {
        if (segments[segments.length - 1].length > 0) segments.push([])
        return
      }
      const x = (index / Math.max(entry.points.length - 1, 1)) * 100
      const y = 40 - ((value - low) / (high - low)) * 40
      segments[segments.length - 1].push({x, y})
    })
    for (const segment of segments) {
      if (segment.length === 0) continue
      if (segment.length === 1) {
        const dot = document.createElementNS(svg.namespaceURI, "circle")
        dot.setAttribute("cx", String(segment[0].x))
        dot.setAttribute("cy", String(segment[0].y))
        dot.setAttribute("r", "1.5")
        dot.setAttribute("style", `fill: ${color}`)
        svg.append(dot)
      } else {
        const line = document.createElementNS(svg.namespaceURI, "polyline")
        line.setAttribute("points", segment.map((point) => `${point.x},${point.y}`).join(" "))
        line.setAttribute("style", `stroke: ${color}`)
        svg.append(line)
      }
    }
  })
  for (const {value, severity} of thresholds) {
    const y = 40 - ((value - low) / (high - low)) * 40
    const rule = document.createElementNS(svg.namespaceURI, "line")
    rule.setAttribute("x1", "0")
    rule.setAttribute("x2", "100")
    rule.setAttribute("y1", String(y))
    rule.setAttribute("y2", String(y))
    rule.setAttribute("class", "threshold")
    rule.setAttribute("style", `stroke: var(--${severity || "muted"})`)
    svg.append(rule)
  }
  const range = [low, high].map(readableValue).join(" to ")
  const legend = lines.length > 1
    ? [element("ul", {class: "legend"}, ...lines.map((entry, index) =>
      element("li", {},
        element("i", {style: `background: ${SERIES_COLORS[index % SERIES_COLORS.length]}`}),
        entry.name)))]
    : []
  const thresholdKey = thresholds.length > 0 ? [thresholdLegend(thresholds)] : []
  return element("div", {class: "line"}, svg, ...legend, ...thresholdKey, element("p", {class: "note"}, [range, unit].filter(Boolean).join(" ")))
}

export function element(tag, attributes = {}, ...children) {
  const node = document.createElement(tag)
  for (const [name, value] of Object.entries(attributes)) node.setAttribute(name, value)
  node.append(...children)
  return node
}
