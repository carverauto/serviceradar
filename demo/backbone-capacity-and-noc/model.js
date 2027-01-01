const BUCKET_SECONDS = 300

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

function exactP95(values) {
  if (!Array.isArray(values) || values.length === 0) return 0
  const sorted = [...values].map((v) => Math.max(0, Number(v) || 0)).sort((a, b) => a - b)
  const rank = Math.ceil(0.95 * sorted.length)
  const idx = Math.max(0, Math.min(sorted.length - 1, rank - 1))
  return Math.round(sorted[idx])
}

function interfaceIdentityKey(row) {
  const dev = String(row?.device_id || row?.device_uid || row?.uid || "").trim()
  const iface = String(row?.interface_uid || "").trim()
  if (dev && iface) return `${dev}:${iface}`
  if (row?.port_key) return String(row.port_key).trim()
  return ""
}

function selectCurrentPeriods(accounts, periods) {
  const activeIds = new Set(accounts.map((a) => a?.id).filter(Boolean))
  const activeNames = new Set(accounts.map((a) => a?.name).filter(Boolean))
  const filterByAccounts = activeIds.size > 0 || activeNames.size > 0

  const latestByAccount = new Map()
  for (const period of periods) {
    const accountId = period?.billing_account_id
    const accountName = period?.account_name
    const key = accountId || accountName
    if (!key) continue

    if (filterByAccounts) {
      const matchesId = accountId && activeIds.has(accountId)
      const matchesName = accountName && activeNames.has(accountName)
      if (!matchesId && !matchesName) continue
    }

    const periodTs = Math.max(parseTimeMs(period?.period_end), parseTimeMs(period?.period_start))
    const prev = latestByAccount.get(key)
    if (!prev || periodTs > prev.ts) {
      latestByAccount.set(key, { ts: periodTs, period })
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

export function buildBackboneRollup(backboneInput) {
  if (
    backboneInput &&
    !Array.isArray(backboneInput) &&
    Array.isArray(backboneInput.links) &&
    backboneInput.combined
  ) {
    const links = backboneInput.links.map((link) => ({
      portKey: String(link.port_key || link.portKey || ""),
      nowInBps: Math.max(0, Number(link.now_in_bps ?? link.nowInBps ?? 0)),
      nowOutBps: Math.max(0, Number(link.now_out_bps ?? link.nowOutBps ?? 0)),
      avgInBps: Math.max(0, Number(link.avg_in_bps ?? link.avgInBps ?? 0)),
      avgOutBps: Math.max(0, Number(link.avg_out_bps ?? link.avgOutBps ?? 0)),
      maxInBps: Math.max(0, Number(link.max_in_bps ?? link.maxInBps ?? 0)),
      maxOutBps: Math.max(0, Number(link.max_out_bps ?? link.maxOutBps ?? 0)),
      p95BillableBps: Math.max(0, Number(link.p95_billable_bps ?? link.p95BillableBps ?? 0)),
      totalInBytes: Math.max(0, Number(link.total_in_bytes ?? link.totalInBytes ?? 0)),
      totalOutBytes: Math.max(0, Number(link.total_out_bytes ?? link.totalOutBytes ?? 0)),
      series: Array.isArray(link.series) ? link.series : [],
    }))
    const c = backboneInput.combined
    return {
      links,
      series: Array.isArray(backboneInput.series) ? backboneInput.series : [],
      dualAxisPoints: Array.isArray(backboneInput.dual_axis_points) ? backboneInput.dual_axis_points : [],
      combined: {
        nowInBps: Math.max(0, Number(c.now_in_bps ?? c.nowInBps ?? 0)),
        nowOutBps: Math.max(0, Number(c.now_out_bps ?? c.nowOutBps ?? 0)),
        avgInBps: Math.max(0, Number(c.avg_in_bps ?? c.avgInBps ?? 0)),
        avgOutBps: Math.max(0, Number(c.avg_out_bps ?? c.avgOutBps ?? 0)),
        maxInBps: Math.max(0, Number(c.max_in_bps ?? c.maxInBps ?? 0)),
        maxOutBps: Math.max(0, Number(c.max_out_bps ?? c.maxOutBps ?? 0)),
        p95BillableBps: Math.max(0, Number(c.p95_billable_bps ?? c.p95BillableBps ?? 0)),
        totalInBytes: Math.max(0, Number(c.total_in_bytes ?? c.totalInBytes ?? 0)),
        totalOutBytes: Math.max(0, Number(c.total_out_bytes ?? c.totalOutBytes ?? 0)),
      },
    }
  }

  const rows = Array.isArray(backboneInput) ? backboneInput : []
  const byBucketAndPort = new Map()
  const dualByBucket = new Map()
  const portKeys = new Set()

  for (const row of rows) {
    const portKey = interfaceIdentityKey(row)
    const tsMs = parseTimeMs(row?.timestamp ?? row?.time)
    if (!portKey || tsMs <= 0) continue

    const bucketSec = Math.floor(tsMs / 1000 / BUCKET_SECONDS) * BUCKET_SECONDS
    portKeys.add(portKey)

    const key = `${bucketSec}|${portKey}`
    const acc = byBucketAndPort.get(key) || {
      bucketSec,
      portKey,
      inSum: 0,
      inCount: 0,
      outSum: 0,
      outCount: 0,
    }

    const inBps = row?.in_bps
    const outBps = row?.out_bps
    if (typeof inBps === "number" && Number.isFinite(inBps)) {
      acc.inSum += Math.max(0, inBps)
      acc.inCount += 1
    }
    if (typeof outBps === "number" && Number.isFinite(outBps)) {
      acc.outSum += Math.max(0, outBps)
      acc.outCount += 1
    }

    const metricName = String(row?.metric_name || "").split("::")[0]
    const metricVal = Number(row?.value)
    if (Number.isFinite(metricVal) && metricVal >= 0) {
      if (metricName === "ifHCInOctets" || metricName === "ifInOctets") {
        acc.inSum += metricVal * 8
        acc.inCount += 1
      } else if (metricName === "ifHCOutOctets" || metricName === "ifOutOctets") {
        acc.outSum += metricVal * 8
        acc.outCount += 1
      }
    }

    byBucketAndPort.set(key, acc)

    const dualAcc = dualByBucket.get(bucketSec) || {
      bucketSec,
      errorsPerSec: 0,
      discardsPerSec: 0,
    }
    dualAcc.errorsPerSec +=
      Math.max(0, Number(row?.in_errors_per_sec || 0)) +
      Math.max(0, Number(row?.out_errors_per_sec || 0))
    dualAcc.discardsPerSec +=
      Math.max(0, Number(row?.in_discards_per_sec || 0)) +
      Math.max(0, Number(row?.out_discards_per_sec || 0))

    if (Number.isFinite(metricVal) && metricVal >= 0) {
      if (metricName === "ifInErrors" || metricName === "ifOutErrors") {
        dualAcc.errorsPerSec += metricVal
      } else if (metricName === "ifInDiscards" || metricName === "ifOutDiscards") {
        dualAcc.discardsPerSec += metricVal
      }
    }
    dualByBucket.set(bucketSec, dualAcc)
  }

  const bucketSet = new Set([...byBucketAndPort.values()].map((e) => e.bucketSec))
  const sortedBuckets = [...bucketSet].sort((a, b) => a - b)
  const latestBucket = sortedBuckets.length > 0 ? sortedBuckets[sortedBuckets.length - 1] : null
  const sortedPorts = [...portKeys].sort()

  const perLinkSeries = new Map(sortedPorts.map((p) => [p, []]))
  const combinedSeries = []
  const dualAxisPoints = []

  for (const bucketSec of sortedBuckets) {
    let sumIn = 0
    let sumOut = 0
    let observed = 0
    const iso = new Date(bucketSec * 1000).toISOString()

    for (const portKey of sortedPorts) {
      const entry = byBucketAndPort.get(`${bucketSec}|${portKey}`)
      if (entry && (entry.inCount > 0 || entry.outCount > 0)) {
        const meanIn = entry.inCount > 0 ? entry.inSum / entry.inCount : 0
        const meanOut = entry.outCount > 0 ? entry.outSum / entry.outCount : 0
        sumIn += meanIn
        sumOut += meanOut
        observed += 1
        perLinkSeries.get(portKey).push({
          bucket_start: bucketSec,
          timestamp: iso,
          in_bps: Math.round(meanIn),
          out_bps: Math.round(meanOut),
        })
      }
    }

    if (observed > 0) {
      const roundedIn = Math.round(sumIn)
      const roundedOut = Math.round(sumOut)
      combinedSeries.push({
        bucket_start: bucketSec,
        timestamp: iso,
        in_bps: roundedIn,
        out_bps: roundedOut,
        selected_bps: Math.max(roundedIn, roundedOut),
      })

      const dual = dualByBucket.get(bucketSec) || { errorsPerSec: 0, discardsPerSec: 0 }
      dualAxisPoints.push({
        bucket_start: bucketSec,
        timestamp: iso,
        inBps: roundedIn,
        outBps: roundedOut,
        errorsPerSec: Number(dual.errorsPerSec.toFixed(4)),
        discardsPerSec: Number(dual.discardsPerSec.toFixed(4)),
      })
    }
  }

  const summarizeSeries = (series, alignToBucket) => {
    const inVals = series.map((p) => p.in_bps)
    const outVals = series.map((p) => p.out_bps)
    const selVals = series.map((p) => Math.max(p.in_bps, p.out_bps))
    const latestPoint = alignToBucket !== null ? series.find((p) => p.bucket_start === alignToBucket) : null
    const avg = (vals) => (vals.length > 0 ? Math.round(vals.reduce((a, b) => a + b, 0) / vals.length) : 0)
    const totalBytes = (vals) => Math.round(vals.reduce((sum, bps) => sum + (bps * BUCKET_SECONDS) / 8, 0))

    return {
      nowInBps: latestPoint ? latestPoint.in_bps : 0,
      nowOutBps: latestPoint ? latestPoint.out_bps : 0,
      avgInBps: avg(inVals),
      avgOutBps: avg(outVals),
      maxInBps: inVals.length > 0 ? Math.max(...inVals) : 0,
      maxOutBps: outVals.length > 0 ? Math.max(...outVals) : 0,
      p95BillableBps: exactP95(selVals),
      totalInBytes: totalBytes(inVals),
      totalOutBytes: totalBytes(outVals),
    }
  }

  const links = sortedPorts.map((portKey) => {
    const series = perLinkSeries.get(portKey) || []
    return {
      portKey,
      ...summarizeSeries(series, latestBucket),
      series,
    }
  })

  return {
    links,
    series: combinedSeries,
    dualAxisPoints,
    combined: summarizeSeries(combinedSeries, latestBucket),
  }
}

export function buildSensorTiles(sensorRows) {
  const rows = Array.isArray(sensorRows) ? sensorRows : []
  const latestByKey = new Map()

  for (const row of rows) {
    const deviceId = String(row?.device_id || row?.uid || "").trim()
    const metricName = String(row?.metric_name || "").trim()
    const value = Number(row?.value)
    if (!deviceId || !metricName || !Number.isFinite(value)) continue

    const phase = String(row?.metadata?.power_phase || row?.phase || "total").trim()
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

export function buildWallboardViewModel(
  accounts,
  billingPeriods,
  interfaces,
  backboneInput = [],
  sensorRows = [],
) {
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

  const backbone = buildBackboneRollup(backboneInput)
  const sensorTiles = buildSensorTiles(sensorRows)

  const displayedLinkKeys = new Set(backbone.links.map((l) => l.portKey).filter(Boolean))
  const scopedInterfaces =
    displayedLinkKeys.size > 0
      ? safeInterfaces.filter((i) => displayedLinkKeys.has(interfaceIdentityKey(i)))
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
    displayedLinkKeys.size > 0 ? backbone.combined.p95BillableBps : totalBillableP95Bps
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
