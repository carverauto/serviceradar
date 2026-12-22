import {detectThemeMode} from "./lifecycle_bootstrap_state_defaults_methods"
import {
  formatLossPct,
  formatRttUs,
  horizonEdgeHealth,
  horizonNodeDisplayLabel,
  normalizeHorizonEgressData,
} from "./horizon_egress_shared"

const CLASS_LABELS = {
  backbone: "Physical Link",
  external: "Internet Egress",
  logical: "Logical Link",
  hosted: "Hosted Link",
  endpoints: "Endpoint Link",
  inferred: "Inferred L2",
  unknown: "Topology Link",
}

const OFF_TILE_LABEL = "Off-tile endpoint"

const EVIDENCE_LABELS = {
  "direct-physical": "Direct physical",
  direct: "Direct physical",
  "direct-logical": "Direct logical",
  logical: "Direct logical",
  "external-egress": "External egress",
  external: "External egress",
  "hosted-virtual": "Hosted virtual",
  hosted: "Hosted virtual",
  "endpoint-attachment": "Endpoint attachment",
  "inferred-segment": "Inferred segment",
  inferred: "Inferred segment",
}

export function escapeTooltipHtml(value) {
  return String(value ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;")
}

export function worldTooltipStyle() {
  const dark = detectThemeMode() === "dark"
  return {
    backgroundColor: dark ? "rgba(19, 19, 22, 0.92)" : "rgba(255, 255, 255, 0.94)",
    backdropFilter: "blur(12px)",
    WebkitBackdropFilter: "blur(12px)",
    border: dark ? "1px solid rgba(63, 63, 70, 0.55)" : "1px solid rgba(203, 213, 225, 0.8)",
    borderRadius: "10px",
    boxShadow: dark ? "0 8px 32px rgba(0, 0, 0, 0.5)" : "0 8px 32px rgba(0, 0, 0, 0.12)",
    color: dark ? "#F4F4F5" : "#0F172A",
    fontFamily: "ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, 'Inter', sans-serif",
    fontSize: "12px",
    letterSpacing: "0.15px",
    lineHeight: "1.4",
    maxWidth: "360px",
    padding: "8px 10px",
    pointerEvents: "none",
    whiteSpace: "normal",
  }
}

function cleanText(value) {
  return typeof value === "string" ? value.trim() : ""
}

function formatCount(value) {
  return new Intl.NumberFormat().format(value)
}

function measuredRate(direction, field) {
  const rate = direction?.[field]
  return direction?.animate === true && Number.isFinite(rate) && rate > 0 ? rate : 0
}

export function formatLinkSpeedBps(rawBps) {
  const bps = Number(rawBps)
  if (!Number.isFinite(bps) || bps <= 0) return ""
  const formatUnit = (divisor, unit) => {
    const scaled = bps / divisor
    const text = scaled >= 100 ? Math.round(scaled).toString() : scaled.toFixed(1).replace(/\.0$/, "")
    return `${text} ${unit}`
  }
  if (bps >= 1_000_000_000) return formatUnit(1_000_000_000, "Gbps")
  if (bps >= 1_000_000) return formatUnit(1_000_000, "Mbps")
  if (bps >= 1_000) return formatUnit(1_000, "Kbps")
  return `${Math.round(bps)} bps`
}

export function formatTrafficBps(rawBps) {
  const bps = Number(rawBps)
  if (!Number.isFinite(bps) || bps <= 0) return ""
  if (bps >= 1_000_000_000) return `${(bps / 1_000_000_000).toFixed(1)} Gbps`
  if (bps >= 1_000_000) return `${(bps / 1_000_000).toFixed(1)} Mbps`
  if (bps >= 1_000) return `${(bps / 1_000).toFixed(1)} Kbps`
  return `${Math.round(bps)} bps`
}

export function formatTrafficPps(rawPps) {
  const pps = Number(rawPps)
  if (!Number.isFinite(pps) || pps <= 0) return ""
  if (pps >= 1_000_000) return `${(pps / 1_000_000).toFixed(1)} Mpps`
  if (pps >= 1_000) return `${(pps / 1_000).toFixed(1)} kpps`
  return `${Math.round(pps)} pps`
}

export function extractEdgeTraffic(edge, overlay) {
  if (!edge || !overlay || edge.stale === true || edge.topologyClass === "inferred") return null
  if (typeof overlay.flowAt !== "function" || !Number.isInteger(edge.index)) return null
  const flow = overlay.flowAt(edge.index)
  if (!flow || flow.total_relations !== edge.count || flow.selected_relations !== edge.count) return null
  const forwardPps =
    measuredRate(flow.forward, "observed_packets_per_second") ||
    measuredRate(flow.forward, "packets_per_second")
  const reversePps =
    measuredRate(flow.reverse, "observed_packets_per_second") ||
    measuredRate(flow.reverse, "packets_per_second")
  const forwardBps =
    (measuredRate(flow.forward, "observed_octets_per_second") ||
      measuredRate(flow.forward, "octets_per_second")) * 8
  const reverseBps =
    (measuredRate(flow.reverse, "observed_octets_per_second") ||
      measuredRate(flow.reverse, "octets_per_second")) * 8
  const totalBps = forwardBps + reverseBps
  const totalPps = forwardPps + reversePps
  if (totalBps + totalPps <= 0) return null
  return {totalBps, forwardBps, reverseBps, totalPps, forwardPps, reversePps}
}

function sharedRelationValue(relations, count, read) {
  if (relations.length === 0 || relations.length < count) return ""
  const [value, ...others] = new Set(relations.map(read))
  return others.length === 0 ? value : ""
}

function relationRole(relation) {
  return cleanText(relation?.role).toLowerCase()
}

export function topologyClassLabel(topologyClass, role = "") {
  if (role === "wireguard") return "WireGuard Tunnel"
  const key = cleanText(topologyClass).toLowerCase()
  return CLASS_LABELS[key] || "Topology Link"
}

function evidenceLabel(relation) {
  const raw = cleanText(relation?.evidence_class).toLowerCase()
  if (!raw) return ""
  return EVIDENCE_LABELS[raw] || raw.replaceAll("-", " ")
}

function endpointLabel(node, externalNode = null) {
  if (externalNode) return horizonNodeDisplayLabel(externalNode)
  if (!node || typeof node !== "object") return ""
  const label = cleanText(node.label)
  if (node.kind === "aggregate") {
    const count = Number(node.count || 0)
    if (label && !/^\d[\d,]*$/.test(label)) return label
    if (count > 0) return `${formatCount(count)} devices`
  }
  if (node.kind === "boundary") return label || OFF_TILE_LABEL
  return label || cleanText(node.id)
}

function soleRelationEndpoint(side, relations, count) {
  const id = sharedRelationValue(relations, count, relation => cleanText(relation?.[`${side}_id`]))
  if (!id) return null
  return {id, label: cleanText(relations[0][`${side}_label`]), kind: "device"}
}

function resolveEndpoint(side, object, geometry, detail, relations, count) {
  const index = object?.[side]
  const selected = detail?.endpoints?.[side === "source" ? 0 : 1] || null
  const rendered = (Number.isInteger(index) ? geometry?.nodes?.[index] : null) || detail?.bundle?.[side] || selected
  const grouped = rendered?.kind === "boundary" || rendered?.kind === "aggregate"
  const device = grouped ? selected || soleRelationEndpoint(side, relations, count) : rendered
  return {
    node: rendered?.kind === "boundary" ? device || rendered : rendered,
    deviceId: cleanText(device?.id),
  }
}

function findHorizonEdgeMatch(srcId, dstId, horizonData) {
  if (!horizonData || (!srcId && !dstId)) return null
  const data = normalizeHorizonEgressData(horizonData)
  const ids = [srcId, dstId].filter(Boolean)

  const matchingEdges = ids.length < 2 ? [] : data.edges.filter(edge => {
    const edgeSrc = cleanText(edge?.src_id)
    const edgeDst = cleanText(edge?.dst_id)
    return (edgeSrc === srcId && edgeDst === dstId) || (edgeSrc === dstId && edgeDst === srcId)
  })
  const externalNode =
    data.external_nodes.find(node => ids.includes(cleanText(node?.id))) || null
  const egressDevice =
    data.egress_devices.find(device => ids.includes(cleanText(device?.id))) || null

  if (matchingEdges.length === 0 && !externalNode) return null
  const edge = matchingEdges[0] || null
  const ifNames = [...new Set(matchingEdges.map(item => cleanText(item?.if_name)).filter(Boolean))]
  return {
    edge,
    ifNames: ifNames.length > 0 ? ifNames : [cleanText(egressDevice?.if_name)].filter(Boolean),
    externalNode,
    egressDevice,
    portSpeedMbps: edge?.port_speed_mbps ?? egressDevice?.port_speed_mbps ?? null,
    egressSource: cleanText(edge?.egress_source) || cleanText(egressDevice?.egress_source),
    egressPrimary: edge?.egress_primary ?? egressDevice?.egress_primary ?? null,
    health: edge?.health || externalNode?.health || null,
    avgRttUs: edge?.avg_rtt_us ?? null,
    lossPct: edge?.loss_pct ?? null,
  }
}

function formatEndpointInterface(name, index) {
  const cleaned = cleanText(name)
  if (cleaned) return cleaned
  if (Number.isInteger(index) && index > 0) return `ifIndex ${index}`
  return ""
}

function formatInterfacePair(relation) {
  const src = formatEndpointInterface(relation?.source_if_name, relation?.source_if_index)
  const dst = formatEndpointInterface(relation?.target_if_name, relation?.target_if_index)
  if (src && dst) return `${src} ↔ ${dst}`
  return src || dst
}

function summarizeRelations(detail) {
  if (Array.isArray(detail?.bundle?.relations) && detail.bundle.relations.length > 0) {
    return detail.bundle.relations
  }
  if (detail?.relation && typeof detail.relation === "object") {
    return [detail.relation]
  }
  return []
}

function summarizeSpeed(relations, count, horizonMatch) {
  const known = relations
    .map(rel => Number(rel?.speed_bps))
    .filter(bps => Number.isFinite(bps) && bps > 0)
  const speeds = [...new Set(known)].sort((a, b) => a - b)
  const suffix = known.length < count ? ` (${formatCount(known.length)} of ${formatCount(count)} links)` : ""

  if (speeds.length === 1) return `${formatLinkSpeedBps(speeds[0])}${suffix}`
  if (speeds.length > 1) return `${formatLinkSpeedBps(speeds[0])} – ${formatLinkSpeedBps(speeds.at(-1))}${suffix}`

  return formatLinkSpeedBps(Number(horizonMatch?.portSpeedMbps) * 1_000_000)
}

function summarizeInterfaces(relations, totalCount, horizonMatch) {
  const pairs = [...new Set(relations.map(formatInterfacePair).filter(Boolean))]
  if (pairs.length > 0) {
    const shown = pairs.slice(0, 2)
    const unsampled = Math.max(0, (Number(totalCount) || relations.length) - relations.length)
    const remaining = pairs.length - shown.length + unsampled
    const suffix = remaining > 0 ? ` (+${remaining} more)` : ""
    return {
      label: shown.length === 1 && !shown[0].includes("↔") ? "Interface" : "Interfaces",
      value: `${shown.join(", ")}${suffix}`,
    }
  }
  if (horizonMatch?.ifNames?.length > 0) {
    return {
      label: horizonMatch.ifNames.length === 1 ? "Interface" : "Interfaces",
      value: horizonMatch.ifNames.join(", "),
    }
  }
  return null
}

function summarizeTrafficLines(traffic) {
  if (!traffic) return []
  const totalParts = [
    formatTrafficBps(traffic.totalBps),
    formatTrafficPps(traffic.totalPps),
  ].filter(Boolean)
  const lines = []
  if (totalParts.length > 0) lines.push({label: "Rate", value: totalParts.join(" · ")})
  if (traffic.forwardBps > 0 && traffic.reverseBps > 0) {
    lines.push({
      label: "Direction",
      value: `↑ ${formatTrafficBps(traffic.forwardBps)} · ↓ ${formatTrafficBps(traffic.reverseBps)}`,
    })
  }
  return lines
}

export function buildWorldEdgeSummary({object, geometry = null, overlay = null, horizonData = null, detail = null}) {
  const relations = summarizeRelations(detail)
  const count = Number(detail?.bundle?.relation_count ?? object?.count ?? 1)
  const {node: sourceNode, deviceId: sourceId} = resolveEndpoint("source", object, geometry, detail, relations, count)
  const {node: targetNode, deviceId: targetId} = resolveEndpoint("target", object, geometry, detail, relations, count)
  const primary = relations[0] || null
  const horizonMatch =
    object?.topologyClass === "external" || primary?.topology_class === "external"
      ? findHorizonEdgeMatch(sourceId, targetId, horizonData)
      : null

  const externalId = cleanText(horizonMatch?.externalNode?.id)
  const sourceLabel = endpointLabel(sourceNode, externalId && cleanText(sourceNode?.id) === externalId ? horizonMatch.externalNode : null)
  const targetLabel = endpointLabel(targetNode, externalId && cleanText(targetNode?.id) === externalId ? horizonMatch.externalNode : null)
  const stale = object?.stale === true || primary?.stale === true
  const topologyClass = primary?.topology_class || object?.topologyClass || "unknown"
  const role = sharedRelationValue(relations, count, relationRole)
  const typeLabel = topologyClassLabel(topologyClass, role)
  const lastSeen = detail?.bundle
    ? cleanText(detail.bundle.last_seen)
    : cleanText(detail?.relation?.last_seen) || cleanText(object?.lastSeen)

  const hasRichEndpoints = Boolean(sourceLabel && targetLabel) &&
    !(sourceLabel === OFF_TILE_LABEL && targetLabel === OFF_TILE_LABEL)
  const titleBase = hasRichEndpoints ? `${sourceLabel} ↔ ${targetLabel}` : typeLabel
  const title = count > 1 ? `${titleBase} · ${formatCount(count)} links` : titleBase

  const typeParts = [typeLabel]
  const evidence = role === "wireguard" ? "" : sharedRelationValue(relations, count, evidenceLabel)
  if (evidence && evidence.toLowerCase() !== typeLabel.toLowerCase() && !typeLabel.toLowerCase().includes(evidence.toLowerCase())) {
    typeParts.push(evidence)
  }
  if (stale) typeParts.push("Last known")

  const rows = [{label: "Type", value: typeParts.join(" · ")}]
  const speed = summarizeSpeed(relations, count, horizonMatch)
  if (speed) rows.push({label: "Speed", value: speed})

  const ifaces = summarizeInterfaces(relations, count, horizonMatch)
  if (ifaces) rows.push(ifaces)

  const traffic = extractEdgeTraffic(object, overlay)
  rows.push(...summarizeTrafficLines(traffic))

  if (horizonMatch) {
    if (horizonMatch.egressSource) {
      const egressRole =
        horizonMatch.egressPrimary === true
          ? "primary"
          : horizonMatch.egressPrimary === false
            ? "secondary"
            : ""
      rows.push({
        label: "Source",
        value: egressRole ? `${horizonMatch.egressSource} (${egressRole})` : horizonMatch.egressSource,
      })
    }
    if (horizonMatch.health) {
      rows.push({label: "Health", value: horizonEdgeHealth({health: horizonMatch.health})})
    }
    const rtt = formatRttUs(horizonMatch.avgRttUs)
    const loss = formatLossPct(horizonMatch.lossPct)
    if (rtt || loss) {
      rows.push({
        label: "Path",
        value: [rtt ? `RTT ${rtt}` : "", loss ? `loss ${loss}` : ""].filter(Boolean).join(" · "),
      })
    }
  }

  if (lastSeen) rows.push({label: "Last seen", value: lastSeen})

  return {
    title,
    rows,
    hasRichContext: hasRichEndpoints || relations.length > 0 || Boolean(traffic) || Boolean(horizonMatch),
  }
}

export function buildWorldEdgeTooltip(context) {
  const {title, rows} = buildWorldEdgeSummary(context)
  const html = [
    `<div style="font-weight:600;margin-bottom:3px;">${escapeTooltipHtml(title)}</div>`,
    ...rows.map(
      row =>
        `<div style="display:flex;gap:6px;justify-content:space-between;"><span style="opacity:0.7;">${escapeTooltipHtml(row.label)}</span><span style="font-weight:500;text-align:right;">${escapeTooltipHtml(row.value)}</span></div>`,
    ),
  ].join("")
  return {html, style: worldTooltipStyle()}
}
