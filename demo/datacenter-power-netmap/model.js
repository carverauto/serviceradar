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

function isEnergyCounter(name, unit) {
  return (
    unit === "kwh" ||
    unit === "wh" ||
    name.includes("kwh") ||
    name.includes("energy") ||
    name.endsWith("wh")
  )
}

function isDemandMetric(name, unit) {
  if (isEnergyCounter(name, unit)) return false
  if (name.includes("powerfactor") || name.includes("apparent") || unit === "kva" || unit === "va") {
    return false
  }
  return unit === "kw" || unit === "w" || name.includes("kw") || name.includes("watts") || name.includes("power")
}

function isFaultMetric(name) {
  return (
    name.includes("alarm") ||
    name.includes("fault") ||
    name === "upsbatterystatus" ||
    name === "upsoutputsource"
  )
}

function isFaultReading(name, value) {
  if (name === "upsbatterystatus") return value > 2
  if (name === "upsoutputsource") return value === 5 || value === 4
  return value > 0
}

function normalizeKw(value, name, unit) {
  if (unit === "kw" || (name.includes("kw") && !name.includes("kwh"))) {
    return value
  }
  return value / 1000
}

function normalizePhase(raw) {
  const val = String(raw || "").trim().toUpperCase()
  if (val === "A" || val === "L1" || val === "1") return "A"
  if (val === "B" || val === "L2" || val === "2") return "B"
  if (val === "C" || val === "L3" || val === "3") return "C"
  return "total"
}

function normalizeFeed(raw) {
  const val = String(raw || "").trim()
  return val ? val.toLowerCase() : null
}

function resolveSubsystem(row, name) {
  const explicit = String(row?.metadata?.power_subsystem || "").trim().toLowerCase()
  if (explicit) return explicit
  if (name.includes("bypass")) return "bypass"
  if (name.includes("input")) return "input"
  if (name.includes("output")) return "output"
  return null
}

function subsystemTier(subsystem) {
  if (subsystem === "output" || subsystem === "pdu_phase" || subsystem === null) return 1
  if (subsystem === "input") return 2
  if (subsystem === "bypass") return 3
  return 4
}

function sampleTimeMs(row) {
  const raw = row?.timestamp ?? row?.time ?? 0
  if (typeof raw === "number") return raw
  const parsed = Date.parse(String(raw))
  return Number.isFinite(parsed) ? parsed : 0
}

export function buildPowerNetMap(edges, metrics) {
  const safeEdges = Array.isArray(edges) ? edges : []
  const safeMetrics = Array.isArray(metrics) ? metrics : []

  const latestBySeries = new Map()
  for (const row of safeMetrics) {
    if (!row?.device_id || !row?.metric_name) continue
    const phase = normalizePhase(row?.metadata?.power_phase ?? row?.phase)
    const feed = normalizeFeed(row?.metadata?.power_feed ?? row?.feed) || ""
    const seriesKey = `${row.device_id}|${row.metric_name}|${phase}|${feed}`
    const ts = sampleTimeMs(row)
    const prev = latestBySeries.get(seriesKey)
    if (!prev || ts >= prev.ts) {
      latestBySeries.set(seriesKey, { ts, row, phase, feed: feed || null })
    }
  }

  const demandCandidatesByDevice = new Map()
  const faultByDevice = new Map()

  for (const { row, phase, feed } of latestBySeries.values()) {
    const dev = row.device_id
    const name = String(row.metric_name || "").toLowerCase()
    const unit = String(row.metadata?.power_unit || row.unit || "").toLowerCase()
    const val = Number(row.value)
    if (!Number.isFinite(val)) continue

    if (isFaultMetric(name) && isFaultReading(name, val)) {
      faultByDevice.set(dev, true)
      continue
    }

    if (isDemandMetric(name, unit)) {
      const kw = Math.max(0, normalizeKw(val, name, unit))
      const tier = subsystemTier(resolveSubsystem(row, name))
      let list = demandCandidatesByDevice.get(dev)
      if (!list) {
        list = []
        demandCandidatesByDevice.set(dev, list)
      }
      list.push({ name, phase, feed, kw, tier })
    }
  }

  const demandByDevicePhase = new Map()
  const demandByDeviceFeed = new Map()
  const demandByDevicePhaseFeed = new Map()

  for (const [dev, candidates] of demandCandidatesByDevice.entries()) {
    const minTier = Math.min(...candidates.map((c) => c.tier))
    const tierRows = candidates.filter((c) => c.tier === minTier)

    const chosenMetricByGranularity = new Map()
    for (const c of tierRows) {
      const gran = c.phase === "total" ? "total" : "phased"
      const prevName = chosenMetricByGranularity.get(gran)
      if (!prevName || c.name.localeCompare(prevName) < 0) {
        chosenMetricByGranularity.set(gran, c.name)
      }
    }

    const selected = tierRows.filter((c) => {
      const gran = c.phase === "total" ? "total" : "phased"
      return c.name === chosenMetricByGranularity.get(gran)
    })

    for (const { phase, feed, kw } of selected) {
      let byPhase = demandByDevicePhase.get(dev)
      if (!byPhase) {
        byPhase = new Map()
        demandByDevicePhase.set(dev, byPhase)
      }
      const curPhase = byPhase.get(phase) || { kw: 0, count: 0 }
      curPhase.kw += kw
      curPhase.count += 1
      byPhase.set(phase, curPhase)

      if (feed) {
        let byFeed = demandByDeviceFeed.get(dev)
        if (!byFeed) {
          byFeed = new Map()
          demandByDeviceFeed.set(dev, byFeed)
        }
        const curFeed = byFeed.get(feed) || { kw: 0, count: 0 }
        curFeed.kw += kw
        curFeed.count += 1
        byFeed.set(feed, curFeed)

        if (phase !== "total") {
          let byPhaseFeed = demandByDevicePhaseFeed.get(dev)
          if (!byPhaseFeed) {
            byPhaseFeed = new Map()
            demandByDevicePhaseFeed.set(dev, byPhaseFeed)
          }
          const jointKey = `${phase}|${feed}`
          const curJoint = byPhaseFeed.get(jointKey) || { kw: 0, count: 0 }
          curJoint.kw += kw
          curJoint.count += 1
          byPhaseFeed.set(jointKey, curJoint)
        }
      }
    }
  }

  const demandByDevice = new Map()
  for (const [dev, byPhase] of demandByDevicePhase.entries()) {
    const phasedEntries = ["A", "B", "C"]
      .map((p) => byPhase.get(p))
      .filter((entry) => entry && entry.count > 0)

    if (phasedEntries.length > 0) {
      const kw = phasedEntries.reduce((sum, entry) => sum + entry.kw, 0)
      const count = phasedEntries.reduce((sum, entry) => sum + entry.count, 0)
      demandByDevice.set(dev, { kw, count })
    } else if (byPhase.has("total")) {
      demandByDevice.set(dev, byPhase.get("total"))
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
        const demand = demandByDevice.get(uid)
        const hasTelemetry = Boolean(demand && demand.count > 0)
        const fault = Boolean(faultByDevice.get(uid))
        nodeMap.set(uid, {
          uid,
          kind,
          label,
          layer,
          hasTelemetry,
          fault,
          loadKw: hasTelemetry ? Number(demand.kw.toFixed(2)) : null,
          state: fault ? "critical" : hasTelemetry ? "ok" : "unknown",
        })
      }
    }
  }

  const sortedNodes = [...nodeMap.values()].sort(
    (a, b) => a.layer - b.layer || a.uid.localeCompare(b.uid),
  )

  const layersPresent = [...new Set(sortedNodes.map((n) => n.layer))].sort((a, b) => a - b)
  const layerColIndex = new Map(layersPresent.map((layer, idx) => [layer, idx]))
  const rowCounter = new Map()
  const positionedNodes = sortedNodes.map((node) => {
    const col = layerColIndex.get(node.layer) || 0
    const rowIdx = rowCounter.get(col) || 0
    rowCounter.set(col, rowIdx + 1)
    return {
      ...node,
      x: 40 + col * 210,
      y: 44 + rowIdx * 96,
    }
  })

  const posByUid = new Map(positionedNodes.map((n) => [n.uid, n]))
  const incomingCountByTarget = new Map()
  for (const e of safeEdges) {
    incomingCountByTarget.set(e.target_uid, (incomingCountByTarget.get(e.target_uid) || 0) + 1)
  }

  const enrichedEdges = safeEdges.map((e) => {
    const targetNode = posByUid.get(e.target_uid)
    const sourceNode = posByUid.get(e.source_uid)
    const incomingCount = incomingCountByTarget.get(e.target_uid) || 0
    const edgePhase = normalizePhase(e.phase)
    const edgeFeed = normalizeFeed(e.feed)
    const targetByPhase = demandByDevicePhase.get(e.target_uid)
    const targetByFeed = demandByDeviceFeed.get(e.target_uid)
    const targetByPhaseFeed = demandByDevicePhaseFeed.get(e.target_uid)

    let edgeLoad = null
    if (edgePhase !== "total" && edgeFeed) {
      const jointEntry = targetByPhaseFeed?.get(`${edgePhase}|${edgeFeed}`)
      if (jointEntry) {
        edgeLoad = Number(jointEntry.kw.toFixed(2))
      }
    } else if (edgePhase !== "total") {
      if (targetByPhase?.has(edgePhase)) {
        edgeLoad = Number(targetByPhase.get(edgePhase).kw.toFixed(2))
      } else if (incomingCount === 1 && targetNode?.hasTelemetry) {
        edgeLoad = targetNode.loadKw
      }
    } else if (edgeFeed && targetByFeed?.has(edgeFeed)) {
      edgeLoad = Number(targetByFeed.get(edgeFeed).kw.toFixed(2))
    } else if (incomingCount === 1 && targetNode?.hasTelemetry) {
      edgeLoad = targetNode.loadKw
    }

    const hasTelemetry = edgeLoad !== null
    const rated = Number(e.rated_kw || 0)
    const utilizationPct =
      hasTelemetry && rated > 0 ? Number(Math.min(100, (edgeLoad / rated) * 100).toFixed(1)) : null
    const fault = Boolean(targetNode?.fault || sourceNode?.fault)

    let state = "unknown"
    if (fault) {
      state = "critical"
    } else if (hasTelemetry) {
      state =
        utilizationPct !== null && utilizationPct >= 90
          ? "critical"
          : utilizationPct !== null && utilizationPct >= 75
            ? "warning"
            : "ok"
    }

    return {
      ...e,
      hasTelemetry,
      loadKw: edgeLoad,
      utilizationPct,
      state,
      x1: (sourceNode?.x || 0) + 150,
      y1: (sourceNode?.y || 0) + 28,
      x2: targetNode?.x || 0,
      y2: (targetNode?.y || 0) + 28,
    }
  })

  return {
    nodes: positionedNodes,
    edges: enrichedEdges,
  }
}
