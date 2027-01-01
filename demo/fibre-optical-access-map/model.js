export function classifyRxPower(rxDbm, warnThreshold = -22, critThreshold = -27) {
  if (rxDbm === null || rxDbm === undefined || rxDbm === "") return "unknown"
  const val = Number(rxDbm)
  if (!Number.isFinite(val)) return "unknown"
  if (val < critThreshold) return "critical"
  if (val < warnThreshold) return "warning"
  return "ok"
}

export function rxStatusColor(status) {
  switch (status) {
    case "critical":
      return [239, 68, 68, 230]
    case "warning":
      return [245, 158, 11, 230]
    case "ok":
      return [16, 185, 129, 230]
    default:
      return [100, 116, 139, 210]
  }
}

function isOpticalRxMetric(row) {
  if (row?.rx_dbm !== undefined && row?.rx_dbm !== null) return true
  const name = String(row?.metric_name || "").toLowerCase()
  const unit = String(row?.unit || row?.metadata?.unit || "").trim().toLowerCase()
  const hasExplicitRx =
    name.includes("rxpower") ||
    name.includes("rx_power") ||
    name.includes("rx_dbm") ||
    name.includes("opticalrx") ||
    name.includes("optical_rx")
  if (!hasExplicitRx) return false
  if (name.includes("txpower") || name.includes("tx_power") || name.includes("tx_dbm")) return false
  return unit === "" || unit === "dbm"
}

function sampleTimeMs(row) {
  const raw = row?.timestamp ?? row?.time ?? 0
  if (typeof raw === "number") return raw
  const parsed = Date.parse(String(raw))
  return Number.isFinite(parsed) ? parsed : 0
}

export function buildOpticalDistrictFeatures(devices, opticalMetrics) {
  const safeDevices = Array.isArray(devices) ? devices : []
  const safeMetrics = Array.isArray(opticalMetrics) ? opticalMetrics : []

  // Keep latest optical RX reading per device_id.
  const latestRxByDevice = new Map()
  for (const m of safeMetrics) {
    if (!isOpticalRxMetric(m)) continue
    const deviceId = m?.device_id || m?.uid || m?.id
    if (!deviceId) continue
    const rawVal = m.rx_dbm ?? m.value
    const val = Number(rawVal)
    if (!Number.isFinite(val)) continue
    const ts = sampleTimeMs(m)
    const prev = latestRxByDevice.get(deviceId)
    if (!prev || ts >= prev.ts) {
      latestRxByDevice.set(deviceId, { ts, rx_dbm: val, metric_name: m.metric_name || "opticalRxPower" })
    }
  }

  return safeDevices
    .map((d) => {
      const id = d?.uid || d?.device_id || d?.id
      const lat = Number(d?.lat ?? d?.latitude ?? d?.metadata?.lat)
      const lon = Number(d?.lon ?? d?.longitude ?? d?.metadata?.lon)
      if (!id || !Number.isFinite(lat) || !Number.isFinite(lon)) return null

      const reading = latestRxByDevice.get(id)
      const rxDbm = reading ? reading.rx_dbm : null
      const status = classifyRxPower(rxDbm)

      return {
        type: "Feature",
        geometry: {
          type: "Point",
          coordinates: [lon, lat],
        },
        properties: {
          id,
          name: String(d?.hostname || d?.name || id),
          ip: d?.ip || null,
          rx_dbm: rxDbm,
          status,
        },
      }
    })
    .filter(Boolean)
}
