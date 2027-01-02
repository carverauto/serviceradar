export const CHECK_MODES = Object.freeze(["sip_wss", "sip_tcp", "ari", "prometheus"])

export const TIME_RANGES = Object.freeze([
  {id: "last_15m", label: "15m"},
  {id: "last_1h", label: "1h"},
  {id: "last_6h", label: "6h"},
  {id: "last_24h", label: "24h"},
])

export function buildSrqlQuery(metricName, timeRange, hostFilter, checkFilter) {
  const parts = [
    "in:timeseries_metrics",
    `metric_name:"${metricName}"`,
    `time:${timeRange || "last_1h"}`,
  ]
  if (hostFilter && hostFilter !== "all") {
    parts.push(`target_device_ip:"${escapeQuotes(hostFilter)}"`)
  }
  if (checkFilter && checkFilter !== "all") {
    parts.push(`tags.check:"${escapeQuotes(checkFilter)}"`)
  }
  parts.push("sort:timestamp:desc", "limit:200")
  return parts.join(" ")
}

function escapeQuotes(value) {
  return String(value).replace(/["\\]/g, "")
}

export function extractTags(row) {
  if (!row || typeof row !== "object") return {}
  const raw = row.tags ?? row.attributes
  if (!raw) return {}
  if (typeof raw === "string") {
    try {
      const parsed = JSON.parse(raw)
      return parsed && typeof parsed === "object" ? parsed : {}
    } catch {
      return {}
    }
  }
  return typeof raw === "object" ? raw : {}
}

export function extractHost(row) {
  if (!row || typeof row !== "object") return "unknown"
  const tags = extractTags(row)
  return (
    row.target_device_ip ||
    tags.host ||
    row.uid ||
    row.device_id ||
    "unknown"
  )
}

export function extractDeviceLabel(row) {
  const tags = extractTags(row)
  const ip = row?.target_device_ip || ""
  const name = tags.host || tags.pbx || row?.uid || row?.device_id || ip || "unknown"
  if (ip && name !== ip) return `${name} (${ip})`
  return name
}

export function toNumber(value, fallback = null) {
  if (typeof value === "number" && Number.isFinite(value)) return value
  if (typeof value === "string" && value.trim() !== "") {
    const parsed = Number(value)
    if (Number.isFinite(parsed)) return parsed
  }
  return fallback
}

export function parseTimestampMs(ts) {
  if (typeof ts === "number" && Number.isFinite(ts)) return ts
  if (typeof ts === "string") {
    const ms = Date.parse(ts)
    if (Number.isFinite(ms)) return ms
  }
  return 0
}

export function formatTimestamp(ts) {
  const ms = parseTimestampMs(ts)
  if (!ms) return "--"
  return new Date(ms).toISOString().replace("T", " ").slice(0, 19) + "Z"
}

export function formatMs(value) {
  const num = toNumber(value, null)
  if (num === null) return "--"
  return num >= 100 ? `${num.toFixed(0)} ms` : `${num.toFixed(1)} ms`
}

function matchesFilter(row, hostFilter, checkFilter) {
  const host = extractHost(row)
  const tags = extractTags(row)
  const check = tags.check || "unknown"
  if (hostFilter && hostFilter !== "all" && host !== hostFilter) return false
  if (checkFilter && checkFilter !== "all" && check !== checkFilter) return false
  return true
}

function latestByKey(rows, keyFn) {
  const map = new Map()
  for (const row of rows) {
    const key = keyFn(row)
    const ts = parseTimestampMs(row.timestamp)
    const existing = map.get(key)
    if (!existing || ts >= parseTimestampMs(existing.timestamp)) {
      map.set(key, row)
    }
  }
  return Array.from(map.values())
}

export function summarizeAsteriskTelemetry({
  probeRows = [],
  rttRows = [],
  onlineRows = [],
  totalRows = [],
  hostFilter = "all",
  checkFilter = "all",
  warnMs = 150,
  critMs = 500,
}) {
  const allRows = [...probeRows, ...rttRows, ...onlineRows, ...totalRows]
  const hostOptions = Array.from(
    new Set(allRows.map(extractHost).filter((h) => h && h !== "unknown")),
  ).sort()

  const detectedChecks = Array.from(
    new Set(
      allRows
        .map((r) => extractTags(r).check)
        .filter((c) => typeof c === "string" && c.length > 0),
    ),
  )
  const checkOptions = Array.from(new Set([...CHECK_MODES, ...detectedChecks]))

  const fProbe = probeRows.filter((r) => matchesFilter(r, hostFilter, checkFilter))
  const fRtt = rttRows.filter((r) => matchesFilter(r, hostFilter, checkFilter))
  const fOnline = onlineRows.filter((r) => matchesFilter(r, hostFilter, "all"))
  const fTotal = totalRows.filter((r) => matchesFilter(r, hostFilter, "all"))

  // Latest probe health per host + check
  const latestProbes = latestByKey(fProbe, (r) => {
    const tags = extractTags(r)
    return `${extractHost(r)}|${tags.check || "unknown"}`
  })
  const probesUp = latestProbes.filter((r) => (toNumber(r.value, 0) || 0) >= 1).length
  const probesTotal = latestProbes.length

  // Latest RTT per host + check
  const rttByProbe = new Map()
  for (const r of latestByKey(fRtt, (row) => `${extractHost(row)}|${extractTags(row).check || "unknown"}`)) {
    rttByProbe.set(`${extractHost(r)}|${extractTags(r).check || "unknown"}`, r)
  }

  // Latest RTT stats + chronological sparkline points
  const rttPoints = fRtt
    .map((r) => ({
      ts: parseTimestampMs(r.timestamp),
      timestamp: r.timestamp,
      value: toNumber(r.value, null),
      host: extractHost(r),
      check: extractTags(r).check || "sip",
    }))
    .filter((p) => p.value !== null)
    .sort((a, b) => a.ts - b.ts)

  const latestRtt = rttPoints.length > 0 ? rttPoints[rttPoints.length - 1].value : null
  const avgRtt =
    rttPoints.length > 0
      ? rttPoints.reduce((sum, p) => sum + p.value, 0) / rttPoints.length
      : null

  // ARI endpoints latest per host
  const latestOnline = latestByKey(fOnline, (r) => extractHost(r))
  const latestTotal = latestByKey(fTotal, (r) => extractHost(r))
  const endpointsOnline =
    latestOnline.length > 0
      ? latestOnline.reduce((sum, r) => sum + (toNumber(r.value, 0) || 0), 0)
      : null
  const endpointsTotal =
    latestTotal.length > 0
      ? latestTotal.reduce((sum, r) => sum + (toNumber(r.value, 0) || 0), 0)
      : null

  // Check mode health summary
  const modeStatus = CHECK_MODES.map((mode) => {
    const modeProbes = latestProbes.filter((r) => extractTags(r).check === mode)
    const up = modeProbes.filter((r) => (toNumber(r.value, 0) || 0) >= 1).length
    const total = modeProbes.length
    let state = "idle"
    if (total > 0) {
      state = up === total ? "up" : up === 0 ? "down" : "degraded"
    }
    return {mode, up, total, state}
  })

  // Detailed probe status table rows
  const probeKeys = new Set([
    ...latestProbes.map((r) => `${extractHost(r)}|${extractTags(r).check || "unknown"}`),
    ...Array.from(rttByProbe.keys()),
  ])
  const probeMap = new Map()
  for (const r of latestProbes) {
    probeMap.set(`${extractHost(r)}|${extractTags(r).check || "unknown"}`, r)
  }

  const tableRows = Array.from(probeKeys)
    .map((key) => {
      const pRow = probeMap.get(key)
      const rRow = rttByProbe.get(key)
      const base = pRow || rRow
      const pTags = extractTags(pRow)
      const rTags = extractTags(rRow)
      const upVal = pRow ? toNumber(pRow.value, null) : null
      const rttVal = rRow ? toNumber(rRow.value, null) : null
      const ts = parseTimestampMs(pRow?.timestamp) >= parseTimestampMs(rRow?.timestamp)
        ? pRow?.timestamp
        : rRow?.timestamp
      let rttState = "normal"
      if (rttVal !== null) {
        if (rttVal >= critMs) rttState = "critical"
        else if (rttVal >= warnMs) rttState = "warning"
      }
      return {
        key,
        host: extractHost(base),
        deviceLabel: extractDeviceLabel(base),
        check: pTags.check || rTags.check || "unknown",
        transport: rTags.transport || pTags.transport || "--",
        statusCode: rTags.status_code ?? pTags.status_code ?? "--",
        rttMs: rttVal,
        rttState,
        up: upVal === null ? null : upVal >= 1,
        timestamp: ts,
      }
    })
    .sort((a, b) => a.host.localeCompare(b.host) || a.check.localeCompare(b.check))

  let overallState = "empty"
  if (probesTotal > 0) {
    if (probesUp === 0) overallState = "down"
    else if (probesUp < probesTotal) overallState = "degraded"
    else if (latestRtt !== null && latestRtt >= critMs) overallState = "down"
    else if (latestRtt !== null && latestRtt >= warnMs) overallState = "degraded"
    else overallState = "healthy"
  }

  return {
    hostOptions,
    checkOptions,
    probesUp,
    probesTotal,
    latestRtt,
    avgRtt,
    endpointsOnline,
    endpointsTotal,
    modeStatus,
    rttPoints,
    tableRows,
    overallState,
  }
}

export function buildSparklineGeometry(points, width, height, warnMs, critMs) {
  const padLeft = 44
  const padRight = 14
  const padTop = 14
  const padBottom = 24
  const innerW = Math.max(10, width - padLeft - padRight)
  const innerH = Math.max(10, height - padTop - padBottom)

  if (!points || points.length === 0) {
    return {empty: true, padLeft, padRight, padTop, padBottom, innerW, innerH}
  }

  const maxData = Math.max(...points.map((p) => p.value), 10)
  const maxY = Math.max(maxData * 1.15, warnMs * 1.1, 20)
  const minY = 0
  const yOf = (val) => padTop + innerH - ((Math.min(Math.max(val, minY), maxY) - minY) / (maxY - minY)) * innerH

  const minTs = points[0].ts
  const maxTs = points[points.length - 1].ts
  const spanTs = maxTs - minTs
  const xOf = (p, idx) => {
    if (points.length === 1) return padLeft + innerW / 2
    if (spanTs > 0) return padLeft + ((p.ts - minTs) / spanTs) * innerW
    return padLeft + (idx / (points.length - 1)) * innerW
  }

  const coords = points.map((p, i) => ({
    x: xOf(p, i),
    y: yOf(p.value),
    value: p.value,
    label: `${p.host} ${p.check}: ${formatMs(p.value)} at ${formatTimestamp(p.timestamp)}`,
  }))

  const linePath = coords
    .map((c, i) => `${i === 0 ? "M" : "L"}${c.x.toFixed(1)},${c.y.toFixed(1)}`)
    .join(" ")

  const areaPath =
    `${linePath} L${coords[coords.length - 1].x.toFixed(1)},${(padTop + innerH).toFixed(1)} ` +
    `L${coords[0].x.toFixed(1)},${(padTop + innerH).toFixed(1)} Z`

  return {
    empty: false,
    padLeft,
    padRight,
    padTop,
    padBottom,
    innerW,
    innerH,
    maxY,
    linePath,
    areaPath,
    coords,
    warnY: warnMs <= maxY ? yOf(warnMs) : null,
    critY: critMs <= maxY ? yOf(critMs) : null,
  }
}
