import {LinearInterpolator, OrthographicView} from "@deck.gl/core"
import {TopologyDeck} from "./topology_deck"
import {Socket} from "phoenix"
import GodViewRenderer from "../GodViewRenderer"
import {GOD_VIEW_DEVICE_PROPS, createTopologyLabelMeasureText} from "./lifecycle_dom_setup_methods"
import {GOD_VIEW_ALPHA_BLEND} from "./gpu_parameters"
import {adoptDeckViewportSize, syncCanvasContextSize} from "./deck_canvas_size"
import {WorldTileCache, tileId} from "./world_tile_cache"
import {WorldOverlays} from "./world_overlays"
import {WorldSceneTraffic} from "./world_scene_traffic"
import {WorldMembership} from "./world_membership"
import {WorldFilterPanel} from "./world_filter_panel"
import {capabilityIdentity} from "./bitmap_capability"
import {detectThemeMode} from "./lifecycle_bootstrap_state_defaults_methods"
import WorldTileLayer from "./world_tile_layer"
import {buildWorldEdgeSummary, buildWorldEdgeTooltip} from "./world_edge_tooltip"
import {WORLD_EXTENT, WORLD_TILE_SIZE, MAX_TILE_BYTES} from "./world_tile_decode"
import {readBoundedBody, topologyTarget, worldExchange, worldJson, worldJsonParams} from "./world_http"
import {clearPlanLocation, readPlanLocation, planLocationURL} from "../spatial_location"
import {installWheelZoomGate} from "../../utils/wheel_zoom_gate"
import {
  formatHorizonHealthSources,
  formatLossPct,
  formatPortSpeedMbps,
  formatRttUs,
  horizonDeviceChains,
  horizonEdgeHealth,
  horizonEdgePathLabel,
  horizonEntityBadges,
  horizonInspectUrl,
  horizonNodeDisplayLabel,
  horizonSeverity,
  normalizeHorizonEgressData,
} from "./horizon_egress_shared"

const QUERY_GENERATION = Symbol("topology query generation")

const BUTTON_BASE = "inline-flex min-h-9 items-center justify-center rounded-sr-control border px-3 text-sm font-semibold outline-none focus-visible:ring-2 focus-visible:ring-sr-focus"
const MAP_BUTTON_CLASS = `${BUTTON_BASE} shrink-0 whitespace-nowrap border-sr-line bg-sr-subtle text-sr-brand shadow-sr-control hover:border-sr-line-hover hover:bg-sr-control`
const PRIMARY_BUTTON_CLASS = `${BUTTON_BASE} border-transparent bg-sr-brand text-sr-on-brand shadow-sr-button hover:bg-sr-brand-strong`

function element(tag, className, text) {
  const node = document.createElement(tag)
  node.className = className
  if (text) node.textContent = text
  return node
}

function selectionTitle(object) {
  const title = object.label || `${object.count.toLocaleString()} ${object.count === 1 ? "relation" : "relations"}`
  const seen = typeof object.lastSeen === "string" && object.lastSeen !== "" ? object.lastSeen : ""
  const parts = [title]
  if (object.topologyClass === "inferred") parts.push("inferred")
  if (object.stale) parts.push("last known")
  if (seen) parts.push(seen)
  return parts.join(" · ")
}

function worldZoomTier(zoom) {
  if (zoom < 2) return "global"
  if (zoom < 7) return "regional"
  return "local"
}

function storedObservation(details) {
  const values = [details?.bundle?.last_seen, details?.relation?.last_seen]
  for (const value of values) {
    if (typeof value === "string" && value !== "") return value
  }
  return ""
}

/** The persistent world camera owns bounded ELK scenes and returns to its retained tiles. */
export default class WorldMapRenderer {
  constructor(el, pushEvent, handleEvent, {csrfToken = ""} = {}) {
    Object.assign(this, {el, pushEvent, handleEvent, csrfToken})
    this.geometryRevision = 0
    this.overlayRevision = 0
    this.membershipRevision = 0
    this.bitmapQuery = null
    this.membershipEnabled = false
    this.membershipProtocolPinned = false
    this.packetFlow = true
    this.links = true
    this.inferred = true
    this.lastKnown = false
    this.horizonEgressEnabled = false
    this.horizonEgressData = null
    this.horizonMetadataById = new Map()
    this.horizonSeverityById = null
    this.horizonPanelSelectionActive = false
    this.zoomMode = "auto"
    this.filters = {}
    this.destroyed = false
    this.sceneCache = new Map()
    this.edgeDetailCache = new Map()
    this.hoverDetailTimer = null
    this.hoverDetailRequest = null
    this.activeHoverEdge = null
    this.sceneControls = new Map()
    this.cache = new WorldTileCache({
      onChange: () => {
        this.geometryRevision += 1
        const signature = this.cache.manifest ? JSON.stringify(this.membershipRequest(this.cache.watchPayload())) : null
        if (this.membershipSignature && signature !== this.membershipSignature) this.invalidateMembership()
        this.render()
      },
      onRetain: () => this.scheduleWatch(),
    })
    this.overlays = new WorldOverlays(() => {this.overlayRevision += 1; this.render()})
    this.membership = new WorldMembership({
      onChange: () => {
        if (this.destroyed) return
        this.membershipRevision += 1
        if (!this.membership.pending && this.membership.sequence !== null) {this.membershipError = null; this.clearMembershipRetry()}
        this.updateFilterPanel()
        this.render()
        if (!this.membership.pending && this.cache.manifest) {
          this.status(this.mapSummary(this.visibleTileCount ?? 0))
        }
      },
      onAck: payload => this.channel?.push("membership:ack", payload),
      onReset: (reason, view_digest) => {
        this.channel?.push("membership:reset", {view_digest})
        this.status(`Topology filter pending: ${reason}`)
        this.retryMembership(this.membershipSignature)
      },
    })
    this.getTileData = ({index, signal}) => this.cache.get(index, {signal})
    this.onViewportLoad = tiles => this.viewportLoaded(tiles)
    this.onTileSelection = tiles => {
      const current = tiles.length === this.cache.visible.size && tiles.every(tile => this.cache.visible.has(tileId(tile.index)))
      if (current === !this.selectionPending) return
      const watched = this.membershipSignature
      this.selectionPending = !current
      this.membershipSignature = null
      if (current) this.scheduleWatch()
      else if (watched) this.membership.beginView()
    }
    this.onTileError = error => {
      if (error.name !== "AbortError") {this.retryTiles = true; this.status(error.message)}
    }
    this.lifetime = new globalThis.AbortController()
  }

  async mount() {
    this.el.replaceChildren()
    this.el.style.position = "relative"
    this.el.style.backgroundColor = "var(--sr-color-canvas)"
    this.canvas = element("canvas", "absolute inset-0 h-full w-full")
    this.canvas.tabIndex = 0
    this.canvas.setAttribute("aria-label", "Topology map")
    this.measureText = createTopologyLabelMeasureText()
    this.summary = element("div", "absolute bottom-2 left-3 right-3 pointer-events-none text-xs text-sr-muted", "Loading topology…")
    this.summary.setAttribute("role", "status")
    this.toolbar = element("form", "absolute left-3 top-3 z-20 flex max-w-[calc(100%-1.5rem)] flex-wrap gap-2")
    const input = element("input", "input input-sm bg-sr-surface")
    input.style.width = "13rem"
    input.style.maxWidth = "100%"
    input.placeholder = "Find device by ID"
    input.setAttribute("aria-label", "Find device by ID")
    const find = element("button", MAP_BUTTON_CLASS, "Find")
    find.type = "submit"
    this.back = element("button", MAP_BUTTON_CLASS, "Back to map")
    this.back.type = "button"
    this.back.hidden = true
    this.back.addEventListener("click", () => this.returnToMap())
    const share = element("button", MAP_BUTTON_CLASS, "Share map")
    share.type = "button"
    share.addEventListener("click", () => this.shareMap())
    this.toolbar.append(input, find, share, this.back)
    this.toolbar.addEventListener("submit", event => {event.preventDefault(); void this.search(input.value.trim())})
    this.panel = element("div", "absolute left-3 z-30 w-88 max-w-[calc(100%-1.5rem)] overflow-y-auto rounded-lg border border-sr-line bg-sr-surface p-3 text-sm text-sr-ink shadow-lg [overflow-wrap:anywhere]")
    this.panel.hidden = true
    this.panel.setAttribute("data-god-view-popup", "")
    this.horizonEgressPanel = element("section", "absolute bottom-10 left-3 z-20 max-h-[36vh] w-80 max-w-[calc(100%-1.5rem)] overflow-y-auto rounded-lg border border-sr-line bg-sr-surface/95 p-3 text-xs text-sr-ink shadow-lg backdrop-blur-md")
    this.horizonEgressPanel.hidden = true
    this.horizonEgressPanel.setAttribute("data-testid", "world-horizon-egress-panel")
    this.horizonEgressPanel.setAttribute("aria-label", "Internet Egress / Horizon")
    this.el.append(this.canvas, this.summary, this.toolbar, this.panel, this.horizonEgressPanel)
    this.filterPanel = new WorldFilterPanel({parent: this.el, toolbar: this.toolbar, onApply: query => this.setBitmapQuery(query)})
    window.addEventListener("keydown", event => {
      if (event.key === "Escape" && !this.panel.hidden) this.dismissPanel(true)
    }, {signal: this.lifetime.signal})
    this.el.addEventListener("pointerdown", event => {
      if (this.detailRenderer && event.target.tagName === "CANVAS") this.dismissPanel()
    }, {signal: this.lifetime.signal})
    // Covers this map's canvas and the detail scene's, which mounts inside el.
    this.removeWheelZoomGate = installWheelZoomGate(this.el, "canvas")
    this.setOverview()
    // The page sets data-theme for an explicit choice and for the system one.
    this.theme = detectThemeMode()
    this.themeObserver = new MutationObserver(() => {
      const theme = detectThemeMode()
      if (theme === this.theme) return
      this.theme = theme
      this.render()
    })
    this.themeObserver.observe(document.documentElement, {attributes: true, attributeFilter: ["data-theme"]})
    this.deck = new TopologyDeck({
      canvas: this.canvas, width: this.el.clientWidth, height: this.el.clientHeight,
      views: new OrthographicView({id: "god-view-world"}),
      deviceProps: {...GOD_VIEW_DEVICE_PROPS, onError: error => this.failRenderer(error)},
      onDeviceInitialized: device => {
        if (device.info.type !== "webgpu") this.failRenderer(new Error("WebGPU is required for topology"))
        else {
          this.deviceType = "webgpu"
          syncCanvasContextSize(device.canvasContext, this.el.clientWidth, this.el.clientHeight)
        }
        const lost = device.handle?.lost || device.lost
        lost?.then(info => {
          if (!this.destroyed && info?.reason !== "destroyed") this.failRenderer(new Error(`WebGPU device lost: ${info?.message || info?.reason || "unknown"}`))
        })
      },
      onLoad: () => {
        if (this.destroyed || this.rendererFailed) return
        this.syncViewportSize()
        if (this.cache.manifest) {
          this.render()
          this.scheduleLocationUpdate()
        }
      },
      onError: error => this.failRenderer(error),
      // Deck advances camera transitions after drawing, before Luma's loop
      // submits. Flush now, before those updates can retire drawn buffers.
      onAfterRender: ({device}) => device.submit(),
      viewState: this.viewState, parameters: GOD_VIEW_ALPHA_BLEND,
      controller: {dragPan: true, scrollZoom: {smooth: true}, touchZoom: true, dragRotate: false, touchRotate: false, doubleClickZoom: false},
      pickingRadius: 6, _animate: true,
      onViewStateChange: ({viewState}) => {
        this.setView(viewState)
      },
      onClick: info => {if (info.object) void this.pick(info); else this.dismissPanel()},
      getTooltip: info => this.worldTooltip(info),
    })
    this.resize = new ResizeObserver(() => this.resizeToContainer())
    this.resize.observe(this.el)
    this.resize.observe(this.toolbar)
    this.el.addEventListener("god_view:resize", () => this.resizeToContainer(), {signal: this.lifetime.signal})
    this.locationPath = window.location.pathname
    this.onLocationHistory = () => {
      if (this.destroyed || !this.cache.manifest || window.location.pathname !== this.locationPath) return
      this.returnToMap()
      this.setOverview()
      this.restoreLocation()
    }
    window.addEventListener("popstate", this.onLocationHistory)
    this.handleEvent("god_view:reset_view", () => {
      // The mounted detail renderer fits its own coordinate space. Fitting
      // must not also discard that scene or move the retained map camera.
      if (this.detailRenderer) this.detailHandlers.get("god_view:reset_view")?.({})
      else {this.returnToMap(); this.setOverview()}
    })
    this.handleEvent("god_view:set_layers", ({layers}) => {
      this.clearHoverEdge()
      this.setSceneControl("god_view:set_layers", {layers})
      const packetFlow = layers?.atmosphere !== false
      const trafficToggled = packetFlow !== this.packetFlow
      this.packetFlow = packetFlow
      this.links = layers?.mantle !== false
      if (trafficToggled) void this.sceneTraffic?.poll(packetFlow)
      this.render()
    })
    this.handleEvent("god_view:set_bitmap_query", ({query}) => this.setBitmapQuery(query))
    this.handleEvent("god_view:set_filters", ({filters}) => {
      this.clearHoverEdge()
      this.setSceneControl("god_view:set_filters", {filters})
      this.filters = {...filters}
      this.render()
    })
    for (const name of ["god_view:set_topology_layers", "god_view:mtr_path_data", "god_view:horizon_egress_data"]) {
      this.handleEvent(name, payload => this.setSceneControl(name, payload))
    }
    this.handleEvent("god_view:set_zoom_mode", ({mode}) => {
      if (this.detailRenderer) return this.detailHandlers.get("god_view:set_zoom_mode")?.({mode})
      const zoom = {global: 0, regional: 4, local: 10, auto: this.overviewView().zoom}[mode]
      if (zoom === undefined) return
      this.setZoomMode(mode)
      this.setView({...this.viewState, zoom: Math.min(this.cache.manifest?.zmax ?? 16, zoom)})
    })
    this.timer = setInterval(() => void this.poll(), 5000)
    await this.poll()
  }

  setZoomMode(mode) {
    this.zoomMode = mode
  }

  setBitmapQuery(query) {
    const next = query === undefined ? null : query
    if (JSON.stringify(next) === JSON.stringify(this.bitmapQuery ?? null)) {
      this.updateFilterPanel()
      this.render()
      if (this.membershipError) {
        this.membershipError = null
        this.membershipSignature = null
        this.clearMembershipRetry()
        this.scheduleWatch()
      }
      return
    }
    this.returnToMap()
    this.clearHoverEdge()
    this.edgeDetailCache.clear()
    this.sceneCache.clear()
    this.queryGeneration = (this.queryGeneration || 0) + 1
    this.bitmapQuery = next
    this.clearMembershipRetry()
    this.invalidateMembership()
    if (!this.membershipEnabled && query) this.status(this.mapSummary(this.visibleTileCount ?? 0))
    this.scheduleWatch()
  }

  updateFilterPanel() {
    this.filterPanel?.update({enabled: this.membershipEnabled, capability: this.cache.manifest?.bitmap,
      query: this.bitmapQuery, pending: this.membership.pending, total: this.membership.total, error: this.membershipError})
  }

  setSceneControl(name, payload) {
    if (name === "god_view:set_topology_layers") {
      const previous = this.sceneControls.get(name)?.layers
      this.sceneControls.set(name, {...payload, layers: {...previous, ...payload.layers}})
    } else {
      this.sceneControls.set(name, payload)
    }
    this.detailHandlers?.get(name)?.(payload)
    this.pendingDetail?.handlers.get(name)?.(payload)
    if (name === "god_view:set_topology_layers") {
      this.clearHoverEdge()
      if (typeof payload.layers?.inferred === "boolean") this.inferred = payload.layers.inferred
      if (typeof payload.layers?.last_known === "boolean") this.lastKnown = payload.layers.last_known
      const wasOverview = !this.detailRenderer && this.atOverview()
      if (typeof payload.layers?.horizon_egress === "boolean") this.horizonEgressEnabled = payload.layers.horizon_egress
      const layerToggled = this.cache.setExternalLayer(this.horizonEgressEnabled)
      if (layerToggled) {
        if (wasOverview) this.setOverview()
        this.watchSignature = null
        this.overlays.setVisible([])
        this.scheduleWatch()
      }
      if (!this.horizonEgressEnabled && this.horizonPanelSelectionActive && this.panel && !this.panel.hidden) {
        this.dismissPanel()
      }
      this.updateHorizonEgressPanel()
      this.render()
    } else if (name === "god_view:horizon_egress_data") {
      const normalized = normalizeHorizonEgressData(payload)
      this.horizonEgressData = normalized
      const meta = new Map()
      const severities = new Map()
      for (const node of normalized.external_nodes) {
        const id = typeof node?.id === "string" ? node.id.trim() : ""
        if (!id) continue
        meta.set(id, node)
        severities.set(id, horizonSeverity(node))
      }
      this.horizonMetadataById = meta
      this.horizonSeverityById = severities.size > 0 ? severities : null
      this.updateHorizonEgressPanel()
      this.render()
    }
  }

  async poll() {
    if (this.destroyed || this.polling) return
    this.polling = true
    let manifestError = null
    try {
      // Index readiness and source catalogs change without geometry publication.
      try {
        await this.refreshManifest()
      } catch (error) {
        manifestError = error
      }
      if (this.destroyed) return
      if (!manifestError) {
        if (!this.channel) this.connect()
        if (this.retryTiles) {
          this.retryTiles = false
          this.geometryRevision += 1
          this.render()
        }
      }
      if (this.sceneTraffic) await this.sceneTraffic.poll(this.packetFlow && !manifestError)
      // Finish the page first so it does not compete for the four tile read
      // slots. A return to the retained map should show current data.
      if (!this.destroyed) await this.overlays.poll()
      if (manifestError && !this.destroyed) this.status(manifestError.message)
    } catch (error) {
      if (!this.destroyed) this.status(error.message)
    } finally {this.polling = false}
  }

  setOverview() {
    this.homeView = this.overviewView()
    this.setView(this.homeView)
  }

  atOverview() {
    if (!this.cache.manifest || !this.homeView || !this.viewState?.target) return false
    const {target, zoom} = this.homeView
    // Shared URLs round the zoom and center. Allow a pixel of projection drift.
    return Math.abs(this.viewState.zoom - zoom) < 0.01 &&
      target.slice(0, 2).every((value, axis) => Math.abs(value - this.viewState.target[axis]) * 2 ** zoom <= 1)
  }

  overviewView() {
    // The manifest bounds only cover internal devices. External peers occupy
    // separate cells anywhere in the world, including beyond those bounds.
    const bounds = this.horizonEgressEnabled
      ? [[0, 0], [WORLD_EXTENT, WORLD_EXTENT]]
      : this.cache.manifest?.bounds
    if (!bounds) return {target: [256, 256, 0], zoom: Math.min(0, Math.max(-2, Math.log2(Math.max(128, Math.min(this.el.clientWidth, this.el.clientHeight) - 100) / WORLD_TILE_SIZE)))}
    const scale = WORLD_TILE_SIZE / WORLD_EXTENT
    const width = Math.max(2, (bounds[1][0] - bounds[0][0]) * scale)
    const height = Math.max(2, (bounds[1][1] - bounds[0][1]) * scale)
    const zoom = Math.log2(Math.min(Math.max(128, this.el.clientWidth - 160) / width, Math.max(128, this.el.clientHeight - 140) / height))
    return {target: [(bounds[0][0] + bounds[1][0]) * scale / 2, (bounds[0][1] + bounds[1][1]) * scale / 2, 0],
      zoom: Math.max(-2, Math.min(this.cache.manifest?.zmax ?? 16, zoom))}
  }

  setView(viewState) {
    this.clearHoverEdge()
    this.viewState = viewState
    this.flushPendingCommands()
    this.deck?.setProps({viewState})
    this.scheduleLocationUpdate()
  }

  flushPendingCommands() {
    this.deck?.device?.submit?.()
  }

  syncViewportSize() {
    const width = this.el.clientWidth
    const height = this.el.clientHeight
    if (!this.deck || width <= 0 || height <= 0) return false
    this.deck.setProps({width, height})
    adoptDeckViewportSize(this.deck, width, height)
    return true
  }

  resizeToContainer() {
    if (this.destroyed) return
    const width = this.el.clientWidth
    const height = this.el.clientHeight
    if (this.panel && !this.panel.hidden) this.positionPanel()
    if (width <= 0 || height <= 0) return
    this.flushPendingCommands()
    this.syncViewportSize()
    if (this.cache.manifest && this.visibleTileCount == null && !this.rendererFailed) {
      this.render()
      this.scheduleLocationUpdate()
    }
  }

  locationFrame() {
    return {resource: "topology", space: "topology-world", version: this.cache.manifest.layout_version,
      bounds: [[0, 0], [WORLD_EXTENT, WORLD_EXTENT]], minZoom: -2, maxZoom: this.cache.manifest.zmax}
  }

  restoreLocation() {
    const params = new URL(window.location.href).searchParams
    // Restore only after the first successful manifest, including retry after
    // an initial outage. Search is asynchronous and resolves the current world.
    if (params.has("device")) {
      const device = params.get("device")
      if (device && device.length <= 512) void this.search(device)
      else this.locationNotice("Invalid device link")
      return
    }
    try {
      const location = readPlanLocation(window.location.href, this.locationFrame())
      if (!location) return
      this.setView({target: [...location.center.map(value => value * WORLD_TILE_SIZE / WORLD_EXTENT), 0], zoom: location.zoom})
    } catch (error) {
      this.setOverview()
      this.locationNotice(`${error.message}. Showing the current Home view.`)
    }
  }

  locationNotice(message) {
    this.selection?.abort()
    this.openPanel(element("p", "text-sr-muted", message))
  }

  dismissPanel(focusMap = false) {
    this.selection?.abort()
    this.searchRequest?.abort()
    if (!this.detailRenderer) this.sceneRequest?.abort()
    this.horizonPanelSelectionActive = false
    this.panel.hidden = true
    if (focusMap) this.canvas.focus({preventScroll: true})
  }

  positionPanel() {
    const top = this.toolbar.offsetTop + this.toolbar.offsetHeight + 8
    this.panel.style.top = `${top}px`
    this.panel.style.maxHeight = `calc(100% - ${top + 32}px)`
  }

  openPanel(heading, ...content) {
    this.horizonPanelSelectionActive = false
    const header = element("div", "flex items-center justify-between gap-3")
    const close = element("button", MAP_BUTTON_CLASS, "Close")
    close.type = "button"
    close.setAttribute("aria-label", "Close map popup")
    close.addEventListener("click", () => this.dismissPanel(true))
    header.append(heading, close)
    this.panel.replaceChildren(header, ...content)
    this.positionPanel()
    this.panel.hidden = false
    this.panel.scrollTop = 0
  }

  scheduleLocationUpdate() {
    clearTimeout(this.locationTimer)
    if (this.destroyed || !this.cache.manifest) return
    this.locationTimer = setTimeout(() => {
      if (this.destroyed || this.rendererFailed) return
      if (!this.deck?.isInitialized) {
        this.scheduleLocationUpdate()
        return
      }
      // Read the rendered camera: controller transition intents can contain
      // legacy zoom alongside independently interpolated zoomX/zoomY values.
      const viewport = this.deck.getViewports()[0]
      if (!viewport) return
      const target = viewport.target.map(value => Math.max(0, Math.min(WORLD_TILE_SIZE, value)))
      const zoom = Math.max(-2, Math.min(this.cache.manifest.zmax, viewport.zoom))
      if (zoom !== viewport.zoom || target.some((value, axis) => value !== viewport.target[axis])) {
        this.setView({target, zoom})
        return
      }
      const url = this.mapURL(viewport)
      if (url.href !== window.location.href) window.history.replaceState(window.history.state, "", url.href)
    }, 250)
  }

  mapURL(view) {
    const center = view.target.slice(0, 2).map(value => value * WORLD_EXTENT / WORLD_TILE_SIZE)
    const url = planLocationURL(window.location.href, {center, zoom: view.zoom}, this.locationFrame())
    url.searchParams.delete("device")
    return url
  }

  shareMap() {
    if (!this.cache.manifest || !this.deck?.isInitialized) return
    // Share the retained map camera even while a bounded detail scene is open.
    const viewport = this.deck.getViewports()[0]
    if (!viewport) return
    this.showLink(this.mapURL(viewport), "Map link")
  }

  shareDevice(id) {
    const url = clearPlanLocation(window.location.href)
    url.searchParams.set("device", id)
    this.showLink(url, "Device link")
  }

  showLink(url, label) {
    this.selection?.abort()
    url.hash = ""
    const input = element("input", "input input-sm w-full mt-2 bg-sr-surface")
    input.setAttribute("aria-label", label)
    input.readOnly = true
    input.value = url.href
    input.addEventListener("click", () => input.select())
    this.openPanel(element("p", "text-sr-muted", `${label}: copy this address to share.`), input)
    input.focus()
    input.select()
  }

  async refreshManifest() {
    if (this.manifestRequest) return this.manifestRequest
    this.manifestRequest = worldJson("/topology/tiles/manifest", this.lifetime.signal, 16384).then(manifest => {
      const previous = this.cache.manifest
      if (this.destroyed) return
      const changed = this.cache.observe(manifest)
      const accepted = this.cache.manifest
      const capability = value => [value?.bitmap?.ready, value?.bitmap?.reason, capabilityIdentity(value?.bitmap?.query)]
      const capabilityChanged = JSON.stringify(capability(previous)) !== JSON.stringify(capability(accepted))
      const protocols = accepted?.bitmap_membership_protocols
      // A replica that predates the capability list may answer for the same
      // generation; it cannot withdraw a version another replica advertised.
      const retained = !Array.isArray(protocols) && accepted?.bitmap_membership_protocol === 1 && this.membershipProtocol === 2 &&
        previous?.layout_version === accepted.layout_version && previous.generation === accepted.generation
      const protocol = (Array.isArray(protocols) && protocols.includes(2)) || retained ? 2 : accepted?.bitmap_membership_protocol === 1 ? 1 : 0
      const membershipChanged = this.membershipProtocol !== protocol
      this.membershipProtocol = protocol
      this.membershipEnabled = protocol > 0
      this.overlays.setSupported(accepted?.world_overlay_protocol === 1)
      this.updateFilterPanel()
      if (!this.membershipEnabled && this.bitmapQuery !== null) this.status(this.mapSummary(this.visibleTileCount ?? 0))
      if (!changed) {
        if (membershipChanged || capabilityChanged) {this.clearMembershipRetry(); this.invalidateMembership(); this.render(); this.scheduleWatch()}
        return
      }
      this.watchSignature = null
      this.clearMembershipRetry()
      this.invalidateMembership()
      this.geometryRevision += 1
      this.clearHoverEdge()
      this.edgeDetailCache.clear()
      this.sceneCache.clear()
      this.overlays.setVisible([])
      this.returnToMap()
      if (!previous) {this.setOverview(); this.restoreLocation()}
      else if (previous.layout_version !== accepted.layout_version) {
        this.setOverview()
        this.locationNotice("The topology layout changed. Showing the current Home view.")
      }
      this.render()
      this.scheduleWatch()
      this.scheduleLocationUpdate()
    }).finally(() => {this.manifestRequest = null})
    return this.manifestRequest
  }

  connect() {
    if (!window.godViewSocket) {
      window.godViewSocket = new Socket("/socket", {params: {_csrf_token: this.csrfToken}})
      window.godViewSocket.connect()
    }
    this.channel = window.godViewSocket.channel("topology:tiles", {})
    const generation = async fence => {
      if (fence.layout_version !== this.cache.manifest?.layout_version || fence.generation > this.cache.manifest.generation) {
        await this.refreshManifest()
        if (!this.destroyed && fence.generation > this.cache.manifest.generation) await this.refreshManifest()
      }
      this.scheduleWatch()
    }
    this.channel.on("topology_generation", fence => {void generation(fence).catch(error => this.status(error.message))})
    this.channel.on("topology_invalidated", message => {
      if (!this.cache.invalidate(message)) this.pendingInvalidation = message
    })
    this.channel.on("membership:frame", bytes => this.membership.receive(bytes))
    this.channel.onClose(() => {if (!this.destroyed) this.invalidateMembership()})
    this.channel.onError(() => {this.watchSignature = null; this.invalidateMembership(); this.status("Topology connection interrupted; reconnecting…")})
    this.channel.join().receive("ok", fence => {
      this.watchSignature = null
      this.membershipProtocolPinned = false
      void generation(fence).catch(error => this.status(error.message))
    }).receive("error", error => this.status(`Topology unavailable: ${error.reason}`))
  }

  scheduleWatch() {
    if (this.destroyed) return
    if (this.membershipSignature && this.cache.manifest &&
        JSON.stringify(this.membershipRequest(this.cache.watchPayload())) !== this.membershipSignature) {
      this.membershipSignature = null
      this.membership.beginView()
    }
    if (this.watchTimer) return
    this.watchTimer = setTimeout(() => {this.watchTimer = null; this.syncWatch()}, 50)
  }

  syncWatch() {
    if (this.destroyed || !this.cache.manifest || this.channel?.state !== "joined") return
    const payload = this.cache.watchPayload()
    const signature = JSON.stringify(payload)
    if (signature === this.watchSignature) {this.syncMembership(payload); return}
    this.watchSignature = signature
    this.channel.push("tiles:watch", payload).receive("ok", reply => {
      if (this.destroyed || signature !== this.watchSignature) return
      this.cache.acknowledgeWatch(reply.watch_id, payload)
      this.syncMembership(payload)
      if (this.pendingInvalidation) {
        this.cache.invalidate(this.pendingInvalidation)
        this.pendingInvalidation = null
      }
    }).receive("error", () => {this.watchSignature = null; void this.refreshManifest().catch(error => this.status(error.message))})
      .receive("timeout", () => {this.watchSignature = null; this.scheduleWatch()})
  }

  invalidateMembership() {
    if ((!this.membershipEnabled || this.bitmapQuery === null) && (this.membershipSignature || this.membership.binding) && this.channel?.state === "joined") {
      this.channel.push("membership:unwatch", {})
    }
    // Disconnect/reconciliation may clear a binding without changing the query
    // or displayed receipts. Keep its retry deadline and history in that case.
    if (!this.membershipEnabled || this.bitmapQuery === null) this.clearMembershipRetry()
    this.membershipError = null
    this.membershipSignature = null
    this.membership?.clear(this.bitmapQuery !== null)
  }

  clearMembershipRetry() {
    clearTimeout(this.membershipRetryTimer)
    this.membershipRetryTimer = null
    this.membershipRetrySignature = null
    this.membershipRetryAttempt = 0
  }

  retryMembership(signature) {
    if (this.destroyed || signature !== this.membershipSignature) return
    this.membershipSignature = null
    this.membership.clear(true)
    this.membershipRetrySignature = signature
    const delay = Math.min(10000, 1000 * 2 ** Math.min(this.membershipRetryAttempt || 0, 4))
    this.membershipRetryAttempt = (this.membershipRetryAttempt || 0) + 1
    this.membershipRetryTimer = setTimeout(() => {
      this.membershipRetryTimer = null
      if (!this.destroyed) this.scheduleWatch()
    }, delay)
  }

  membershipRequest(payload) {
    // Prefetched geometry stays watched for invalidation but cannot change the
    // displayed membership view. Canonical order also ignores cache LRU churn.
    const tiles = payload.tiles.filter(tile => this.cache.visible.has(`${tile.z}/${tile.x}/${tile.y}`) && typeof tile.revision === "string")
      .sort((left, right) => left.z - right.z || left.x - right.x || left.y - right.y)
    return {
      protocol: this.membershipProtocolPinned ? 1 : this.membershipProtocol || 1,
      boundary_endpoints: true,
      layout_version: payload.layout_version,
      ...(this.cache.externalLayer ? {layers: "external"} : {}),
      generation: this.cache.manifest?.generation,
      tiles,
      query: this.bitmapQuery,
    }
  }

  syncMembership(payload) {
    if (!this.membershipEnabled || this.bitmapQuery === null || this.selectionPending) return
    const request = this.membershipRequest(payload)
    const {tiles} = request
    const signature = JSON.stringify(request)
    if (signature === this.membershipRetrySignature && this.membershipRetryTimer) return
    if (signature !== this.membershipRetrySignature) this.clearMembershipRetry()
    if (signature === this.membershipSignature) return
    this.membershipSignature = signature
    this.membershipPush = (this.membershipPush || 0) + 1
    const pushId = this.membershipPush
    this.membership.beginView()
    this.channel.push("membership:watch", request).receive("ok", binding => {
      if (this.destroyed || pushId !== this.membershipPush || signature !== this.membershipSignature) return
      const geometries = tiles.map(tile => this.cache.entries.get(`${tile.z}/${tile.x}/${tile.y}`)?.geometry)
      if (geometries.some((geometry, index) => !geometry || geometry.revision !== tiles[index].revision)) {
        this.invalidateMembership()
        this.scheduleWatch()
        return
      }
      this.membershipProjectionIncomplete = binding.projection?.mapped < binding.projection?.total
      try {this.membership.bind({...binding, protocol: request.protocol}, geometries)} catch (error) {this.status(error.message)}
    }).receive("error", error => {
      if (this.destroyed || pushId !== this.membershipPush || signature !== this.membershipSignature) return
      if (error.reason === "unsupported_membership_protocol" && request.protocol === 2) {
        // The joined replica predates version 2. Keep version 1 until the socket rejoins.
        this.membershipProtocolPinned = true
        this.invalidateMembership()
        this.scheduleWatch()
        return
      }
      this.membership.clear(true)
      this.membershipError = error.reason || "unsupported filter"
      this.updateFilterPanel()
      this.status(`Topology query unavailable: ${error.reason || "unsupported filter"}`)
      if (["membership_not_ready", "membership_replaced", "index_not_ready", "index_unavailable", "prefix_source_unavailable", "source_changed", "query_busy", "query_timeout", "query_unavailable"].includes(error.reason)) this.retryMembership(signature)
    }).receive("timeout", () => {
      if (this.destroyed || pushId !== this.membershipPush || signature !== this.membershipSignature) return
      this.retryMembership(signature)
    })
  }

  viewportLoaded(tiles) {
    if (this.destroyed) return
    this.selectionPending = false
    this.cache.setVisible(tiles.map(tile => tile.index))
    const geometries = tiles.map(tile => tile.content).filter(Boolean)
    const count = Math.max(1, tiles.length)
    if (count !== this.visibleTileCount) {this.visibleTileCount = count; this.render()}
    this.overlays.setVisible(geometries)
    void this.overlays.poll()
    this.scheduleWatch()
    const prefetchViewport = `${this.cache.manifest.layout_version}:${tiles.map(tile => `${tile.index.z}/${tile.index.x}/${tile.index.y}`).sort().join(",")}`
    if (prefetchViewport !== this.prefetchViewport) {
      this.prefetchViewport = prefetchViewport
      this.cache.prefetch()
    }
    const manifest = this.cache.manifest
    this.status(this.mapSummary(tiles.length))
    const payload = {
      schema_version: 3, revision: manifest.generation, node_count: manifest.node_count, edge_count: manifest.relation_count,
      rendered_node_count: geometries.reduce((sum, tile) => sum + tile.nodes.length, 0),
      rendered_edge_count: geometries.reduce((sum, tile) => sum + tile.edges.length, 0),
      bytes: geometries.reduce((sum, tile) => sum + tile.byteLength, 0), renderer_mode: this.deviceType,
    }
    if (typeof manifest.generated_at === "string") payload.generated_at = manifest.generated_at
    const stats = {}
    if (manifest.pipeline_stats && typeof manifest.pipeline_stats === "object") {
      for (const [key, value] of Object.entries(manifest.pipeline_stats)) {
        if (Number.isInteger(value)) stats[key] = value
      }
    }
    if (Object.keys(stats).length > 0) payload.pipeline_stats = stats
    if (typeof this.viewState?.zoom === "number") payload.zoom_tier = worldZoomTier(this.viewState.zoom)
    if (this.zoomMode) payload.zoom_mode = this.zoomMode
    this.pushEvent("god_view_stream_stats", payload)
  }

  edgeOverlayFor(geometry) {
    if (!geometry?.key) return null
    const candidate = this.overlays.entries.get(tileId(geometry.key))
    return candidate?.layout_version === geometry.key.layout_version &&
      candidate?.generation === geometry.generation && candidate?.revision === geometry.revision
      ? candidate
      : null
  }

  edgeDetailCacheKey(object, geometry) {
    if (!geometry?.key || !object?.id) return null
    return `${geometry.key.layout_version}:${geometry.generation}:${geometry.revision}:${geometry.key.layers || ""}:${object.kind}:${object.id}`
  }

  cacheEdgeDetail(cacheKey, details) {
    if (!cacheKey || !details) return
    this.edgeDetailCache.delete(cacheKey)
    this.edgeDetailCache.set(cacheKey, details)
    while (this.edgeDetailCache.size > 64) {
      this.edgeDetailCache.delete(this.edgeDetailCache.keys().next().value)
    }
  }

  clearHoverEdge() {
    clearTimeout(this.hoverDetailTimer)
    this.hoverDetailTimer = null
    this.hoverDetailRequest?.abort()
    this.hoverDetailRequest = null
    this.activeHoverEdge = null
  }

  updateActiveTooltip(tooltip, info) {
    const widgetManager = this.deck?.widgetManager
    const widget = widgetManager?.getWidgets?.().find(
      item => item?.id === "default-tooltip" && typeof item.setTooltip === "function",
    )
    if (!widget) return
    const bounds = widgetManager?.getCanvasBounds?.(info?.viewport)
    widget.setTooltip(tooltip, (info?.x || 0) + (bounds?.x || 0), (info?.y || 0) + (bounds?.y || 0))
  }

  scheduleEdgeHoverDetail(cacheKey, info) {
    if (this.activeHoverEdge?.cacheKey === cacheKey && (this.hoverDetailTimer || this.hoverDetailRequest)) {
      this.activeHoverEdge = {cacheKey, info}
      return
    }
    this.clearHoverEdge()
    this.activeHoverEdge = {cacheKey, info}
    const geometry = info.sourceTile?.content
    const object = info.object
    if (!geometry?.key || !object?.id) return
    const params = {
      ...geometry.key,
      generation: geometry.generation,
      tile_revision: geometry.revision,
      kind: object.kind,
      id: object.id,
    }
    this.hoverDetailTimer = setTimeout(() => {
      this.hoverDetailTimer = null
      if (this.destroyed || this.activeHoverEdge?.cacheKey !== cacheKey || this.bitmapQuery !== null) return
      const request = new globalThis.AbortController()
      this.hoverDetailRequest = request
      void worldJsonParams("/topology/details", params, {signal: request.signal, csrfToken: this.csrfToken})
        .then(result => {
          if (this.destroyed || request.signal.aborted || !result?.details) return
          this.cacheEdgeDetail(cacheKey, result.details)
          if (this.activeHoverEdge?.cacheKey !== cacheKey) return
          const activeInfo = this.activeHoverEdge.info
          const activeGeometry = activeInfo?.sourceTile?.content || geometry
          const updated = buildWorldEdgeTooltip({
            object: activeInfo?.object || object,
            geometry: activeGeometry,
            overlay: this.edgeOverlayFor(activeGeometry),
            horizonData: this.horizonEgressEnabled ? this.horizonEgressData : null,
            detail: result.details,
          })
          this.updateActiveTooltip(updated, activeInfo)
        })
        .catch(() => {})
        .finally(() => {
          if (this.hoverDetailRequest === request) this.hoverDetailRequest = null
        })
    }, 120)
  }

  worldTooltip(info) {
    const object = info?.object
    if (!object) {
      this.clearHoverEdge()
      return null
    }
    if (object.kind === "bundle" || object.kind === "relation") {
      const geometry = info.sourceTile?.content || null
      const overlay = geometry ? this.edgeOverlayFor(geometry) : null
      const cacheKey = geometry ? this.edgeDetailCacheKey(object, geometry) : null
      const detail = cacheKey ? this.edgeDetailCache.get(cacheKey) || null : null
      if (cacheKey && !detail && this.bitmapQuery === null) {
        this.scheduleEdgeHoverDetail(cacheKey, info)
      } else {
        if (this.activeHoverEdge?.cacheKey !== cacheKey) this.clearHoverEdge()
        this.activeHoverEdge = cacheKey ? {cacheKey, info} : null
      }
      return buildWorldEdgeTooltip({
        object,
        geometry,
        overlay,
        horizonData: this.horizonEgressEnabled ? this.horizonEgressData : null,
        detail,
      })
    }
    this.clearHoverEdge()
    if (this.horizonEgressEnabled && typeof object.id === "string" && this.horizonMetadataById.has(object.id)) {
      const meta = this.horizonMetadataById.get(object.id)
      const badges = horizonEntityBadges(meta)
      return {text: [horizonNodeDisplayLabel(meta), ...badges].join(" ")}
    }
    return {text: selectionTitle(object)}
  }

  updateHorizonEgressPanel() {
    if (!this.horizonEgressPanel) return
    if (!this.horizonEgressEnabled || this.detailRenderer) {
      this.horizonEgressPanel.hidden = true
      return
    }
    this.horizonEgressPanel.hidden = false
    const data = normalizeHorizonEgressData(this.horizonEgressData)
    const chains = horizonDeviceChains(data, 6)

    const header = element("div", "flex items-center justify-between gap-2 pb-2 border-b border-sr-line/60")
    header.append(element("div", "font-semibold text-xs", "Internet Egress / Horizon"))
    const openLink = element("a", "link link-primary text-[11px] font-semibold", "Open Horizon")
    openLink.href = "/dashboards/horizon#tab=weather_map"
    header.append(openLink)

    const nodes = [header]
    const deviceIds = new Set(
      data.egress_devices
        .map((device) => String(device?.id || "").trim())
        .filter(Boolean),
    )
    const asnById = new Map(
      data.external_nodes
        .filter((node) => String(node?.kind || "").trim() === "ASN" && String(node?.id || "").trim() !== "")
        .map((node) => [String(node.id).trim(), node]),
    )
    const seenDirectEdges = new Set()
    const directEdges = []
    const renderedAsns = new Map()
    for (const edge of data.edges) {
      const src = String(edge?.src_id || "").trim()
      const dst = String(edge?.dst_id || "").trim()
      const kind = String(edge?.kind || "EGRESSES_TO").trim().toUpperCase()
      if (kind !== "EGRESSES_TO" || !deviceIds.has(src) || !asnById.has(dst)) continue
      const iface = typeof edge?.if_name === "string" ? edge.if_name.trim() : ""
      const key = `${src}|${iface}|${dst}`
      if (seenDirectEdges.has(key)) continue
      seenDirectEdges.add(key)
      directEdges.push(edge)
      renderedAsns.set(dst, asnById.get(dst))
    }
    const outages = [...renderedAsns.values()].filter((node) => {
      const sev = horizonSeverity(node)
      return sev === "outage" || sev === "degraded"
    }).length
    const summaryText = `${data.egress_devices.length} egress · ${renderedAsns.size} external · ${directEdges.length} links${outages > 0 ? ` · ${outages} alerts` : ""}`
    nodes.push(element("div", "mt-1.5 text-[11px] text-sr-muted", summaryText))

    if (data.egress_devices.length === 0) {
      nodes.push(element("p", "mt-2 text-[11px] text-sr-muted", "No Internet egress paths active yet."))
    } else {
      const list = element("div", "mt-2 space-y-2")
      for (const device of data.egress_devices.slice(0, 6)) {
        const devId = String(device?.id || "").trim()
        const card = element("div", "rounded border border-sr-line/60 bg-sr-subtle/40 p-2 space-y-1")
        const speed = formatPortSpeedMbps(device.port_speed_mbps)
        const titleParts = [device.label || device.id, device.egress_source, device.if_name, speed].filter(Boolean)
        const cardHead = element("div", "flex items-center justify-between gap-2")
        cardHead.append(element("div", "font-medium text-[11px] break-all", titleParts.join(" · ")))
        card.append(cardHead)

        const chain = chains.get(devId) || []
        for (const {ext, edge} of chain) {
          const row = element("div", "flex items-center justify-between gap-2 text-[11px]")
          const badges = horizonEntityBadges(edge?.health ? edge : ext)
          const edgeSpeed = formatPortSpeedMbps(edge?.port_speed_mbps)
          if (edgeSpeed && !badges.includes(edgeSpeed)) badges.push(edgeSpeed)
          const edgeLabel = edge?.if_name
            ? `${edge.if_name} → ${horizonNodeDisplayLabel(ext)}`
            : horizonNodeDisplayLabel(ext)
          row.append(element("span", "truncate", [edgeLabel, ...badges].join(" ")))
          const inspect = element("a", "link link-primary shrink-0 font-semibold", "Inspect")
          inspect.href = horizonInspectUrl(ext)
          row.append(inspect)
          card.append(row)
          const sources = formatHorizonHealthSources(edge || ext)
          if (sources.length > 0) {
            card.append(element("div", "text-[10px] text-sr-muted", sources.join(" · ")))
          }
        }
        list.append(card)
      }
      nodes.push(list)
    }

    this.horizonEgressPanel.replaceChildren(...nodes)
  }

  showHorizonEgressSelection(object) {
    this.selection?.abort()
    const isEdge = object?.horizonEntityType === "edge" || Boolean(object?.src_id && object?.dst_id)
    const titleText = isEdge ? `${object.kind || "EGRESSES_TO"}` : horizonNodeDisplayLabel(object)
    const title = element("div", "font-semibold", titleText)
    const content = [title]
    const badges = horizonEntityBadges(object)
    if (badges.length > 0) content.push(element("p", "mt-1 font-mono text-xs", badges.join(" ")))
    if (isEdge) {
      content.push(element("p", "mt-1 text-xs text-sr-muted", horizonEdgePathLabel(object)))
    }
    if (object?.health) {
      content.push(element("p", "mt-1 text-xs", `Health: ${horizonEdgeHealth(object)}`))
    }
    for (const sourceLine of formatHorizonHealthSources(object)) {
      content.push(element("p", "mt-0.5 text-xs text-sr-muted", sourceLine))
    }
    const meta = []
    if (object?.egress_source) {
      const role =
        object.egress_primary === true ? "primary" : object.egress_primary === false ? "secondary" : ""
      meta.push(`source: ${role ? `${object.egress_source} (${role})` : object.egress_source}`)
    }
    const speed = formatPortSpeedMbps(object?.port_speed_mbps)
    if (speed) meta.push(speed)
    const rtt = formatRttUs(object?.avg_rtt_us)
    if (rtt) meta.push(`RTT ${rtt}`)
    const loss = formatLossPct(object?.loss_pct)
    if (loss) meta.push(`loss ${loss}`)
    if (meta.length > 0) content.push(element("p", "mt-1 text-xs text-sr-muted", meta.join(" · ")))

    const link = element("a", `${MAP_BUTTON_CLASS} mt-3`, "Inspect in Horizon")
    link.href = horizonInspectUrl(object, object?.connectedNodes || [])
    content.push(link)
    this.openPanel(...content)
    this.horizonPanelSelectionActive = true
  }

  render() {
    if (!this.deck || !this.cache.manifest || this.destroyed || this.rendererFailed) return
    this.flushPendingCommands()
    const width = this.el.clientWidth
    const height = this.el.clientHeight
    if (width > 0 && height > 0 &&
        (Number(this.deck.width) !== width || Number(this.deck.height) !== height)) {
      this.syncViewportSize()
    }
    const filterRequested = this.bitmapQuery !== null
    const membershipBlocked = filterRequested && !this.membershipEnabled
    if (membershipBlocked) this.membership.pending = true
    const membershipApplied = this.membershipEnabled && filterRequested
    this.deck.setProps({layers: [new WorldTileLayer({
      id: `god-view-world-${this.cache.manifest.layout_version}`, visible: !this.detailRenderer,
      maxZoom: this.cache.manifest.zmax, getTileData: this.getTileData,
      updateTriggers: {getTileData: this.geometryRevision},
      overlays: this.overlays.entries, overlayRevision: this.overlayRevision, packetFlow: this.packetFlow,
      membership: membershipApplied ? this.membership.entries : null, membershipRevision: this.membershipRevision,
      membershipEnabled: membershipApplied || membershipBlocked,
      membershipPending: (membershipApplied && this.membership.pending && this.membership.entries.size === 0) || membershipBlocked,
      links: this.links, inferred: this.inferred, lastKnown: this.lastKnown,
      filters: this.filters, visibleTileCount: this.visibleTileCount ?? 64, theme: this.theme,
      horizonSeverityById: this.horizonEgressEnabled ? this.horizonSeverityById : null,
      onViewportLoad: this.onViewportLoad, onTileSelection: this.onTileSelection, onTileError: this.onTileError, measureText: this.measureText,
    })], _animate: !this.detailRenderer && this.packetFlow})
  }

  async search(id) {
    if (!id) return
    this.searchRequest?.abort()
    const request = new globalThis.AbortController()
    this.searchRequest = request
    try {
      const params = this.queryParams({device_id: id})
      const result = await worldJsonParams("/topology/tiles/search", params, {signal: request.signal, limit: 16384, csrfToken: this.csrfToken})
      this.assertQuery(params)
      if (this.destroyed || request.signal.aborted) return
      await this.refreshManifest()
      if (this.destroyed || request.signal.aborted) return
      if (result.layout_version !== this.cache.manifest.layout_version || result.generation !== this.cache.manifest.generation) throw new Error("Topology changed; search again")
      if (![result.x, result.y].every(value => Number.isInteger(value) && value >= 0 && value < WORLD_EXTENT) ||
          !Number.isInteger(result.zoom) || result.zoom < 0 || result.zoom > this.cache.manifest.zmax) throw new Error("Invalid device location")
      this.searchRequest = null
      this.returnToMap()
      this.setView({target: [result.x, result.y, 0].map(value => value * WORLD_TILE_SIZE / WORLD_EXTENT), zoom: result.zoom,
        transitionDuration: 500, transitionInterpolator: new LinearInterpolator(["target", "zoom"])})
      await this.showSelection({kind: "device", id, label: id}, {
        layout_version: result.layout_version, generation: result.generation, kind: "device", id,
      })
    } catch (error) {if (!this.destroyed && !request.signal.aborted) this.locationNotice(error.message)}
  }

  async pick(info) {
    const geometry = info.sourceTile?.content
    if (!geometry) return
    const object = info.object
    if (this.horizonEgressEnabled && object?.kind === "device" && typeof object.id === "string" && this.horizonMetadataById.has(object.id)) {
      this.showHorizonEgressSelection(this.horizonMetadataById.get(object.id))
      return
    }
    if (object.kind === "aggregate") {
      this.dismissPanel()
      if (!this.deck?.isInitialized) return
      const viewport = this.deck.getViewports()[0]
      if (!viewport) return
      const zoom = Math.min(this.cache.manifest.zmax, Math.max(viewport.zoom, geometry.key.z) + 2)
      if (zoom > viewport.zoom) {
        const target = [geometry.positions[object.index * 2], geometry.positions[object.index * 2 + 1], 0]
        this.setView({target, zoom, transitionDuration: 500, transitionInterpolator: new LinearInterpolator(["target", "zoom"])})
        return
      }
      const selection = new globalThis.AbortController()
      this.selection = selection
      const params = {...geometry.key, generation: geometry.generation, tile_revision: geometry.revision, kind: object.kind, id: object.id}
      try {
        const bound = this.queryParams(params)
        const result = await worldJsonParams("/topology/details", bound, {signal: selection.signal, csrfToken: this.csrfToken})
        this.assertQuery(bound)
        if (selection.signal.aborted || this.destroyed) return
        await this.openScene({layout_version: params.layout_version, generation: params.generation, ...result.details.scene})
      } catch (error) {if (!selection.signal.aborted && !this.destroyed) this.locationNotice(error.message)}
      return
    }
    return this.showSelection(
      object,
      {...geometry.key, generation: geometry.generation, tile_revision: geometry.revision, kind: object.kind, id: object.id},
      {geometry},
    )
  }

  async showSelection(object, params, {geometry = null} = {}) {
    this.selection?.abort()
    const selection = new globalThis.AbortController()
    this.selection = selection
    const isEdge = object?.kind === "bundle" || object?.kind === "relation"
    const overlay = geometry ? this.edgeOverlayFor(geometry) : null
    const cacheKey = isEdge && geometry ? this.edgeDetailCacheKey(object, geometry) : null
    const cachedDetail = cacheKey ? this.edgeDetailCache.get(cacheKey) || null : null
    const initialEdgeSummary = isEdge
      ? buildWorldEdgeSummary({
        object,
        geometry,
        overlay,
        horizonData: this.horizonEgressEnabled ? this.horizonEgressData : null,
        detail: cachedDetail,
      })
      : null
    const initialTitle = initialEdgeSummary?.hasRichContext ? initialEdgeSummary.title : selectionTitle(object)
    const title = element("h3", "min-w-0 text-base font-semibold", initialTitle)
    this.openPanel(title)
    try {
      params = this.queryParams(params)
      const result = await worldJsonParams("/topology/details", params, {signal: selection.signal, csrfToken: this.csrfToken})
      this.assertQuery(params)
      if (selection.signal.aborted || this.destroyed) return
      const details = result.details
      if (cacheKey) this.cacheEdgeDetail(cacheKey, details)
      const seen = storedObservation(details)
      const stale = object?.stale === true || details?.relation?.stale === true
      const edgeSummary = isEdge
        ? buildWorldEdgeSummary({
          object: {...object, stale, lastSeen: seen},
          geometry,
          overlay,
          horizonData: this.horizonEgressEnabled ? this.horizonEgressData : null,
          detail: details,
        })
        : null
      if (edgeSummary?.hasRichContext) {
        title.textContent = edgeSummary.title
        const list = element("dl", "mt-2 space-y-1 text-xs")
        for (const row of edgeSummary.rows) {
          const item = element("div", "flex items-baseline justify-between gap-3")
          item.append(
            element("dt", "shrink-0 text-sr-muted", row.label),
            element("dd", "min-w-0 text-right font-medium text-sr-ink", row.value),
          )
          list.append(item)
        }
        this.panel.append(list)
      } else {
        title.textContent = selectionTitle({...object, stale, lastSeen: seen})
        const text = details.members ? `${details.members.toLocaleString()} devices` : details.device?.label || details.device?.id || "Selected topology connection"
        if (text !== object.label) this.panel.append(element("p", "mt-2 text-sr-muted", text))
        const observation = []
        if (stale) observation.push("last known")
        if (seen) observation.push(seen)
        if (observation.length > 0) this.panel.append(element("p", "mt-2 text-sr-muted", observation.join(" · ")))
      }
      const actions = element("div", "mt-3 flex flex-wrap gap-2 border-t border-sr-line pt-3")
      actions.setAttribute("role", "group")
      actions.setAttribute("aria-label", object.kind === "device" ? "Device actions" : "Connection actions")
      const open = element("button", `${PRIMARY_BUTTON_CLASS} grow`, object.kind === "device" ? "Open neighborhood" : "Show members")
      open.type = "button"
      // Scene identity comes from the server. A device neighborhood is the
      // same scene when picked from a parent tile, child tile, or search.
      const scene = {layout_version: params.layout_version, generation: params.generation, ...details.scene, query: params.query}
      open.addEventListener("click", () => void this.openScene(scene))
      actions.append(open)
      if (object.kind === "device") {
        const share = element("button", `${MAP_BUTTON_CLASS} grow`, "Share device")
        share.type = "button"
        share.addEventListener("click", () => this.shareDevice(object.id))
        actions.append(share)
      }
      this.panel.append(actions)
    } catch (error) {if (!selection.signal.aborted && !this.destroyed) this.panel.append(element("p", "mt-2", error.message))}
  }

  async openScene(params) {
    this.sceneRequest?.abort()
    this.pendingDetail?.renderer.destroy()
    this.pendingDetail?.el.remove()
    this.pendingDetail = null
    const request = new globalThis.AbortController()
    this.sceneRequest = request
    let candidate
    try {
      params = this.queryParams(params)
      const url = topologyTarget("/topology/snapshot/latest", params).target
      let scene = params.query ? null : this.sceneCache.get(url)
      if (!scene) {
        const exchange = await worldExchange("/topology/snapshot/latest", params, {
          signal: request.signal, accept: "application/vnd.apache.arrow.file", csrfToken: this.csrfToken,
        })
        if (!exchange.response.ok) throw new Error(`Topology detail HTTP ${exchange.response.status}`)
        scene = {bytes: await readBoundedBody(exchange.response, MAX_TILE_BYTES), headers: exchange.response.headers}
      }
      this.assertQuery(params)
      if (request.signal.aborted || this.destroyed) return
      const {bytes, headers} = scene
      if (headers.get("x-sr-topology-layout-version") !== this.cache.manifest.layout_version ||
          Number(headers.get("x-sr-topology-generation")) !== this.cache.manifest.generation) throw new Error("Topology changed; select the item again")
      const el = element("div", "absolute inset-0 h-full w-full")
      el.style.visibility = "hidden"
      this.el.insertBefore(el, this.toolbar)
      const events = (name, payload) => {
        if (request.signal.aborted || this.destroyed) return
        if (name === "god_view_stream_error") this.status(payload.message || "Detail unavailable")
        else if (name !== "god_view_stream_stats") this.pushEvent(name, payload)
      }
      const handlers = new Map()
      const handleSceneEvent = (name, callback) => {
        handlers.set(name, callback)
        if (this.sceneControls.has(name)) callback(this.sceneControls.get(name))
      }
      candidate = {el, handlers, renderer: new GodViewRenderer(el, events, handleSceneEvent, {csrfToken: this.csrfToken})}
      this.pendingDetail = candidate
      await candidate.renderer.mountScene(bytes, headers)
      this.assertQuery(params)
      if (request.signal.aborted || this.destroyed) return
      if (!params.query) {
        this.sceneCache.delete(url)
        this.sceneCache.set(url, scene)
        while (this.sceneCache.size > 4) this.sceneCache.delete(this.sceneCache.keys().next().value)
      }
      this.clearHoverEdge()
      this.sceneTraffic?.cancel()
      this.detailRenderer?.destroy()
      this.detailEl?.remove()
      this.detailEl = candidate.el
      this.detailRenderer = candidate.renderer
      this.detailHandlers = candidate.handlers
      this.sceneTraffic = new WorldSceneTraffic(params, headers, this.detailRenderer, this.csrfToken)
      void this.sceneTraffic.poll(this.packetFlow)
      this.detailEl.style.visibility = "visible"
      this.pendingDetail = null
      candidate = null
      this.panel.hidden = true
      if (this.horizonEgressPanel) this.horizonEgressPanel.hidden = true
      this.back.hidden = false
      this.render()
      this.nextPage?.remove()
      const cursor = headers.get("x-sr-topology-next-cursor")
      if (cursor) {
        this.nextPage = element("button", MAP_BUTTON_CLASS, "Next page")
        this.nextPage.type = "button"
        this.nextPage.addEventListener("click", () => void this.openScene({...params, cursor}))
        this.toolbar.append(this.nextPage)
      }
    } catch (error) {if (!request.signal.aborted && !this.destroyed) this.status(error.message)}
    finally {
      if (candidate) {
        candidate.renderer.destroy()
        candidate.el.remove()
        if (this.pendingDetail === candidate) this.pendingDetail = null
      }
    }
  }

  queryParams(params) {
    const blocked = this.bitmapQuery !== null && !this.membershipEnabled
    const query = this.membershipEnabled && this.bitmapQuery !== null ? JSON.stringify(this.bitmapQuery) : null
    if (blocked || (query !== null && this.membership.pending)) {
      throw new Error("Topology filter pending; try again when the map is ready")
    }
    if (params.query && params.query !== query) throw new Error("Topology query changed; select the item again")
    if (query && new TextEncoder().encode(query).length > 16384) throw new Error("Topology filter is too large")
    const {query: _unused, ...bound} = params
    if (query) bound.query = query
    Object.defineProperty(bound, QUERY_GENERATION, {value: this.queryGeneration || 0})
    return bound
  }

  assertQuery(params) {
    if (params[QUERY_GENERATION] !== (this.queryGeneration || 0)) {
      throw new Error("Topology query changed; select the item again")
    }
  }

  returnToMap() {
    this.searchRequest?.abort()
    this.selection?.abort()
    this.sceneRequest?.abort()
    this.pendingDetail?.renderer.destroy()
    this.pendingDetail?.el.remove()
    this.pendingDetail = null
    this.detailRenderer?.destroy()
    this.sceneTraffic?.cancel()
    this.sceneTraffic = null
    this.detailRenderer = null
    this.detailHandlers = null
    this.detailEl?.remove()
    this.nextPage?.remove()
    if (this.back) this.back.hidden = true
    if (this.panel) this.panel.hidden = true
    this.updateHorizonEgressPanel()
    this.render()
  }

  mapSummary(tiles) {
    if (this.bitmapQuery !== null && !this.membershipEnabled) return "Topology query unavailable: membership protocol is not available"
    if (this.bitmapQuery !== null && this.membershipError) return `Topology query unavailable: ${this.membershipError}`
    if (this.bitmapQuery !== null && (this.membership.pending || this.membership.total === null)) return "Topology filter pending…"
    const summary = this.bitmapQuery === null ? `${this.cache.manifest.node_count.toLocaleString()} devices · ${tiles} visible tiles` :
      `${new Intl.NumberFormat().format(this.membership.total)} matching inventory devices · ${tiles} visible tiles`
    return this.bitmapQuery !== null && this.membershipProjectionIncomplete ? `${summary} · Some geometry has no canonical device identity` : summary
  }

  status(message) {if (this.summary) this.summary.textContent = this.rendererError || message}

  failRenderer(error) {
    if (this.rendererFailed) return
    this.rendererFailed = true
    clearInterval(this.timer)
    this.rendererError = `Topology renderer stopped: ${error.message}. Reload to try again.`
    this.flushPendingCommands()
    this.deck?.setProps({_animate: false, layers: []})
    this.status(this.rendererError)
  }

  update() {}

  destroy() {
    this.destroyed = true
    this.lifetime.abort()
    this.removeWheelZoomGate?.()
    this.filterPanel?.destroy()
    this.selection?.abort()
    this.clearHoverEdge()
    this.edgeDetailCache.clear()
    this.returnToMap()
    clearInterval(this.timer)
    clearTimeout(this.watchTimer)
    this.clearMembershipRetry()
    clearTimeout(this.locationTimer)
    window.removeEventListener("popstate", this.onLocationHistory)
    this.channel?.leave()
    this.membership.clear()
    this.overlays.destroy()
    this.cache.destroy()
    this.sceneCache.clear()
    this.resize?.disconnect()
    this.themeObserver?.disconnect()
    this.deck?.finalize()
    this.deck = null
  }
}
