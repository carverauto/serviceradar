export function exactP95(values) {
  if (!Array.isArray(values) || values.length === 0) return 0
  const sorted = [...values].map(Number).filter(Number.isFinite).sort((a, b) => a - b)
  if (sorted.length === 0) return 0
  const n = sorted.length
  const rank = Math.floor((95 * n + 99) / 100)
  const index = Math.max(0, Math.min(n - 1, rank - 1))
  return Math.round(sorted[index])
}

export function summarizeBackboneSeries(series) {
  const rows = Array.isArray(series) ? series : []
  if (rows.length === 0) {
    return { nowInBps: 0, nowOutBps: 0, avgInBps: 0, maxInBps: 0, p95InBps: 0, totalBytes: 0 }
  }
  const ins = rows.map((r) => Number(r.in_bps || 0))
  const outs = rows.map((r) => Number(r.out_bps || 0))
  const last = rows[rows.length - 1]
  const totalBytes = rows.reduce((acc, r) => acc + Math.floor(((Number(r.in_bps || 0) + Number(r.out_bps || 0)) * 300) / 8), 0)

  return {
    nowInBps: Math.round(Number(last.in_bps || 0)),
    nowOutBps: Math.round(Number(last.out_bps || 0)),
    avgInBps: Math.round(ins.reduce((a, b) => a + b, 0) / ins.length),
    maxInBps: Math.round(Math.max(...ins)),
    p95InBps: exactP95(ins),
    totalBytes,
  }
}

export function gaugeArcPath(percent, radius = 40) {
  const clamped = Math.max(0, Math.min(100, Number(percent) || 0))
  const angle = Math.PI * (1 - clamped / 100)
  const x = 50 + radius * Math.cos(angle)
  const y = 50 - radius * Math.sin(angle)
  return {
    percent: clamped,
    endX: Number(x.toFixed(2)),
    endY: Number(y.toFixed(2)),
  }
}

export function formatBps(bps) {
  const val = Number(bps || 0)
  if (val >= 1e9) return `${(val / 1e9).toFixed(2)} Gbps`
  if (val >= 1e6) return `${(val / 1e6).toFixed(2)} Mbps`
  if (val >= 1e3) return `${(val / 1e3).toFixed(1)} kbps`
  return `${Math.round(val)} bps`
}
