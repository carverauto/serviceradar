import {COORDINATE_SYSTEM} from "@deck.gl/core"
import {TileLayer, _Tileset2D as Tileset2D} from "@deck.gl/geo-layers"
import {LineLayer, ScatterplotLayer, TextLayer, _MultiIconLayer} from "@deck.gl/layers"
import PacketFlowLayer from "../deckgl/PacketFlowLayer"
import {GOD_VIEW_ALPHA_BLEND} from "./gpu_parameters"
import {nodeGlyphLayerData} from "./rendering_node_frame"
import {admitTopologyLabels} from "./rendering_label_collision"
import {godViewRenderingStyleEdgeParticleMethods} from "./rendering_style_edge_particle_methods"
import {edgeTopologyClassValue, edgeTopologyVisualStyleValue} from "./rendering_style_edge_topology_methods"
import {WORLD_TILE_SIZE} from "./world_tile_decode"
import {worldPalette} from "./world_palette"

// Coarsen the complete viewport instead of dropping tiles when a large display
// would exceed the watch/geometry budget. TileLayer keeps parent/child coverage.
class BoundedWorldTileset extends Tileset2D {
  reloadAll() {
    // deck.gl's reloadAll drops unselected cache entries without rebuilding
    // its render list. A visible fallback parent can then survive refinement
    // forever. Retain bounded cached tiles and invalidate their content in
    // place so refinement still owns visibility, including while loading.
    for (const tile of this.tiles) tile.setNeedsReload()
  }

  getTileIndices(options) {
    let maxZoom = options.maxZoom
    let indices = super.getTileIndices(options)
    while (indices.length > 64 && maxZoom > 0) {
      maxZoom = Math.min(maxZoom - 1, indices[0].z - 1)
      indices = super.getTileIndices({...options, maxZoom})
    }
    return indices
  }
}

const geometryFrames = new WeakMap()
const flowFrames = new WeakMap()

function healthLookup(overlay) {
  return overlay ? node => overlay.healthAt(node.index) : () => null
}

function completeMember(geometry, membership, row) {
  const population = geometry.nodes[row].kind === "boundary" ? 1 : geometry.nodes[row].count
  return membership.mask[row] === 1 && membership.counts[row] === population
}

function matchingRelations(geometry, membership, edge) {
  if (membership.edgeCounts) return membership.edgeCounts[edge.index]
  return completeMember(geometry, membership, edge.source) && completeMember(geometry, membership, edge.target) ? edge.count : 0
}

// Tile completion and viewport refinement also update text outside Deck's
// draw callbacks. Submit references to the old character buffers before the
// owning layer reallocates or finalizes them, including rowIndexes.
class WorldLabelCharactersLayer extends _MultiIconLayer {
  static layerName = "WorldLabelCharactersLayer"

  updateState(params) {
    this.context.device.submit()
    super.updateState(params)
  }

  finalizeState() {
    this.context.device.submit()
    super.finalizeState()
  }
}

function geometryFrame(geometry) {
  let frame = geometryFrames.get(geometry.positions)
  if (frame) return frame
  const position = index => [geometry.positions[index * 2], geometry.positions[index * 2 + 1], 0]
  const externalIncident = new Set()
  const internalIncident = new Set()
  const sources = new Float64Array(geometry.edges.length * 2)
  const targets = new Float64Array(sources.length)
  for (const edge of geometry.edges) {
    sources.set(position(edge.source).slice(0, 2), edge.index * 2)
    targets.set(position(edge.target).slice(0, 2), edge.index * 2)
    if (edgeTopologyClassValue(edge) === "external") {
      externalIncident.add(edge.source)
      externalIncident.add(edge.target)
    } else {
      internalIncident.add(edge.source)
      internalIncident.add(edge.target)
    }
  }
  const nodes = geometry.nodes
    .filter(node => node.kind !== "boundary")
    .map(node => ({
      ...node,
      isExternal: externalIncident.has(node.index) && !internalIncident.has(node.index),
      position: position(node.index),
    }))
  frame = {
    nodes,
    glyphs: nodeGlyphLayerData(nodes),
    lines: {length: geometry.edges.length, attributes: {
      getSourcePosition: {value: sources, size: 2},
      getTargetPosition: {value: targets, size: 2},
    }, resolve: index => ({...geometry.edges[index], kind: "bundle"})},
  }
  geometryFrames.set(geometry.positions, frame)
  return frame
}

function edgeSeed(id) {
  let hash = 2166136261
  for (let i = 0; i < id.length; i += 1) hash = Math.imul(hash ^ id.charCodeAt(i), 16777619)
  // Exactly representable by the Float32 seed attribute, stable across tiles.
  return (hash >>> 0) % 1_000_000
}

function measured(direction, field) {
  const rate = direction?.[field]
  return direction?.animate === true && Number.isFinite(rate) && rate > 0 ? rate : 0
}

function packetRate(direction) {
  return measured(direction, "observed_packets_per_second") || measured(direction, "packets_per_second")
}

function flowFrame(geometry, overlay, membership) {
  let frames = flowFrames.get(geometry.positions)
  if (!frames) {
    frames = new WeakMap()
    flowFrames.set(geometry.positions, frames)
  }
  let overlayFrames = frames.get(overlay)
  if (!overlayFrames) {
    overlayFrames = new WeakMap()
    frames.set(overlay, overlayFrames)
  }
  const key = membership || overlay
  if (overlayFrames.has(key)) return overlayFrames.get(key)
  const edges = geometry.edges.flatMap(edge => {
    if (edge.stale || edgeTopologyClassValue(edge) === "inferred") return []
    if (membership && matchingRelations(geometry, membership, edge) !== edge.count) return []
    const flow = overlay.flowAt(edge.index)
    if (!flow || flow.total_relations !== edge.count || flow.selected_relations !== edge.count) return []
    const ab = packetRate(flow.forward)
    const ba = packetRate(flow.reverse)
    const bpsAb = (measured(flow.forward, "observed_octets_per_second") || measured(flow.forward, "octets_per_second")) * 8
    const bpsBa = (measured(flow.reverse, "observed_octets_per_second") || measured(flow.reverse, "octets_per_second")) * 8
    if (ab + ba + bpsAb + bpsBa === 0) return []
    return [{
      sourcePosition: Array.from(geometry.positions.subarray(edge.source * 2, edge.source * 2 + 2)),
      targetPosition: Array.from(geometry.positions.subarray(edge.target * 2, edge.target * 2 + 2)),
      flowPps: ab + ba, flowPpsAb: ab, flowPpsBa: ba,
      flowBps: bpsAb + bpsBa,
      flowBpsAb: bpsAb, flowBpsBa: bpsBa,
      weight: edge.count, topologyClass: "backbone", telemetryEligible: true,
      phaseStart: edge.start, phaseEnd: edge.end, flowSeed: edgeSeed(edge.id),
      worldUnitsPerPixel: 2 ** -geometry.key.z,
    }]
  })
  const frame = godViewRenderingStyleEdgeParticleMethods.buildPacketFlowEdges(edges)
  overlayFrames.set(key, frame)
  return frame
}

/** Schema-3 binary sublayers, sharing #4749's glyph packing and packet shader. */
export default class WorldTileLayer extends TileLayer {
  updateState(params) {
    super.updateState(params)
    const selected = this.state.tileset.selectedTiles
    if (selected && (selected.length !== this.state.selectedTiles?.length || selected.some((tile, index) => tile !== this.state.selectedTiles[index]))) {
      this.state.selectedTiles = [...selected]
      this.props.onTileSelection?.(selected)
    }
    // Filtered fallback geometry can stay visible while an already-cached
    // selection changes. Membership still needs the new viewport receipts.
    if (this.state.tileset.isLoaded) this._onViewportLoad()
  }

  _onViewportLoad() {
    const selected = this.state.tileset.selectedTiles
    const reported = this.state.reportedTiles
    // A membership-only visibility change does not need another watch or
    // telemetry request. Content changes on retained tile headers do.
    if (reported?.length === selected.length && selected.every((tile, index) =>
      tile === reported[index].tile && tile.content === reported[index].content)) return
    this.state.reportedTiles = selected.map(tile => ({tile, content: tile.content}))
    super._onViewportLoad()
  }

  _getTilesetOptions() {
    const options = super._getTilesetOptions()
    if (this.props.membershipEnabled) options.refinementStrategy = tiles => this.refineMembershipTiles(tiles)
    return options
  }

  refineMembershipTiles(tiles) {
    const ready = tile => tile.content && !this.props.membershipPending && this.tileMembership(tile.content)
    const visible = new Set()
    const children = tile => {
      for (const child of tile.children) {
        if (ready(child)) visible.add(child)
        else children(child)
      }
    }
    for (const tile of tiles) {
      if (!tile.isSelected) continue
      let fallback = tile
      while (fallback && !ready(fallback)) fallback = fallback.parent
      if (fallback) visible.add(fallback)
      else children(tile)
    }
    // Keep parent/child representations disjoint, just like no-overlap
    // refinement, but require validated membership as well as geometry.
    for (const tile of tiles) {
      let parent = tile.parent
      while (parent && !visible.has(parent)) parent = parent.parent
      tile.isVisible = visible.has(tile) && !parent
    }
  }

  tileOverlay(geometry) {
    const candidate = this.props.overlays?.get(`${geometry.key.z}/${geometry.key.x}/${geometry.key.y}`)
    return candidate?.layout_version === geometry.key.layout_version &&
      candidate?.generation === geometry.generation && candidate?.revision === geometry.revision ? candidate : null
  }

  tileMembership(geometry) {
    const entry = this.props.membership?.get(`${geometry.key.z}/${geometry.key.x}/${geometry.key.y}`)
    return entry?.revision === geometry.revision ? entry : null
  }

  memberShown(geometry, index) {
    return !this.props.membershipEnabled || (!this.props.membershipPending && this.tileMembership(geometry)?.mask[index] === 1)
  }

  relationShown(geometry, edge) {
    if (edge.stale && !this.props.lastKnown) return false
    if (!this.props.inferred && edgeTopologyClassValue(edge) === "inferred") return false
    if (!this.props.membershipEnabled) return true
    const membership = this.tileMembership(geometry)
    return !this.props.membershipPending && membership && matchingRelations(geometry, membership, edge) > 0
  }

  nodeShown(counts, membership, row) {
    const filters = this.props.filters || {}
    if (membership) return filters[["healthy", "unavailable", "unknown"][membership.availability[row]]] !== false
    return counts
      ? ["healthy", "unavailable", "unknown"].some(state => counts[state] > 0 && filters[state] !== false)
      : filters.unknown !== false
  }

  renderLayers() {
    const layers = super.renderLayers()
    const {viewport} = this.context
    const {tileset} = this.state
    const nodes = new Map()
    const infrastructure = new Set()
    const glyphBoxes = []
    const routeCorridors = []
    for (const tile of tileset.tiles) {
      if (!tile.content || !tileset.isTileVisible(tile)) continue
      const geometry = tile.content
      const health = healthLookup(this.tileOverlay(geometry))
      for (const node of geometryFrame(geometry).nodes) {
        if (!this.memberShown(geometry, node.index) || !this.nodeShown(health(node), this.tileMembership(geometry), node.index) || nodes.has(node.id)) continue
        const point = viewport.project(node.position)
        const radius = node.kind === "aggregate" ? 9 : 4
        if (point[0] + radius < 0 || point[0] - radius > viewport.width ||
            point[1] + radius < 0 || point[1] - radius > viewport.height) continue
        nodes.set(node.id, {...node, point, count: this.tileMembership(geometry)?.counts[node.index] ?? node.count})
        glyphBoxes.push({nodeId: node.id, left: point[0] - radius, right: point[0] + radius,
          top: point[1] - radius, bottom: point[1] + radius})
      }
      for (const edge of geometry.edges) {
        if (edgeTopologyClassValue(edge) !== "backbone") continue
        infrastructure.add(geometry.nodes[edge.source].id)
        infrastructure.add(geometry.nodes[edge.target].id)
      }
      if (this.props.links === false) continue
      for (const edge of geometry.edges) {
        if (!this.relationShown(geometry, edge)) continue
        routeCorridors.push({
          sourceId: geometry.nodes[edge.source].id, targetId: geometry.nodes[edge.target].id,
          points: [edge.source, edge.target].map(index => viewport.project([
            geometry.positions[index * 2], geometry.positions[index * 2 + 1], 0,
          ])),
          strokeWidth: 1.5,
        })
      }
    }
    // One admission pass covers all refined visible tiles. Tile-local passes
    // would independently accept colliding labels on either side of a seam.
    const candidates = [...nodes.values()]
      .sort((a, b) => Number(infrastructure.has(b.id)) - Number(infrastructure.has(a.id)) ||
        b.count - a.count || a.id.localeCompare(b.id))
      .slice(0, 512)
      .map(node => ({nodeId: node.id, point: node.point, fontSize: 11,
        text: node.kind === "aggregate" ? node.count.toLocaleString() : node.label,
        role: node.kind === "aggregate" ? "summary" : infrastructure.has(node.id) ? "infrastructure" : "member"}))
    const {admitted} = admitTopologyLabels({
      candidates, glyphBoxes, routeCorridors, maximumCount: 128,
      safeRect: {left: 0, top: 0, right: viewport.width, bottom: viewport.height},
      measureText: this.props.measureText,
    })
    const texts = new Map(candidates.map(candidate => [candidate.nodeId, candidate.text]))
    const labels = admitted.map(placement => {
      const node = nodes.get(placement.nodeId)
      return {...node, ...placement, text: texts.get(placement.nodeId),
        position: viewport.unproject([
          node.point[0] + placement.pixelOffset[0], node.point[1] + placement.pixelOffset[1],
        ]),
      }
    })
    // An empty automatic character set cannot initialize a WebGPU font atlas.
    if (labels.length === 0) return layers
    return [layers, new TextLayer(this.getSubLayerProps({id: "labels"}), {
      coordinateSystem: COORDINATE_SYSTEM.CARTESIAN, parameters: GOD_VIEW_ALPHA_BLEND,
      data: labels, pickable: false, getPosition: item => item.position,
      _subLayerProps: {characters: {type: WorldLabelCharactersLayer}},
      getText: item => item.text,
      getSize: 11, sizeUnits: "pixels", getColor: worldPalette(this.props.theme).label,
      // Placement is already projected above. A constant offset avoids the
      // resizable character-offset GPU buffer during zoom admission changes.
      getTextAnchor: item => item.textAnchor,
      getAlignmentBaseline: item => item.alignmentBaseline,
      fontFamily: "Inter, system-ui, sans-serif", fontWeight: 600, characterSet: "auto",
    })]
  }

  filterSubLayer(context) {
    return context.layer.props.tile ? super.filterSubLayer(context) : true
  }

  getPickingInfo(params) {
    const info = super.getPickingInfo(params)
    if (info.picked && !info.object) info.object = info.sourceTileSubLayer?.props.data.resolve?.(info.index)
    const membership = info.sourceTile?.content && this.tileMembership(info.sourceTile.content)
    if (membership && info.object?.kind === "aggregate") {
      const count = membership.counts[info.object.index]
      info.object = {...info.object, count, label: `${count.toLocaleString()} matching ${count === 1 ? "device" : "devices"}`}
    }
    if (membership?.edgeCounts && info.object?.kind === "bundle") {
      const count = membership.edgeCounts[info.object.index]
      info.object = {...info.object, count, label: `${count.toLocaleString()} matching ${count === 1 ? "connection" : "connections"}`}
    }
    return info
  }

  renderSubLayers(props) {
    const geometry = props.data
    if (!geometry) return null
    const frame = geometryFrame(geometry)
    const overlay = this.tileOverlay(geometry)
    const edgeClass = index => edgeTopologyClassValue(geometry.edges[index])
    const edgeStyle = index => edgeTopologyVisualStyleValue({topologyClass: edgeClass(index)})
    const membership = this.tileMembership(geometry)
    const shownEdge = index => this.relationShown(geometry, geometry.edges[index])
    const edgeTriggers = [this.props.inferred, this.props.lastKnown, membership, this.props.membershipPending, this.props.membershipEnabled, this.props.theme]
    const health = healthLookup(overlay)
    const filters = this.props.filters || {}
    const shown = item => this.memberShown(geometry, item.index) && this.nodeShown(health(item), membership, item.index)
    const common = {coordinateSystem: COORDINATE_SYSTEM.CARTESIAN, parameters: GOD_VIEW_ALPHA_BLEND}
    const node = ({index}) => frame.nodes[index]
    const severityById = this.props.horizonSeverityById
    const palette = worldPalette(this.props.theme)
    const healthColor = item => {
      const extSeverity = severityById?.get(item.id)
      if (extSeverity === "outage" || extSeverity === "down") return palette.outage
      if (extSeverity === "degraded") return palette.degraded
      if (extSeverity === "healthy") return palette.healthy
      if (extSeverity === "unknown") return palette.unknownSeverity
      if (item.isExternal || severityById?.has(item.id)) return palette.external
      if (membership) return [palette.available, palette.unavailable, palette.unknown][membership.availability[item.index]]
      const counts = health(item)
      if (!counts || counts.unknown > 0) return palette.unknown
      return counts.unavailable > 0 ? palette.unavailable : palette.available
    }
    const flow = overlay && this.props.packetFlow !== false && (!this.props.membershipEnabled || (membership && !this.props.membershipPending)) ? flowFrame(geometry, overlay, membership) : null
    const edgeColor = (index, color) => geometry.edges[index].stale
      ? [...palette.staleEdge, Math.max(1, Math.round(color[3] * 0.45))]
      : color
    // Unknown links keep a fixed alpha; the class scale applies to the rest.
    const edgeInk = index => {
      const cls = edgeClass(index)
      if (cls === "unknown") return {...palette.unknownEdge, mantleScale: 1, crustScale: 1}
      const style = edgeStyle(index)
      return {...(cls === "external" ? palette.externalEdge : palette.edge),
        mantleScale: style.mantleAlphaScale, crustScale: style.crustAlphaScale}
    }
    const mantleColor = index => {
      const ink = edgeInk(index)
      return [...ink.rgb, Math.min(255, Math.round(ink.mantleAlpha * ink.mantleScale))]
    }
    const crustColor = index => {
      const ink = edgeInk(index)
      return [...ink.rgb, Math.min(255, Math.round(ink.crustAlpha * ink.crustScale))]
    }
    return [
      frame.lines.length > 0 && new LineLayer(props, common, {
        id: `${props.id}-edge-mantle`, data: frame.lines, pickable: false,
        visible: this.props.links !== false,
        getColor: (_, {index}) => !shownEdge(index) ? [0, 0, 0, 0] : edgeColor(index, mantleColor(index)),
        getWidth: (_, {index}) => shownEdge(index) ? 6 * edgeStyle(index).mantleWidthScale : 0,
        widthUnits: "pixels", updateTriggers: {getWidth: edgeTriggers, getColor: edgeTriggers},
      }),
      frame.lines.length > 0 && new LineLayer(props, common, {
        id: `${props.id}-edges`, data: frame.lines, pickable: true,
        visible: this.props.links !== false,
        getColor: (_, {index}) => !shownEdge(index) ? [0, 0, 0, 0] : edgeColor(index, crustColor(index)),
        getWidth: (_, {index}) => shownEdge(index) ? 1.5 * edgeStyle(index).crustWidthScale : 0, widthUnits: "pixels",
        updateTriggers: {getWidth: edgeTriggers, getColor: edgeTriggers},
      }),
      flow && flow.length > 0 && new PacketFlowLayer(props, common, {
        id: `${props.id}-packets`, data: flow, animate: true, pickable: false,
        // World units to periods of two tile widths, shared across this level.
        periodsPerUnit: 2 ** geometry.key.z / (2 * WORLD_TILE_SIZE),
        parameters: palette.packetBlend, cyan: palette.packetCyan, magenta: palette.packetMagenta,
        // Across at most 64 tiles, bound particles globally as well as per edge.
        zoomDensity: 1 / Math.max(1, Math.min(64, this.props.visibleTileCount)),
      }),
      frame.glyphs.length > 0 && new ScatterplotLayer(props, common, {
        id: `${props.id}-node-glow`, data: frame.glyphs, pickable: false,
        radiusUnits: "pixels",
        getRadius: (_, info) => shown(node(info)) ? (node(info).kind === "aggregate" ? 13 : 9) : 0,
        getFillColor: (_, info) => shown(node(info)) ? [...healthColor(node(info)).slice(0, 3), palette.glowAlpha] : [0, 0, 0, 0],
        updateTriggers: {getFillColor: [overlay, filters, membership, this.props.membershipPending, this.props.membershipEnabled, severityById, this.props.theme], getRadius: [overlay, filters, membership, this.props.membershipPending, this.props.membershipEnabled]},
      }),
      frame.glyphs.length > 0 && new ScatterplotLayer(props, common, {
        id: `${props.id}-nodes`, data: frame.glyphs, pickable: true,
        radiusUnits: "pixels", radiusMinPixels: 0, stroked: true, lineWidthUnits: "pixels", lineWidthMinPixels: 0,
        // A zero-radius glyph still has a pickable stroke unless its width is zero too.
        getLineWidth: (_, info) => shown(node(info)) ? 1.5 : 0,
        getRadius: (_, info) => shown(node(info)) ? (node(info).kind === "aggregate" ? 9 : 4) : 0,
        getFillColor: (_, info) => {
          if (!shown(node(info))) return [0, 0, 0, 0]
          if (node(info).kind === "device" && !node(info).isExternal && !severityById?.has(node(info).id)) return palette.deviceFill
          return healthColor(node(info))
        },
        getLineColor: (_, info) => {
          if (!shown(node(info))) return [0, 0, 0, 0]
          if (node(info).kind !== "device") return palette.aggregateRing
          return healthColor(node(info))
        },
        updateTriggers: {getLineWidth: [overlay, filters, membership, this.props.membershipPending, this.props.membershipEnabled], getFillColor: [overlay, filters, membership, this.props.membershipPending, this.props.membershipEnabled, severityById, this.props.theme], getLineColor: [overlay, filters, membership, this.props.membershipPending, this.props.membershipEnabled, severityById, this.props.theme], getRadius: [overlay, filters, membership, this.props.membershipPending, this.props.membershipEnabled]},
      }),
    ]
  }
}

WorldTileLayer.layerName = "WorldTileLayer"
WorldTileLayer.defaultProps = {
  TilesetClass: BoundedWorldTileset,
  tileSize: WORLD_TILE_SIZE,
  extent: [0, 0, WORLD_TILE_SIZE, WORLD_TILE_SIZE],
  minZoom: 0,
  maxCacheSize: 64,
  maxCacheByteSize: 32 * 1024 * 1024,
  maxRequests: 4,
  refinementStrategy: "no-overlap",
  overlays: {type: "object", value: null, compare: false},
  overlayRevision: 0,
  visibleTileCount: 64,
  measureText: {type: "function", value: null, compare: false},
  packetFlow: true,
  links: true,
  inferred: true,
  lastKnown: false,
  filters: {type: "object", value: null, compare: false},
  membership: {type: "object", value: null, compare: false},
  membershipEnabled: false,
  membershipPending: false,
  membershipRevision: 0,
  horizonSeverityById: {type: "object", value: null, compare: false},
  theme: "dark",
}
