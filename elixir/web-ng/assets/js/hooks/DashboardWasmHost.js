import {Socket} from "phoenix"
import countries110m from "world-atlas/countries-110m.json"
import {feature} from "topojson-client"
import {builtInDashboardRenderers} from "../dashboards"
import {createDashboardCameraApi} from "../lib/camera_relay/dashboard_camera"
import {
  createDashboardActionsApi,
  createDashboardEventsApi,
  createFrameRefresh,
} from "../lib/dashboard_runtime/channel_apis"
import {MAPBOX_WHEEL_SURFACE, installWheelZoomGate} from "../utils/wheel_zoom_gate"

const DEFAULT_LIGHT_STYLE = "mapbox://styles/mapbox/light-v11"
const DEFAULT_DARK_STYLE = "mapbox://styles/mapbox/dark-v11"
const FALLBACK_STYLE_ID = "serviceradar-dashboard-fallback"
const WORLD_COUNTRIES = feature(countries110m, countries110m.objects.countries)
// Matches MapPalette in mobile/android/core/src/map/MapPalette.kt.
const FALLBACK_MAP_PALETTE = {
  light: {sea: "#eff4f1", land: "#fcfdfd", border: "#74877e"},
  dark: {sea: "#17252a", land: "#10191d", border: "#6d8077"},
}
// Device-neutral luma.gl v9 parameters so flat fallback basemap layers composite
// strictly in layer order without depth-buffer z-fighting against markers.
const FALLBACK_NO_DEPTH = Object.freeze({
  depthWriteEnabled: false,
  depthCompare: "always",
})
// Dashboard packages build maps with the host's Mapbox GL / Deck fallback and
// plan views with the host's Deck, which gives the canvas it creates this id.
const WHEEL_SURFACES = `${MAPBOX_WHEEL_SURFACE}, #deckgl-overlay`
const MAX_INLINE_LAYER_ROWS = 10000
const DEFAULT_RENDERER_BOOT_TIMEOUT_MS = 10000

const DASHBOARD_WASM_INTERFACE = "dashboard-wasm-v1"
const DASHBOARD_BROWSER_MODULE_INTERFACE = "dashboard-browser-module-v1"
const DASHBOARD_BUILT_IN_INTERFACE = "dashboard-built-in-v1"
const MAX_MERCATOR_LAT = 85.05112878
const SESSION_KEEPALIVE_INTERVAL_MS = 15 * 60 * 1000
const SESSION_KEEPALIVE_PATH = "/auth/session/keepalive"

let mapDependenciesPromise = null

async function loadMapDependencies() {
  mapDependenciesPromise ||= Promise.all([
    import("mapbox-gl"),
    import("@deck.gl/core"),
    import("@deck.gl/layers"),
    import("@deck.gl/geo-layers"),
    import("@deck.gl/mapbox"),
  ]).then(([mapboxModule, coreModule, layerModule, geoLayerModule, mapboxDeckModule]) => ({
    mapboxgl: mapboxModule.default || mapboxModule,
    // Deck + OrthographicView back the SDK's plan-view canvas (floorplans and
    // schematics with no basemap). MapView + WebMercatorViewport back the
    // token-free interactive WebGL fallback map.
    Deck: coreModule.Deck,
    MapView: coreModule.MapView,
    OrthographicView: coreModule.OrthographicView,
    WebMercatorViewport: coreModule.WebMercatorViewport,
    ArcLayer: layerModule.ArcLayer,
    BitmapLayer: layerModule.BitmapLayer,
    GeoJsonLayer: layerModule.GeoJsonLayer,
    IconLayer: layerModule.IconLayer,
    LineLayer: layerModule.LineLayer,
    PathLayer: layerModule.PathLayer,
    PolygonLayer: layerModule.PolygonLayer,
    ScatterplotLayer: layerModule.ScatterplotLayer,
    TextLayer: layerModule.TextLayer,
    TileLayer: geoLayerModule.TileLayer,
    MapboxOverlay: mapboxDeckModule.MapboxOverlay,
  }))

  return mapDependenciesPromise
}

function hexToRgba(hex, alpha = 255) {
  const clean = String(hex || "").replace(/^#/, "")
  if (clean.length !== 6) return [0, 0, 0, alpha]
  return [
    Number.parseInt(clean.slice(0, 2), 16),
    Number.parseInt(clean.slice(2, 4), 16),
    Number.parseInt(clean.slice(4, 6), 16),
    alpha,
  ]
}

function fallbackPalette(dark) {
  return dark ? FALLBACK_MAP_PALETTE.dark : FALLBACK_MAP_PALETTE.light
}

function isValidHttpsTileUrl(url) {
  if (typeof url !== "string" || !url.startsWith("https://")) return false
  try {
    const parsed = new URL(url.replaceAll("{", "%7B").replaceAll("}", "%7D"))
    return (
      parsed.protocol === "https:" &&
      !parsed.username &&
      !parsed.password &&
      /^(?:[A-Za-z0-9._-]+|\[[A-Fa-f0-9:.]+\])$/.test(parsed.hostname)
    )
  } catch (_error) {
    return false
  }
}

function resolveFallbackTileSource(mapbox, dark) {
  const lightUrl = String(mapbox?.tile_url_light || "").trim()
  if (!isValidHttpsTileUrl(lightUrl)) return null

  const darkUrl = String(mapbox?.tile_url_dark || "").trim()
  const url = dark && isValidHttpsTileUrl(darkUrl) ? darkUrl : lightUrl
  const attribution = String(mapbox?.tile_attribution || "").trim()

  return {url, attribution}
}

function fallbackStyleId(dark, mapbox) {
  const mode = dark ? "dark" : "light"
  const tileSource = resolveFallbackTileSource(mapbox, dark)
  return tileSource ? `${FALLBACK_STYLE_ID}-${mode}-${tileSource.url}` : `${FALLBACK_STYLE_ID}-${mode}-outline`
}

function fallbackTileUrl(template, index) {
  const z = Math.max(0, Math.round(Number(index?.z) || 0))
  const tileCount = 2 ** z
  const y = Math.round(Number(index?.y) || 0)
  if (y < 0 || y >= tileCount) return null
  const rawX = Math.round(Number(index?.x) || 0)
  const wrappedX = ((rawX % tileCount) + tileCount) % tileCount
  return template
    .replaceAll("{z}", String(z))
    .replaceAll("{x}", String(wrappedX))
    .replaceAll("{y}", String(y))
}

function createAbortError() {
  if (typeof globalThis.DOMException === "function") return new globalThis.DOMException("Aborted", "AbortError")
  const error = new Error("Aborted")
  error.name = "AbortError"
  return error
}

function loadTileImage(url, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(createAbortError())
      return
    }

    const image = new globalThis.Image()
    image.crossOrigin = "anonymous"

    const cleanup = () => {
      image.onload = null
      image.onerror = null
      signal?.removeEventListener?.("abort", onAbort)
    }

    const onAbort = () => {
      cleanup()
      image.src = ""
      reject(createAbortError())
    }

    image.onload = () => {
      cleanup()
      resolve(image)
    }

    image.onerror = () => {
      cleanup()
      reject(new Error(`failed to load tile: ${url}`))
    }

    signal?.addEventListener?.("abort", onAbort, {once: true})
    image.src = url
  })
}

function worldCountryRingPath(ring, project, lngOffset) {
  if (!Array.isArray(ring) || ring.length < 2) return ""
  let d = ""
  let prevLng = null
  let split = false

  for (let i = 0; i < ring.length; i += 1) {
    const [rawLng, lat] = ring[i]
    if (!Number.isFinite(rawLng) || !Number.isFinite(lat)) continue
    const [x, y] = project(rawLng + lngOffset, lat)
    const jump = prevLng !== null && Math.abs(rawLng - prevLng) > 180
    if (jump) split = true
    const command = i === 0 || jump ? "M" : "L"
    d += `${command}${x.toFixed(1)},${y.toFixed(1)}`
    prevLng = rawLng
  }

  return d && !split ? `${d}Z` : d
}

function worldCountriesSvgPaths(project, topLeft, width, zoom) {
  const worldWidth = 256 * 2 ** zoom
  const minCopy = Math.floor(topLeft.x / worldWidth)
  const maxCopy = Math.floor((topLeft.x + width) / worldWidth)
  const paths = []

  for (let copy = minCopy; copy <= maxCopy; copy += 1) {
    const lngOffset = copy * 360

    for (const country of WORLD_COUNTRIES.features || []) {
      const geometry = country?.geometry
      if (!geometry) continue
      const polygons = geometry.type === "Polygon"
        ? [geometry.coordinates]
        : geometry.type === "MultiPolygon"
          ? geometry.coordinates
          : []
      const parts = []

      for (const polygon of polygons) {
        for (const ring of polygon || []) {
          const segment = worldCountryRingPath(ring, project, lngOffset)
          if (segment) parts.push(segment)
        }
      }

      if (parts.length > 0) paths.push(parts.join(" "))
    }
  }

  return paths
}

function looksLikeMapboxPublicToken(token) {
  return /^pk\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(String(token || "").trim())
}

function shouldUseMapbox(mapbox) {
  return looksLikeMapboxPublicToken(mapbox?.access_token)
}

function createSrqlApi({frames, pushQuery, pageFrame}) {
  const resolveFrames = () => {
    const list = typeof frames === "function" ? frames() : frames
    return Array.isArray(list) ? list : []
  }
  const currentQuery = (frameId = "sites") => {
    const list = resolveFrames()
    const preferred = list.find((frame) => String(frame?.id || "") === String(frameId || ""))
    return preferred?.query || list[0]?.query || ""
  }
  const update = (query, frameQueries = {}) => pushQuery(query, frameQueries)
  const page = (frameId, cursor) => {
    if (typeof pageFrame === "function") pageFrame(frameId, cursor)
  }
  const api = Object.assign(() => ({query: currentQuery()}), {
    query: currentQuery,
    update,
    updateQuery: update,
    setQuery: update,
    page,
    escapeValue: srqlValue,
    list: (values) => `(${Array.from(values || []).map(srqlValue).join(",")})`,
    build: buildSrqlQuery,
  })

  return api
}

function buildSrqlQuery(options = {}) {
  const entity = String(options.entity || "devices").trim()
  const tokens = [`in:${entity || "devices"}`]
  const search = String(options.search || "").trim()
  const searchField = String(options.searchField || "").trim()

  if (search && searchField) tokens.push(`${searchField}:%${srqlValue(search)}%`)
  appendSrqlFilters(tokens, options.include)

  for (const [field, values] of Object.entries(options.exclude || {})) {
    const list = Array.from(values || []).filter(Boolean)
    if (field && list.length > 0) tokens.push(`!${field}:${apiSrqlList(list)}`)
  }

  for (const clause of Array.from(options.where || [])) {
    const text = String(clause || "").trim()
    if (text) tokens.push(text)
  }

  const limit = Number(options.limit)
  if (Number.isInteger(limit) && limit > 0) tokens.push(`limit:${limit}`)

  return tokens.join(" ")
}

function appendSrqlFilters(tokens, filters) {
  for (const [field, values] of Object.entries(filters || {})) {
    const list = Array.from(values || []).filter(Boolean)
    if (field && list.length > 0) tokens.push(`${field}:${apiSrqlList(list)}`)
  }
}

function apiSrqlList(values) {
  return `(${Array.from(values || []).map(srqlValue).join(",")})`
}

function srqlValue(value) {
  return String(value || "").trim().replace(/\s+/g, "\\ ")
}

function clamp(value, min, max) {
  return Math.min(max, Math.max(min, value))
}

function numberOr(value, fallback) {
  const number = Number(value)
  return Number.isFinite(number) ? number : fallback
}

function colorOr(value, fallback) {
  if (!Array.isArray(value)) return fallback
  const color = value.slice(0, 4).map((part) => clamp(Math.round(Number(part) || 0), 0, 255))
  return color.length >= 3 ? (color.length === 3 ? [...color, 255] : color) : fallback
}

function callAccessor(accessor, row) {
  return typeof accessor === "function" ? accessor(row) : accessor
}

function cssColor(value) {
  const color = colorOr(value, [37, 99, 235, 210])
  const alpha = numberOr(color[3], 255) / 255
  return `rgba(${color[0]}, ${color[1]}, ${color[2]}, ${clamp(alpha, 0, 1)})`
}

function base64ToBytes(payload) {
  const decoded = atob(String(payload || ""))
  const bytes = new Uint8Array(decoded.length)

  for (let index = 0; index < decoded.length; index += 1) {
    bytes[index] = decoded.charCodeAt(index)
  }

  return bytes
}

function binaryMessageBytes(message) {
  if (message instanceof ArrayBuffer) return new Uint8Array(message)
  if (message?.binary instanceof ArrayBuffer) return new Uint8Array(message.binary)
  if (ArrayBuffer.isView(message)) return new Uint8Array(message.buffer, message.byteOffset, message.byteLength)
  if (Array.isArray(message) && message[0] === "binary" && typeof message[1] === "string") return base64ToBytes(message[1])
  return new Uint8Array()
}

function rendererBootTimeoutMs(host) {
  const timeout =
    host?.package?.renderer?.timeout_ms ??
    host?.package?.renderer?.timeoutMs ??
    host?.host?.renderer_timeout_ms ??
    host?.host?.rendererTimeoutMs ??
    DEFAULT_RENDERER_BOOT_TIMEOUT_MS

  return clamp(numberOr(timeout, DEFAULT_RENDERER_BOOT_TIMEOUT_MS), 100, 60000)
}

function withTimeout(promise, timeoutMs, message) {
  let timeout

  const timer = new Promise((_, reject) => {
    timeout = setTimeout(() => reject(new Error(message)), timeoutMs)
  })

  return Promise.race([promise, timer]).finally(() => clearTimeout(timeout))
}

function parseFrameBinaryMessage(message) {
  const bytes = binaryMessageBytes(message)
  if (bytes.byteLength < 10) throw new Error("invalid dashboard frame binary payload")

  const magic = String.fromCharCode(bytes[0], bytes[1], bytes[2], bytes[3])
  if (magic !== "DFB1") throw new Error("unexpected dashboard frame binary magic")

  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const idSize = view.getUint16(4, false)
  const metadataSize = view.getUint32(6, false)
  const metadataStart = 10 + idSize
  const payloadStart = metadataStart + metadataSize

  if (payloadStart > bytes.byteLength) throw new Error("truncated dashboard frame binary payload")

  const decoder = new TextDecoder()
  const id = decoder.decode(bytes.slice(10, metadataStart))
  const metadata = JSON.parse(decoder.decode(bytes.slice(metadataStart, payloadStart)))
  const payload = bytes.slice(payloadStart)

  return {id, frame: {...metadata, id, payload, payload_encoding: "arraybuffer"}}
}

function getField(row, field) {
  if (!field) return undefined
  return String(field)
    .split(".")
    .reduce((acc, key) => (acc && typeof acc === "object" ? acc[key] : undefined), row)
}

function positionAccessor(spec, fallback = ["longitude", "latitude"]) {
  let fields = fallback

  if (Array.isArray(spec)) {
    fields = spec
  } else if (spec && typeof spec === "object") {
    fields = [spec.longitude || spec.lng || spec.x || fallback[0], spec.latitude || spec.lat || spec.y || fallback[1]]
  }

  const [lngField, latField] = fields

  return (row) => {
    const longitude = numberOr(getField(row, lngField), NaN)
    const latitude = numberOr(getField(row, latField), NaN)
    return [longitude, latitude]
  }
}

function isFinitePosition(position) {
  const [longitude, latitude] = position || []

  return (
    Number.isFinite(longitude) &&
    Number.isFinite(latitude) &&
    longitude >= -180 &&
    longitude <= 180 &&
    latitude >= -90 &&
    latitude <= 90
  )
}

function currentLayerZoom(map, viewState) {
  if (map && typeof map.getZoom === "function") return numberOr(map.getZoom(), 0)
  return numberOr(viewState?.zoom, 0)
}

function lngLatToWorld(longitude, latitude, zoom = 0) {
  const lat = clamp(latitude, -MAX_MERCATOR_LAT, MAX_MERCATOR_LAT)
  const scale = 256 * 2 ** zoom
  const sinLat = Math.sin((lat * Math.PI) / 180)

  return {
    x: ((longitude + 180) / 360) * scale,
    y: (0.5 - Math.log((1 + sinLat) / (1 - sinLat)) / (4 * Math.PI)) * scale,
  }
}

function stableHostValue(value) {
  if (value === null || typeof value !== "object") return JSON.stringify(value)
  if (Array.isArray(value)) return `[${value.map(stableHostValue).join(",")}]`
  const keys = Object.keys(value).sort()
  return `{${keys.map((key) => `${JSON.stringify(key)}:${stableHostValue(value[key])}`).join(",")}}`
}

function hostRuntimeContextChanged(currentHost, nextHost) {
  return (
    stableHostValue(currentHost?.instance?.settings ?? null) !== stableHostValue(nextHost?.instance?.settings ?? null) ||
    stableHostValue(currentHost?.settings ?? null) !== stableHostValue(nextHost?.settings ?? null) ||
    stableHostValue(currentHost?.package?.capabilities ?? null) !== stableHostValue(nextHost?.package?.capabilities ?? null) ||
    stableHostValue(currentHost?.permissions ?? null) !== stableHostValue(nextHost?.permissions ?? null)
  )
}

const DashboardWasmHost = {
  mounted() {
    this._destroyed = false
    this._bootGen = 0
    this._frameUpdateCallbacks = []
    this._hostPayloadSignature = null
    this._keepaliveTimer = null
    this._keepaliveInFlight = null
    this._lastKeepaliveAt = Date.now()
    this._onResize = () => this.resizeMap()
    this._onThemeChange = () => this.applyThemeStyle()
    this._onVisibilityChange = () => {
      if (document.visibilityState === "hidden") {
        this._cameraApi?.pageHidden()
      } else {
        this._cameraApi?.pageVisible()
        this.maybeTriggerSessionKeepalive()
      }
    }
    window.addEventListener("resize", this._onResize)
    this._removeWheelZoomGate = installWheelZoomGate(this.el, WHEEL_SURFACES)
    document.addEventListener("visibilitychange", this._onVisibilityChange)

    this._themeObserver = new MutationObserver(this._onThemeChange)
    this._themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme", "class", "style"],
    })
    this._themeObserver.observe(document.body, {
      attributes: true,
      attributeFilter: ["data-theme", "class", "style"],
    })

    this.startSessionKeepalive()
    this.boot()
  },

  updated() {
    if (this._destroyed) return
    const signature = this.el.dataset.host || ""
    if (!signature || signature === this._hostPayloadSignature) return

    const nextHost = this.readHostPayload()
    if (nextHost && this.updateBrowserModuleHost(nextHost, signature)) return

    this._bootGen = (this._bootGen || 0) + 1
    try {
      this._bootAbortController?.abort()
    } catch (_error) {}
    this._bootAbortController = null

    try {
      this._moduleDestroy?.()
    } catch (_error) {}

    this.disconnectFrameStream()
    this.teardownMap()
    this.closeCameraSessions()
    this._frameUpdateCallbacks = []
    this._moduleDestroy = null
    this._wasmContext = null
    this._wasmInstance = null
    this._host = null
    this.boot()
  },

  updateBrowserModuleHost(nextHost, signature) {
    const currentKind = this._host ? this.rendererKind(this._host) : null
    const nextKind = this.rendererKind(nextHost)
    if (!this._host || currentKind !== nextKind) {
      return false
    }

    if (currentKind === "browser_module") {
      const currentUrl = this._host?.package?.renderer_url || this._host?.package?.wasm_url
      const nextUrl = nextHost?.package?.renderer_url || nextHost?.package?.wasm_url
      if (!currentUrl || currentUrl !== nextUrl) return false
    } else if (currentKind === "built_in") {
      if (
        this._host?.package?.source_type !== "first_party" ||
        nextHost?.package?.source_type !== "first_party"
      ) {
        return false
      }
      const currentEntrypoint = String(
        this._host?.package?.renderer?.entrypoint || this._host?.package?.renderer?.artifact || "",
      )
      const nextEntrypoint = String(
        nextHost?.package?.renderer?.entrypoint || nextHost?.package?.renderer?.artifact || "",
      )
      if (!currentEntrypoint || currentEntrypoint !== nextEntrypoint) return false
      if (
        (nextHost?.package?.renderer?.interface_version || nextHost?.host?.interface_version) !==
        (this._host?.package?.renderer?.interface_version || this._host?.host?.interface_version)
      ) {
        return false
      }
    } else {
      return false
    }

    if (hostRuntimeContextChanged(this._host, nextHost)) {
      return false
    }

    const currentStreamToken = this._host?.data_provider?.stream_token || ""
    const currentStreamTopic = this._host?.data_provider?.stream_topic || ""
    const nextStreamToken = nextHost?.data_provider?.stream_token || ""
    const nextStreamTopic = nextHost?.data_provider?.stream_topic || ""
    const shouldReconnectFrameStream =
      currentStreamToken !== nextStreamToken || currentStreamTopic !== nextStreamTopic

    const currentFrames = Array.isArray(this._host.package?.frames) ? this._host.package.frames : []
    const nextFrames = Array.isArray(nextHost.package?.frames) ? nextHost.package.frames : []
    const previousById = new Map(currentFrames.map((frame) => [String(frame?.id), frame]))
    const nextIds = new Set(nextFrames.map((frame) => String(frame?.id)))
    const hasPendingLoadingFrame = nextFrames.some((frame) => frame?.status === "loading")
    const frameQuery = (frame) => String(frame?.query ?? "").trim()
    const nextDataFrames = Array.isArray(nextHost.package?.data_frames) ? nextHost.package.data_frames : []
    const nextQueryById = new Map(nextDataFrames.map((frame) => [String(frame?.id), frameQuery(frame)]))

    const mergedFrames = nextFrames.map((frame) => {
      const previous = previousById.get(String(frame?.id))
      if (!previous) return frame

      const isEmptyPendingFrame =
        frame?.status === "loading" &&
        (!Array.isArray(frame?.results) || frame.results.length === 0) &&
        frame?.payload == null &&
        typeof frame?.payload_base64 !== "string"

      if (!isEmptyPendingFrame || frameQuery(frame) !== frameQuery(previous)) return frame

      const prevHasResults = Array.isArray(previous?.results) && previous.results.length > 0
      const prevHasPayload = previous?.payload != null || typeof previous?.payload_base64 === "string"
      if (!prevHasResults && !prevHasPayload) return frame

      return {
        ...previous,
        ...frame,
        ...(prevHasResults ? {results: previous.results} : {}),
        ...(prevHasPayload && !prevHasResults && previous?.encoding
          ? {
              encoding: previous.encoding,
              ...(previous?.payload_transport !== undefined ? {payload_transport: previous.payload_transport} : {}),
            }
          : {}),
        ...(previous?.payload !== undefined
          ? {
              payload: previous.payload,
              ...(previous?.payload_encoding !== undefined ? {payload_encoding: previous.payload_encoding} : {}),
            }
          : {}),
        ...(previous?.payload_base64 !== undefined && frame?.payload_base64 === undefined
          ? {payload_base64: previous.payload_base64}
          : {}),
        ...(previous?.row_count !== undefined && frame?.row_count === undefined
          ? {row_count: previous.row_count}
          : {}),
        ...(previous?.truncated !== undefined && frame?.truncated === undefined
          ? {truncated: previous.truncated}
          : {}),
        ...(previous?.refreshed_at !== undefined && frame?.refreshed_at === undefined
          ? {refreshed_at: previous.refreshed_at}
          : {}),
        ...(previous?.generated_at !== undefined && frame?.generated_at === undefined
          ? {generated_at: previous.generated_at}
          : {}),
      }
    })

    if (hasPendingLoadingFrame) {
      for (const previous of currentFrames) {
        const id = String(previous?.id)
        const nextQuery = nextQueryById.get(id)
        if (!nextIds.has(id) && (nextQuery === undefined || nextQuery === frameQuery(previous))) {
          mergedFrames.push(previous)
        }
      }
    }

    currentFrames.splice(0, currentFrames.length, ...mergedFrames)

    this._host = {
      ...this._host,
      ...nextHost,
      package: {
        ...(this._host.package || {}),
        ...(nextHost.package || {}),
        frames: currentFrames,
      },
    }
    this._hostPayloadSignature = signature
    this.notifyFrameUpdate({frames: currentFrames, host_update: true})
    if (shouldReconnectFrameStream) {
      this.disconnectFrameStream()
      this.connectFrameStream(this._host)
    }
    return true
  },

  destroyed() {
    this._destroyed = true
    this._bootGen = (this._bootGen || 0) + 1
    this.stopSessionKeepalive()
    try {
      this._bootAbortController?.abort()
    } catch (_error) {}
    this._bootAbortController = null
    window.removeEventListener("resize", this._onResize)
    this._removeWheelZoomGate?.()
    document.removeEventListener("visibilitychange", this._onVisibilityChange)

    try {
      this._themeObserver?.disconnect()
    } catch (_error) {}

    try {
      this._moduleDestroy?.()
    } catch (_error) {}

    this.disconnectFrameStream()
    this.teardownMap()
    this.closeCameraSessions()
    this._eventsApi?.clear()
    this._eventsApi = null
    this._actionsApi = null
  },

  startSessionKeepalive() {
    this.stopSessionKeepalive()
    if (typeof setInterval !== "function") return

    this._keepaliveTimer = setInterval(() => {
      this.sendSessionKeepalive()
    }, SESSION_KEEPALIVE_INTERVAL_MS)
    this._keepaliveTimer?.unref?.()
  },

  stopSessionKeepalive() {
    if (this._keepaliveTimer) {
      clearInterval(this._keepaliveTimer)
      this._keepaliveTimer = null
    }
    this._keepaliveInFlight = null
  },

  maybeTriggerSessionKeepalive() {
    if (this._destroyed) return
    if (Date.now() - (this._lastKeepaliveAt || 0) >= SESSION_KEEPALIVE_INTERVAL_MS) {
      this.sendSessionKeepalive()
    }
  },

  sendSessionKeepalive() {
    if (this._destroyed) return Promise.resolve(false)
    if (typeof document !== "undefined" && document.visibilityState === "hidden") return Promise.resolve(false)
    if (typeof globalThis.fetch !== "function") return Promise.resolve(false)
    if (this._keepaliveInFlight) return this._keepaliveInFlight

    const csrfToken = document?.querySelector?.("meta[name='csrf-token']")?.getAttribute?.("content") || ""

    const request = Promise.resolve()
      .then(() =>
        globalThis.fetch(SESSION_KEEPALIVE_PATH, {
          method: "POST",
          credentials: "same-origin",
          headers: {
            "x-csrf-token": csrfToken,
            accept: "application/json",
          },
        }),
      )
      .then((response) => {
        if (this._destroyed) return false
        if (response?.ok) {
          this._lastKeepaliveAt = Date.now()
          return true
        }
        if (response?.status === 401) {
          this.stopSessionKeepalive()
        }
        return false
      })
      .catch(() => false)
      .finally(() => {
        if (this._keepaliveInFlight === request) {
          this._keepaliveInFlight = null
        }
      })

    this._keepaliveInFlight = request
    return request
  },

  closeCameraSessions() {
    this._cameraApi?.closeAll()
    this._cameraApi = null
  },

  cameraApiFor(host, capabilityAllowed) {
    this.closeCameraSessions()
    this._cameraApi = createDashboardCameraApi({
      capabilityAllowed,
      permitted: host?.permissions?.camera_stream_view === true,
    })
    return this._cameraApi.publicApi()
  },

  async boot() {
    const bootGen = (this._bootGen = (this._bootGen || 0) + 1)
    if (this._destroyed) return
    try {
      this._bootAbortController?.abort()
    } catch (_error) {}
    const bootAbort = typeof AbortController === "function" ? new AbortController() : null
    this._bootAbortController = bootAbort
    const host = this.readHostPayload()
    if (!host) {
      if (this._bootAbortController === bootAbort) this._bootAbortController = null
      return
    }
    this._hostPayloadSignature = this.el.dataset.host || ""

    this.renderState("loading", "Loading dashboard renderer")

    try {
      this.validateInterfaceVersion(host)

      if (this.rendererKind(host) === "built_in") {
        await this.bootBuiltInRenderer(host, bootGen, bootAbort)
        return
      }

      if (this.rendererKind(host) === "browser_module") {
        await this.bootBrowserModule(host, bootGen, bootAbort)
        return
      }

      const wasmUrl = host?.package?.wasm_url
      if (!wasmUrl) throw new Error("renderer URL is missing")

      const response = await fetch(wasmUrl, {credentials: "same-origin", cache: "force-cache"})
      if (this._bootGen !== bootGen) return
      if (!response.ok) throw new Error(`renderer fetch failed (${response.status})`)

      const wasmContext = {instance: null, memory: null, renderModel: null}
      const imports = this.importsFor(host, wasmContext)
      let result

      if (WebAssembly.instantiateStreaming) {
        try {
          result = await WebAssembly.instantiateStreaming(response, imports)
        } catch (_error) {
          if (this._bootGen !== bootGen) return
          const retry = await fetch(wasmUrl, {credentials: "same-origin", cache: "force-cache"})
          if (this._bootGen !== bootGen) return
          const bytes = await retry.arrayBuffer()
          if (this._bootGen !== bootGen) return
          result = await WebAssembly.instantiate(bytes, imports)
        }
      } else {
        const bytes = await response.arrayBuffer()
        if (this._bootGen !== bootGen) return
        result = await WebAssembly.instantiate(bytes, imports)
      }

      if (this._bootGen !== bootGen) return

      const instance = result.instance || result
      wasmContext.instance = instance
      wasmContext.memory = instance?.exports?.memory || null
      this._wasmContext = wasmContext
      this._wasmInstance = instance
      this.validateExports(instance, host)
      this.invokeEntrypoint(instance, host)

      if (wasmContext.renderModel) {
        this.renderModel(wasmContext.renderModel, host, bootGen)
      } else {
        this.renderState("ready", `${host.package.name} renderer loaded`)
      }

      this.connectFrameStream(host)
    } catch (error) {
      if (this._bootGen === bootGen && !this._destroyed) {
        this.renderState("error", error?.message || String(error))
      }
    } finally {
      if (this._bootAbortController === bootAbort) {
        this._bootAbortController = null
      }
    }
  },

  readHostPayload() {
    try {
      return JSON.parse(this.el.dataset.host || "{}")
    } catch (_error) {
      this.renderState("error", "dashboard host payload is invalid")
      return null
    }
  },

  async mountExternalRenderer(host, bootGen, libraries, mount, bootAbort = null) {
    const effectiveAbort = bootAbort || (typeof AbortController === "function" ? new AbortController() : null)
    if (!bootAbort && effectiveAbort) {
      try {
        this._bootAbortController?.abort()
      } catch (_error) {}
      this._bootAbortController = effectiveAbort
    }

    const api = this.browserModuleApi(host, {
      signal: effectiveAbort?.signal,
      libraries,
    })

    let timedOut = false
    let destroyedLate = false
    const destroyStaleMount = (candidate) => {
      if (destroyedLate) return
      destroyedLate = true
      const fn = typeof candidate === "function" ? candidate : candidate?.destroy
      if (typeof fn === "function") {
        try {
          fn()
        } catch (_error) {}
      }
    }

    const mountPromise = Promise.resolve().then(() => mount(this.el, host, api))
    mountPromise.then(
      (lateMounted) => {
        if (timedOut || (this._bootGen ?? 0) !== bootGen || this._destroyed || effectiveAbort?.signal?.aborted) {
          destroyStaleMount(lateMounted)
        }
      },
      () => {},
    )

    let mounted
    try {
      mounted = await withTimeout(
        mountPromise,
        rendererBootTimeoutMs(host),
        `dashboard renderer timed out after ${rendererBootTimeoutMs(host)}ms`,
      )
    } catch (error) {
      timedOut = true
      try {
        effectiveAbort?.abort()
      } catch (_abortErr) {}
      if (this._bootAbortController === effectiveAbort) {
        this._bootAbortController = null
      }
      if ((this._bootGen ?? 0) === bootGen && !this._destroyed) {
        this.closeCameraSessions()
        this._eventsApi?.clear()
        this._eventsApi = null
        this._actionsApi = null
        this._frameUpdateCallbacks = []
      }
      throw error
    }

    if (this._bootAbortController === effectiveAbort) {
      this._bootAbortController = null
    }

    if ((this._bootGen ?? 0) !== bootGen || this._destroyed || effectiveAbort?.signal?.aborted) {
      timedOut = true
      try {
        effectiveAbort?.abort()
      } catch (_abortErr) {}
      destroyStaleMount(mounted)
      return
    }

    const destroyFn = typeof mounted === "function" ? mounted : mounted?.destroy
    this._host = host
    this._dashboardLibraries = libraries
    this._moduleDestroy = destroyFn
    this.connectFrameStream(this._host)
  },

  async bootBrowserModule(host, bootGen = this._bootGen ?? 0, bootAbort = null) {
    const moduleUrl = host?.package?.renderer_url || host?.package?.wasm_url
    if (!moduleUrl) throw new Error("renderer module URL is missing")
    if (host?.package?.renderer?.trust !== "trusted") {
      throw new Error("dashboard browser module renderer must declare trust: trusted")
    }

    const module = await import(/* @vite-ignore */ moduleUrl)
    if ((this._bootGen ?? 0) !== bootGen) return

    const mount = module.mountDashboard || module.default
    if (typeof mount !== "function") {
      throw new Error("dashboard browser module must export mountDashboard(hostElement, hostPayload, api)")
    }

    const libraries = await loadMapDependencies()
    if ((this._bootGen ?? 0) !== bootGen) return

    this.el.innerHTML = ""
    this.el.classList.add("sr-dashboard-browser-module")
    await this.mountExternalRenderer(host, bootGen, libraries, mount, bootAbort)
  },

  async bootBuiltInRenderer(host, bootGen = this._bootGen ?? 0, bootAbort = null) {
    const entrypoint = String(host?.package?.renderer?.entrypoint || host?.package?.renderer?.artifact || "")
    const mount = builtInDashboardRenderers[entrypoint]

    if (host?.package?.source_type !== "first_party") {
      throw new Error("built-in dashboard renderers are only available to first-party packages")
    }

    if (typeof mount !== "function") {
      throw new Error(`unknown built-in dashboard renderer: ${entrypoint || "missing"}`)
    }

    const libraries = await loadMapDependencies()
    if ((this._bootGen ?? 0) !== bootGen) return

    this.el.innerHTML = ""
    this.el.classList.add("sr-dashboard-built-in")
    await this.mountExternalRenderer(host, bootGen, libraries, mount, bootAbort)
  },

  actionsApiFor(host, capabilityAllowed) {
    this._actionsApi = createDashboardActionsApi({
      capabilityAllowed,
      permitted: host?.permissions?.actions_invoke === true,
      getChannel: () => this._frameChannel,
    })
    return this._actionsApi.publicApi()
  },

  eventsApiFor(host, capabilityAllowed) {
    this._eventsApi?.clear()
    this._eventsApi = createDashboardEventsApi({
      capabilityAllowed,
      permitted: host?.permissions?.events_subscribe === true,
      getChannel: () => this._frameChannel,
    })
    return this._eventsApi.publicApi()
  },

  proxyApiFor(host, capabilityAllowed) {
    const slug = String(host?.instance?.route_slug || host?.instance?.slug || host?.route_slug || "").trim()
    const allowed = () => capabilityAllowed("api.proxy") && slug.length > 0

    const requireAllowed = () => {
      if (!capabilityAllowed("api.proxy")) {
        const error = new Error("dashboard capability is not approved: api.proxy")
        error.code = "capability_denied"
        throw error
      }
      if (!slug) {
        const error = new Error("dashboard instance route_slug is unavailable for api.proxy")
        error.code = "not_configured"
        throw error
      }
    }

    const buildUrl = (path, query) => {
      requireAllowed()
      const cleanPath = String(path || "").trim().replace(/^\/+/, "")
      if (!cleanPath) throw new Error("dashboard api.proxy path is required")
      const base = `/api/dashboards/${encodeURIComponent(slug)}/proxy/${cleanPath}`
      if (!query) return base
      if (typeof query === "string") {
        const trimmed = query.replace(/^\?/, "")
        return trimmed ? `${base}?${trimmed}` : base
      }
      const params = query instanceof URLSearchParams ? query : new URLSearchParams()
      if (!(query instanceof URLSearchParams) && typeof query === "object") {
        for (const [key, value] of Object.entries(query)) {
          if (value === undefined || value === null) continue
          if (Array.isArray(value)) {
            for (const item of value) params.append(key, String(item))
          } else {
            params.set(key, String(value))
          }
        }
      }
      const qs = params.toString()
      return qs ? `${base}?${qs}` : base
    }

    const proxyFetch = (path, init = {}) => {
      const {query, body, headers: rawHeaders, ...rest} = init || {}
      const url = buildUrl(path, query)
      const method = String(rest.method || "GET").toUpperCase()
      const headers = new globalThis.Headers(rawHeaders || {})

      let normalizedBody = body
      if (
        body &&
        typeof body === "object" &&
        !(typeof globalThis.FormData === "function" && body instanceof globalThis.FormData) &&
        !(body instanceof URLSearchParams) &&
        !(typeof globalThis.Blob === "function" && body instanceof globalThis.Blob) &&
        !(body instanceof ArrayBuffer) &&
        !ArrayBuffer.isView(body)
      ) {
        normalizedBody = JSON.stringify(body)
        if (!headers.has("content-type")) headers.set("content-type", "application/json")
      }

      if (
        method !== "GET" &&
        method !== "HEAD" &&
        !headers.has("x-csrf-token") &&
        typeof document !== "undefined" &&
        typeof document?.querySelector === "function"
      ) {
        const csrfToken = document.querySelector('meta[name="csrf-token"]')?.getAttribute("content")
        if (csrfToken) headers.set("x-csrf-token", csrfToken)
      }

      return globalThis.fetch(url, {
        credentials: "same-origin",
        ...rest,
        method,
        headers,
        ...(normalizedBody !== undefined ? {body: normalizedBody} : {}),
      })
    }

    const proxyJson = async (path, init = {}) => {
      const headers = new globalThis.Headers(init?.headers || {})
      if (!headers.has("accept")) headers.set("accept", "application/json")
      const response = await proxyFetch(path, {...init, headers})
      if (response.status === 204) return null
      const text = await response.text()
      let parsed = null
      if (text) {
        try {
          parsed = JSON.parse(text)
        } catch {
          parsed = text
        }
      }
      if (!response.ok) {
        const error = new Error(`dashboard proxy request failed with status ${response.status}`)
        error.status = response.status
        error.body = parsed
        throw error
      }
      return parsed
    }

    return {
      allowed,
      url: buildUrl,
      fetch: proxyFetch,
      json: proxyJson,
    }
  },

  browserModuleApi(host, options = {}) {
    const capabilities = new Set(Array.isArray(host?.package?.capabilities) ? host.package.capabilities : [])
    const capabilityAllowed = (capability) => capabilities.has(String(capability || ""))
    const initialFrames = Array.isArray(host?.package?.frames) ? host.package.frames : []
    const currentFrames = () => (Array.isArray(this._host?.package?.frames) ? this._host.package.frames : initialFrames)
    const resolveFrame = (idOrFrame) => {
      if (idOrFrame && typeof idOrFrame === "object") return idOrFrame
      return currentFrames().find((frame) => String(frame?.id) === String(idOrFrame))
    }
    const arrowBytes = (idOrFrame) => {
      const frame = resolveFrame(idOrFrame)
      if (!frame) return new Uint8Array()

      if (frame.encoding !== "arrow_ipc") {
        throw new Error(`dashboard frame ${frame.id || "unknown"} is ${frame.encoding || "unencoded"}, not arrow_ipc`)
      }

      if (frame.payload instanceof ArrayBuffer) return new Uint8Array(frame.payload)
      if (frame.payload instanceof Uint8Array) return frame.payload
      if (frame.payload_encoding === "base64" && typeof frame.payload === "string") return base64ToBytes(frame.payload)
      if (typeof frame.payload_base64 === "string") return base64ToBytes(frame.payload_base64)

      return new Uint8Array()
    }
    const pushSrqlQuery = (query, frameQueries = {}) => {
      const payload = {q: String(query || "")}

      if (frameQueries && typeof frameQueries === "object") {
        for (const [id, value] of Object.entries(frameQueries)) {
          const frameId = String(id || "").trim()
          const frameQuery = String(value || "").trim()
          if (frameId && frameQuery) payload[`frame_${frameId}`] = frameQuery
        }
      }

      const nextUrl = this.srqlUrlFor(payload)
      if (!this.currentSrqlUrlMatches(nextUrl)) {
        window.history.replaceState(window.history.state, "", nextUrl)
      }
      this.pushEvent("dashboard_srql_query", payload)
    }
    const pageFrame = (frameId, cursor) => {
      if (!capabilityAllowed("srql.execute")) {
        throw new Error("dashboard capability is not approved: srql.execute")
      }

      const id = String(frameId || "").trim()
      const token = String(cursor || "").trim()
      if (!id || !token) {
        throw new Error("dashboard frame page requires frame id and cursor")
      }

      if (!this._frameChannel || typeof this._frameChannel.push !== "function") {
        throw new Error("dashboard frame stream is not connected")
      }

      this._frameChannel.push("frames:page", {frame_id: id, cursor: token})
    }
    const srql = createSrqlApi({frames: currentFrames, pushQuery: pushSrqlQuery, pageFrame})
    const navigate = (target) => {
      if (!capabilityAllowed("navigation.open")) {
        throw new Error("dashboard capability is not approved: navigation.open")
      }

      const path = this.navigationPath(target)
      if (!path) return
      window.location.assign(path)
    }
    const preferencesApi = {
      all: () => ({...this.dashboardPreferences(host)}),
      get: (key, fallback = undefined) => {
        const preferences = this.dashboardPreferences(host)
        const normalized = String(key || "")
        return Object.prototype.hasOwnProperty.call(preferences, normalized) ? preferences[normalized] : fallback
      },
      set: (key, value) => {
        if (!capabilityAllowed("dashboard.preferences.write")) {
          throw new Error("dashboard capability is not approved: dashboard.preferences.write")
        }

        const normalized = String(key || "").trim()
        if (!normalized) throw new Error("dashboard preference key is required")

        const settings = this.dashboardSettings(host)
        const nextPreferences = {...this.dashboardPreferences(host), [normalized]: value}
        settings.preferences = nextPreferences
        this.pushEvent("dashboard_preference_update", {key: normalized, value})
        return {...nextPreferences}
      },
    }
    const savedQueriesApi = {
      list: () => {
        if (!capabilityAllowed("saved_queries.read")) {
          throw new Error("dashboard capability is not approved: saved_queries.read")
        }

        return this.dashboardSavedQueries(host).map((query) => ({...query}))
      },
      current: (frameId = "sites") => srql.query(frameId),
      apply: (query, frameQueries = {}) => srql.update(query, frameQueries),
    }
    const popupApi = {
      open: (content, options = {}) => {
        if (!capabilityAllowed("popup.open")) {
          throw new Error("dashboard capability is not approved: popup.open")
        }

        return this.openHostPopup(content, options)
      },
      close: () => this.closeHostPopup(),
    }
    const detailsApi = {
      open: (target) => {
        if (!capabilityAllowed("details.open")) {
          throw new Error("dashboard capability is not approved: details.open")
        }

        this.pushEvent("dashboard_detail_request", this.detailRequestPayload(target))
      },
    }

    return {
      version: "dashboard-browser-module-host-v1",
      ...(options.signal ? {signal: options.signal} : {}),
      capabilityAllowed,
      requireCapability: (capability) => {
        if (!capabilityAllowed(capability)) throw new Error(`dashboard capability is not approved: ${capability}`)
      },
      theme: () => (this.isDarkMode() ? "dark" : "light"),
      isDarkMode: () => this.isDarkMode(),
      frames: () => currentFrames(),
      frame: (id) => resolveFrame(id),
      srql,
      setSrqlQuery: srql.update,
      navigate,
      openDevice: (uid) => navigate({type: "device", uid}),
      openDashboard: (routeSlug) => navigate({type: "dashboard", route_slug: routeSlug}),
      preferences: preferencesApi,
      savedQueries: savedQueriesApi,
      popup: popupApi,
      details: detailsApi,
      camera: this.cameraApiFor(host, capabilityAllowed),
      actions: this.actionsApiFor(host, capabilityAllowed),
      events: this.eventsApiFor(host, capabilityAllowed),
      proxy: this.proxyApiFor(host, capabilityAllowed),
      refreshFrames: createFrameRefresh({capabilityAllowed, getChannel: () => this._frameChannel}),
      onFrameUpdate: (callback) => {
        if (typeof callback !== "function") return () => {}

        this._frameUpdateCallbacks.push(callback)
        return () => {
          this._frameUpdateCallbacks = this._frameUpdateCallbacks.filter((registered) => registered !== callback)
        }
      },
      arrow: {
        frameBytes: arrowBytes,
        table: async (idOrFrame) => {
          const {tableFromIPC} = await import("apache-arrow")
          return tableFromIPC(arrowBytes(idOrFrame))
        },
      },
      mapbox: () => (capabilityAllowed("map.basemap.read") ? host?.mapbox || {} : {}),
      libraries: options.libraries || this._dashboardLibraries || {loadDependencies: loadMapDependencies},
      onThemeChange: (callback) => {
        if (typeof callback !== "function") return () => {}

        const observer = new MutationObserver(() => callback(this.isDarkMode() ? "dark" : "light"))
        observer.observe(document.documentElement, {attributes: true, attributeFilter: ["data-theme", "class", "style"]})
        observer.observe(document.body, {attributes: true, attributeFilter: ["data-theme", "class", "style"]})

        return () => observer.disconnect()
      },
    }
  },

  dashboardSettings(host) {
    if (host?.instance && typeof host.instance === "object") {
      if (!host.instance.settings || typeof host.instance.settings !== "object") host.instance.settings = {}
      return host.instance.settings
    }

    if (host && typeof host === "object") {
      if (!host.settings || typeof host.settings !== "object") host.settings = {}
      return host.settings
    }

    return {}
  },

  dashboardPreferences(host) {
    const preferences = this.dashboardSettings(host).preferences
    return preferences && typeof preferences === "object" && !Array.isArray(preferences) ? preferences : {}
  },

  dashboardSavedQueries(host) {
    const savedQueries = this.dashboardSettings(host).saved_queries || this.dashboardSettings(host).savedQueries
    return Array.isArray(savedQueries) ? savedQueries : []
  },

  openHostPopup(content, options = {}) {
    this.closeHostPopup()

    const popup = document.createElement("div")
    popup.className = "sr-dashboard-host-popup absolute z-20 max-w-96 rounded-box border border-base-300 bg-base-100 p-3 text-base-content shadow-xl"
    popup.setAttribute("role", "dialog")
    popup.setAttribute("aria-label", String(options.title || "Dashboard popup"))

    if (typeof globalThis.HTMLElement !== "undefined" && content instanceof globalThis.HTMLElement) {
      popup.appendChild(content)
    } else if (typeof content === "object" && content !== null) {
      popup.innerHTML = this.hostPopupHtml(content, options)
    } else {
      popup.textContent = String(content || "")
    }

    popup.style.left = `${numberOr(options.x, 16)}px`
    popup.style.top = `${numberOr(options.y, 16)}px`
    this.el.appendChild(popup)
    this._hostPopup = popup
    return {
      close: () => this.closeHostPopup(),
    }
  },

  closeHostPopup() {
    try {
      this._hostPopup?.remove()
    } catch (_error) {}

    this._hostPopup = null
  },

  hostPopupHtml(content, options = {}) {
    const title = content.title || options.title
    const body = content.body || content.message || ""
    const rows = Array.isArray(content.fields) ? content.fields : []

    return `
      ${title ? `<div class="pb-2 text-sm font-semibold">${escapeHtml(title)}</div>` : ""}
      ${body ? `<div class="text-xs text-base-content/80">${escapeHtml(body)}</div>` : ""}
      ${rows
        .map((row) => {
          const label = row.label || row.field || ""
          const value = row.value ?? row.text ?? ""
          if (!label && !value) return ""
          return `<div class="flex justify-between gap-4 border-t border-base-300 py-1.5 text-xs"><span class="text-base-content/60">${escapeHtml(label)}</span><strong class="max-w-48 text-right font-medium">${escapeHtml(formatPopupValue(value))}</strong></div>`
        })
        .join("")}
    `
  },

  detailRequestPayload(target) {
    if (typeof target === "string") return {type: "id", id: target}
    if (target && typeof target === "object") return {...target}
    return {}
  },

  navigationPath(target) {
    if (typeof target === "string") {
      const path = target.trim()
      return path.startsWith("/") ? path : null
    }

    const type = String(target?.type || "").trim()

    if (type === "device") {
      const uid = String(target?.uid || target?.device_uid || "").trim()
      return uid ? `/devices/${encodeURIComponent(uid)}` : null
    }

    if (type === "dashboard") {
      const routeSlug = String(target?.route_slug || target?.routeSlug || "").trim()
      return routeSlug ? `/dashboards/${encodeURIComponent(routeSlug)}` : null
    }

    if (type === "path") {
      const path = String(target?.path || "").trim()
      return path.startsWith("/") ? path : null
    }

    return null
  },

  srqlUrlFor(payload) {
    const url = new URL(window.location.href)

    url.searchParams.delete("_probe")
    url.searchParams.delete("q")

    for (const key of Array.from(url.searchParams.keys())) {
      if (key.startsWith("frame_")) url.searchParams.delete(key)
    }

    if (payload.q) url.searchParams.set("q", payload.q)

    for (const [key, value] of Object.entries(payload)) {
      if (key.startsWith("frame_") && value) url.searchParams.set(key, value)
    }

    return url
  },

  currentSrqlUrlMatches(nextUrl) {
    const current = new URL(window.location.href)
    return current.pathname === nextUrl.pathname && current.search === nextUrl.search
  },

  connectFrameStream(host) {
    const topic = host?.data_provider?.stream_topic
    const token = host?.data_provider?.stream_token
    if (!topic || !token || this._frameChannel || this._destroyed) return

    const csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content") || ""

    this._frameSocket = new Socket("/socket", {params: {_csrf_token: csrfToken}})
    this._frameSocket.connect()
    this._frameChannel = this._frameSocket.channel(topic, {
      token,
      refresh_interval_ms: host?.data_provider?.refresh_interval_ms,
    })

    this._frameChannel.on("frames:replace", (payload) => this.replaceFramePayload(payload))
    this._frameChannel.on("frame:binary", (payload) => this.replaceBinaryFramePayload(payload))
    this._frameChannel.on("frames:error", (payload) => {
      console.warn("[DashboardWasmHost] dashboard frame stream error:", payload?.reason || payload)
    })
    this._frameChannel.on("actions:progress", (payload) => this._actionsApi?.handleProgress(payload))
    this._frameChannel.on("actions:confirmation", (payload) => this._actionsApi?.handleConfirmation(payload))
    this._frameChannel.on("events:batch", (payload) => this._eventsApi?.handleBatch(payload))
    this._frameChannel.on("events:error", (payload) => this._eventsApi?.handleError(payload))

    this._frameChannel.join()
      .receive("ok", () => this._eventsApi?.resubscribeAll())
      .receive("error", (reply) => {
        console.warn("[DashboardWasmHost] dashboard frame stream join failed:", reply?.reason || reply)
        this.disconnectFrameStream()
      })
  },

  disconnectFrameStream() {
    try {
      this._frameChannel?.leave()
    } catch (_error) {}

    try {
      this._frameSocket?.disconnect()
    } catch (_error) {}

    this._frameChannel = null
    this._frameSocket = null
  },

  replaceFramePayload(payload) {
    const frames = Array.isArray(payload?.frames) ? payload.frames : []
    if (frames.length === 0 || !this._host?.package) return

    const currentFrames = Array.isArray(this._host.package.frames) ? this._host.package.frames : []
    const pending = new Set(Array.isArray(payload?.pending_binary_frame_ids) ? payload.pending_binary_frame_ids.map(String) : [])

    // A partial refresh re-sends binaries only for the frames it re-queried.
    // Arrow frames whose bytes are not arriving again keep the previous
    // payload; without this the metadata-only entries would leave them blank.
    const retainedPayloads = new Map()
    for (const frame of currentFrames) {
      if (frame?.payload != null && !pending.has(String(frame?.id))) {
        retainedPayloads.set(String(frame.id), {payload: frame.payload, payload_encoding: frame.payload_encoding})
      }
    }
    const merged = frames.map((frame) => {
      const retained = retainedPayloads.get(String(frame?.id))
      if (frame?.payload_transport === "channel_binary" && frame?.payload == null && retained) {
        return {...frame, payload: retained.payload, payload_encoding: retained.payload_encoding}
      }
      return frame
    })

    currentFrames.splice(0, currentFrames.length, ...merged)
    this._host.package.frames = currentFrames
    this._pendingBinaryFrameIds = pending

    if (payload?.data_provider && this._host.data_provider) {
      this._host.data_provider.frames = payload.data_provider.frames || this._host.data_provider.frames
      this._host.data_provider.generated_at = payload.generated_at
    }

    if (this._pendingBinaryFrameIds.size > 0) return
    this.notifyFrameUpdate(payload)
  },

  replaceBinaryFramePayload(message) {
    if (!this._host?.package) return

    try {
      const {id, frame} = parseFrameBinaryMessage(message)
      const currentFrames = Array.isArray(this._host.package.frames) ? this._host.package.frames : []
      const index = currentFrames.findIndex((candidate) => String(candidate?.id) === String(id))

      if (index >= 0) {
        currentFrames.splice(index, 1, {...currentFrames[index], ...frame})
      } else {
        currentFrames.push(frame)
      }
      this._host.package.frames = currentFrames

      this._pendingBinaryFrameIds?.delete(String(id))
      if (!this._pendingBinaryFrameIds || this._pendingBinaryFrameIds.size === 0) {
        this.notifyFrameUpdate({frames: currentFrames})
      }
    } catch (error) {
      console.warn("[DashboardWasmHost] invalid dashboard frame binary payload:", error?.message || error)
    }
  },

  notifyFrameUpdate(payload) {
    const currentFrames = Array.isArray(this._host?.package?.frames) ? this._host.package.frames : []

    this.invokeWasmFrameUpdate()
    this.refreshDeckLayers()

    for (const callback of this._frameUpdateCallbacks || []) {
      try {
        callback({frames: currentFrames, payload})
      } catch (error) {
        console.warn("[DashboardWasmHost] frame update callback failed:", error?.message || error)
      }
    }
  },

  invokeWasmFrameUpdate() {
    const exports = this._wasmInstance?.exports || {}
    const update = exports.sr_dashboard_frames_updated || exports.sr_dashboard_update
    if (typeof update !== "function") return

    try {
      update()
    } catch (error) {
      console.warn("[DashboardWasmHost] dashboard WASM frame update failed:", error?.message || error)
    }
  },

  importsFor(host, wasmContext) {
    const encoder = new TextEncoder()
    const frames = Array.isArray(host?.package?.frames) ? host.package.frames : []
    const encodedFrame = (index) => {
      if (!Number.isInteger(index) || index < 0 || index >= frames.length) return new Uint8Array()
      return encoder.encode(JSON.stringify(frames[index]))
    }
    const framePayloadBytes = (index) => {
      if (!Number.isInteger(index) || index < 0 || index >= frames.length) return new Uint8Array()

      const frame = frames[index]
      if (frame?.encoding !== "arrow_ipc") return new Uint8Array()
      if (frame.payload instanceof ArrayBuffer) return new Uint8Array(frame.payload)
      if (frame.payload instanceof Uint8Array) return frame.payload
      if (frame.payload_encoding === "base64" && typeof frame.payload === "string") return base64ToBytes(frame.payload)
      if (typeof frame.payload_base64 === "string") return base64ToBytes(frame.payload_base64)

      return new Uint8Array()
    }
    const writeBytes = (ptr, len, bytes) => {
      const memory = wasmContext.memory || wasmContext.instance?.exports?.memory
      if (!memory) return 0

      const writable = Math.min(Number(len) || 0, bytes.byteLength)
      new Uint8Array(memory.buffer, ptr, writable).set(bytes.slice(0, writable))
      return writable
    }
    const readJson = (ptr, len) => {
      const memory = wasmContext.memory || wasmContext.instance?.exports?.memory
      if (!memory) throw new Error("renderer memory is unavailable")

      const bytes = new Uint8Array(memory.buffer, ptr, len)
      return JSON.parse(new TextDecoder().decode(bytes))
    }
    const emitRenderModel = (ptr, len) => {
      try {
        wasmContext.renderModel = readJson(ptr, len)
        if (this._host && this._renderModel) {
          this.updateRenderModel(wasmContext.renderModel, host)
        }
        return 1
      } catch (error) {
        console.warn("[DashboardWasmHost] invalid render model:", error?.message || error)
        return 0
      }
    }

    return {
      env: {
        sr_log: (_ptr, _len) => {},
        sr_capability_allowed: (_ptr, _len) => 0,
        sr_emit_render_model: emitRenderModel,
        sr_frame_count: () => frames.length,
        sr_frame_status: index => (frames[index]?.status === "ok" ? 1 : 0),
        sr_frame_row_count: index => frames[index]?.results?.length || 0,
        sr_frame_json_len: index => encodedFrame(index).byteLength,
        sr_frame_json_write: (index, ptr, len) => writeBytes(ptr, len, encodedFrame(index)),
        sr_frame_bytes_len: index => framePayloadBytes(index).byteLength,
        sr_frame_bytes_write: (index, ptr, len) => writeBytes(ptr, len, framePayloadBytes(index)),
        sr_frame_encoding: index => (frames[index]?.encoding === "arrow_ipc" ? 1 : 0),
        sr_theme: () => (this.isDarkMode() ? 1 : 0),
      },
      serviceradar: {
        log: (_level, _ptr, _len) => {},
        emit_render_model: emitRenderModel,
        frame_count: () => frames.length,
        frame_status: index => (frames[index]?.status === "ok" ? 1 : 0),
        frame_row_count: index => frames[index]?.results?.length || 0,
        frame_json_len: index => encodedFrame(index).byteLength,
        frame_json_write: (index, ptr, len) => writeBytes(ptr, len, encodedFrame(index)),
        frame_bytes_len: index => framePayloadBytes(index).byteLength,
        frame_bytes_write: (index, ptr, len) => writeBytes(ptr, len, framePayloadBytes(index)),
        frame_encoding: index => (frames[index]?.encoding === "arrow_ipc" ? 1 : 0),
        theme: () => (this.isDarkMode() ? 1 : 0),
        host_version: () => encoder.encode("dashboard-host-v1").byteLength,
      },
      wasi_snapshot_preview1: {
        fd_write: () => 0,
        proc_exit: code => {
          throw new Error(`renderer exited with code ${code}`)
        },
        random_get: (ptr, len) => {
          const memory = wasmContext.memory || wasmContext.instance?.exports?.memory
          if (!memory) return 1
          globalThis.crypto.getRandomValues(new Uint8Array(memory.buffer, ptr, len))
          return 0
        },
      },
    }
  },

  validateInterfaceVersion(host) {
    const declared = host?.package?.renderer?.interface_version || host?.host?.interface_version
    const kind = this.rendererKind(host)

    if (kind === "built_in" && declared !== DASHBOARD_BUILT_IN_INTERFACE) {
      throw new Error(`unsupported built-in dashboard renderer interface: ${declared || "missing"}`)
    }

    if (kind === "browser_module" && declared !== DASHBOARD_BROWSER_MODULE_INTERFACE) {
      throw new Error(`unsupported dashboard browser module interface: ${declared || "missing"}`)
    }

    if (kind !== "browser_module" && kind !== "built_in" && declared !== DASHBOARD_WASM_INTERFACE) {
      throw new Error(`unsupported dashboard WASM interface: ${declared || "missing"}`)
    }
  },

  rendererKind(host) {
    return String(host?.package?.renderer?.kind || "browser_wasm")
  },

  validateExports(instance, host) {
    const exports = instance?.exports || {}
    const declared = host?.package?.renderer?.exports

    if (Array.isArray(declared) && declared.length > 0) {
      const missing = declared.filter(name => typeof exports[name] === "undefined")
      if (missing.length > 0) throw new Error(`renderer missing exports: ${missing.join(", ")}`)
    }
  },

  invokeEntrypoint(instance, host) {
    const exports = instance?.exports || {}
    const configured = host?.package?.renderer?.entrypoint

    if (typeof exports.sr_dashboard_init_json === "function") {
      this.callJsonEntrypoint(instance, exports.sr_dashboard_init_json, host)
      return
    }

    if (typeof exports.sr_dashboard_render_json === "function") {
      this.callJsonEntrypoint(instance, exports.sr_dashboard_render_json, host)
      return
    }

    const candidates = [configured, "sr_dashboard_init", "render"].filter(Boolean)

    for (const name of candidates) {
      if (typeof exports[name] === "function") {
        exports[name]()
        return
      }
    }
  },

  callJsonEntrypoint(instance, entrypoint, host) {
    const exports = instance?.exports || {}
    const memory = exports.memory

    if (!memory || typeof exports.alloc_bytes !== "function") {
      throw new Error("renderer JSON ABI requires memory and alloc_bytes exports")
    }

    const payload = new TextEncoder().encode(JSON.stringify(this.rendererInitPayload(host)))
    const ptr = exports.alloc_bytes(payload.length)

    if (!ptr && payload.length > 0) {
      throw new Error(`renderer could not allocate init payload (${payload.length} bytes)`)
    }

    try {
      new Uint8Array(memory.buffer, ptr, payload.length).set(payload)
      entrypoint(ptr, payload.length)
    } finally {
      if (typeof exports.free_bytes === "function") {
        exports.free_bytes(ptr, payload.length)
      }
    }
  },

  rendererInitPayload(host) {
    const packagePayload = {...(host?.package || {})}
    delete packagePayload.frames

    return {
      ...host,
      package: packagePayload,
    }
  },

  renderModel(model, host, bootGen = this._bootGen || 0) {
    const kind = String(model?.kind || "deck_map")

    if (kind !== "deck_map") {
      this.renderState("error", `unsupported render model kind: ${kind}`)
      return
    }

    this._host = host
    this._renderModel = model
    this._webglUnavailable = false
    this.ensureMapContainers()
    this.createMap(bootGen)
  },

  updateRenderModel(model, host) {
    const kind = String(model?.kind || "deck_map")
    if (kind !== "deck_map") {
      console.warn("[DashboardWasmHost] unsupported render model update kind:", kind)
      return
    }

    this._host = host || this._host
    this._renderModel = model
    this.refreshDeckLayers()
    this.fitToLayerData()
  },

  ensureMapContainers() {
    if (this._mapContainer) return

    this.el.innerHTML = ""
    this.el.classList.add("sr-dashboard-wasm-map")

    this._mapContainer = document.createElement("div")
    this._mapContainer.className = "absolute inset-0"
    // Unlayered mapbox-gl.css sets `.mapboxgl-map { position: relative }`, which
    // overrides Tailwind v4 `@layer utilities` `.absolute` and collapses the container.
    this._mapContainer.style.position = "absolute"
    this._mapContainer.style.top = "0"
    this._mapContainer.style.right = "0"
    this._mapContainer.style.bottom = "0"
    this._mapContainer.style.left = "0"

    this.el.appendChild(this._mapContainer)
  },

  async createMap(bootGen = this._bootGen ?? 0) {
    const mapbox = this._host?.mapbox || {}
    const useMapbox = shouldUseMapbox(mapbox)
    const initialViewState = this.initialViewState()
    const libraries = await loadMapDependencies()
    if (this._destroyed || (this._bootGen ?? 0) !== bootGen) return

    this._mapboxgl = libraries.mapboxgl
    this._MapboxOverlay = libraries.MapboxOverlay
    this._Deck = libraries.Deck
    this._MapView = libraries.MapView
    this._WebMercatorViewport = libraries.WebMercatorViewport
    this._ArcLayer = libraries.ArcLayer
    this._BitmapLayer = libraries.BitmapLayer
    this._GeoJsonLayer = libraries.GeoJsonLayer
    this._LineLayer = libraries.LineLayer
    this._ScatterplotLayer = libraries.ScatterplotLayer
    this._TextLayer = libraries.TextLayer
    this._TileLayer = libraries.TileLayer

    if (!useMapbox) {
      this.createFallbackDeckMap(initialViewState)
      return
    }

    const style = this.currentStyle(true)
    this._mapboxgl.accessToken = mapbox.access_token

    try {
      this._map = new this._mapboxgl.Map({
        container: this._mapContainer,
        style,
        center: [initialViewState.longitude, initialViewState.latitude],
        zoom: initialViewState.zoom,
        bearing: initialViewState.bearing,
        pitch: initialViewState.pitch,
        attributionControl: false,
        interactive: this._renderModel?.interactive !== false,
      })
    } catch (error) {
      console.warn("[DashboardWasmHost] map initialization failed:", error?.message || error)
      this.handleRenderingUnavailable()
      return
    }

    this._map.addControl(new this._mapboxgl.NavigationControl({showCompass: true}), "top-right")
    this._map.once("webglcontextlost", () => this.handleRenderingUnavailable())
    this._map.getCanvas?.()?.addEventListener?.("webglcontextlost", () => this.handleRenderingUnavailable(), {once: true})

    this._map.on("load", () => {
      this.stampStyleUrl(this.currentStyleId(true))
      this.createDeckOverlay()
      this.fitToLayerData()
      this.resizeMap()
    })

    this._map.on("error", (event) => {
      const msg = event?.error?.message || event?.message || "Unknown map error"
      console.warn("[DashboardWasmHost] map error:", msg)

      if (msg.toLowerCase().includes("webgl") || msg.toLowerCase().includes("context lost")) {
        this.handleRenderingUnavailable()
      }
    })
  },

  createFallbackDeckMap(initialViewState) {
    if (!this._Deck || !this._MapView || !this._GeoJsonLayer) {
      this.handleRenderingUnavailable()
      return
    }

    const interactive = this._renderModel?.interactive !== false
    this._fallbackStyleId = this.currentStyleId(false)
    this.applyFallbackContainerTheme()
    this.updateFallbackAttribution()

    this.setViewState(this.computedFitViewState() || initialViewState, false)

    try {
      this._deck = new this._Deck({
        id: interactive ? "deckgl-overlay" : "deckgl-static",
        parent: this._mapContainer,
        width: "100%",
        height: "100%",
        views: new this._MapView({id: "main", repeat: true}),
        viewState: this._viewState,
        controller: interactive,
        layers: this.fallbackLayers(),
        getCursor: ({isDragging, isHovering}) =>
          isHovering ? "pointer" : isDragging ? "grabbing" : interactive ? "grab" : "default",
        onViewStateChange: ({viewState}) => {
          this.setViewState(viewState, true)
        },
        onInteractionStateChange: (state) => {
          if (!state?.isDragging && !state?.isZooming && !state?.isPanning) {
            this.refreshDeckLayers()
          }
        },
        onClick: (info) => this.handleLayerClick(info),
        onError: (error, layer) => {
          if (layer?.id?.startsWith("sr-fallback-tiles")) {
            if (error?.name !== "AbortError") {
              console.warn("[DashboardWasmHost] fallback tile error:", error?.message || error)
            }
            return true
          }
          console.warn("[DashboardWasmHost] deck error:", error?.message || error)
          this.handleRenderingUnavailable()
          return true
        },
      })
    } catch (error) {
      console.warn("[DashboardWasmHost] fallback deck initialization failed:", error?.message || error)
      this.handleRenderingUnavailable()
      return
    }

    const canvas = this._deck.getCanvas?.() || this._mapContainer?.querySelector?.("canvas")
    canvas?.addEventListener?.("webglcontextlost", () => this.handleRenderingUnavailable(), {once: true})

    if (typeof ResizeObserver === "function" && this._mapContainer) {
      this._deckResizeObserver = new ResizeObserver(() => this.resizeMap())
      this._deckResizeObserver.observe(this._mapContainer)
    }
  },

  applyFallbackContainerTheme() {
    if (!this._mapContainer) return
    const palette = fallbackPalette(this.isDarkMode())
    this._mapContainer.style.backgroundColor = palette.sea
  },

  updateFallbackAttribution() {
    if (!this._mapContainer) return
    const tileSource = this.fallbackTileSource()
    const attribution = tileSource?.attribution || ""

    if (!attribution) {
      try {
        this._attributionControl?.remove()
      } catch (_error) {}
      this._attributionControl = null
      return
    }

    if (!this._attributionControl) {
      const node = document.createElement("div")
      node.className =
        "sr-dashboard-map-attribution absolute right-3 bottom-3 z-10 rounded-sr-control border border-sr-line bg-sr-surface/95 px-2.5 py-1 text-[0.65rem] text-sr-ink shadow"
      node.setAttribute("role", "contentinfo")
      this._mapContainer.appendChild(node)
      this._attributionControl = node
    }

    this._attributionControl.textContent = attribution
  },

  fallbackTileSource(dark = this.isDarkMode()) {
    return resolveFallbackTileSource(this._host?.mapbox, dark)
  },

  fallbackBasemapLayers() {
    const dark = this.isDarkMode()
    const palette = fallbackPalette(dark)
    const layers = []

    if (this._GeoJsonLayer) {
      layers.push(
        new this._GeoJsonLayer({
          id: "sr-fallback-countries",
          data: WORLD_COUNTRIES,
          pickable: false,
          filled: true,
          stroked: true,
          wrapLongitude: true,
          lineWidthUnits: "pixels",
          getLineWidth: 1,
          lineWidthMinPixels: 0.75,
          getFillColor: hexToRgba(palette.land),
          getLineColor: hexToRgba(palette.border),
          parameters: FALLBACK_NO_DEPTH,
          updateTriggers: {
            getFillColor: [palette.land],
            getLineColor: [palette.border],
          },
        }),
      )
    }

    const tileSource = this.fallbackTileSource(dark)
    if (tileSource && this._TileLayer && this._BitmapLayer) {
      layers.push(
        new this._TileLayer({
          id: `sr-fallback-tiles-${tileSource.url}`,
          data: tileSource.url,
          minZoom: 0,
          maxZoom: 19,
          tileSize: 256,
          pickable: false,
          getTileData: ({index, signal}) => {
            const resolvedUrl = fallbackTileUrl(tileSource.url, index)
            if (!resolvedUrl) return null
            return loadTileImage(resolvedUrl, signal)
          },
          renderSubLayers: (subLayerProps) => {
            if (!subLayerProps.data) return null
            const bbox = subLayerProps.tile?.bbox
            const bounds =
              bbox && "west" in bbox
                ? [bbox.west, bbox.south, bbox.east, bbox.north]
                : [
                    subLayerProps.tile.boundingBox[0][0],
                    subLayerProps.tile.boundingBox[0][1],
                    subLayerProps.tile.boundingBox[1][0],
                    subLayerProps.tile.boundingBox[1][1],
                  ]
            return new this._BitmapLayer(subLayerProps, {
              data: undefined,
              image: subLayerProps.data,
              bounds,
              parameters: FALLBACK_NO_DEPTH,
            })
          },
          onTileError: (error) => {
            if (error?.name !== "AbortError") {
              console.warn("[DashboardWasmHost] fallback tile error:", error?.message || error)
            }
          },
        }),
      )
    }

    return layers
  },

  fallbackLayers() {
    return [...this.fallbackBasemapLayers(), ...this.deckLayers()]
  },

  createDeckOverlay() {
    try {
      this._overlay = new this._MapboxOverlay({
        interleaved: false,
        onError: (error) => {
          console.warn("[DashboardWasmHost] deck error:", error?.message || error)
          this.handleRenderingUnavailable()
          return true
        },
        onClick: (info) => this.handleLayerClick(info),
        onHover: (info) => {
          const canvas = this._map?.getCanvas?.()
          if (canvas) canvas.style.cursor = info?.object ? "pointer" : ""
        },
        layers: this.deckLayers(),
      })
      this._map.addControl(this._overlay)
      this._map.on("moveend", () => this.refreshDeckLayers())
      this._map.on("zoomend", () => this.refreshDeckLayers())
    } catch (error) {
      console.warn("[DashboardWasmHost] deck overlay initialization failed:", error?.message || error)
      this.handleRenderingUnavailable()
    }
  },

  refreshDeckLayers() {
    try {
      if (this._overlay) {
        this._overlay.setProps({layers: this.deckLayers()})
      } else if (this._deck) {
        this._deck.setProps({layers: this.fallbackLayers()})
      }
    } catch (error) {
      console.warn("[DashboardWasmHost] deck refresh failed:", error?.message || error)
    }
  },

  deckLayers() {
    const layerModels = Array.isArray(this._renderModel?.layers) ? this._renderModel.layers : []

    return layerModels
      .map((layer) => this.deckLayer(layer))
      .filter(Boolean)
  },

  deckLayer(layer) {
    const type = String(layer?.type || "").toLowerCase()
    if (!this.layerVisible(layer)) return null

    const data = this.layerData(layer)
    const id = String(layer?.id || `${type}-${Math.random().toString(16).slice(2)}`)

    if (type === "scatterplot") {
      return new this._ScatterplotLayer({
        id,
        data,
        pickable: layer.pickable !== false,
        opacity: numberOr(layer.opacity, 0.72),
        radiusUnits: "pixels",
        getPosition: positionAccessor(layer.position),
        getRadius: this.radiusAccessor(layer),
        getFillColor: this.colorAccessor(layer, "fill_color", [37, 99, 235, 210]),
        getLineColor: colorOr(layer.line_color, [255, 255, 255, 220]),
        lineWidthUnits: "pixels",
        getLineWidth: numberOr(layer.line_width, 1),
      })
    }

    if (type === "text") {
      return new this._TextLayer({
        id,
        data,
        pickable: layer.pickable === true,
        getPosition: positionAccessor(layer.position),
        getText: (row) => String(row.__cluster ? row.__cluster_label || row.__cluster_count || "" : getField(row, layer.text_field) ?? layer.text ?? ""),
        getSize: numberOr(layer.size, 12),
        getPixelOffset: Array.isArray(layer.pixel_offset) ? layer.pixel_offset : [0, -16],
        getColor: this.colorAccessor(layer, "color", [15, 23, 42, 255]),
        getTextAnchor: layer.text_anchor || "middle",
        getAlignmentBaseline: layer.alignment_baseline || "bottom",
        background: layer.background !== false,
        getBackgroundColor: colorOr(layer.background_color, [255, 255, 255, 235]),
        backgroundPadding: Array.isArray(layer.background_padding) ? layer.background_padding : [6, 3],
      })
    }

    if (type === "line") {
      return new this._LineLayer({
        id,
        data,
        pickable: layer.pickable === true,
        getSourcePosition: positionAccessor(layer.source_position),
        getTargetPosition: positionAccessor(layer.target_position),
        getColor: this.colorAccessor(layer, "color", [59, 130, 246, 190]),
        getWidth: numberOr(layer.width, 2),
      })
    }

    if (type === "arc") {
      return new this._ArcLayer({
        id,
        data,
        pickable: layer.pickable === true,
        getSourcePosition: positionAccessor(layer.source_position),
        getTargetPosition: positionAccessor(layer.target_position),
        getSourceColor: colorOr(layer.source_color, [34, 197, 94, 180]),
        getTargetColor: colorOr(layer.target_color, [59, 130, 246, 180]),
        getWidth: numberOr(layer.width, 2),
      })
    }

    console.warn("[DashboardWasmHost] unsupported deck layer type:", type)
    return null
  },

  layerData(layer) {
    const results = this.mappableLayerData(layer, this.rawLayerData(layer))
    return this.clusteredLayerData(layer, results)
  },

  rawLayerData(layer) {
    if (Array.isArray(layer?.data)) return layer.data.slice(0, MAX_INLINE_LAYER_ROWS)

    const frameId = layer?.data_frame || layer?.frame
    const frames = Array.isArray(this._host?.package?.frames) ? this._host.package.frames : []
    const frame = frames.find((item) => item?.id === frameId)
    const results = Array.isArray(frame?.results) ? frame.results : []
    return results.slice(0, MAX_INLINE_LAYER_ROWS)
  },

  mappableLayerData(layer, rows) {
    const type = String(layer?.type || "").toLowerCase()

    if (type === "scatterplot" || type === "text") {
      const getPosition = positionAccessor(layer.position)
      return rows.filter((row) => isFinitePosition(getPosition(row)))
    }

    if (type === "line" || type === "arc") {
      const getSourcePosition = positionAccessor(layer.source_position)
      const getTargetPosition = positionAccessor(layer.target_position)

      return rows.filter((row) => isFinitePosition(getSourcePosition(row)) && isFinitePosition(getTargetPosition(row)))
    }

    return rows
  },

  clusteredLayerData(layer, rows) {
    const cluster = layer?.cluster
    if (!cluster || cluster.enabled === false) return rows

    const zoom = currentLayerZoom(this._map, this._viewState || this.initialViewState())
    if (zoom >= numberOr(cluster.disable_at_zoom, 7)) return rows

    const getPosition = positionAccessor(layer.position)
    const radius = Math.max(8, numberOr(cluster.radius_pixels || cluster.max_radius_pixels, 50))
    const buckets = new Map()
    const bucketKey = (point) => `${Math.floor(point.x / radius)}:${Math.floor(point.y / radius)}`
    const aggregateFields = Array.isArray(cluster.aggregate_fields)
      ? cluster.aggregate_fields
      : ["ap_count", "up_count", "down_count", "wlc_count"]

    for (const row of rows) {
      const position = getPosition(row)
      if (!isFinitePosition(position)) continue

      const point = this.projectClusterPoint(position, zoom)
      const key = bucketKey(point)
      const bucket = buckets.get(key) || {
        rows: [],
        longitudeSum: 0,
        latitudeSum: 0,
        xSum: 0,
        ySum: 0,
        aggregates: {},
      }

      bucket.rows.push(row)
      bucket.longitudeSum += position[0]
      bucket.latitudeSum += position[1]
      bucket.xSum += point.x
      bucket.ySum += point.y

      for (const field of aggregateFields) {
        bucket.aggregates[field] = numberOr(bucket.aggregates[field], 0) + numberOr(getField(row, field), 0)
      }

      buckets.set(key, bucket)
    }

    return Array.from(buckets.values()).map((bucket) => {
      if (bucket.rows.length === 1) return bucket.rows[0]

      const count = bucket.rows.length
      const representative = bucket.rows[0] || {}
      const clustered = {
        ...representative,
        __cluster: true,
        __cluster_count: count,
        __cluster_label: String(count),
        __cluster_rows: bucket.rows,
        longitude: bucket.longitudeSum / count,
        latitude: bucket.latitudeSum / count,
      }

      for (const [field, value] of Object.entries(bucket.aggregates)) {
        clustered[`__cluster_${field}`] = value
        if (field in clustered) clustered[field] = value
      }

      return clustered
    })
  },

  projectClusterPoint(position, zoom) {
    if (this._map && typeof this._map.project === "function") {
      const point = this._map.project(position)
      return {x: numberOr(point.x, 0), y: numberOr(point.y, 0)}
    }

    return lngLatToWorld(position[0], position[1], zoom)
  },

  layerVisible(layer) {
    const zoom = currentLayerZoom(this._map, this._viewState || this.initialViewState())
    const minZoom = Number(layer?.min_zoom ?? layer?.minZoom)
    const maxZoom = Number(layer?.max_zoom ?? layer?.maxZoom)

    if (Number.isFinite(minZoom) && zoom < minZoom) return false
    if (Number.isFinite(maxZoom) && zoom > maxZoom) return false
    return true
  },

  radiusAccessor(layer) {
    const radius = numberOr(layer.radius, null)
    if (radius !== null) return radius

    const field = layer.radius_field
    const scale = numberOr(layer.radius_scale, 1)
    const min = numberOr(layer.radius_min, 5)
    const max = numberOr(layer.radius_max, 24)
    const sqrt = layer.radius_sqrt !== false

    return (row) => {
      if (row?.__cluster) {
        const cluster = layer?.cluster || {}
        const clusterField = cluster.radius_field || "__cluster_count"
        const clusterScale = numberOr(cluster.radius_scale, 4)
        const clusterMin = numberOr(cluster.radius_min, 18)
        const clusterMax = numberOr(cluster.radius_max, 46)
        const clusterValue = numberOr(getField(row, clusterField), row.__cluster_count || 1)
        return clamp(14 + Math.sqrt(Math.max(clusterValue, 1)) * clusterScale, clusterMin, clusterMax)
      }

      const value = numberOr(getField(row, field), 0)
      const scaled = (sqrt ? Math.sqrt(Math.max(value, 0)) : value) * scale
      return clamp(scaled, min, max)
    }
  },

  colorAccessor(layer, key, fallback) {
    const staticColor = colorOr(layer[key], null)
    if (staticColor) return staticColor

    const field = layer[`${key}_field`] || layer.color_field
    const colorMap = layer[`${key}_map`] || layer.color_map || {}
    const defaultColor = colorOr(layer[`default_${key}`] || layer.default_color, fallback)

    if (!field || typeof colorMap !== "object" || Array.isArray(colorMap)) return defaultColor

    return (row) => {
      const clusterColor = row?.__cluster && key === "fill_color" ? row.__cluster_fill_color || layer?.cluster?.fill_color : null
      if (clusterColor) return colorOr(clusterColor, defaultColor)
      return colorOr(colorMap[String(getField(row, field))], defaultColor)
    }
  },

  handleLayerClick(info) {
    const layerModel = this.layerModelFor(info?.layer?.id)
    const row = info?.object
    if (!row || !layerModel || (!this._map && !this._deck)) {
      if (!row && this._deck) {
        try {
          this._popup?.remove()
        } catch (_error) {}
        this._popup = null
      }
      return
    }

    if (row.__cluster) {
      const position = info.coordinate || positionAccessor(layerModel.position)(row)
      if (!isFinitePosition(position)) return

      const disableAtZoom = numberOr(layerModel?.cluster?.disable_at_zoom, 7)
      const nextZoom = Math.min(Math.max(currentLayerZoom(this._map, this._viewState) + 2, disableAtZoom), 14)
      if (this._map) {
        this._map.easeTo({center: position, zoom: nextZoom, duration: 350})
      } else {
        this.setViewState(
          {
            ...(this._viewState || this.initialViewState()),
            longitude: position[0],
            latitude: position[1],
            zoom: nextZoom,
          },
          true,
        )
        this.refreshDeckLayers()
      }
      return
    }

    if (layerModel?.popup !== false) {
      const position = info.coordinate || positionAccessor(layerModel.position)(row)
      if (!isFinitePosition(position)) return

      try {
        this._popup?.remove()
      } catch (_error) {}

      if (this._map) {
        this._popup = new this._mapboxgl.Popup({offset: 18, closeButton: true})
          .setLngLat(position)
          .setHTML(this.popupHtml(row, layerModel.popup || {}))
          .addTo(this._map)
      } else {
        this.showDeckFallbackPopup(info, row, layerModel.popup || {})
      }
    }
  },

  showDeckFallbackPopup(info, row, popupConfig) {
    if (!this.el) return

    const popup = document.createElement("div")
    popup.className =
      "sr-dashboard-deck-popup absolute z-20 max-w-80 rounded-box border border-base-300 bg-base-100 p-3 text-base-content shadow-xl"
    popup.setAttribute("role", "dialog")

    const closeButton = document.createElement("button")
    closeButton.type = "button"
    closeButton.className = "absolute top-2 right-2 text-xs text-base-content/60 hover:text-base-content"
    closeButton.setAttribute("aria-label", "Close popup")
    closeButton.textContent = "×"
    closeButton.addEventListener("click", () => {
      try {
        popup.remove()
      } catch (_error) {}
      if (this._popup === popup) this._popup = null
    })

    const content = document.createElement("div")
    content.innerHTML = this.popupHtml(row, popupConfig || {})
    popup.appendChild(closeButton)
    popup.appendChild(content)

    const hostRect = this.el.getBoundingClientRect?.() || {width: 800, height: 600}
    const x = numberOr(info?.x, 16)
    const y = numberOr(info?.y, 16)
    popup.style.left = `${clamp(x + 14, 12, Math.max(12, hostRect.width - 340))}px`
    popup.style.top = `${clamp(y - 24, 12, Math.max(12, hostRect.height - 220))}px`
    this.el.appendChild(popup)
    this._popup = popup
  },

  layerModelFor(id) {
    const layers = Array.isArray(this._renderModel?.layers) ? this._renderModel.layers : []
    return layers.find((layer) => String(layer?.id) === String(id))
  },

  popupHtml(row, popup) {
    const title = getField(row, popup.title_field) || popup.title || getField(row, "name") || getField(row, "id") || "Asset"
    const fields = Array.isArray(popup.fields) && popup.fields.length > 0 ? popup.fields : this.defaultPopupFields(row)
    const rows = fields
      .map((field) => {
        const label = field.label || field.field
        const value = getField(row, field.field)
        if (value === undefined || value === null || value === "") return ""
        return `<div class="flex justify-between gap-4 border-t border-base-300 py-1.5 text-xs"><span class="text-base-content/60">${escapeHtml(label)}</span><strong class="max-w-48 text-right font-medium">${escapeHtml(formatPopupValue(value))}</strong></div>`
      })
      .join("")

    return `<div class="min-w-56 max-w-80 rounded-box bg-base-100 text-base-content"><div class="pb-2 text-sm font-semibold">${escapeHtml(title)}</div>${rows}</div>`
  },

  defaultPopupFields(row) {
    return Object.keys(row || {})
      .filter((key) => !["latitude", "longitude", "lat", "lng"].includes(key))
      .slice(0, 8)
      .map((key) => ({label: key, field: key}))
  },

  initialViewState() {
    const view = this._renderModel?.view_state || {}

    return {
      longitude: numberOr(view.longitude, -98),
      latitude: numberOr(view.latitude, 39),
      zoom: numberOr(view.zoom, 2.8),
      bearing: numberOr(view.bearing, 0),
      pitch: numberOr(view.pitch, 0),
    }
  },

  setViewState(viewState, syncMap) {
    this._viewState = {
      longitude: numberOr(viewState.longitude, -98),
      latitude: numberOr(viewState.latitude, 39),
      zoom: clamp(numberOr(viewState.zoom, 2.8), 0, 20),
      bearing: numberOr(viewState.bearing, 0),
      pitch: clamp(numberOr(viewState.pitch, 0), 0, 60),
    }

    if (syncMap && this._map) {
      this._map.jumpTo({
        center: [this._viewState.longitude, this._viewState.latitude],
        zoom: this._viewState.zoom,
        bearing: this._viewState.bearing,
        pitch: this._viewState.pitch,
      })
    } else if (syncMap && this._deck) {
      this._deck.setProps({viewState: this._viewState})
    }
  },

  layerPositions() {
    const positions = []

    for (const layer of this._renderModel?.layers || []) {
      const getPosition = positionAccessor(layer.position)

      for (const row of this.layerData(layer)) {
        const position = getPosition(row)
        if (isFinitePosition(position)) positions.push(position)
      }
    }

    return positions
  },

  computedFitViewState() {
    if (this._renderModel?.fit_bounds === false) return null
    const positions = this.layerPositions()
    if (positions.length === 0) return null

    const maxZoom = numberOr(this._renderModel?.max_fit_zoom, 8)
    if (positions.length === 1) {
      const [longitude, latitude] = positions[0]
      return {longitude, latitude, zoom: Math.min(6, maxZoom), bearing: 0, pitch: 0}
    }

    const bounds = positions.reduce(
      (acc, [lng, lat]) => ({
        minLng: Math.min(acc.minLng, lng),
        maxLng: Math.max(acc.maxLng, lng),
        minLat: Math.min(acc.minLat, lat),
        maxLat: Math.max(acc.maxLat, lat),
      }),
      {minLng: Infinity, maxLng: -Infinity, minLat: Infinity, maxLat: -Infinity},
    )

    if (Math.abs(bounds.maxLng - bounds.minLng) < 1e-6 && Math.abs(bounds.maxLat - bounds.minLat) < 1e-6) {
      return {longitude: bounds.minLng, latitude: bounds.minLat, zoom: Math.min(6, maxZoom), bearing: 0, pitch: 0}
    }

    const width = Math.max(this._mapContainer?.clientWidth || this.el?.clientWidth || 1000, 1)
    const height = Math.max(this._mapContainer?.clientHeight || this.el?.clientHeight || 620, 1)
    const padding = Math.min(72, Math.floor(Math.min(width, height) / 4))

    if (typeof this._WebMercatorViewport === "function") {
      try {
        const viewport = new this._WebMercatorViewport({width, height})
        const fitted = viewport.fitBounds(
          [
            [bounds.minLng, bounds.minLat],
            [bounds.maxLng, bounds.maxLat],
          ],
          {padding},
        )
        return {
          longitude: fitted.longitude,
          latitude: fitted.latitude,
          zoom: clamp(fitted.zoom, 0.5, maxZoom),
          bearing: 0,
          pitch: 0,
        }
      } catch (_error) {}
    }

    const worldBounds = [
      lngLatToWorld(bounds.minLng, bounds.maxLat, 0),
      lngLatToWorld(bounds.maxLng, bounds.minLat, 0),
    ]
    const spanX = Math.max(Math.abs(worldBounds[1].x - worldBounds[0].x), 1)
    const spanY = Math.max(Math.abs(worldBounds[1].y - worldBounds[0].y), 1)
    const fitZoom = Math.log2(Math.min((width - padding * 2) / spanX, (height - padding * 2) / spanY))
    return {
      longitude: (bounds.minLng + bounds.maxLng) / 2,
      latitude: (bounds.minLat + bounds.maxLat) / 2,
      zoom: clamp(fitZoom, 0.5, maxZoom),
      bearing: 0,
      pitch: 0,
    }
  },

  fitToLayerData() {
    if (this._renderModel?.fit_bounds === false || (!this._map && !this._deck)) return

    if (this._deck) {
      const fitted = this.computedFitViewState()
      if (fitted) {
        this.setViewState(fitted, true)
        this.refreshDeckLayers()
      }
      return
    }

    const positions = this.layerPositions()
    if (positions.length === 0) return

    if (positions.length === 1) {
      const [longitude, latitude] = positions[0]
      this.setViewState({longitude, latitude, zoom: 6, bearing: 0, pitch: 0}, true)
      return
    }

    const bounds = positions.reduce((acc, coord) => acc.extend(coord), new this._mapboxgl.LngLatBounds(positions[0], positions[0]))
    this._map.fitBounds(bounds, {padding: 72, duration: 0, maxZoom: numberOr(this._renderModel?.max_fit_zoom, 8)})
    this.setViewState(
      {
        longitude: this._map.getCenter().lng,
        latitude: this._map.getCenter().lat,
        zoom: this._map.getZoom(),
        bearing: this._map.getBearing(),
        pitch: this._map.getPitch(),
      },
      false,
    )
  },

  currentStyle(useMapbox = null) {
    const mapbox = this._host?.mapbox || {}
    const enabled = useMapbox === null ? shouldUseMapbox(mapbox) : useMapbox
    if (!enabled) return null
    return this.isDarkMode() ? mapbox.style_dark || DEFAULT_DARK_STYLE : mapbox.style_light || DEFAULT_LIGHT_STYLE
  },

  currentStyleId(useMapbox = null) {
    const mapbox = this._host?.mapbox || {}
    const enabled = useMapbox === null ? shouldUseMapbox(mapbox) : useMapbox
    if (!enabled) return fallbackStyleId(this.isDarkMode(), mapbox)
    return this.isDarkMode() ? mapbox.style_dark || DEFAULT_DARK_STYLE : mapbox.style_light || DEFAULT_LIGHT_STYLE
  },

  isDarkMode() {
    try {
      const colorScheme = window.getComputedStyle(document.documentElement).colorScheme
      if (typeof colorScheme === "string") {
        if (colorScheme.includes("dark")) return true
        if (colorScheme.includes("light")) return false
      }
    } catch (_error) {}

    const theme =
      document.documentElement.getAttribute("data-theme") || document.body?.getAttribute?.("data-theme") || ""
    const normalizedTheme = String(theme || "").toLowerCase().trim()

    if (normalizedTheme === "dark") return true
    if (normalizedTheme === "light") return false

    try {
      const background =
        (document.body && window.getComputedStyle(document.body).backgroundColor) ||
        window.getComputedStyle(document.documentElement).backgroundColor ||
        ""
      const match = String(background).match(/rgba?\((\d+),\s*(\d+),\s*(\d+)/i)

      if (match) {
        const red = Number(match[1]) / 255
        const green = Number(match[2]) / 255
        const blue = Number(match[3]) / 255
        const luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        return luminance < 0.45
      }
    } catch (_error) {}

    return Boolean(window.matchMedia?.("(prefers-color-scheme: dark)")?.matches)
  },

  applyThemeStyle() {
    if (this._deck) {
      const desiredId = this.currentStyleId(false)
      if (this._fallbackStyleId === desiredId) return
      this._fallbackStyleId = desiredId
      this.applyFallbackContainerTheme()
      this.updateFallbackAttribution()
      this.refreshDeckLayers()
      return
    }

    if (!this._map) return

    const desiredId = this.currentStyleId(true)
    if (this.styleUrlFromMeta() === desiredId) return

    this._map.setStyle(this.currentStyle(true), {diff: true})
    this._map.once("style.load", () => {
      this.stampStyleUrl(desiredId)
      this._overlay?.setProps({layers: this.deckLayers()})
    })
  },

  styleUrlFromMeta() {
    try {
      return this._map?.getStyle?.()?.metadata?.sr_style_url
    } catch (_error) {
      return null
    }
  },

  stampStyleUrl(url) {
    try {
      const style = this._map.getStyle()
      style.metadata = {...(style.metadata || {}), sr_style_url: url}
    } catch (_error) {}
  },

  resizeMap() {
    try {
      this._map?.resize()
    } catch (_error) {}

    try {
      if (this._overlay) {
        this._overlay.setProps({layers: this.deckLayers()})
      } else if (this._deck) {
        this._deck.setProps({layers: this.fallbackLayers()})
      }
    } catch (_error) {}
  },

  teardownMap() {
    try {
      this._popup?.remove()
    } catch (_error) {}

    try {
      this._attributionControl?.remove()
    } catch (_error) {}

    try {
      this._deckResizeObserver?.disconnect()
    } catch (_error) {}

    try {
      if (this._overlay && this._map) {
        this._map.removeControl(this._overlay)
      } else {
        this._overlay?.finalize?.()
      }
    } catch (_error) {}

    try {
      this._deck?.finalize?.()
    } catch (_error) {}

    try {
      this._map?.remove()
    } catch (_error) {}

    this._popup = null
    this._attributionControl = null
    this._deckResizeObserver = null
    this._overlay = null
    this._deck = null
    this._fallbackStyleId = null
    this._map = null
    this._mapContainer = null
    this._moduleDestroy = null
  },

  handleRenderingUnavailable() {
    if (this._webglUnavailable) return

    this._webglUnavailable = true
    this.teardownMap()

    if (this.renderSvgFallback()) return

    this.renderState("error", "Map rendering requires WebGL.")
  },

  renderSvgFallback() {
    const layers = Array.isArray(this._renderModel?.layers) ? this._renderModel.layers : []
    const scatterLayers = layers.filter((layer) => String(layer?.type || "").toLowerCase() === "scatterplot")
    const textLayers = layers.filter((layer) => String(layer?.type || "").toLowerCase() === "text")
    const points = []

    for (const layer of scatterLayers) {
      const getPosition = positionAccessor(layer.position)
      const getRadius = this.radiusAccessor(layer)
      const getFillColor = this.colorAccessor(layer, "fill_color", [37, 99, 235, 210])
      const getLineColor = this.colorAccessor(layer, "line_color", [255, 255, 255, 230])

      for (const row of this.layerData(layer)) {
        const position = getPosition(row)
        if (!isFinitePosition(position)) continue

        points.push({
          layer,
          row,
          longitude: position[0],
          latitude: position[1],
          radius: clamp(numberOr(callAccessor(getRadius, row), 8), 4, 28),
          fill: cssColor(callAccessor(getFillColor, row)),
          stroke: cssColor(callAccessor(getLineColor, row)),
        })
      }
    }

    if (points.length === 0) return false

    const width = 1000
    const height = 620
    const padding = 56
    const lngLatBounds = points.reduce(
      (acc, point) => ({
        minLng: Math.min(acc.minLng, point.longitude),
        maxLng: Math.max(acc.maxLng, point.longitude),
        minLat: Math.min(acc.minLat, point.latitude),
        maxLat: Math.max(acc.maxLat, point.latitude),
      }),
      {minLng: Infinity, maxLng: -Infinity, minLat: Infinity, maxLat: -Infinity},
    )
    const worldBoundsAtZero = [
      lngLatToWorld(lngLatBounds.minLng, lngLatBounds.maxLat, 0),
      lngLatToWorld(lngLatBounds.maxLng, lngLatBounds.minLat, 0),
    ]
    const worldSpanX = Math.max(Math.abs(worldBoundsAtZero[1].x - worldBoundsAtZero[0].x), 1)
    const worldSpanY = Math.max(Math.abs(worldBoundsAtZero[1].y - worldBoundsAtZero[0].y), 1)
    const fitZoom = Math.floor(Math.log2(Math.min((width - padding * 2) / worldSpanX, (height - padding * 2) / worldSpanY)))
    const zoom = clamp(numberOr(this._renderModel?.fallback_zoom, fitZoom), 1, 6)
    const center = lngLatToWorld((lngLatBounds.minLng + lngLatBounds.maxLng) / 2, (lngLatBounds.minLat + lngLatBounds.maxLat) / 2, zoom)
    const topLeft = {x: center.x - width / 2, y: center.y - height / 2}
    const project = (longitude, latitude) => {
      const point = lngLatToWorld(longitude, latitude, zoom)
      return [point.x - topLeft.x, point.y - topLeft.y]
    }
    const labelFor = (row) => {
      if (row.__cluster) return String(row.__cluster_label || row.__cluster_count || "")

      for (const layer of textLayers) {
        if (!this.layerVisible(layer)) continue
        const text = getField(row, layer.text_field) ?? layer.text
        if (text !== undefined && text !== null && text !== "") return String(text)
      }

      return String(getField(row, "site_code") || getField(row, "label") || "")
    }
    const dark = this.isDarkMode()
    const palette = dark ? FALLBACK_MAP_PALETTE.dark : FALLBACK_MAP_PALETTE.light
    const tileSource = resolveFallbackTileSource(this._host?.mapbox, dark)
    const outlines = worldCountriesSvgPaths(project, topLeft, width, zoom)
      .map(
        (d) =>
          `<path d="${d}" fill="${palette.land}" stroke="${palette.border}" stroke-width="0.75" stroke-linejoin="round" />`,
      )
      .join("")
    const tiles = this.svgTileImages(topLeft, width, height, zoom)
    const badgeText = tileSource ? tileSource.attribution || "Custom tiles" : "Country outlines"
    const rows = points
      .map((point, index) => {
        const [x, y] = project(point.longitude, point.latitude)
        const label = labelFor(point.row)
        const clusterClass = point.row.__cluster ? "font-bold" : "font-semibold"
        const clusterLabelY = point.row.__cluster ? y + 4 : y - point.radius - 7

        return `
          <g class="sr-dashboard-svg-point cursor-pointer" data-point-index="${index}" tabindex="0" role="button" aria-label="${escapeHtml(label || "Map asset")}">
            <circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="${point.radius.toFixed(1)}" fill="${point.fill}" stroke="${point.stroke}" stroke-width="2" />
            ${
              label
                ? `<text x="${x.toFixed(1)}" y="${clusterLabelY.toFixed(1)}" text-anchor="middle" class="fill-base-content text-[11px] ${clusterClass}">${escapeHtml(label)}</text>`
                : ""
            }
          </g>
        `
      })
      .join("")

    this._svgFallbackPoints = points
    this.el.innerHTML = `
      <div class="relative h-full min-h-[calc(100vh-10rem)] overflow-hidden bg-base-200">
        <svg class="absolute inset-0 h-full w-full" viewBox="0 0 ${width} ${height}" role="img" aria-label="Network asset map">
          <defs>
            <clipPath id="sr-dashboard-svg-clip">
              <rect width="${width}" height="${height}" />
            </clipPath>
          </defs>
          <rect width="${width}" height="${height}" fill="${palette.sea}" />
          <g class="sr-dashboard-svg-outlines" clip-path="url(#sr-dashboard-svg-clip)">
            ${outlines}
          </g>
          <g class="sr-dashboard-svg-tiles" clip-path="url(#sr-dashboard-svg-clip)">
            ${tiles}
          </g>
          ${rows}
        </svg>
        <div class="absolute right-4 bottom-4 rounded-box border border-base-300 bg-base-100/90 px-3 py-2 text-[0.65rem] text-base-content/70 shadow">
          ${escapeHtml(badgeText)}
        </div>
      </div>
    `
    this.el.querySelectorAll(".sr-dashboard-svg-point").forEach((node) => {
      node.addEventListener("click", (event) => this.showSvgFallbackPopup(event, Number(node.dataset.pointIndex)))
      node.addEventListener("keydown", (event) => {
        if (event.key === "Enter" || event.key === " ") {
          event.preventDefault()
          this.showSvgFallbackPopup(event, Number(node.dataset.pointIndex))
        }
      })
    })

    return true
  },

  svgTileImages(topLeft, width, height, zoom) {
    const tileSource = resolveFallbackTileSource(this._host?.mapbox, this.isDarkMode())
    if (!tileSource) return ""

    const z = Math.round(zoom)
    const tileCount = 2 ** z
    const minTileX = Math.floor(topLeft.x / 256)
    const maxTileX = Math.floor((topLeft.x + width) / 256)
    const minTileY = clamp(Math.floor(topLeft.y / 256), 0, tileCount - 1)
    const maxTileY = clamp(Math.floor((topLeft.y + height) / 256), 0, tileCount - 1)
    const tileUrl = (x, y) => {
      const wrappedX = ((x % tileCount) + tileCount) % tileCount
      return tileSource.url
        .replaceAll("{z}", String(z))
        .replaceAll("{x}", String(wrappedX))
        .replaceAll("{y}", String(y))
    }
    const images = []

    for (let y = minTileY; y <= maxTileY; y += 1) {
      for (let x = minTileX; x <= maxTileX; x += 1) {
        const imageX = x * 256 - topLeft.x
        const imageY = y * 256 - topLeft.y
        images.push(
          `<image href="${escapeHtml(tileUrl(x, y))}" x="${imageX.toFixed(1)}" y="${imageY.toFixed(1)}" width="256" height="256" preserveAspectRatio="none" />`,
        )
      }
    }

    return images.join("")
  },

  showSvgFallbackPopup(event, index) {
    const point = this._svgFallbackPoints?.[index]
    if (!point) return

    try {
      this._popup?.remove()
    } catch (_error) {}

    const popup = document.createElement("div")
    popup.className = "absolute z-10 max-w-80 rounded-box border border-base-300 bg-base-100 p-3 text-base-content shadow-xl"
    popup.innerHTML = this.popupHtml(point.row, point.layer.popup || {})

    const hostRect = this.el.getBoundingClientRect()
    const targetRect = event.currentTarget.getBoundingClientRect()
    popup.style.left = `${clamp(targetRect.left - hostRect.left + targetRect.width / 2 + 14, 12, hostRect.width - 340)}px`
    popup.style.top = `${clamp(targetRect.top - hostRect.top - 24, 12, hostRect.height - 220)}px`
    this.el.appendChild(popup)
    this._popup = popup
  },

  renderState(kind, message) {
    const alertClass = kind === "error" ? "alert-error" : kind === "ready" ? "alert-success" : "alert-info"
    const title = kind === "error" ? "Dashboard renderer failed" : kind === "ready" ? "Dashboard renderer ready" : "Dashboard renderer"

    this.el.innerHTML = `
      <div class="flex min-h-[calc(100vh-10rem)] items-center justify-center p-6">
        <div class="alert ${alertClass} max-w-xl">
          <div>
            <div class="font-semibold">${escapeHtml(title)}</div>
            <div class="text-sm opacity-80">${escapeHtml(message)}</div>
          </div>
        </div>
      </div>
    `
  },
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#039;")
}

function formatPopupValue(value) {
  if (Array.isArray(value)) return value.filter((item) => item !== null && item !== undefined && item !== "").join(", ")

  if (value && typeof value === "object") {
    return Object.entries(value)
      .filter(([, item]) => item !== null && item !== undefined && item !== "")
      .map(([key, item]) => `${key}: ${item}`)
      .join(", ")
  }

  if (typeof value === "number") return Number.isInteger(value) ? value.toLocaleString() : value.toLocaleString(undefined, {maximumFractionDigits: 3})
  return value
}

export default DashboardWasmHost
