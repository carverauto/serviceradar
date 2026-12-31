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

export function buildWallboardViewModel(accounts, overagePeriods, interfaces) {
  const safeAccounts = Array.isArray(accounts) ? accounts : []
  const safePeriods = Array.isArray(overagePeriods) ? overagePeriods : []
  const safeInterfaces = Array.isArray(interfaces) ? interfaces : []

  const totalCommitmentBps = safeAccounts.reduce(
    (sum, a) => sum + Math.max(0, Number(a?.commitment_bps || 0)),
    0,
  )
  const totalBillableP95Bps = safePeriods.reduce(
    (sum, p) => sum + Math.max(0, Number(p?.p95_billable_bps || 0)),
    0,
  )
  const totalOverageBps = safePeriods.reduce(
    (sum, p) => sum + Math.max(0, Number(p?.overage_bps || 0)),
    0,
  )
  const totalTransferBytes = safePeriods.reduce(
    (sum, p) => sum + Math.max(0, Number(p?.total_in_bytes || 0)) + Math.max(0, Number(p?.total_out_bytes || 0)),
    0,
  )

  const totalInterfaceCapacityBps = safeInterfaces.reduce(
    (sum, i) => sum + Math.max(0, Number(i?.speed_bps || i?.capacity_bps || 0)),
    0,
  )
  const upInterfaces = safeInterfaces.filter(
    (i) => String(i?.oper_status || i?.status || "").toLowerCase() === "up",
  ).length

  const cdrDenominator = totalCommitmentBps > 0 ? totalCommitmentBps : totalInterfaceCapacityBps
  const cdrUtilizationPct =
    cdrDenominator > 0 ? Math.min(100, (totalBillableP95Bps / cdrDenominator) * 100) : 0
  const capacityUtilizationPct =
    totalInterfaceCapacityBps > 0
      ? Math.min(100, (totalBillableP95Bps / totalInterfaceCapacityBps) * 100)
      : 0

  const overageBars = safePeriods.map((p) => {
    const commit = Math.max(0, Number(p?.commitment_bps || 0))
    const p95 = Math.max(0, Number(p?.p95_billable_bps || 0))
    const overage = Math.max(0, Number(p?.overage_bps || 0))
    const pctOfCommit = commit > 0 ? Number(((p95 / commit) * 100).toFixed(1)) : 0
    return {
      accountName: String(p?.account_name || p?.billing_account_id || "Account"),
      p95BillableBps: p95,
      commitmentBps: commit,
      overageBps: overage,
      pctOfCommit,
    }
  })

  return {
    activeAccounts: safeAccounts.length,
    overageCount: safePeriods.length,
    totalCommitmentBps,
    totalBillableP95Bps,
    totalOverageBps,
    totalTransferBytes,
    totalInterfaceCapacityBps,
    interfaceCount: safeInterfaces.length,
    upInterfaces,
    cdrGauge: gaugeArcPath(cdrUtilizationPct),
    capacityGauge: gaugeArcPath(capacityUtilizationPct),
    overageBars,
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
