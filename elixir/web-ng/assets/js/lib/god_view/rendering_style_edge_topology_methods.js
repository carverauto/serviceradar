const TOPOLOGY_VISUAL_PROFILES = {
  backbone: {
    mantleAlphaScale: 1.0,
    mantleAlphaFloor: 24,
    mantleWidthScale: 1.0,
    crustAlphaScale: 1.0,
    crustAlphaFloor: 28,
    crustWidthScale: 1.0,
    particleDensityScale: 1.0,
    particleAlphaScale: 1.0,
    particleSizeScale: 1.0,
  },
  inferred: {
    mantleAlphaScale: 0.8,
    mantleAlphaFloor: 20,
    mantleWidthScale: 0.88,
    crustAlphaScale: 0.82,
    crustAlphaFloor: 24,
    crustWidthScale: 0.9,
    particleDensityScale: 0.72,
    particleAlphaScale: 0.8,
    particleSizeScale: 0.92,
  },
  logical: {
    mantleAlphaScale: 0.92,
    mantleAlphaFloor: 22,
    mantleWidthScale: 0.96,
    crustAlphaScale: 0.94,
    crustAlphaFloor: 26,
    crustWidthScale: 0.98,
    particleDensityScale: 0.88,
    particleAlphaScale: 0.92,
    particleSizeScale: 0.96,
  },
  hosted: {
    mantleAlphaScale: 0.78,
    mantleAlphaFloor: 18,
    mantleWidthScale: 0.84,
    crustAlphaScale: 0.8,
    crustAlphaFloor: 22,
    crustWidthScale: 0.88,
    particleDensityScale: 0.5,
    particleAlphaScale: 0.62,
    particleSizeScale: 0.9,
  },
  observed: {
    mantleAlphaScale: 0.56,
    mantleAlphaFloor: 16,
    mantleWidthScale: 0.72,
    crustAlphaScale: 0.6,
    crustAlphaFloor: 20,
    crustWidthScale: 0.78,
    particleDensityScale: 0.32,
    particleAlphaScale: 0.46,
    particleSizeScale: 0.84,
  },
  endpoints: {
    mantleAlphaScale: 0.48,
    mantleAlphaFloor: 16,
    mantleWidthScale: 0.68,
    crustAlphaScale: 0.56,
    crustAlphaFloor: 20,
    crustWidthScale: 0.74,
    particleDensityScale: 0.28,
    particleAlphaScale: 0.42,
    particleSizeScale: 0.82,
  },
  external: {
    mantleAlphaScale: 0.9,
    mantleAlphaFloor: 24,
    mantleWidthScale: 1.0,
    crustAlphaScale: 0.96,
    crustAlphaFloor: 32,
    crustWidthScale: 1.05,
    particleDensityScale: 0.7,
    particleAlphaScale: 0.85,
    particleSizeScale: 0.95,
  },
  unknown: {
    mantleAlphaScale: 0.9,
    mantleAlphaFloor: 22,
    mantleWidthScale: 0.94,
    crustAlphaScale: 0.9,
    crustAlphaFloor: 24,
    crustWidthScale: 0.94,
    particleDensityScale: 0.85,
    particleAlphaScale: 0.88,
    particleSizeScale: 0.96,
  },
}

export function relationIsStale(relation) {
  if (relation?.stale === true) return true
  if (relation?.stale === false) return false
  return relation?.details?.stale === true
}

export function inferredOnly(counts) {
  return counts?.inferred > 0 && !Object.keys(counts).some(key => key !== "inferred" && counts[key] > 0)
}

function normalizeTopologyClass(value) {
  const normalized = String(value || "").trim().toLowerCase()
  if (normalized === "endpoint") return "endpoints"
  if (
    normalized === "inferred" ||
    normalized === "logical" ||
    normalized === "hosted" ||
    normalized === "observed" ||
    normalized === "endpoints" ||
    normalized === "backbone" ||
    normalized === "external" ||
    normalized === "unknown"
  ) {
    return normalized
  }

  return "unknown"
}

function dominantTopologyClassFromCounts(classCounts) {
  if (!classCounts || typeof classCounts !== "object") return null

  const orderedCounts = [
    ["backbone", Number(classCounts.backbone || 0)],
    ["logical", Number(classCounts.logical || 0)],
    ["hosted", Number(classCounts.hosted || 0)],
    ["inferred", Number(classCounts.inferred || 0)],
    ["observed", Number(classCounts.observed || 0)],
    ["endpoints", Number(classCounts.endpoints || 0)],
    ["external", Number(classCounts.external || 0)],
    ["unknown", Number(classCounts.unknown || 0)],
  ]

  let bestClass = null
  let bestCount = -1
  for (const [name, count] of orderedCounts) {
    if (count > bestCount) {
      bestClass = name
      bestCount = count
    }
  }

  return bestCount > 0 ? bestClass : null
}

export function edgeTopologyClassValue(edge) {
  const explicit = normalizeTopologyClass(edge?.topologyClass)
  if (explicit !== "unknown") return explicit

  return dominantTopologyClassFromCounts(edge?.topologyClassCounts) || explicit
}

export function edgeTopologyVisualStyleValue(edge) {
  const topologyClass = edgeTopologyClassValue(edge)
  return TOPOLOGY_VISUAL_PROFILES[topologyClass] || TOPOLOGY_VISUAL_PROFILES.unknown
}

export const godViewRenderingStyleEdgeTopologyMethods = {
  edgeTopologyClass(edge) {
    return edgeTopologyClassValue(edge)
  },
  edgeTopologyVisualStyle(edge) {
    return edgeTopologyVisualStyleValue(edge)
  },
  edgeEnabledByTopologyLayer(edge) {
    const classCounts = edge?.topologyClassCounts
    if (classCounts && typeof classCounts === "object") {
      const showBackbone =
        Number(classCounts.backbone || 0) > 0 && this.state.topologyLayers.backbone !== false
      const showLogical =
        Number(classCounts.logical || 0) > 0 && this.state.topologyLayers.backbone !== false
      const showHosted =
        Number(classCounts.hosted || 0) > 0 && this.state.topologyLayers.backbone !== false
      const showInferred =
        Number(classCounts.inferred || 0) > 0 && this.state.topologyLayers.inferred === true
      const showObserved =
        Number(classCounts.observed || 0) > 0 && this.state.topologyLayers.endpoints === true
      const showEndpoints =
        Number(classCounts.endpoints || 0) > 0 && this.state.topologyLayers.endpoints === true
      const showExternal =
        Number(classCounts.external || 0) > 0 && this.state.topologyLayers.horizon_egress === true
      const showUnknown =
        Number(classCounts.unknown || 0) > 0 && this.state.topologyLayers.backbone !== false
      return showBackbone || showLogical || showHosted || showInferred || showObserved || showEndpoints || showExternal || showUnknown
    }

    const topologyClass = edgeTopologyClassValue(edge)
    if (topologyClass === "inferred") return this.state.topologyLayers.inferred === true
    if (topologyClass === "observed") return this.state.topologyLayers.endpoints === true
    if (topologyClass === "endpoints") return this.state.topologyLayers.endpoints === true
    if (topologyClass === "external") return this.state.topologyLayers.horizon_egress === true
    return this.state.topologyLayers.backbone !== false
  },
}
