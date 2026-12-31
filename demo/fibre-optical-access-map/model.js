export function classifyRxPower(rxDbm, warnThreshold = -22, critThreshold = -27) {
  const val = Number(rxDbm)
  if (!Number.isFinite(val)) return "unknown"
  if (val < critThreshold) return "critical"
  if (val < warnThreshold) return "warning"
  return "ok"
}

export function buildOpticalDistrictFeatures(districts) {
  return (Array.isArray(districts) ? districts : []).map((d) => ({
    type: "Feature",
    geometry: {
      type: "Point",
      coordinates: [Number(d.lon || 0), Number(d.lat || 0)],
    },
    properties: {
      id: d.id,
      name: d.name,
      rx_dbm: Number(d.rx_dbm),
      status: classifyRxPower(d.rx_dbm),
    },
  }))
}
