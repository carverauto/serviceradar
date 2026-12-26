// Simple renderers for the panels of a mobile view that are not maps. They show
// the author which rows and fields a panel uses; the phone draws them better.

import {fieldValue, readableName, readableValue, toNumber} from "./mobile-data.js"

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

  switch (panel.visual_type) {
    case "stat":
    case "count":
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
          }
        }),
      }
    case "bar":
    case "category":
      return {
        kind: "bars",
        items: rows.slice(0, MAX_ROWS).map((row) => ({
          label: readableValue(fieldValue(row, labelField)),
          value: toNumber(fieldValue(row, valueField)) ?? 0,
          text: withUnit(fieldValue(row, valueField)),
        })),
      }
    case "line":
    case "area": {
      const seriesFields = Array.isArray(binding.series_fields) ? binding.series_fields : []
      if (seriesFields.length > 0) {
        const series = seriesFields
          .map((entry) => ({
            name: entry.label || readableName(entry.field),
            points: rows.map((row) => toNumber(fieldValue(row, entry.field))),
          }))
          .filter((entry) => entry.points.some((value) => value !== null))
        return series.length > 0 ? {kind: "line", unit, series} : {kind: "empty"}
      }
      const points = rows.map((row) => toNumber(fieldValue(row, valueField))).filter((value) => value !== null)
      return points.length > 0 ? {kind: "line", unit, points} : {kind: "empty"}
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
        rows: rows.slice(0, MAX_ROWS).map((row) => columns.map((column) => readableValue(fieldValue(row, column.field)))),
      }
    }
  }
}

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

export function drawContent(content) {
  switch (content.kind) {
    case "value": return element("p", {class: "value"}, content.text)
    case "kpi_grid":
      return element("div", {class: "kpi-grid"}, ...content.items.map(({label, text, caption}) =>
        element("div", {class: "kpi-card"},
          element("span", {class: "kpi-label"}, label),
          element("strong", {class: "kpi-value"}, text),
          ...(caption ? [element("span", {class: "note"}, caption)] : []))))
    case "bars": return drawBars(content)
    case "line": return drawLine(content)
    case "list":
      return element("ul", {class: "list"}, ...content.items.map(({label, text}) =>
        element("li", {}, element("span", {}, label), element("strong", {}, text))))
    case "table":
      return element("div", {class: "scroll"}, element("table", {},
        element("tr", {}, ...content.columns.map((column) => element("th", {}, column))),
        ...content.rows.map((row) => element("tr", {}, ...row.map((cell) => element("td", {}, cell))))))
    default: return element("p", {class: "note"}, "No data")
  }
}

function drawBars({items}) {
  const largest = Math.max(...items.map((item) => Math.abs(item.value)), 1e-9)
  return element("ul", {class: "bars"}, ...items.map(({label, value, text}) => {
    const bar = element("i", {})
    bar.style.width = `${(Math.abs(value) / largest) * 100}%`
    return element("li", {}, element("span", {}, label), element("strong", {}, text), bar)
  }))
}

const SERIES_COLORS = ["var(--brand)", "#0ea5e9", "#f59e0b", "#ef4444", "#8b5cf6", "#10b981"]

function drawLine({points, series, unit}) {
  const lines = Array.isArray(series) && series.length > 0 ? series : [{name: null, points: points || []}]
  const allPoints = lines.flatMap((entry) => entry.points).filter((value) => value !== null)
  const low = Math.min(...allPoints, 0)
  const high = Math.max(...allPoints, low + 1e-9)
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg")
  svg.setAttribute("viewBox", "0 0 100 40")
  svg.setAttribute("preserveAspectRatio", "none")
  lines.forEach((entry, lineIndex) => {
    const segments = [[]]
    entry.points.forEach((value, index) => {
      if (value === null) {
        if (segments[segments.length - 1].length > 0) segments.push([])
        return
      }
      segments[segments.length - 1].push(`${(index / Math.max(entry.points.length - 1, 1)) * 100},${40 - ((value - low) / (high - low)) * 40}`)
    })
    for (const segment of segments.filter((points) => points.length > 0)) {
      const line = document.createElementNS(svg.namespaceURI, "polyline")
      line.setAttribute("points", segment.join(" "))
      line.setAttribute("style", `stroke: ${SERIES_COLORS[lineIndex % SERIES_COLORS.length]}`)
      svg.append(line)
    }
  })
  const range = [low, high].map(readableValue).join(" to ")
  const legend = lines.length > 1
    ? [element("ul", {class: "legend"}, ...lines.map((entry, index) =>
      element("li", {},
        element("i", {style: `background: ${SERIES_COLORS[index % SERIES_COLORS.length]}`}),
        entry.name)))]
    : []
  return element("div", {class: "line"}, svg, ...legend, element("p", {class: "note"}, [range, unit].filter(Boolean).join(" ")))
}

export function element(tag, attributes = {}, ...children) {
  const node = document.createElement(tag)
  for (const [name, value] of Object.entries(attributes)) node.setAttribute(name, value)
  node.append(...children)
  return node
}
