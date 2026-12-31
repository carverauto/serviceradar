const LAYER_ORDER = [
  "utility_meter",
  "ups",
  "ats",
  "busway",
  "rpp",
  "pdu",
  "rack_outlet",
  "device",
]

export function buildPowerNetMap(edges, metrics) {
  const safeEdges = Array.isArray(edges) ? edges : []
  const safeMetrics = Array.isArray(metrics) ? metrics : []
  const loadByDevice = new Map()

  for (const row of safeMetrics) {
    if (!row?.device_id) continue
    const prev = loadByDevice.get(row.device_id) || 0
    if (String(row.metric_name || "").toLowerCase().includes("kw")) {
      loadByDevice.set(row.device_id, prev + Number(row.value || 0))
    }
  }

  const nodeMap = new Map()
  for (const e of safeEdges) {
    for (const [uid, kind, label] of [
      [e.source_uid, e.source_kind, e.source_label || e.source_uid],
      [e.target_uid, e.target_kind, e.target_label || e.target_uid],
    ]) {
      if (!nodeMap.has(uid)) {
        const layer = Math.max(0, LAYER_ORDER.indexOf(kind))
        nodeMap.set(uid, {
          uid,
          kind,
          label,
          layer,
          loadKw: Number((loadByDevice.get(uid) || 0).toFixed(2)),
        })
      }
    }
  }

  const enrichedEdges = safeEdges.map((e) => {
    const targetLoad = loadByDevice.get(e.target_uid) || 0
    const rated = Number(e.rated_kw || 0)
    const utilizationPct = rated > 0 ? Math.min(100, (targetLoad / rated) * 100) : 0
    return {
      ...e,
      utilizationPct: Number(utilizationPct.toFixed(1)),
      state: utilizationPct >= 90 ? "critical" : utilizationPct >= 75 ? "warning" : "ok",
    }
  })

  return {
    nodes: [...nodeMap.values()].sort((a, b) => a.layer - b.layer || a.uid.localeCompare(b.uid)),
    edges: enrichedEdges,
  }
}

export function phaseImbalancePct(currents) {
  const vals = (Array.isArray(currents) ? currents : []).map(Number).filter((v) => Number.isFinite(v) && v >= 0)
  if (vals.length < 2) return 0
  const mean = vals.reduce((a, b) => a + b, 0) / vals.length
  if (mean <= 0) return 0
  const maxDev = Math.max(...vals.map((v) => Math.abs(v - mean)))
  return Number(((maxDev / mean) * 100).toFixed(2))
}
