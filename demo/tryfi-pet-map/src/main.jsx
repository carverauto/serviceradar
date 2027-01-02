import React, {useCallback, useEffect, useMemo, useState} from "react"
import {
  mountReactDashboard,
  useDashboardMapbox,
  useDashboardSettings,
  useDashboardTheme,
  useFrameRows,
} from "@carverauto/serviceradar-dashboard-sdk/react"
import {path, polygon, scatter, useDeckLayers, useDeckMap} from "@carverauto/serviceradar-dashboard-sdk/map"
import {useMapPopup} from "@carverauto/serviceradar-dashboard-sdk/popup"

const DEFAULT_CENTER_LAT = 37.7749
const DEFAULT_CENTER_LON = -122.4194
const DEFAULT_ZOOM = 15
const DEFAULT_LOW_BATTERY_PCT = 20
const EARTH_RADIUS_M = 6371000
const MIN_ZONE_RADIUS_M = 1
const MAX_ZONE_RADIUS_M = 100000
const CIRCLE_SEGMENTS = 48

function getRowTags(row) {
  if (!row || typeof row !== "object") return {}
  if (row.tags && typeof row.tags === "object") return row.tags
  return {}
}

function pickField(row, key, fallback) {
  if (row && row[key] !== undefined && row[key] !== null && row[key] !== "") return row[key]
  const tags = getRowTags(row)
  if (tags[key] !== undefined && tags[key] !== null && tags[key] !== "") return tags[key]
  return fallback
}

function toFiniteNumber(value) {
  if (value === undefined || value === null || value === "") return null
  const num = Number(value)
  return Number.isFinite(num) ? num : null
}

function isValidCoord(lat, lon) {
  return lat !== null && lon !== null && lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180
}

function parseGaugeFlag(value, defaultValue) {
  const num = toFiniteNumber(value)
  if (num === null) return defaultValue
  return num > 0
}

function parseTimestampMs(value) {
  if (!value) return 0
  const ms = Date.parse(String(value))
  return Number.isFinite(ms) ? ms : 0
}

function formatTimestamp(value) {
  const ms = parseTimestampMs(value)
  if (!ms) return "Unknown"
  return new Date(ms).toLocaleString()
}

function circleToPolygon(centerLat, centerLon, radiusM) {
  const latRad = (centerLat * Math.PI) / 180
  const cosLat = Math.max(0.01, Math.cos(latRad))
  const ring = []
  for (let i = 0; i <= CIRCLE_SEGMENTS; i += 1) {
    const theta = (i / CIRCLE_SEGMENTS) * Math.PI * 2
    const dLat = ((radiusM * Math.sin(theta)) / EARTH_RADIUS_M) * (180 / Math.PI)
    const dLon = ((radiusM * Math.cos(theta)) / (EARTH_RADIUS_M * cosLat)) * (180 / Math.PI)
    ring.push([centerLon + dLon, centerLat + dLat])
  }
  return ring
}

function normalizeZone(raw, index) {
  if (!raw || typeof raw !== "object") return null
  const id = String(raw.id || `zone-${index + 1}`)
  const name = String(raw.name || id)
  const petIds = Array.isArray(raw.pet_ids) ? raw.pet_ids.map((item) => String(item)) : null

  const hasAnyCircle =
    (raw.center_lat !== undefined && raw.center_lat !== null) ||
    (raw.center_lon !== undefined && raw.center_lon !== null) ||
    (raw.radius_m !== undefined && raw.radius_m !== null)
  const hasPoly = raw.polygon !== undefined && raw.polygon !== null

  if (hasAnyCircle === hasPoly) return null

  if (hasPoly) {
    if (!Array.isArray(raw.polygon) || raw.polygon.length < 3) return null
    const ring = []
    for (const pt of raw.polygon) {
      if (!Array.isArray(pt) || pt.length !== 2) return null
      const lon = toFiniteNumber(pt[0])
      const lat = toFiniteNumber(pt[1])
      if (!isValidCoord(lat, lon)) return null
      ring.push([lon, lat])
    }
    const first = ring[0]
    const last = ring[ring.length - 1]
    if (first[0] !== last[0] || first[1] !== last[1]) {
      ring.push([first[0], first[1]])
    }
    return {id, name, petIds, ring, kind: "polygon"}
  }

  const centerLat = toFiniteNumber(raw.center_lat)
  const centerLon = toFiniteNumber(raw.center_lon)
  const radiusM = toFiniteNumber(raw.radius_m)
  if (!isValidCoord(centerLat, centerLon) || radiusM === null || radiusM < MIN_ZONE_RADIUS_M || radiusM > MAX_ZONE_RADIUS_M) {
    return null
  }
  return {
    id,
    name,
    petIds,
    ring: circleToPolygon(centerLat, centerLon, radiusM),
    kind: "circle",
    radiusM,
  }
}

function parseAllowedZones(raw) {
  let list = []
  if (Array.isArray(raw)) {
    list = raw
  } else if (typeof raw === "string" && raw.trim() !== "") {
    try {
      const decoded = JSON.parse(raw)
      if (Array.isArray(decoded)) list = decoded
    } catch (_err) {
      list = []
    }
  }
  return list.map(normalizeZone).filter(Boolean)
}

function buildMetricIndex(rows, keyName) {
  const latest = new Map()
  const byObservation = new Map()
  for (const row of rows) {
    const rawId = pickField(row, keyName, null)
    if (rawId === null) continue
    const key = String(rawId).trim()
    if (!key) continue
    const ts = parseTimestampMs(row.timestamp)
    const val = toFiniteNumber(row.value)
    if (val === null) continue
    const obsKey = `${key}\u0000${ts}`
    if (!byObservation.has(obsKey)) {
      byObservation.set(obsKey, val)
    }
    const prev = latest.get(key)
    if (!prev || ts >= prev.ts) {
      latest.set(key, {value: val, ts})
    }
  }
  return {latest, byObservation}
}

function lookupMetric(index, id, ts) {
  const exact = index.byObservation.get(`${id}\u0000${ts}`)
  if (exact !== undefined) return exact
  const latest = index.latest.get(id)
  return latest ? latest.value : null
}

function buildPetData(locationRows, batteryRows, stepRows, lostModeRows, distanceRows, errorRadiusRows, lowBatteryPct) {
  const batteryIndex = buildMetricIndex(batteryRows, "pet_id")
  const stepsIndex = buildMetricIndex(stepRows, "pet_id")
  const lostModeIndex = buildMetricIndex(lostModeRows, "pet_id")
  const distanceIndex = buildMetricIndex(distanceRows, "pet_id")
  const errorRadiusIndex = buildMetricIndex(errorRadiusRows, "pet_id")
  const grouped = new Map()

  for (const row of locationRows) {
    const rawPetId = pickField(row, "pet_id", null)
    if (rawPetId === null) continue
    const petId = String(rawPetId).trim()
    if (!petId) continue
    const lat = toFiniteNumber(pickField(row, "latitude", null))
    const lon = toFiniteNumber(pickField(row, "longitude", null))
    if (!isValidCoord(lat, lon)) continue
    const ts = parseTimestampMs(row.timestamp)
    const inAllowed = parseGaugeFlag(row.value, true)
    const lostVal = lookupMetric(lostModeIndex, petId, ts)
    const distVal = lookupMetric(distanceIndex, petId, ts)
    const errorRadiusVal = lookupMetric(errorRadiusIndex, petId, ts)

    const point = {
      pet_id: petId,
      pet_name: String(pickField(row, "pet_name", petId)),
      household_id: String(pickField(row, "household_id", "")),
      area_name: String(pickField(row, "area_name", "Unknown")),
      zone_name: String(pickField(row, "zone_name", "Default")),
      activity_type: String(pickField(row, "activity_type", "UNKNOWN")),
      connection_type: String(pickField(row, "connection_type", "UNKNOWN")),
      in_allowed_zone: inAllowed,
      lost_mode: lostVal !== null && lostVal > 0,
      distance_outside_zone_m: distVal !== null && distVal > 0 ? distVal : 0,
      error_radius_m: errorRadiusVal,
      latitude: lat,
      longitude: lon,
      timestamp: row.timestamp || "",
      ts,
    }

    if (!grouped.has(petId)) grouped.set(petId, [])
    grouped.get(petId).push(point)
  }

  const pets = []
  const trails = []

  for (const [petId, points] of grouped.entries()) {
    points.sort((a, b) => a.ts - b.ts)
    const latest = points[points.length - 1]
    const battery = lookupMetric(batteryIndex, petId, latest.ts)
    const steps = lookupMetric(stepsIndex, petId, latest.ts)
    const lowBattery = battery !== null && battery <= lowBatteryPct

    let status = "ok"
    if (latest.lost_mode) status = "lost"
    else if (!latest.in_allowed_zone) status = "breach"
    else if (lowBattery) status = "low_battery"

    pets.push({
      ...latest,
      battery_percent: battery,
      daily_steps: steps,
      low_battery: lowBattery,
      status,
    })

    if (points.length >= 2) {
      trails.push({
        pet_id: petId,
        pet_name: latest.pet_name,
        status,
        path: points.map((pt) => [pt.longitude, pt.latitude]),
      })
    }
  }

  const rank = {lost: 0, breach: 1, low_battery: 2, ok: 3}
  pets.sort((a, b) => {
    const diff = (rank[a.status] ?? 9) - (rank[b.status] ?? 9)
    if (diff !== 0) return diff
    return a.pet_name.localeCompare(b.pet_name)
  })

  return {pets, trails}
}

function buildBases(baseRows) {
  const byId = new Map()
  for (const row of baseRows) {
    const rawBaseId = pickField(row, "base_id", null)
    if (rawBaseId === null) continue
    const baseId = String(rawBaseId).trim()
    if (!baseId) continue
    const lat = toFiniteNumber(pickField(row, "latitude", null))
    const lon = toFiniteNumber(pickField(row, "longitude", null))
    if (!isValidCoord(lat, lon)) continue
    const ts = parseTimestampMs(row.timestamp)
    const prev = byId.get(baseId)
    if (!prev || ts >= prev.ts) {
      byId.set(baseId, {
        base_id: baseId,
        base_name: String(pickField(row, "base_name", baseId)),
        household_id: String(pickField(row, "household_id", "")),
        online: parseGaugeFlag(row.value, false),
        latitude: lat,
        longitude: lon,
        timestamp: row.timestamp || "",
        ts,
      })
    }
  }
  return Array.from(byId.values())
}

function petFillColor(status) {
  if (status === "lost" || status === "breach") return [220, 38, 38, 240]
  if (status === "low_battery") return [217, 119, 6, 240]
  return [16, 185, 129, 240]
}

function trailColor(status) {
  if (status === "lost" || status === "breach") return [239, 68, 68, 200]
  if (status === "low_battery") return [245, 158, 11, 185]
  return [52, 211, 153, 180]
}

function statusMeta(status) {
  if (status === "lost") {
    return {label: "Lost Mode", bg: "rgba(220, 38, 38, 0.18)", fg: "#fca5a5", border: "rgba(220, 38, 38, 0.55)"}
  }
  if (status === "breach") {
    return {label: "Geofence Breach", bg: "rgba(220, 38, 38, 0.16)", fg: "#fca5a5", border: "rgba(220, 38, 38, 0.5)"}
  }
  if (status === "low_battery") {
    return {label: "Low Battery", bg: "rgba(217, 119, 6, 0.18)", fg: "#fcd34d", border: "rgba(217, 119, 6, 0.5)"}
  }
  return {label: "Inside Zone", bg: "rgba(16, 185, 129, 0.16)", fg: "#6ee7b7", border: "rgba(16, 185, 129, 0.45)"}
}

function lightStatusMeta(status) {
  if (status === "lost" || status === "breach") {
    return {label: status === "lost" ? "Lost Mode" : "Geofence Breach", bg: "#fee2e2", fg: "#991b1b", border: "#fca5a5"}
  }
  if (status === "low_battery") {
    return {label: "Low Battery", bg: "#fef3c7", fg: "#92400e", border: "#fcd34d"}
  }
  return {label: "Inside Zone", bg: "#d1fae5", fg: "#065f46", border: "#6ee7b7"}
}

function TryFiPetMapDashboard() {
  const locationRows = useFrameRows("pet_locations", {decode: "auto"})
  const batteryRows = useFrameRows("pet_battery", {decode: "auto"})
  const stepRows = useFrameRows("pet_steps", {decode: "auto"})
  const lostModeRows = useFrameRows("pet_lost_mode", {decode: "auto"})
  const distanceRows = useFrameRows("pet_distance_outside", {decode: "auto"})
  const errorRadiusRows = useFrameRows("pet_error_radius", {decode: "auto"})
  const baseRows = useFrameRows("base_stations", {decode: "auto"})
  const settings = useDashboardSettings() || {}
  const mapbox = useDashboardMapbox() || {}
  const dark = useDashboardTheme() === "dark"

  const [showZones, setShowZones] = useState(true)
  const [selected, setSelected] = useState(null)

  const lowBatteryPct = toFiniteNumber(settings.low_battery_warn_pct) ?? DEFAULT_LOW_BATTERY_PCT
  const defaultLat = toFiniteNumber(settings.default_center_lat) ?? DEFAULT_CENTER_LAT
  const defaultLon = toFiniteNumber(settings.default_center_lon) ?? DEFAULT_CENTER_LON
  const defaultZoom = toFiniteNumber(settings.default_zoom) ?? DEFAULT_ZOOM

  const allowedZones = useMemo(() => parseAllowedZones(settings.allowed_zones), [settings.allowed_zones])

  const {pets, trails} = useMemo(
    () => buildPetData(locationRows, batteryRows, stepRows, lostModeRows, distanceRows, errorRadiusRows, lowBatteryPct),
    [locationRows, batteryRows, stepRows, lostModeRows, distanceRows, errorRadiusRows, lowBatteryPct],
  )

  const bases = useMemo(() => buildBases(baseRows), [baseRows])

  const selectedEntity = useMemo(() => {
    if (!selected) return null
    if (selected.kind === "base") {
      const base = bases.find((b) => b.base_id === selected.id)
      return base ? {kind: "base", item: base} : null
    }
    const pet = pets.find((p) => p.pet_id === selected.id)
    return pet ? {kind: "pet", item: pet} : null
  }, [selected, pets, bases])

  const breachedPets = useMemo(
    () => pets.filter((pet) => pet.status === "breach" || pet.status === "lost"),
    [pets],
  )

  const zoneFeatures = useMemo(() => {
    const anyBreach = breachedPets.length > 0
    return allowedZones.map((zone) => {
      const breached = anyBreach && breachedPets.some((pet) => {
        if (zone.petIds && zone.petIds.length > 0) return zone.petIds.includes(pet.pet_id)
        return pet.zone_name === zone.name || pet.zone_name === "Default"
      })
      return {...zone, breached}
    })
  }, [allowedZones, breachedPets])

  const initialCenter = useMemo(() => {
    if (pets.length > 0) return [pets[0].longitude, pets[0].latitude]
    if (bases.length > 0) return [bases[0].longitude, bases[0].latitude]
    return [defaultLon, defaultLat]
  }, [pets, bases, defaultLon, defaultLat])

  const handle = useDeckMap({
    initialViewState: {
      center: initialCenter,
      zoom: defaultZoom,
      bearing: 0,
      pitch: 0,
    },
    viewportThrottleMs: 120,
  })

  const popup = useMapPopup(handle.map, {
    closeOnClick: false,
    offset: 14,
    onClose: () => setSelected(null),
  })

  const onPetClick = useCallback((info) => {
    const pet = info?.object
    if (!pet) return
    setSelected({kind: "pet", id: pet.pet_id})
  }, [])

  const onBaseClick = useCallback((info) => {
    const base = info?.object
    if (!base) return
    setSelected({kind: "base", id: base.base_id})
  }, [])

  useDeckLayers(handle, {
    allowed_zones: polygon("tryfi-allowed-zones", {
      data: showZones ? zoneFeatures : [],
      accessors: {
        getPolygon: (z) => z.ring,
        getFillColor: (z) => (z.breached ? [239, 68, 68, 42] : [16, 185, 129, 36]),
        getLineColor: (z) => (z.breached ? [220, 38, 38, 220] : [16, 185, 129, 210]),
        getLineWidth: 2,
      },
      visualProps: {
        pickable: false,
        filled: true,
        stroked: true,
        lineWidthUnits: "pixels",
        updateTriggers: {
          getFillColor: [breachedPets.length],
          getLineColor: [breachedPets.length],
        },
      },
    }),
    pet_trails: path("tryfi-pet-trails", {
      data: trails,
      accessors: {
        getPath: (t) => t.path,
        getColor: (t) => trailColor(t.status),
        getWidth: 3,
      },
      visualProps: {
        pickable: false,
        widthUnits: "pixels",
        capRounded: true,
        jointRounded: true,
      },
    }),
    base_stations: scatter("tryfi-base-stations", {
      data: bases,
      accessors: {
        getPosition: (b) => [b.longitude, b.latitude],
        getRadius: 7,
        getFillColor: (b) => (b.online ? [56, 189, 248, 235] : [100, 116, 139, 220]),
        getLineColor: dark ? [15, 23, 42, 255] : [255, 255, 255, 255],
      },
      visualProps: {
        pickable: true,
        radiusUnits: "pixels",
        filled: true,
        stroked: true,
        lineWidthUnits: "pixels",
        getLineWidth: 2,
        updateTriggers: {getLineColor: [dark]},
      },
      events: {onClick: onBaseClick},
    }),
    pet_markers: scatter("tryfi-pet-markers", {
      data: pets,
      accessors: {
        getPosition: (p) => [p.longitude, p.latitude],
        getRadius: (p) => (p.status === "lost" || p.status === "breach" ? 11 : 9),
        getFillColor: (p) => petFillColor(p.status),
        getLineColor: dark ? [15, 23, 42, 255] : [255, 255, 255, 255],
      },
      visualProps: {
        pickable: true,
        radiusUnits: "pixels",
        filled: true,
        stroked: true,
        lineWidthUnits: "pixels",
        getLineWidth: 2.5,
        updateTriggers: {getLineColor: [dark]},
      },
      events: {onClick: onPetClick},
    }),
  })

  useEffect(() => {
    if (!selectedEntity) {
      popup.close()
      if (selected) setSelected(null)
      return
    }

    if (selectedEntity.kind === "base") {
      const base = selectedEntity.item
      popup.open({
        coordinates: [base.longitude, base.latitude],
        content: (
          <div style={{minWidth: 190, fontSize: 12, lineHeight: 1.45, color: "#0f172a"}}>
            <div style={{fontWeight: 700, fontSize: 13}}>{base.base_name}</div>
            <div style={{marginTop: 4}}>
              Status: <strong>{base.online ? "Online" : "Offline"}</strong>
            </div>
            <div style={{color: "#475569", marginTop: 4}}>
              Last report: {formatTimestamp(base.timestamp)}
            </div>
          </div>
        ),
      })
      return
    }

    const pet = selectedEntity.item
    const badge = lightStatusMeta(pet.status)
    popup.open({
      coordinates: [pet.longitude, pet.latitude],
      content: (
        <div style={{minWidth: 220, fontSize: 12, lineHeight: 1.45, color: "#0f172a"}}>
          <div style={{display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8}}>
            <strong style={{fontSize: 13}}>{pet.pet_name}</strong>
            <span
              style={{
                fontSize: 10,
                fontWeight: 600,
                padding: "2px 6px",
                borderRadius: 999,
                background: badge.bg,
                color: badge.fg,
                border: `1px solid ${badge.border}`,
              }}
            >
              {badge.label}
            </span>
          </div>
          <div style={{marginTop: 6, display: "grid", gridTemplateColumns: "1fr 1fr", gap: 4}}>
            <div>Battery: <strong>{pet.battery_percent !== null ? `${Math.round(pet.battery_percent)}%` : "N/A"}</strong></div>
            <div>Steps: <strong>{pet.daily_steps !== null ? Math.round(pet.daily_steps).toLocaleString() : "N/A"}</strong></div>
            <div>Activity: <strong>{pet.activity_type}</strong></div>
            <div>Link: <strong>{pet.connection_type}</strong></div>
          </div>
          {pet.distance_outside_zone_m > 0 ? (
            <div style={{marginTop: 4, color: "#991b1b", fontWeight: 600}}>
              Outside zone by {Math.round(pet.distance_outside_zone_m)} m
            </div>
          ) : null}
          {pet.error_radius_m !== null ? (
            <div style={{marginTop: 4, color: "#475569"}}>
              GPS accuracy: +/-{Math.round(pet.error_radius_m)} m
            </div>
          ) : null}
          <div style={{marginTop: 4, color: "#334155"}}>
            Area: {pet.area_name} ({pet.zone_name})
          </div>
          <div style={{marginTop: 2, color: "#64748b", fontSize: 11}}>
            Last report: {formatTimestamp(pet.timestamp)}
          </div>
        </div>
      ),
    })
  }, [selected, selectedEntity, popup])

  const focusPet = useCallback((pet) => {
    setSelected({kind: "pet", id: pet.pet_id})
    handle.flyTo({center: [pet.longitude, pet.latitude], zoom: Math.max(defaultZoom, 15)})
  }, [handle, defaultZoom])

  const palette = dark
    ? {
        bg: "#0f172a",
        panel: "rgba(15, 23, 42, 0.92)",
        card: "rgba(30, 41, 59, 0.88)",
        border: "rgba(148, 163, 184, 0.25)",
        text: "#e2e8f0",
        muted: "#94a3b8",
      }
    : {
        bg: "#e2e8f0",
        panel: "rgba(255, 255, 255, 0.94)",
        card: "rgba(248, 250, 252, 0.96)",
        border: "rgba(15, 23, 42, 0.14)",
        text: "#0f172a",
        muted: "#475569",
      }

  const hasMapboxToken = Boolean(mapbox && mapbox.access_token)
  const onlineBases = bases.filter((b) => b.online).length

  return (
    <div
      style={{
        position: "relative",
        height: "100%",
        width: "100%",
        minHeight: 480,
        background: palette.bg,
        color: palette.text,
        fontFamily: "ui-sans-serif, system-ui, sans-serif",
      }}
    >
      <div ref={handle.containerRef} style={{position: "absolute", inset: 0}} />

      {!hasMapboxToken ? (
        <div
          style={{
            position: "absolute",
            right: 16,
            bottom: 16,
            maxWidth: 300,
            padding: "8px 12px",
            borderRadius: 8,
            background: palette.panel,
            border: `1px solid ${palette.border}`,
            fontSize: 11,
            color: palette.muted,
          }}
        >
          Configure a Mapbox token in dashboard settings to display street basemap tiles.
        </div>
      ) : null}

      <aside
        style={{
          position: "absolute",
          top: 16,
          left: 16,
          width: 296,
          maxHeight: "calc(100% - 32px)",
          overflow: "auto",
          display: "flex",
          flexDirection: "column",
          gap: 10,
          padding: 12,
          borderRadius: 10,
          background: palette.panel,
          border: `1px solid ${palette.border}`,
          boxShadow: "0 10px 30px rgba(0, 0, 0, 0.25)",
        }}
      >
        <div style={{display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8}}>
          <div>
            <h1 style={{margin: 0, fontSize: 14, fontWeight: 700}}>TryFi Pet Map &amp; Geofences</h1>
            <div style={{fontSize: 11, color: palette.muted, marginTop: 2}}>
              {pets.length} pets, {onlineBases}/{bases.length} bases online
            </div>
          </div>
          <button
            type="button"
            onClick={() => setShowZones((prev) => !prev)}
            style={{
              padding: "4px 8px",
              fontSize: 11,
              fontWeight: 600,
              borderRadius: 6,
              border: `1px solid ${palette.border}`,
              background: showZones ? "rgba(16, 185, 129, 0.18)" : "transparent",
              color: palette.text,
              cursor: "pointer",
            }}
          >
            {showZones ? "Hide Zones" : "Show Zones"}
          </button>
        </div>

        {breachedPets.length > 0 ? (
          <div
            role="alert"
            style={{
              padding: "8px 10px",
              borderRadius: 8,
              background: dark ? "rgba(127, 29, 29, 0.55)" : "#fee2e2",
              border: "1px solid rgba(220, 38, 38, 0.55)",
              color: dark ? "#fecaca" : "#991b1b",
              fontSize: 12,
            }}
          >
            <strong>Active Alert:</strong>{" "}
            {breachedPets.map((p) => (
              p.status === "lost"
                ? `${p.pet_name} (Lost Mode)`
                : `${p.pet_name} (${Math.round(p.distance_outside_zone_m)} m outside zone)`
            )).join(", ")}
          </div>
        ) : null}

        <div style={{display: "flex", flexDirection: "column", gap: 8}}>
          {pets.length === 0 ? (
            <div style={{fontSize: 12, color: palette.muted, padding: "8px 0"}}>
              No pet collar telemetry received in the selected window.
            </div>
          ) : null}
          {pets.map((pet) => {
            const badge = dark ? statusMeta(pet.status) : lightStatusMeta(pet.status)
            const isSelected = selected?.kind === "pet" && selected.id === pet.pet_id
            return (
              <button
                key={pet.pet_id}
                type="button"
                onClick={() => focusPet(pet)}
                style={{
                  textAlign: "left",
                  width: "100%",
                  padding: "9px 10px",
                  borderRadius: 8,
                  border: isSelected ? "1px solid #38bdf8" : `1px solid ${palette.border}`,
                  background: palette.card,
                  color: palette.text,
                  cursor: "pointer",
                }}
              >
                <div style={{display: "flex", alignItems: "center", justifyContent: "space-between", gap: 6}}>
                  <span style={{fontWeight: 700, fontSize: 13}}>{pet.pet_name}</span>
                  <span
                    style={{
                      fontSize: 10,
                      fontWeight: 600,
                      padding: "2px 6px",
                      borderRadius: 999,
                      background: badge.bg,
                      color: badge.fg,
                      border: `1px solid ${badge.border}`,
                    }}
                  >
                    {badge.label}
                  </span>
                </div>
                <div
                  style={{
                    marginTop: 5,
                    display: "flex",
                    flexWrap: "wrap",
                    gap: "4px 10px",
                    fontSize: 11,
                    color: palette.muted,
                  }}
                >
                  <span>Bat: {pet.battery_percent !== null ? `${Math.round(pet.battery_percent)}%` : "N/A"}</span>
                  <span>Steps: {pet.daily_steps !== null ? Math.round(pet.daily_steps).toLocaleString() : "N/A"}</span>
                  <span>{pet.area_name}</span>
                </div>
                {pet.distance_outside_zone_m > 0 ? (
                  <div style={{marginTop: 4, fontSize: 11, fontWeight: 600, color: dark ? "#fca5a5" : "#991b1b"}}>
                    {Math.round(pet.distance_outside_zone_m)} m outside allowed zone
                  </div>
                ) : null}
              </button>
            )
          })}
        </div>

        <div style={{fontSize: 11, color: palette.muted, borderTop: `1px solid ${palette.border}`, paddingTop: 8}}>
          {allowedZones.length} configured geofence zone{allowedZones.length === 1 ? "" : "s"}. Click a pet or base to inspect details.
        </div>
      </aside>
    </div>
  )
}

export const mountDashboard = mountReactDashboard(TryFiPetMapDashboard, {waitForReady: true})
export default mountDashboard
