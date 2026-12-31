// Pure view-model and styling logic for the Backbone NetMap reference package.
// Framework-free so unit tests run directly with `node --test`.

export const LENSES = Object.freeze([
  "utilization",
  "errors",
  "availability",
])

export const UTILIZATION_BANDS = Object.freeze([
  Object.freeze({id: "idle", label: "Idle (0%)", min: 0, max: 0, hex: "#64748b", rgba: [100, 116, 139, 190]}),
  Object.freeze({id: "low", label: "< 20%", min: 0, max: 20, hex: "#2563eb", rgba: [37, 99, 235, 220]}),
  Object.freeze({id: "moderate", label: "20-39%", min: 20, max: 40, hex: "#10b981", rgba: [16, 185, 129, 225]}),
  Object.freeze({id: "elevated", label: "40-59%", min: 40, max: 60, hex: "#f59e0b", rgba: [245, 158, 11, 235]}),
  Object.freeze({id: "high", label: "60-79%", min: 60, max: 80, hex: "#f97316", rgba: [249, 115, 22, 240]}),
  Object.freeze({id: "critical", label: ">= 80%", min: 80, max: 100, hex: "#ef4444", rgba: [239, 68, 68, 250]}),
])

const SPEED_TIERS = Object.freeze([
  {minBps: 400_000_000_000, width: 8.5, label: "400G"},
  {minBps: 100_000_000_000, width: 6.5, label: "100G"},
  {minBps: 40_000_000_000, width: 5.0, label: "40G"},
  {minBps: 10_000_000_000, width: 3.5, label: "10G"},
  {minBps: 1_000_000_000, width: 2.2, label: "1G"},
])

export function isValidCoordinate(lat, lon) {
  if (typeof lat !== "number" || typeof lon !== "number") return false
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return false
  if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return false
  if (lat === 0 && lon === 0) return false
  return true
}

function toFiniteNumber(value) {
  if (value === null || value === undefined || value === "") return null
  const num = Number(value)
  return Number.isFinite(num) ? num : null
}

function parseTimestampMs(value) {
  if (typeof value === "number" && Number.isFinite(value)) return value
  if (typeof value === "string" && value.trim() !== "") {
    const parsed = Date.parse(value)
    return Number.isFinite(parsed) ? parsed : null
  }
  return null
}

function clampPct(value) {
  const num = toFiniteNumber(value)
  if (num === null) return 0
  return Math.max(0, Math.min(100, Math.round(num * 100) / 100))
}

export function decodeTopologyReplayResponse(payload) {
  const envelope = payload && typeof payload === "object" ? payload.data : null
  if (!envelope || typeof envelope !== "object") {
    return {frames: [], live: null, meta: null}
  }

  const frames = Array.isArray(envelope.frames) ? envelope.frames : []
  const live = envelope.live && typeof envelope.live === "object" ? envelope.live : null
  const meta = envelope.meta && typeof envelope.meta === "object" ? envelope.meta : null
  return {frames, live, meta}
}

export function utilizationBand(utilizationPct) {
  const pct = clampPct(utilizationPct)
  if (pct <= 0) return UTILIZATION_BANDS[0]
  if (pct < 20) return UTILIZATION_BANDS[1]
  if (pct < 40) return UTILIZATION_BANDS[2]
  if (pct < 60) return UTILIZATION_BANDS[3]
  if (pct < 80) return UTILIZATION_BANDS[4]
  return UTILIZATION_BANDS[5]
}

export function linkStrokeWidth(capacityBps) {
  const bps = toFiniteNumber(capacityBps)
  if (bps === null || bps <= 0) return 1.8
  for (const tier of SPEED_TIERS) {
    if (bps >= tier.minBps) return tier.width
  }
  return 1.8
}

export function linkSpeedLabel(capacityBps) {
  const bps = toFiniteNumber(capacityBps)
  if (bps === null || bps <= 0) return "unknown"
  for (const tier of SPEED_TIERS) {
    if (bps >= tier.minBps) return tier.label
  }
  return `${Math.round(bps / 1_000_000)}M`
}

export function hasErrorAlert(edge) {
  const errors = toFiniteNumber(edge?.errors_per_sec) ?? 0
  const discards = toFiniteNumber(edge?.discards_per_sec) ?? 0
  return errors > 0 || discards > 0
}

export function computeUtilizationPct(edge) {
  const capacity = toFiniteNumber(edge?.capacity_bps)
  if (capacity === null || capacity <= 0) {
    return 0
  }
  const rx = Math.max(0, toFiniteNumber(edge?.rx_bps) ?? 0)
  const tx = Math.max(0, toFiniteNumber(edge?.tx_bps) ?? 0)
  const explicit = toFiniteNumber(edge?.utilization_pct)
  if (rx === 0 && tx === 0 && explicit !== null) {
    return clampPct(explicit)
  }
  return clampPct((Math.max(rx, tx) / capacity) * 100)
}

export function edgeStyle(edge, lens = "utilization") {
  const activeLens = LENSES.includes(lens) ? lens : "utilization"
  const pct = computeUtilizationPct(edge)
  const band = utilizationBand(pct)
  const strokeWidth = linkStrokeWidth(edge?.capacity_bps)
  const errored = hasErrorAlert(edge)
  const status = String(edge?.status || "up").toLowerCase()

  let color = band.rgba
  let hex = band.hex
  let label = `${pct.toFixed(1)}% (${linkSpeedLabel(edge?.capacity_bps)})`

  if (activeLens === "errors") {
    if (errored) {
      color = [220, 38, 38, 250]
      hex = "#dc2626"
      label = `${(toFiniteNumber(edge?.errors_per_sec) ?? 0).toFixed(1)} err/s, ${(toFiniteNumber(edge?.discards_per_sec) ?? 0).toFixed(1)} disc/s`
    } else {
      color = [100, 116, 139, 130]
      hex = "#64748b"
      label = "0 err/s"
    }
  } else if (activeLens === "availability") {
    if (status === "down") {
      color = [220, 38, 38, 250]
      hex = "#dc2626"
      label = "down"
    } else if (status === "degraded" || status === "error") {
      color = [245, 158, 11, 240]
      hex = "#f59e0b"
      label = status
    } else {
      color = [16, 185, 129, 230]
      hex = "#10b981"
      label = "up"
    }
  }

  return {
    lens: activeLens,
    band: band.id,
    strokeWidth,
    color,
    hex,
    hasErrors: errored,
    outlineColor: errored ? [250, 204, 21, 255] : null,
    outlineHex: errored ? "#facc15" : null,
    outlineWidth: errored ? strokeWidth + 4 : 0,
    utilizationPct: pct,
    speedLabel: linkSpeedLabel(edge?.capacity_bps),
    label,
  }
}

export function deviceDrilldownUrl(uid) {
  const clean = String(uid || "").trim()
  if (!clean) return null
  return `/devices/${encodeURIComponent(clean)}`
}

export function interfaceDrilldownUrl(deviceUid, interfaceUid) {
  const cleanDevice = String(deviceUid || "").trim()
  const cleanInterface = String(interfaceUid || "").trim()
  if (!cleanDevice || !cleanInterface) return null
  return `/devices/${encodeURIComponent(cleanDevice)}/interfaces/${encodeURIComponent(cleanInterface)}`
}

export function formatUptime(uptimeSeconds) {
  const seconds = toFiniteNumber(uptimeSeconds)
  if (seconds === null || seconds < 0) return "n/a"
  const days = Math.floor(seconds / 86_400)
  const hours = Math.floor((seconds % 86_400) / 3_600)
  if (days > 0) return `${days}d ${hours}h`
  const mins = Math.floor((seconds % 3_600) / 60)
  return `${hours}h ${mins}m`
}

function indexMetricsByDevice(metricsRows = []) {
  const cpuCoresByDevice = new Map()
  const scalarByDevice = new Map()

  const recordLatest = (bucket, key, value, ts) => {
    const existing = bucket.get(key)
    if (!existing || (ts !== null && (existing.ts === null || ts > existing.ts))) {
      bucket.set(key, {value, ts})
    }
  }

  for (const row of metricsRows) {
    const uid = String(row?.device_uid || row?.device_id || row?.uid || row?.tags?.device_uid || "").trim()
    const metricName = String(row?.metric_name || "").trim()
    const value = toFiniteNumber(row?.value)
    if (!uid || !metricName || value === null) continue

    const ts = parseTimestampMs(row?.timestamp)

    if (metricName === "cpu.usage_percent") {
      if (!cpuCoresByDevice.has(uid)) cpuCoresByDevice.set(uid, new Map())
      const coreKey =
        String(row?.tags?.core_id ?? row?.tags?.cpu ?? row?.core_id ?? row?.series_key ?? "__overall__").trim() ||
        "__overall__"
      recordLatest(cpuCoresByDevice.get(uid), coreKey, value, ts)
    } else if (metricName === "memory.used_percent") {
      if (!scalarByDevice.has(uid)) scalarByDevice.set(uid, new Map())
      recordLatest(scalarByDevice.get(uid), "memory_pct", value, ts)
    } else if (metricName === "sysUpTime") {
      if (!scalarByDevice.has(uid)) scalarByDevice.set(uid, new Map())
      recordLatest(scalarByDevice.get(uid), "uptime_seconds", value, ts)
    }
  }

  const allUids = new Set([...cpuCoresByDevice.keys(), ...scalarByDevice.keys()])
  const result = new Map()
  for (const uid of allUids) {
    const flat = {}
    const cores = cpuCoresByDevice.get(uid)
    if (cores && cores.size > 0) {
      let sum = 0
      for (const entry of cores.values()) sum += entry.value
      flat.cpu_pct = Math.round((sum / cores.size) * 100) / 100
    }
    const scalars = scalarByDevice.get(uid)
    if (scalars) {
      for (const [slot, entry] of scalars.entries()) {
        flat[slot] = entry.value
      }
    }
    result.set(uid, flat)
  }
  return result
}

function indexInterfaces(interfaces = []) {
  const byName = new Map()
  const byIndex = new Map()

  for (const iface of interfaces) {
    const deviceUid = String(iface?.uid || iface?.device_id || "").trim()
    if (!deviceUid) continue

    const ifName = String(iface?.if_name || "").trim()
    const ifIndex = toFiniteNumber(iface?.if_index)
    if (ifName) byName.set(`${deviceUid}::${ifName}`, iface)
    if (ifIndex !== null) byIndex.set(`${deviceUid}::${ifIndex}`, iface)
  }

  return {byName, byIndex}
}

function matchInterface(index, deviceUid, ifName, ifIndex) {
  if (!deviceUid) return null
  const cleanName = String(ifName || "").trim()
  if (cleanName) {
    const found = index.byName.get(`${deviceUid}::${cleanName}`)
    if (found) return found
  }
  const parsedIdx = toFiniteNumber(ifIndex)
  if (parsedIdx !== null) {
    const found = index.byIndex.get(`${deviceUid}::${parsedIdx}`)
    if (found) return found
  }
  return null
}

function enrichLiveEdgesWithInterfaces(edges = [], interfaces = []) {
  if (!Array.isArray(edges) || edges.length === 0) return []
  const ifaceIndex = indexInterfaces(interfaces)

  return edges.map((edge) => {
    const sourceUid = String(edge?.source_uid || "").trim()
    const targetUid = String(edge?.target_uid || "").trim()
    const sourceIface = matchInterface(ifaceIndex, sourceUid, edge?.source_if, edge?.source_if_index)
    const targetIface = matchInterface(ifaceIndex, targetUid, edge?.target_if, edge?.target_if_index)

    const existingCapacity = toFiniteNumber(edge?.capacity_bps)
    const fallbackCapacity =
      toFiniteNumber(sourceIface?.speed_bps) ??
      toFiniteNumber(sourceIface?.if_speed) ??
      toFiniteNumber(targetIface?.speed_bps) ??
      toFiniteNumber(targetIface?.if_speed)

    const existingErrors = toFiniteNumber(edge?.errors_per_sec)
    const ifaceErrors =
      (toFiniteNumber(sourceIface?.in_errors) ?? 0) + (toFiniteNumber(sourceIface?.out_errors) ?? 0)

    return {
      ...edge,
      source_if_uid: edge?.source_if_uid || sourceIface?.interface_uid || null,
      target_if_uid: edge?.target_if_uid || targetIface?.interface_uid || null,
      capacity_bps: existingCapacity && existingCapacity > 0 ? existingCapacity : (fallbackCapacity ?? 0),
      errors_per_sec: existingErrors !== null && existingErrors > 0 ? existingErrors : ifaceErrors,
    }
  })
}

function resolveSiteIdentity(device, uid) {
  const siteCode = String(device?.site_code || "").trim()
  const siteName = String(device?.site_name || "").trim()

  if (siteCode) {
    return {
      site_id: `code:${siteCode}`,
      site_code: siteCode,
      site_name: siteName || siteCode,
    }
  }
  if (siteName) {
    return {
      site_id: `name:${siteName}`,
      site_code: null,
      site_name: siteName,
    }
  }
  return {
    site_id: `device:${uid}`,
    site_code: null,
    site_name: String(device?.hostname || uid),
  }
}

export function aggregateSites(devices = [], metricsRows = []) {
  const metricsByDevice = indexMetricsByDevice(metricsRows)
  const siteMap = new Map()

  for (const device of devices) {
    const uid = String(device?.uid || device?.device_uid || "").trim()
    const lat = toFiniteNumber(device?.latitude)
    const lon = toFiniteNumber(device?.longitude)
    if (!uid || !isValidCoordinate(lat, lon)) continue

    const metrics = metricsByDevice.get(uid) || {}
    const cpuPct = toFiniteNumber(device?.cpu_pct) ?? metrics.cpu_pct ?? null
    const memoryPct = toFiniteNumber(device?.memory_pct) ?? metrics.memory_pct ?? null
    const uptimeSeconds = toFiniteNumber(device?.uptime_seconds) ?? metrics.uptime_seconds ?? null
    const isAvailable = device?.is_available !== false
    const alertCount = Math.max(0, Math.floor(toFiniteNumber(device?.alert_count) ?? 0))

    const identity = resolveSiteIdentity(device, uid)
    const siteKey = identity.site_id
    if (!siteMap.has(siteKey)) {
      siteMap.set(siteKey, {
        site_id: identity.site_id,
        site_name: identity.site_name,
        site_code: identity.site_code,
        latitudeSum: 0,
        longitudeSum: 0,
        cpuValues: [],
        memoryValues: [],
        uptimeValues: [],
        availableCount: 0,
        alert_count: 0,
        devices: [],
      })
    }

    const bucket = siteMap.get(siteKey)
    bucket.latitudeSum += lat
    bucket.longitudeSum += lon
    if (cpuPct !== null) bucket.cpuValues.push(cpuPct)
    if (memoryPct !== null) bucket.memoryValues.push(memoryPct)
    if (uptimeSeconds !== null) bucket.uptimeValues.push(uptimeSeconds)
    if (isAvailable) bucket.availableCount += 1
    bucket.alert_count += alertCount
    bucket.devices.push({
      uid,
      hostname: device?.hostname || uid,
      ip: device?.ip || null,
      latitude: lat,
      longitude: lon,
      cpu_pct: cpuPct,
      memory_pct: memoryPct,
      uptime_seconds: uptimeSeconds,
      is_available: isAvailable,
      alert_count: alertCount,
      drilldown_url: deviceDrilldownUrl(uid),
    })
  }

  return Array.from(siteMap.values())
    .map((bucket) => {
      const count = bucket.devices.length
      const avg = (arr) =>
        arr.length === 0 ? null : Math.round((arr.reduce((sum, v) => sum + v, 0) / arr.length) * 100) / 100
      const minVal = (arr) => (arr.length === 0 ? null : Math.min(...arr))

      return {
        site_id: bucket.site_id,
        site_name: bucket.site_name,
        site_code: bucket.site_code,
        latitude: Math.round((bucket.latitudeSum / count) * 1_000_000) / 1_000_000,
        longitude: Math.round((bucket.longitudeSum / count) * 1_000_000) / 1_000_000,
        device_count: count,
        available_count: bucket.availableCount,
        is_available: bucket.availableCount === count,
        cpu_pct: avg(bucket.cpuValues),
        memory_pct: avg(bucket.memoryValues),
        uptime_seconds: minVal(bucket.uptimeValues),
        uptime_label: formatUptime(minVal(bucket.uptimeValues)),
        alert_count: bucket.alert_count,
        primary_device_uid: bucket.devices[0]?.uid || null,
        drilldown_url: deviceDrilldownUrl(bucket.devices[0]?.uid),
        devices: bucket.devices,
      }
    })
    .sort((a, b) => a.site_name.localeCompare(b.site_name) || a.site_id.localeCompare(b.site_id))
}

function offsetSegment(source, target, offsetAmount = 0.22) {
  const dx = target[0] - source[0]
  const dy = target[1] - source[1]
  const len = Math.hypot(dx, dy)
  if (len === 0) return [source, target]
  const nx = (-dy / len) * offsetAmount
  const ny = (dx / len) * offsetAmount
  return [
    [Math.round((source[0] + nx) * 1_000_000) / 1_000_000, Math.round((source[1] + ny) * 1_000_000) / 1_000_000],
    [Math.round((target[0] + nx) * 1_000_000) / 1_000_000, Math.round((target[1] + ny) * 1_000_000) / 1_000_000],
  ]
}

export function buildDirectionalLinks(edges = [], sites = [], lens = "utilization") {
  const coordByUid = new Map()
  for (const site of sites) {
    coordByUid.set(site.site_id, [site.longitude, site.latitude])
    if (site.site_code) {
      coordByUid.set(site.site_code, [site.longitude, site.latitude])
    }
    for (const dev of site.devices) {
      coordByUid.set(dev.uid, [dev.longitude, dev.latitude])
    }
  }

  const links = []
  for (const edge of edges) {
    const sourceUid = String(edge?.source_uid || "").trim()
    const targetUid = String(edge?.target_uid || "").trim()
    const sourceCoord = coordByUid.get(sourceUid)
    const targetCoord = coordByUid.get(targetUid)
    if (!sourceCoord || !targetCoord) continue

    const [start, end] = offsetSegment(sourceCoord, targetCoord)
    const style = edgeStyle(edge, lens)
    const sourceIfUid = String(edge?.source_if_uid || "").trim() || null
    const targetIfUid = String(edge?.target_if_uid || "").trim() || null

    links.push({
      id: `${sourceUid}:${edge?.source_if || "0"}->${targetUid}:${edge?.target_if || "0"}`,
      source_uid: sourceUid,
      target_uid: targetUid,
      source_if: edge?.source_if || null,
      target_if: edge?.target_if || null,
      source_if_uid: sourceIfUid,
      target_if_uid: targetIfUid,
      source_position: start,
      target_position: end,
      capacity_bps: toFiniteNumber(edge?.capacity_bps) ?? 0,
      rx_bps: toFiniteNumber(edge?.rx_bps) ?? 0,
      tx_bps: toFiniteNumber(edge?.tx_bps) ?? 0,
      errors_per_sec: toFiniteNumber(edge?.errors_per_sec) ?? 0,
      discards_per_sec: toFiniteNumber(edge?.discards_per_sec) ?? 0,
      status: String(edge?.status || "up").toLowerCase(),
      style,
      source_drilldown_url: interfaceDrilldownUrl(sourceUid, sourceIfUid),
      target_drilldown_url: interfaceDrilldownUrl(targetUid, targetIfUid),
      source_device_url: deviceDrilldownUrl(sourceUid),
      target_device_url: deviceDrilldownUrl(targetUid),
    })
  }

  return links
}

export function createReplayState(frames = [], initialIndex = null, mode = "live") {
  const safeFrames = Array.isArray(frames) ? frames : []
  const maxIndex = Math.max(0, safeFrames.length - 1)
  const index =
    initialIndex === null || initialIndex === undefined
      ? maxIndex
      : Math.max(0, Math.min(maxIndex, Math.floor(initialIndex)))
  const resolvedMode = mode === "replay" && safeFrames.length > 0 ? "replay" : "live"

  return {
    frames: safeFrames,
    index,
    mode: resolvedMode,
    playing: false,
    currentFrame: resolvedMode === "replay" ? (safeFrames[index] || null) : null,
  }
}

export function selectReplayFrame(state, nextIndex) {
  if (!state || !Array.isArray(state.frames) || state.frames.length === 0) {
    return createReplayState([], 0, "live")
  }
  const bounded = Math.max(0, Math.min(state.frames.length - 1, Math.floor(Number(nextIndex) || 0)))
  return {
    ...state,
    mode: "replay",
    index: bounded,
    currentFrame: state.frames[bounded],
  }
}

export function returnToLiveMode(state) {
  const frames = Array.isArray(state?.frames) ? state.frames : []
  return {
    ...state,
    frames,
    mode: "live",
    playing: false,
    currentFrame: null,
  }
}

export function stepReplayFrame(state, delta = 1) {
  if (!state || state.frames.length === 0) return state
  const next = state.index + delta
  if (next >= state.frames.length) {
    return {...selectReplayFrame(state, 0), playing: state.playing}
  }
  if (next < 0) {
    return {...selectReplayFrame(state, state.frames.length - 1), playing: state.playing}
  }
  return {...selectReplayFrame(state, next), playing: state.playing}
}

export function toggleReplayPlayback(state) {
  if (!state || state.frames.length <= 1) return {...state, playing: false}
  const nextPlaying = !state.playing
  if (nextPlaying) {
    return {...selectReplayFrame(state, state.index), playing: true}
  }
  return {...state, playing: false}
}

export function buildNetmapViewModel({
  devices = [],
  interfaces = [],
  metrics = [],
  edges = [],
  replayFrames = [],
  replayIndex = null,
  mode = "live",
  lens = "utilization",
} = {}) {
  const replay = createReplayState(replayFrames, replayIndex, mode)
  const inReplay = replay.mode === "replay" && replay.currentFrame !== null
  const activeLens = LENSES.includes(lens) ? lens : "utilization"

  const activeNodes = inReplay
    ? (Array.isArray(replay.currentFrame.nodes) ? replay.currentFrame.nodes : [])
    : (Array.isArray(devices) ? devices : [])

  const activeEdges = inReplay
    ? (Array.isArray(replay.currentFrame.edges) ? replay.currentFrame.edges : [])
    : enrichLiveEdgesWithInterfaces(edges, interfaces)

  const activeMetrics = inReplay ? [] : (Array.isArray(metrics) ? metrics : [])

  const sites = aggregateSites(activeNodes, activeMetrics)
  const links = buildDirectionalLinks(activeEdges, sites, activeLens)

  const erroredLinks = links.filter((link) => link.style.hasErrors).length
  const totalAlerts = sites.reduce((sum, site) => sum + site.alert_count, 0)
  const avgUtilization =
    links.length === 0
      ? 0
      : Math.round((links.reduce((sum, link) => sum + link.style.utilizationPct, 0) / links.length) * 10) / 10

  return {
    mode: inReplay ? "replay" : "live",
    activeLens,
    lenses: LENSES,
    legend: UTILIZATION_BANDS,
    sites,
    links,
    interfacesCount: Array.isArray(interfaces) ? interfaces.length : 0,
    replay,
    summary: {
      siteCount: sites.length,
      linkCount: links.length,
      erroredLinks,
      totalAlerts,
      avgUtilization,
    },
  }
}

export function projectGeoPoint(lat, lon, bounds, width = 800, height = 420, padding = 48) {
  const spanLon = Math.max(1, bounds.maxLon - bounds.minLon)
  const spanLat = Math.max(1, bounds.maxLat - bounds.minLat)
  const x = padding + ((lon - bounds.minLon) / spanLon) * (width - padding * 2)
  const y = padding + ((bounds.maxLat - lat) / spanLat) * (height - padding * 2)
  return {x: Math.round(x * 10) / 10, y: Math.round(y * 10) / 10}
}

export function computeGeoBounds(sites = []) {
  if (sites.length === 0) {
    return {minLat: 24, maxLat: 50, minLon: -126, maxLon: -66}
  }
  const lats = sites.map((s) => s.latitude)
  const lons = sites.map((s) => s.longitude)
  const latPad = Math.max(2, (Math.max(...lats) - Math.min(...lats)) * 0.18)
  const lonPad = Math.max(4, (Math.max(...lons) - Math.min(...lons)) * 0.14)
  return {
    minLat: Math.min(...lats) - latPad,
    maxLat: Math.max(...lats) + latPad,
    minLon: Math.min(...lons) - lonPad,
    maxLon: Math.max(...lons) + lonPad,
  }
}
