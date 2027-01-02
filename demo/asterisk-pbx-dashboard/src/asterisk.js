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

export function parseEffectiveFilters(query) {
  const text = typeof query === "string" ? query : ""
  const timeMatch = text.match(/(?:^|\s)time:([^\s]+)/)
  const hostMatch = text.match(/(?:^|\s)target_device_ip:(?:"([^"]*)"|([^\s]+))/)
  const checkMatch = text.match(/(?:^|\s)tags\.check:(?:"([^"]*)"|([^\s]+))/)

  const rawTime = timeMatch?.[1] || "last_1h"
  const rawHost = hostMatch?.[1] ?? hostMatch?.[2] ?? ""
  const rawCheck = checkMatch?.[1] ?? checkMatch?.[2] ?? ""

  return {
    timeRange: rawTime,
    hostFilter: rawHost || "all",
    checkFilter: CHECK_MODES.includes(rawCheck) ? rawCheck : "all",
  }
}

function escapeQuotes(value) {
  return String(value).replace(/["\\]/g, "")
}

export function extractTags(row) {
  if (!row || typeof row !== "object") return {}
  const raw = row.tags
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
  if (!row || typeof row !== "object") return ""
  return typeof row.target_device_ip === "string" ? row.target_device_ip.trim() : ""
}

function rowHostKey(row) {
  return extractHost(row) || (typeof row?.uid === "string" ? row.uid.trim() : "") || "unknown"
}

export function extractDeviceLabel(row) {
  const tags = extractTags(row)
  const ip = extractHost(row)
  const uid = typeof row?.uid === "string" ? row.uid.trim() : ""
  const name = tags.host || uid || ip || "unknown"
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

const MONITORED_FRAME_IDS = Object.freeze([
  "probe_health",
  "sip_rtt",
  "ari_endpoints",
  "ari_endpoints_total",
])

function isSupportedCheck(row) {
  const check = extractTags(row).check || ""
  return CHECK_MODES.includes(check)
}

function matchesFilter(row, hostFilter, checkFilter) {
  const host = extractHost(row)
  const tags = extractTags(row)
  const check = tags.check || ""
  if (hostFilter && hostFilter !== "all" && host !== hostFilter) return false
  if (checkFilter && checkFilter !== "all" && check !== checkFilter) return false
  return true
}

function matchesProbeFilter(row, hostFilter, checkFilter) {
  if (!isSupportedCheck(row)) return false
  return matchesFilter(row, hostFilter, checkFilter)
}

export function summarizeFrameHealth(framesById = {}) {
  const staleFrames = []
  const errorFrames = []

  for (const id of MONITORED_FRAME_IDS) {
    const frame = framesById?.[id]
    if (!frame || typeof frame !== "object") continue
    const rows = Array.isArray(frame.results)
      ? frame.results
      : Array.isArray(frame.rows)
        ? frame.rows
        : []
    const hasRows = rows.length > 0 || (typeof frame.row_count === "number" && frame.row_count > 0)
    const isError = frame.status === "error"
    const isStale = frame.stale === true
    if (!isError && !isStale) continue

    const reason =
      (typeof frame.error === "string" && frame.error.trim()) ||
      (typeof frame.stale_reason === "string" && frame.stale_reason.trim()) ||
      (isStale ? "frame_refresh_failed" : "query_failed")

    const entry = {
      id,
      reason,
      refreshedAt: typeof frame.refreshed_at === "string" ? frame.refreshed_at : null,
      checkedAt: typeof frame.checked_at === "string" ? frame.checked_at : null,
      hasRows,
    }

    if (isStale || (isError && hasRows)) {
      staleFrames.push(entry)
    } else {
      errorFrames.push(entry)
    }
  }

  return {
    staleFrames,
    errorFrames,
    hasStale: staleFrames.length > 0,
    hasErrors: errorFrames.length > 0,
    hasIssue: staleFrames.length > 0 || errorFrames.length > 0,
  }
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
  const supportedProbeRows = probeRows.filter(isSupportedCheck)
  const supportedRttRows = rttRows.filter(isSupportedCheck)
  const allRows = [...supportedProbeRows, ...supportedRttRows, ...onlineRows, ...totalRows]
  const hostSet = new Set(allRows.map(extractHost).filter(Boolean))
  if (hostFilter && hostFilter !== "all") hostSet.add(hostFilter)
  const hostOptions = Array.from(hostSet).sort()
  const checkOptions = CHECK_MODES

  const fProbe = supportedProbeRows.filter((r) => matchesProbeFilter(r, hostFilter, checkFilter))
  const fRtt = supportedRttRows.filter((r) => matchesProbeFilter(r, hostFilter, checkFilter))
  const fOnline = onlineRows.filter((r) => matchesFilter(r, hostFilter, "all"))
  const fTotal = totalRows.filter((r) => matchesFilter(r, hostFilter, "all"))

  // Latest probe health per host + check
  const latestProbes = latestByKey(fProbe, (r) => {
    const tags = extractTags(r)
    return `${rowHostKey(r)}|${tags.check || "unknown"}`
  })
  const probesUp = latestProbes.filter((r) => (toNumber(r.value, 0) || 0) >= 1).length
  const probesTotal = latestProbes.length

  // RTT rows indexed by host + check + observation timestamp, plus latest per probe for RTT-only rows
  const rttByProbeTs = new Map()
  for (const r of fRtt) {
    const ts = parseTimestampMs(r.timestamp)
    if (ts > 0) {
      const key = `${rowHostKey(r)}|${extractTags(r).check || "unknown"}|${ts}`
      rttByProbeTs.set(key, r)
    }
  }

  const latestRttByProbe = new Map()
  for (const r of latestByKey(fRtt, (row) => `${rowHostKey(row)}|${extractTags(row).check || "unknown"}`)) {
    latestRttByProbe.set(`${rowHostKey(r)}|${extractTags(r).check || "unknown"}`, r)
  }

  // Latest RTT stats + chronological sparkline points
  const rttPoints = fRtt
    .map((r) => ({
      ts: parseTimestampMs(r.timestamp),
      timestamp: r.timestamp,
      value: toNumber(r.value, null),
      host: rowHostKey(r),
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
  const latestOnline = latestByKey(fOnline, (r) => rowHostKey(r))
  const latestTotal = latestByKey(fTotal, (r) => rowHostKey(r))
  const endpointsOnline =
    latestOnline.length > 0
      ? latestOnline.reduce((sum, r) => sum + (toNumber(r.value, 0) || 0), 0)
      : null
  const endpointsTotal =
    latestTotal.length > 0
      ? latestTotal.reduce((sum, r) => sum + (toNumber(r.value, 0) || 0), 0)
      : null

  // Detailed probe status table rows
  const probeKeys = new Set([
    ...latestProbes.map((r) => `${rowHostKey(r)}|${extractTags(r).check || "unknown"}`),
    ...Array.from(latestRttByProbe.keys()),
  ])
  const probeMap = new Map()
  for (const r of latestProbes) {
    probeMap.set(`${rowHostKey(r)}|${extractTags(r).check || "unknown"}`, r)
  }

  const tableRows = Array.from(probeKeys)
    .map((key) => {
      const pRow = probeMap.get(key)
      const pTs = pRow ? parseTimestampMs(pRow.timestamp) : 0
      const rRow = pRow
        ? (pTs > 0 ? rttByProbeTs.get(`${key}|${pTs}`) || null : null)
        : latestRttByProbe.get(key) || null
      const base = pRow || rRow
      const pTags = extractTags(pRow)
      const rTags = extractTags(rRow)
      const upVal = pRow ? toNumber(pRow.value, null) : null
      const rttVal = rRow ? toNumber(rRow.value, null) : null
      const ts = pRow ? pRow.timestamp : rRow?.timestamp
      let rttState = "normal"
      if (rttVal !== null) {
        if (rttVal >= critMs) rttState = "critical"
        else if (rttVal >= warnMs) rttState = "warning"
      }
      return {
        key,
        host: rowHostKey(base),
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

  return {
    hostOptions,
    checkOptions,
    probesUp,
    probesTotal,
    latestRtt,
    avgRtt,
    endpointsOnline,
    endpointsTotal,
    rttPoints,
    tableRows,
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
  const maxY = Math.max(maxData * 1.15, warnMs * 1.1, critMs * 1.1, 20)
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
    warnY: yOf(warnMs),
    critY: yOf(critMs),
  }
}
