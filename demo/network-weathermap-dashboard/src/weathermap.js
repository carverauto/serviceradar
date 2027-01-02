// Pure domain logic, SRQL multi-map configuration, Tour state, and arrow geometry
// for the ServiceRadar Network Weathermap SDK dashboard.

import {REGION_PRESETS} from "./world-map.js"

export const PREFERENCE_KEY = "weathermap_config_v1"
export const MIN_TOUR_INTERVAL_SECONDS = 5
export const MAX_TOUR_INTERVAL_SECONDS = 300
export const DEFAULT_TOUR_INTERVAL_SECONDS = 15
export const DEFAULT_WARN_PCT = 50
export const DEFAULT_CRIT_PCT = 80

export const TOUR_INTERVAL_PRESETS = Object.freeze([10, 15, 30, 60, 120])
export const MAP_THEMES = Object.freeze(["dark", "light", "auto"])

export const DEFAULT_DEVICES_SRQL = "in:devices has_location:true limit:500"
export const DEFAULT_INTERFACES_SRQL = "in:interfaces limit:2000"
export const DEFAULT_METRICS_SRQL = "in:snmp_metrics time:last_24h sort:timestamp:desc limit:4000"

function toFiniteNumber(value) {
  if (value === null || value === undefined || value === "") return null
  const num = Number(value)
  return Number.isFinite(num) ? num : null
}

export function isValidCoordinate(lat, lon) {
  if (typeof lat !== "number" || typeof lon !== "number") return false
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return false
  if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return false
  if (lat === 0 && lon === 0) return false
  return true
}

export function clampTourInterval(value) {
  const num = toFiniteNumber(value)
  if (num === null) return DEFAULT_TOUR_INTERVAL_SECONDS
  return Math.max(MIN_TOUR_INTERVAL_SECONDS, Math.min(MAX_TOUR_INTERVAL_SECONDS, Math.round(num)))
}

export function clampThreshold(value, fallback, min = 1, max = 100) {
  const num = toFiniteNumber(value)
  if (num === null) return fallback
  return Math.max(min, Math.min(max, Math.round(num * 10) / 10))
}

export function formatBitrate(bps) {
  const value = Math.max(0, toFiniteNumber(bps) ?? 0)
  if (value === 0) return "0"
  if (value >= 1_000_000_000_000) {
    const t = value / 1_000_000_000_000
    return `${t >= 10 ? Math.round(t) : t.toFixed(1)}T`
  }
  if (value >= 1_000_000_000) {
    const g = value / 1_000_000_000
    return `${g >= 10 ? Math.round(g) : g.toFixed(1)}G`
  }
  if (value >= 1_000_000) {
    const m = value / 1_000_000
    return `${m >= 10 ? Math.round(m) : m.toFixed(1)}M`
  }
  if (value >= 1_000) {
    const k = value / 1_000
    return `${k >= 10 ? Math.round(k) : k.toFixed(1)}K`
  }
  return `${Math.round(value)}b`
}

export function normalizeThemeMode(value, fallback = "dark") {
  const clean = String(value || "").trim().toLowerCase()
  if (MAP_THEMES.includes(clean)) return clean
  return MAP_THEMES.includes(fallback) ? fallback : "dark"
}

export function resolveEffectiveTheme(themeMode, hostTheme = "dark") {
  const mode = normalizeThemeMode(themeMode, "dark")
  if (mode === "light") return "light"
  if (mode === "dark") return "dark"
  return String(hostTheme || "").toLowerCase() === "light" ? "light" : "dark"
}

export function utilizationTone(pct, warnPct = DEFAULT_WARN_PCT, critPct = DEFAULT_CRIT_PCT, status = "up", effectiveTheme = "dark") {
  const isLight = effectiveTheme === "light"
  const normStatus = String(status || "up").toLowerCase()
  if (normStatus === "down") {
    return {
      band: "down",
      fill: isLight ? "#64748b" : "#475569",
      hoverFill: isLight ? "#475569" : "#64748b",
      label: "Down",
      dashed: true,
    }
  }
  const value = Math.max(0, Math.min(100, toFiniteNumber(pct) ?? 0))
  const safeWarn = clampThreshold(warnPct, DEFAULT_WARN_PCT, 5, 95)
  const safeCrit = Math.max(safeWarn + 5, clampThreshold(critPct, DEFAULT_CRIT_PCT, 10, 100))

  if (value >= safeCrit) {
    return {
      band: "critical",
      fill: isLight ? "#c53030" : "#d9534f",
      hoverFill: isLight ? "#9b2c2c" : "#ef6c68",
      label: "Critical",
      dashed: false,
    }
  }
  if (value >= safeWarn) {
    return {
      band: "warning",
      fill: isLight ? "#b7791f" : "#c89635",
      hoverFill: isLight ? "#975a16" : "#dfa946",
      label: "Elevated",
      dashed: false,
    }
  }
  return {
    band: "healthy",
    fill: isLight ? "#2f7d46" : "#4f9a62",
    hoverFill: isLight ? "#27673a" : "#64b579",
    label: "Healthy",
    dashed: false,
  }
}

export function arrowHalfWidthForBps(bps, capacityBps = 0) {
  const ref = Math.max(toFiniteNumber(bps) ?? 0, (toFiniteNumber(capacityBps) ?? 0) * 0.25)
  if (ref <= 0) return 3.2
  // Smooth log curve from ~3.4px (hundreds of Mbps) up to ~9.2px (40G-100G+)
  const logVal = Math.log10(Math.max(10_000_000, ref))
  const normalized = Math.max(0, Math.min(1, (logVal - 7) / 4.2))
  return Math.round((3.4 + normalized * 5.8) * 10) / 10
}

export function createDefaultMaps(settings = {}) {
  const devicesSrql = String(settings.devices_srql || DEFAULT_DEVICES_SRQL).trim() || DEFAULT_DEVICES_SRQL
  const interfacesSrql = String(settings.interfaces_srql || DEFAULT_INTERFACES_SRQL).trim() || DEFAULT_INTERFACES_SRQL
  const metricsSrql = String(settings.metrics_srql || DEFAULT_METRICS_SRQL).trim() || DEFAULT_METRICS_SRQL
  const warnPct = clampThreshold(settings.utilization_warn_pct, DEFAULT_WARN_PCT, 5, 95)
  const critPct = Math.max(warnPct + 5, clampThreshold(settings.utilization_crit_pct, DEFAULT_CRIT_PCT, 10, 100))

  return [
    {
      id: "eu-backbone",
      name: "European Backbone",
      caption: "A day of traffic on a NetMap",
      region: "europe",
      preview_scenario: "europe",
      devices_query: devicesSrql,
      interfaces_query: interfacesSrql,
      metrics_query: metricsSrql,
      warn_pct: warnPct,
      crit_pct: critPct,
    },
    {
      id: "na-core",
      name: "North America Core",
      caption: "North America Core Backbone",
      region: "north_america",
      preview_scenario: "north_america",
      devices_query: devicesSrql,
      interfaces_query: interfacesSrql,
      metrics_query: metricsSrql,
      warn_pct: warnPct,
      crit_pct: critPct,
    },
    {
      id: "global-edge",
      name: "Global Transoceanic Edge",
      caption: "Global Transoceanic Edge",
      region: "global",
      preview_scenario: "global",
      devices_query: devicesSrql,
      interfaces_query: interfacesSrql,
      metrics_query: metricsSrql,
      warn_pct: warnPct,
      crit_pct: critPct,
    },
  ]
}

export function sanitizeMapEntry(entry, index = 0, fallbackSettings = {}) {
  const defaults = createDefaultMaps(fallbackSettings)[0]
  const raw = entry && typeof entry === "object" ? entry : {}
  const id =
    String(raw.id || "")
      .trim()
      .toLowerCase()
      .replace(/[^a-z0-9_-]+/g, "-")
      .replace(/^-+|-+$/g, "") || `map-${index + 1}`

  const name = String(raw.name || "").trim() || `Weathermap ${index + 1}`
  const caption = String(raw.caption || "").trim() || name
  const regionCandidate = String(raw.region || "auto").trim()
  const region = Object.prototype.hasOwnProperty.call(REGION_PRESETS, regionCandidate)
    ? regionCandidate
    : "auto"

  const warnPct = clampThreshold(raw.warn_pct, defaults.warn_pct, 5, 95)
  const critPct = Math.max(warnPct + 5, clampThreshold(raw.crit_pct, defaults.crit_pct, 10, 100))

  return {
    id,
    name,
    caption,
    region,
    preview_scenario: String(raw.preview_scenario || (region === "auto" ? "europe" : region)).trim() || "europe",
    devices_query: String(raw.devices_query || defaults.devices_query).trim() || defaults.devices_query,
    interfaces_query: String(raw.interfaces_query || defaults.interfaces_query).trim() || defaults.interfaces_query,
    metrics_query: String(raw.metrics_query || defaults.metrics_query).trim() || defaults.metrics_query,
    warn_pct: warnPct,
    crit_pct: critPct,
  }
}

export function normalizeWeathermapConfig(settings = {}, storedPref = null) {
  const pref = storedPref && typeof storedPref === "object" ? storedPref : {}
  const rawMaps = Array.isArray(pref.maps) && pref.maps.length > 0 ? pref.maps : createDefaultMaps(settings)

  const seenIds = new Set()
  const maps = rawMaps.map((entry, idx) => {
    const clean = sanitizeMapEntry(entry, idx, settings)
    let uniqueId = clean.id
    let suffix = 2
    while (seenIds.has(uniqueId)) {
      uniqueId = `${clean.id}-${suffix}`
      suffix += 1
    }
    seenIds.add(uniqueId)
    return {...clean, id: uniqueId}
  })

  const defaultTourEnabled = Boolean(settings.tour_enabled === true)
  const tourEnabled = typeof pref.tour_enabled === "boolean" ? pref.tour_enabled : defaultTourEnabled
  const tourIntervalSeconds = clampTourInterval(
    pref.tour_interval_seconds ?? settings.tour_interval_seconds ?? DEFAULT_TOUR_INTERVAL_SECONDS,
  )
  const pauseTourOnHover = typeof pref.pause_tour_on_hover === "boolean" ? pref.pause_tour_on_hover : true
  const defaultTheme = normalizeThemeMode(settings.map_theme, "dark")
  const mapTheme = normalizeThemeMode(pref.map_theme ?? defaultTheme, defaultTheme)
  const defaultShowBasemap = settings.show_basemap !== false
  const showBasemap = typeof pref.show_basemap === "boolean" ? pref.show_basemap : defaultShowBasemap

  const candidateActiveId = String(pref.active_map_id || "").trim()
  const activeMapId = maps.some((m) => m.id === candidateActiveId) ? candidateActiveId : maps[0].id

  return {
    maps,
    active_map_id: activeMapId,
    tour_enabled: tourEnabled,
    tour_interval_seconds: tourIntervalSeconds,
    pause_tour_on_hover: pauseTourOnHover,
    map_theme: mapTheme,
    show_basemap: showBasemap,
  }
}

export function nextTourIndex(currentIndex, totalMaps, step = 1) {
  const total = Math.max(0, Math.floor(Number(totalMaps) || 0))
  if (total <= 1) return 0
  const idx = Math.floor(Number(currentIndex) || 0)
  const delta = Math.floor(Number(step) || 1)
  return (((idx + delta) % total) + total) % total
}

export function buildSrqlOverridesForMap(mapDef) {
  if (!mapDef || typeof mapDef !== "object") {
    return {
      primaryQuery: DEFAULT_DEVICES_SRQL,
      frameQueries: {
        devices: DEFAULT_DEVICES_SRQL,
        interfaces: DEFAULT_INTERFACES_SRQL,
        snmp_metrics: DEFAULT_METRICS_SRQL,
      },
    }
  }
  const devices = String(mapDef.devices_query || DEFAULT_DEVICES_SRQL).trim() || DEFAULT_DEVICES_SRQL
  const interfaces = String(mapDef.interfaces_query || DEFAULT_INTERFACES_SRQL).trim() || DEFAULT_INTERFACES_SRQL
  const metrics = String(mapDef.metrics_query || DEFAULT_METRICS_SRQL).trim() || DEFAULT_METRICS_SRQL

  return {
    primaryQuery: devices,
    frameQueries: {
      devices,
      interfaces,
      snmp_metrics: metrics,
    },
  }
}

export function parseImportedConfig(jsonText, fallbackSettings = {}) {
  const parsed = JSON.parse(String(jsonText || ""))
  if (!parsed || typeof parsed !== "object" || !Array.isArray(parsed.maps) || parsed.maps.length === 0) {
    throw new Error("Configuration JSON must contain a non-empty maps array.")
  }
  return normalizeWeathermapConfig(fallbackSettings, parsed)
}

export function computeSplitArrowGeometry(p1, p2, forwardHalfW = 5, reverseHalfW = 5) {
  const dx = p2.x - p1.x
  const dy = p2.y - p1.y
  const dist = Math.hypot(dx, dy)
  if (dist < 16) return null

  const ux = dx / dist
  const uy = dy / dist
  const nx = -uy
  const ny = ux

  const nodePad = Math.min(10, dist * 0.12)
  const centerGap = 2.0
  const halfLen = dist / 2 - nodePad - centerGap
  if (halfLen < 6) return null

  const midX = (p1.x + p2.x) / 2
  const midY = (p1.y + p2.y) / 2

  const makeHalfPolygon = (startPt, dirX, dirY, halfW) => {
    const sx = startPt.x + dirX * nodePad
    const sy = startPt.y + dirY * nodePad
    const tipDist = dist / 2 - centerGap
    const tx = startPt.x + dirX * tipDist
    const ty = startPt.y + dirY * tipDist

    // Taper smoothly into a sharp spearhead tip (classic NetMap silhouette)
    const taperLen = Math.min(Math.max(12, halfW * 3.1), halfLen * 0.44)
    const shoulderDist = tipDist - taperLen
    const shX = startPt.x + dirX * shoulderDist
    const shY = startPt.y + dirY * shoulderDist

    // Slightly tapered tail near the node ring, full ribbon along the body, sharp spear tip at midpoint
    const tailW = Math.max(2.0, halfW * 0.72)
    const bodyW = halfW

    const pts = [
      [sx + nx * tailW, sy + ny * tailW],
      [shX + nx * bodyW, shY + ny * bodyW],
      [tx, ty],
      [shX - nx * bodyW, shY - ny * bodyW],
      [sx - nx * tailW, sy - ny * tailW],
    ]

    const path =
      pts.map(([x, y], idx) => `${idx === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`).join(" ") + " Z"

    // Label sits cleanly on the body at ~52% of the half-arrow length from node
    const labelDist = nodePad + halfLen * 0.5
    const labelX = startPt.x + dirX * labelDist
    const labelY = startPt.y + dirY * labelDist

    return {path, labelX, labelY}
  }

  return {
    dist,
    midX,
    midY,
    forward: makeHalfPolygon(p1, ux, uy, forwardHalfW),
    reverse: makeHalfPolygon(p2, -ux, -uy, reverseHalfW),
  }
}

export function resolveRatePillCollisions(pills = []) {
  // Iterative gentle separation for overlapping rate pills on dense hub clusters
  const items = pills.map((p) => ({...p}))
  const padX = 4
  const padY = 3
  const maxPasses = 8

  for (let pass = 0; pass < maxPasses; pass += 1) {
    let moved = false
    for (let i = 0; i < items.length; i += 1) {
      for (let j = i + 1; j < items.length; j += 1) {
        const a = items[i]
        const b = items[j]
        const overlapX = (a.w + b.w) / 2 + padX - Math.abs(a.x - b.x)
        const overlapY = (a.h + b.h) / 2 + padY - Math.abs(a.y - b.y)
        if (overlapX > 0 && overlapY > 0) {
          moved = true
          // Push primarily along Y if Y overlap is smaller, else along X
          if (overlapY <= overlapX) {
            const dir = a.y <= b.y ? -1 : 1
            const shift = overlapY / 2 + 0.5
            a.y += dir * shift
            b.y -= dir * shift
          } else {
            const dir = a.x <= b.x ? -1 : 1
            const shift = overlapX / 2 + 0.5
            a.x += dir * shift
            b.x -= dir * shift
          }
        }
      }
    }
    if (!moved) break
  }

  const byKey = new Map()
  for (const item of items) byKey.set(item.key, {x: item.x, y: item.y})
  return byKey
}

export function computeSiteLabelPositions(sites, links, projectedBySiteId) {
  const anglesBySite = new Map()
  for (const s of sites) anglesBySite.set(s.site_id, [])

  for (const link of links) {
    const a = projectedBySiteId.get(link.source_site_id)
    const b = projectedBySiteId.get(link.target_site_id)
    if (!a || !b) continue
    anglesBySite.get(link.source_site_id)?.push(Math.atan2(b.y - a.y, b.x - a.x))
    anglesBySite.get(link.target_site_id)?.push(Math.atan2(a.y - b.y, a.x - b.x))
  }

  // Candidate label slots around a node: right, left, top, bottom, and diagonals
  const candidates = [
    {angle: 0, dx: 13, dy: 4, anchor: "start"},
    {angle: Math.PI, dx: -13, dy: 4, anchor: "end"},
    {angle: -Math.PI / 2, dx: 0, dy: -13, anchor: "middle"},
    {angle: Math.PI / 2, dx: 0, dy: 20, anchor: "middle"},
    {angle: -Math.PI / 4, dx: 11, dy: -10, anchor: "start"},
    {angle: -3 * Math.PI / 4, dx: -11, dy: -10, anchor: "end"},
    {angle: Math.PI / 4, dx: 11, dy: 17, anchor: "start"},
    {angle: 3 * Math.PI / 4, dx: -11, dy: 17, anchor: "end"},
  ]

  const angleDiff = (a, b) => {
    let d = Math.abs(a - b) % (Math.PI * 2)
    if (d > Math.PI) d = Math.PI * 2 - d
    return d
  }

  const placements = new Map()
  for (const site of sites) {
    const incident = anglesBySite.get(site.site_id) || []
    let best = candidates[0]
    let bestScore = -1

    for (const cand of candidates) {
      if (incident.length === 0) {
        best = candidates[2] // top centered by default when isolated
        break
      }
      let minClearance = Math.PI
      for (const edgeAngle of incident) {
        const diff = angleDiff(cand.angle, edgeAngle)
        if (diff < minClearance) minClearance = diff
      }
      // Slight preference for cardinal positions (horizontal/vertical readability)
      const cardinalBonus = Math.abs(cand.dx) === 13 || cand.dx === 0 ? 0.08 : 0
      const score = minClearance + cardinalBonus
      if (score > bestScore) {
        bestScore = score
        best = cand
      }
    }

    placements.set(site.site_id, best)
  }

  return placements
}

export function decodeTopologyReplayResponse(payload) {
  const envelope = payload && typeof payload === "object" ? payload.data : null
  if (!envelope || typeof envelope !== "object") {
    return {frames: [], live: null, meta: null}
  }
  return {
    frames: Array.isArray(envelope.frames) ? envelope.frames : [],
    live: envelope.live && typeof envelope.live === "object" ? envelope.live : null,
    meta: envelope.meta && typeof envelope.meta === "object" ? envelope.meta : null,
  }
}

function resolveSiteIdentity(device, uid) {
  const code = String(device?.site_code || "").trim()
  const name = String(device?.site_name || "").trim()
  if (code) {
    return {site_id: `site:${code.toUpperCase()}`, site_code: code, site_name: name || code}
  }
  if (name) {
    return {site_id: `site:${name.toLowerCase()}`, site_code: null, site_name: name}
  }
  const label = String(device?.hostname || device?.ip || uid).trim() || uid
  return {site_id: `device:${uid}`, site_code: null, site_name: label}
}

function aggregateSites(devices = []) {
  const siteMap = new Map()
  const deviceToSite = new Map()

  for (const device of Array.isArray(devices) ? devices : []) {
    const uid = String(device?.uid || device?.device_id || "").trim()
    const lat = toFiniteNumber(device?.latitude)
    const lon = toFiniteNumber(device?.longitude)
    if (!uid || !isValidCoordinate(lat, lon)) continue

    const identity = resolveSiteIdentity(device, uid)
    deviceToSite.set(uid, identity.site_id)

    if (!siteMap.has(identity.site_id)) {
      siteMap.set(identity.site_id, {
        site_id: identity.site_id,
        site_name: identity.site_name,
        site_code: identity.site_code,
        latSum: 0,
        lonSum: 0,
        count: 0,
        availableCount: 0,
        alert_count: 0,
        devices: [],
      })
    }

    const site = siteMap.get(identity.site_id)
    site.latSum += lat
    site.lonSum += lon
    site.count += 1
    if (device?.is_available !== false) site.availableCount += 1
    site.alert_count += Math.max(0, Math.floor(toFiniteNumber(device?.alert_count) ?? 0))
    site.devices.push({
      uid,
      hostname: String(device?.hostname || device?.ip || uid),
      ip: String(device?.ip || ""),
      is_available: device?.is_available !== false,
    })
  }

  const sites = []
  for (const site of siteMap.values()) {
    const primaryUid = site.devices[0]?.uid || null
    sites.push({
      site_id: site.site_id,
      site_name: site.site_name,
      site_code: site.site_code,
      latitude: site.latSum / site.count,
      longitude: site.lonSum / site.count,
      device_count: site.count,
      is_available: site.availableCount > 0,
      alert_count: site.alert_count,
      devices: site.devices,
      drilldown_url: primaryUid ? `/devices/${encodeURIComponent(primaryUid)}` : null,
    })
  }

  return {sites, deviceToSite}
}

function aggregateLinksBetweenSites(edges = [], sites = [], deviceToSite = new Map(), warnPct, critPct, effectiveTheme = "dark") {
  const siteById = new Map(sites.map((s) => [s.site_id, s]))
  const merged = new Map()

  for (const edge of Array.isArray(edges) ? edges : []) {
    const srcUid = String(edge?.source_uid || "").trim()
    const dstUid = String(edge?.target_uid || "").trim()
    const srcSiteId = deviceToSite.get(srcUid)
    const dstSiteId = deviceToSite.get(dstUid)
    if (!srcSiteId || !dstSiteId || srcSiteId === dstSiteId) continue
    if (!siteById.has(srcSiteId) || !siteById.has(dstSiteId)) continue

    // Normalize undirected pair key while preserving directional A->B and B->A rates
    const forwardOrder = srcSiteId < dstSiteId
    const aId = forwardOrder ? srcSiteId : dstSiteId
    const bId = forwardOrder ? dstSiteId : srcSiteId
    const pairKey = `${aId}<->${bId}`

    const tx = Math.max(0, toFiniteNumber(edge?.tx_bps) ?? 0)
    const rx = Math.max(0, toFiniteNumber(edge?.rx_bps) ?? 0)
    const cap = Math.max(0, toFiniteNumber(edge?.capacity_bps) ?? 0)
    const status = String(edge?.status || "up").toLowerCase()

    if (!merged.has(pairKey)) {
      merged.set(pairKey, {
        id: edge?.id || pairKey,
        source_site_id: aId,
        target_site_id: bId,
        source_name: siteById.get(aId).site_name,
        target_name: siteById.get(bId).site_name,
        source_uid: forwardOrder ? srcUid : dstUid,
        target_uid: forwardOrder ? dstUid : srcUid,
        source_if: forwardOrder ? edge?.source_if : edge?.target_if,
        target_if: forwardOrder ? edge?.target_if : edge?.source_if,
        forward_bps: 0,
        reverse_bps: 0,
        capacity_bps: 0,
        errors_per_sec: 0,
        discards_per_sec: 0,
        status: "up",
        member_count: 0,
      })
    }

    const agg = merged.get(pairKey)
    agg.forward_bps += forwardOrder ? tx : rx
    agg.reverse_bps += forwardOrder ? rx : tx
    agg.capacity_bps += cap
    agg.errors_per_sec += Math.max(0, toFiniteNumber(edge?.errors_per_sec) ?? 0)
    agg.discards_per_sec += Math.max(0, toFiniteNumber(edge?.discards_per_sec) ?? 0)
    if (status === "down") agg.status = "down"
    agg.member_count += 1
  }

  const links = []
  for (const agg of merged.values()) {
    const cap = agg.capacity_bps
    const fwdPct = cap > 0 ? Math.min(100, Math.round((agg.forward_bps / cap) * 1000) / 10) : 0
    const revPct = cap > 0 ? Math.min(100, Math.round((agg.reverse_bps / cap) * 1000) / 10) : 0

    links.push({
      ...agg,
      forward_label: formatBitrate(agg.forward_bps),
      reverse_label: formatBitrate(agg.reverse_bps),
      forward_pct: fwdPct,
      reverse_pct: revPct,
      forward_tone: utilizationTone(fwdPct, warnPct, critPct, agg.status, effectiveTheme),
      reverse_tone: utilizationTone(revPct, warnPct, critPct, agg.status, effectiveTheme),
      forward_half_w: arrowHalfWidthForBps(agg.forward_bps, cap),
      reverse_half_w: arrowHalfWidthForBps(agg.reverse_bps, cap),
    })
  }

  return links
}

export function buildSparklineGeometry(series = [], width = 176, height = 28) {
  const values = Array.isArray(series) ? series.map((v) => Math.max(0, toFiniteNumber(v) ?? 0)) : []
  if (values.length === 0) {
    return {areaPath: "", linePath: "", points: []}
  }
  const maxVal = Math.max(1, ...values)
  const stepX = values.length > 1 ? width / (values.length - 1) : width
  const padTop = 3
  const usableH = Math.max(6, height - padTop - 1)

  const points = values.map((val, idx) => {
    const x = values.length > 1 ? idx * stepX : width / 2
    const ratio = val / maxVal
    const y = height - Math.max(2, ratio * usableH)
    return {x, y}
  })

  const linePath = points
    .map((pt, idx) => `${idx === 0 ? "M" : "L"}${pt.x.toFixed(1)},${pt.y.toFixed(1)}`)
    .join(" ")
  const areaPath = `${linePath} L${width.toFixed(1)},${height.toFixed(1)} L0,${height.toFixed(1)} Z`

  return {areaPath, linePath, points}
}

export function buildWeathermapViewModel({
  devices = [],
  liveEdges = [],
  replayFrames = [],
  timelineIndex = null,
  activeMap = null,
  syntheticScenario = null,
  forceSynthetic = false,
  effectiveTheme = "dark",
}) {
  const warnPct = activeMap?.warn_pct ?? DEFAULT_WARN_PCT
  const critPct = activeMap?.crit_pct ?? DEFAULT_CRIT_PCT

  const liveAgg = aggregateSites(devices)
  const liveMergedLinks = aggregateLinksBetweenSites(
    liveEdges,
    liveAgg.sites,
    liveAgg.deviceToSite,
    warnPct,
    critPct,
    effectiveTheme,
  )
  const hasLiveTopology = liveAgg.sites.length > 0 && (liveMergedLinks.length > 0 || replayFrames.length > 0)

  const useSynthetic = forceSynthetic || (!hasLiveTopology && Boolean(syntheticScenario))

  if (useSynthetic && syntheticScenario) {
    const frames = syntheticScenario.frames || []
    const clampedIdx =
      timelineIndex !== null && frames.length > 0
        ? Math.max(0, Math.min(frames.length - 1, Math.floor(timelineIndex)))
        : Math.min(syntheticScenario.defaultIndex ?? 0, Math.max(0, frames.length - 1))

    const current = frames[clampedIdx] || frames[0]
    const agg = aggregateSites(current?.nodes || [])
    const links = aggregateLinksBetweenSites(
      current?.edges || [],
      agg.sites,
      agg.deviceToSite,
      warnPct,
      critPct,
      effectiveTheme,
    )
    const series = frames.map((f) => f.total_bps || 0)

    return {
      source: "preview",
      sites: agg.sites,
      links,
      timeline: {
        count: frames.length,
        index: clampedIdx,
        clock: current?.clock || "11:55",
        series,
      },
      summary: {
        siteCount: agg.sites.length,
        linkCount: links.length,
        totalBps: links.reduce((sum, l) => sum + l.forward_bps + l.reverse_bps, 0),
        congestedCount: links.filter(
          (l) =>
            l.forward_tone.band === "warning" ||
            l.forward_tone.band === "critical" ||
            l.reverse_tone.band === "warning" ||
            l.reverse_tone.band === "critical",
        ).length,
      },
    }
  }

  // Live SRQL + optional replay frames
  const frames = Array.isArray(replayFrames) ? replayFrames : []
  const isLiveTail = timelineIndex === null || frames.length === 0 || timelineIndex >= frames.length - 1
  const clampedIdx =
    frames.length > 0
      ? isLiveTail
        ? frames.length - 1
        : Math.max(0, Math.min(frames.length - 1, Math.floor(timelineIndex)))
      : 0

  const selectedFrame = !isLiveTail && frames[clampedIdx] ? frames[clampedIdx] : null
  const activeEdges = selectedFrame?.edges || liveEdges
  const activeDevices = selectedFrame?.nodes?.length ? selectedFrame.nodes : devices
  const agg = aggregateSites(activeDevices)
  const links = aggregateLinksBetweenSites(activeEdges, agg.sites, agg.deviceToSite, warnPct, critPct, effectiveTheme)

  const series =
    frames.length > 1
      ? frames.map((f) =>
          (Array.isArray(f.edges) ? f.edges : []).reduce(
            (sum, e) => sum + Math.max(0, toFiniteNumber(e?.tx_bps) ?? 0) + Math.max(0, toFiniteNumber(e?.rx_bps) ?? 0),
            0,
          ),
        )
      : [links.reduce((sum, l) => sum + l.forward_bps + l.reverse_bps, 0)]

  let clock = "LIVE"
  if (selectedFrame?.captured_at || selectedFrame?.timestamp) {
    const dt = new Date(selectedFrame.captured_at || selectedFrame.timestamp)
    if (!Number.isNaN(dt.getTime())) {
      clock = `${String(dt.getUTCHours()).padStart(2, "0")}:${String(dt.getUTCMinutes()).padStart(2, "0")}`
    }
  }

  return {
    source: "live",
    sites: agg.sites,
    links,
    timeline: {
      count: Math.max(1, frames.length),
      index: clampedIdx,
      clock,
      series,
    },
    summary: {
      siteCount: agg.sites.length,
      linkCount: links.length,
      totalBps: links.reduce((sum, l) => sum + l.forward_bps + l.reverse_bps, 0),
      congestedCount: links.filter(
        (l) =>
          l.forward_tone.band === "warning" ||
          l.forward_tone.band === "critical" ||
          l.reverse_tone.band === "warning" ||
          l.reverse_tone.band === "critical",
      ).length,
    },
  }
}
