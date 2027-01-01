const EMPTY_SUMMARY = {
  nowInBps: 0,
  nowOutBps: 0,
  avgInBps: 0,
  avgOutBps: 0,
  maxInBps: 0,
  maxOutBps: 0,
  p95BillableBps: 0,
  totalInBytes: 0,
  totalOutBytes: 0,
}

export function gaugeArcPath(percent, radius = 40) {
  const clamped = Math.max(0, Math.min(100, Number(percent) || 0))
  const angle = Math.PI * (1 - clamped / 100)
  const x = 50 + radius * Math.cos(angle)
  const y = 50 - radius * Math.sin(angle)
  return {
    percent: Number(clamped.toFixed(1)),
    endX: Number(x.toFixed(2)),
    endY: Number(y.toFixed(2)),
    path: `M ${50 - radius} 50 A ${radius} ${radius} 0 0 1 ${x.toFixed(2)} ${y.toFixed(2)}`,
  }
}

export function isInterfaceUp(iface) {
  const raw = iface?.if_oper_status
  if (typeof raw === "number") return raw === 1
  if (typeof raw === "string") {
    const trimmed = raw.trim().toLowerCase()
    return trimmed === "1" || trimmed === "up"
  }
  return false
}

function parseTimeMs(raw) {
  if (typeof raw === "number" && Number.isFinite(raw)) {
    return raw < 1e12 ? raw * 1000 : raw
  }
  if (typeof raw === "string" && raw.trim() !== "") {
    const parsed = Date.parse(raw)
    return Number.isFinite(parsed) ? parsed : 0
  }
  return 0
}

function interfaceIdentityKey(row) {
  const dev = String(row?.device_uid || row?.device_id || row?.uid || "").trim()
  const iface = String(row?.interface_uid || "").trim()
  if (dev && iface) return `${dev}:${iface}`
  return ""
}

function selectCurrentPeriods(accounts, periods) {
  const activeIds = new Set(accounts.map((a) => a?.id).filter(Boolean))
  if (activeIds.size === 0) return []

  const latestByAccount = new Map()
  for (const period of periods) {
    const accountId = period?.billing_account_id
    if (!accountId || !activeIds.has(accountId)) continue

    const periodTs = Math.max(parseTimeMs(period?.period_end), parseTimeMs(period?.period_start))
    const prev = latestByAccount.get(accountId)
    if (!prev || periodTs > prev.ts) {
      latestByAccount.set(accountId, { ts: periodTs, period })
    }
  }

  return [...latestByAccount.values()]
    .map((entry) => entry.period)
    .sort((a, b) =>
      String(a?.account_name || a?.billing_account_id || "").localeCompare(
        String(b?.account_name || b?.billing_account_id || ""),
      ),
    )
}

function normalizeSummary(summary) {
  if (!summary || typeof summary !== "object") {
    return { ...EMPTY_SUMMARY }
  }
  return {
    nowInBps: Math.max(0, Number(summary.now_in_bps || 0)),
    nowOutBps: Math.max(0, Number(summary.now_out_bps || 0)),
    avgInBps: Math.max(0, Number(summary.avg_in_bps || 0)),
    avgOutBps: Math.max(0, Number(summary.avg_out_bps || 0)),
    maxInBps: Math.max(0, Number(summary.max_in_bps || 0)),
    maxOutBps: Math.max(0, Number(summary.max_out_bps || 0)),
    p95BillableBps: Math.max(0, Number(summary.p95_billable_bps || 0)),
    totalInBytes: Math.max(0, Number(summary.total_in_bytes || 0)),
    totalOutBytes: Math.max(0, Number(summary.total_out_bytes || 0)),
  }
}

function normalizeBucketSeries(series) {
  if (!Array.isArray(series)) return []
  return series
    .filter((p) => p && typeof p.bucket_start === "number" && Number.isFinite(p.bucket_start))
    .map((p) => ({
      bucket_start: p.bucket_start,
      timestamp: p.timestamp || new Date(p.bucket_start * 1000).toISOString(),
      in_bps: Math.max(0, Number(p.in_bps || 0)),
      out_bps: Math.max(0, Number(p.out_bps || 0)),
    }))
    .sort((a, b) => a.bucket_start - b.bucket_start)
}

export function decodeBackboneGroupsResponse(payload) {
  const rows = Array.isArray(payload?.data) ? payload.data : []
  return rows
    .filter((g) => g && typeof g.id === "string" && g.id.trim() !== "")
    .map((g) => {
      const ports = Array.isArray(g.members?.ports)
        ? g.members.ports
            .map((p) => ({
              device_uid: String(p?.device_uid || "").trim(),
              interface_uid: String(p?.interface_uid || "").trim(),
            }))
            .filter((p) => p.device_uid !== "" && p.interface_uid !== "")
        : []
      return {
        id: g.id,
        name: String(g.name || g.id),
        description: g.description ? String(g.description) : "",
        ports,
      }
    })
}

export function decodeBackboneGroupSeriesResponse(payload) {
  const data = payload?.data
  if (!data || typeof data !== "object") {
    return {
      groupId: null,
      groupName: "",
      series: [],
      links: [],
      combined: { ...EMPTY_SUMMARY },
    }
  }

  const links = Array.isArray(data.links)
    ? data.links
        .filter((link) => link && typeof link.port_key === "string" && link.port_key.trim() !== "")
        .map((link) => ({
          portKey: link.port_key.trim(),
          ...normalizeSummary(link),
          series: normalizeBucketSeries(link.series),
        }))
    : []

  return {
    groupId: data.group_id || null,
    groupName: String(data.group_name || ""),
    series: normalizeBucketSeries(data.series),
    links,
    combined: normalizeSummary(data.combined),
  }
}

export function decodeDualAxisResponse(payload) {
  const data = payload?.data
  if (!data || typeof data !== "object" || !Array.isArray(data.points)) {
    return {
      deviceUid: null,
      interfaceUid: null,
      points: [],
    }
  }

  const points = data.points
    .filter((p) => p && parseTimeMs(p.timestamp) > 0)
    .map((p) => ({
      timestamp: String(p.timestamp),
      inBps: Math.max(0, Number(p.in_bps || 0)),
      outBps: Math.max(0, Number(p.out_bps || 0)),
      errorsPerSec: Number(
        (
          Math.max(0, Number(p.in_errors_per_sec || 0)) +
          Math.max(0, Number(p.out_errors_per_sec || 0))
        ).toFixed(4),
      ),
      discardsPerSec: Number(
        (
          Math.max(0, Number(p.in_discards_per_sec || 0)) +
          Math.max(0, Number(p.out_discards_per_sec || 0))
        ).toFixed(4),
      ),
    }))
    .sort((a, b) => parseTimeMs(a.timestamp) - parseTimeMs(b.timestamp))

  return {
    deviceUid: data.device_uid ? String(data.device_uid) : null,
    interfaceUid: data.interface_uid ? String(data.interface_uid) : null,
    points,
  }
}

export function selectPrimaryGroupPort(group, interfaces = []) {
  if (group && Array.isArray(group.ports) && group.ports.length > 0) {
    return group.ports[0]
  }
  const safeInterfaces = Array.isArray(interfaces) ? interfaces : []
  const candidate = safeInterfaces.find(isInterfaceUp) || safeInterfaces[0]
  if (!candidate) return null
  const deviceUid = String(candidate.device_uid || candidate.device_id || candidate.uid || "").trim()
  const interfaceUid = String(candidate.interface_uid || "").trim()
  if (!deviceUid || !interfaceUid) return null
  return { device_uid: deviceUid, interface_uid: interfaceUid }
}

export function buildStackedSeriesGeometry(backbone, dims = {}) {
  const width = dims.width ?? 640
  const height = dims.height ?? 200
  const padX = dims.padX ?? 24
  const padY = dims.padY ?? 16
  const plotW = width - padX * 2
  const halfH = (height - padY * 2) / 2
  const midY = padY + halfH

  const buckets = (backbone?.series || []).map((p) => p.bucket_start)
  if (buckets.length === 0) {
    return { width, height, midY, maxBps: 0, inboundPolygons: [], outboundPolygons: [] }
  }

  const maxBps = Math.max(
    1,
    ...backbone.series.map((p) => Math.max(p.in_bps || 0, p.out_bps || 0)),
  )
  const count = Math.max(buckets.length - 1, 1)

  const linkMaps = (backbone.links || []).map((link) => ({
    portKey: link.portKey,
    byBucket: new Map((link.series || []).map((p) => [p.bucket_start, p])),
  }))

  const inBase = new Array(buckets.length).fill(0)
  const inboundPolygons = linkMaps.map((link) => {
    const topVals = buckets.map((b, i) => inBase[i] + (link.byBucket.get(b)?.in_bps || 0))
    const upperPts = topVals.map((val, i) => {
      const x = padX + (plotW * i) / count
      const y = midY - (val / maxBps) * halfH
      return `${x.toFixed(1)},${y.toFixed(1)}`
    })
    const lowerPts = inBase
      .map((val, i) => {
        const x = padX + (plotW * i) / count
        const y = midY - (val / maxBps) * halfH
        return `${x.toFixed(1)},${y.toFixed(1)}`
      })
      .reverse()
    for (let i = 0; i < buckets.length; i += 1) {
      inBase[i] = topVals[i]
    }
    return { portKey: link.portKey, direction: "in", points: [...upperPts, ...lowerPts].join(" ") }
  })

  const outBase = new Array(buckets.length).fill(0)
  const outboundPolygons = linkMaps.map((link) => {
    const bottomVals = buckets.map((b, i) => outBase[i] + (link.byBucket.get(b)?.out_bps || 0))
    const lowerPts = bottomVals.map((val, i) => {
      const x = padX + (plotW * i) / count
      const y = midY + (val / maxBps) * halfH
      return `${x.toFixed(1)},${y.toFixed(1)}`
    })
    const upperPts = outBase
      .map((val, i) => {
        const x = padX + (plotW * i) / count
        const y = midY + (val / maxBps) * halfH
        return `${x.toFixed(1)},${y.toFixed(1)}`
      })
      .reverse()
    for (let i = 0; i < buckets.length; i += 1) {
      outBase[i] = bottomVals[i]
    }
    return { portKey: link.portKey, direction: "out", points: [...upperPts, ...lowerPts].join(" ") }
  })

  return { width, height, midY, maxBps, inboundPolygons, outboundPolygons }
}

export function buildSensorTiles(sensorRows) {
  const rows = Array.isArray(sensorRows) ? sensorRows : []
  const latestByKey = new Map()

  for (const row of rows) {
    const deviceId = String(row?.device_id || row?.uid || "").trim()
    const metricName = String(row?.metric_name || "").trim()
    const value = Number(row?.value)
    if (!deviceId || !metricName || !Number.isFinite(value)) continue

    const phase = String(row?.metadata?.power_phase || "total").trim()
    const unit = String(row?.metadata?.power_unit || row?.unit || "").trim()
    const key = `${deviceId}|${metricName}|${phase}`
    const ts = parseTimeMs(row?.timestamp ?? row?.time)
    const prev = latestByKey.get(key)
    if (!prev || ts >= prev.ts) {
      latestByKey.set(key, {
        ts,
        id: key,
        deviceId,
        metricName,
        label: String(row?.label || metricName),
        phase,
        unit,
        value: Number(value.toFixed(2)),
        status: classifySensorStatus(metricName, unit, value),
      })
    }
  }

  return [...latestByKey.values()].sort((a, b) => a.id.localeCompare(b.id))
}

function classifySensorStatus(metricName, unit, value) {
  const name = metricName.toLowerCase()
  const u = unit.toLowerCase()
  if (name.includes("rxpower") || name.includes("rx_power") || u === "dbm") {
    if (value < -27) return "critical"
    if (value < -22) return "warning"
    return "ok"
  }
  if (name.includes("temp") || u === "c") {
    if (value >= 75) return "critical"
    if (value >= 60) return "warning"
    return "ok"
  }
  if (name.includes("load") && (u === "pct" || u === "%")) {
    if (value >= 90) return "critical"
    if (value >= 75) return "warning"
    return "ok"
  }
  return "ok"
}

export function buildWallboardViewModel({
  accounts = [],
  billingPeriods = [],
  interfaces = [],
  backboneGroup = null,
  backboneGroupSeries = null,
  dualAxisSeries = null,
  sensorRows = [],
} = {}) {
  const safeAccounts = Array.isArray(accounts) ? accounts : []
  const safePeriods = Array.isArray(billingPeriods) ? billingPeriods : []
  const safeInterfaces = Array.isArray(interfaces) ? interfaces : []

  const currentPeriods = selectCurrentPeriods(safeAccounts, safePeriods)
  const overageHistory = safePeriods.filter((p) => Number(p?.overage_bps || 0) > 0)

  const totalCommitmentBps = safeAccounts.reduce(
    (sum, a) => sum + Math.max(0, Number(a?.commitment_bps || 0)),
    0,
  )
  const totalBillableP95Bps = currentPeriods.reduce(
    (sum, p) => sum + Math.max(0, Number(p?.p95_billable_bps || 0)),
    0,
  )
  const currentOverageBps = currentPeriods.reduce(
    (sum, p) => sum + Math.max(0, Number(p?.overage_bps || 0)),
    0,
  )
  const totalTransferBytes = currentPeriods.reduce(
    (sum, p) =>
      sum + Math.max(0, Number(p?.total_in_bytes || 0)) + Math.max(0, Number(p?.total_out_bytes || 0)),
    0,
  )

  const backbone = backboneGroupSeries || {
    groupId: backboneGroup?.id || null,
    groupName: backboneGroup?.name || "",
    series: [],
    links: [],
    combined: { ...EMPTY_SUMMARY },
  }
  const dualAxis = dualAxisSeries || { deviceUid: null, interfaceUid: null, points: [] }
  const sensorTiles = buildSensorTiles(sensorRows)

  const memberPortKeys = new Set(
    Array.isArray(backboneGroup?.ports) && backboneGroup.ports.length > 0
      ? backboneGroup.ports.map((p) => `${p.device_uid}:${p.interface_uid}`)
      : backbone.links.map((l) => l.portKey).filter(Boolean),
  )

  const scopedInterfaces =
    memberPortKeys.size > 0
      ? safeInterfaces.filter((i) => memberPortKeys.has(interfaceIdentityKey(i)))
      : safeInterfaces

  const totalInterfaceCapacityBps = scopedInterfaces.reduce(
    (sum, i) => sum + Math.max(0, Number(i?.speed_bps || i?.capacity_bps || 0)),
    0,
  )
  const upInterfaces = safeInterfaces.filter(isInterfaceUp).length

  const cdrDenominator = totalCommitmentBps > 0 ? totalCommitmentBps : totalInterfaceCapacityBps
  const cdrUtilizationPct =
    cdrDenominator > 0 ? Math.min(100, (totalBillableP95Bps / cdrDenominator) * 100) : 0

  const capacityDemandBps =
    memberPortKeys.size > 0 ? backbone.combined.p95BillableBps : totalBillableP95Bps
  const capacityUtilizationPct =
    totalInterfaceCapacityBps > 0
      ? Math.min(100, (capacityDemandBps / totalInterfaceCapacityBps) * 100)
      : 0

  const toBar = (p) => {
    const commit = Math.max(0, Number(p?.commitment_bps || 0))
    const p95 = Math.max(0, Number(p?.p95_billable_bps || 0))
    const overage = Math.max(0, Number(p?.overage_bps || 0))
    const pctOfCommit = commit > 0 ? Number(((p95 / commit) * 100).toFixed(1)) : 0
    return {
      accountName: String(p?.account_name || p?.billing_account_id || "Account"),
      periodStart: p?.period_start || null,
      periodEnd: p?.period_end || null,
      p95BillableBps: p95,
      commitmentBps: commit,
      overageBps: overage,
      pctOfCommit,
    }
  }

  return {
    activeAccounts: safeAccounts.length,
    currentPeriodCount: currentPeriods.length,
    overageCount: overageHistory.length,
    totalCommitmentBps,
    totalBillableP95Bps,
    totalOverageBps: currentOverageBps,
    totalTransferBytes,
    totalInterfaceCapacityBps,
    displayedInterfaceCount: scopedInterfaces.length,
    interfaceCount: safeInterfaces.length,
    upInterfaces,
    cdrGauge: gaugeArcPath(cdrUtilizationPct),
    capacityGauge: gaugeArcPath(capacityUtilizationPct),
    currentCdrBars: currentPeriods.map(toBar),
    overageBars: overageHistory.map(toBar),
    backbone,
    dualAxis,
    sensorTiles,
  }
}

export function formatBps(bps) {
  const val = Number(bps || 0)
  if (val >= 1e9) return `${(val / 1e9).toFixed(2)} Gbps`
  if (val >= 1e6) return `${(val / 1e6).toFixed(2)} Mbps`
  if (val >= 1e3) return `${(val / 1e3).toFixed(1)} kbps`
  return `${Math.round(val)} bps`
}

export function formatBytes(bytes) {
  const val = Number(bytes || 0)
  if (val >= 1099511627776) return `${(val / 1099511627776).toFixed(2)} TiB`
  if (val >= 1073741824) return `${(val / 1073741824).toFixed(2)} GiB`
  if (val >= 1048576) return `${(val / 1048576).toFixed(2)} MiB`
  return `${Math.round(val)} B`
}
