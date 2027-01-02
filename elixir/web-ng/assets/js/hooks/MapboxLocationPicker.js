import mapboxgl from "mapbox-gl"
import countries110m from "world-atlas/countries-110m.json"
import {feature} from "topojson-client"

import {MAPBOX_WHEEL_SURFACE, installWheelZoomGate} from "../utils/wheel_zoom_gate"

const WORLD_COUNTRIES = feature(countries110m, countries110m.objects.countries)
const FALLBACK_MAP_PALETTE = {
  light: {sea: "#eff4f1", land: "#fcfdfd", border: "#74877e"},
  dark: {sea: "#17252a", land: "#10191d", border: "#6d8077"},
}

function drawCountryRing(ctx, ring, width, height) {
  if (!Array.isArray(ring) || ring.length < 2) return
  let prevLon = null
  for (let i = 0; i < ring.length; i += 1) {
    const [lon, lat] = ring[i]
    const x = ((lon + 180) / 360) * width
    const y = ((90 - lat) / 180) * height
    if (i === 0 || (prevLon !== null && Math.abs(lon - prevLon) > 180)) {
      ctx.moveTo(x, y)
    } else {
      ctx.lineTo(x, y)
    }
    prevLon = lon
  }
}

function drawWorldCountries(ctx, width, height, palette) {
  ctx.fillStyle = palette.land
  ctx.strokeStyle = palette.border
  ctx.lineWidth = 0.75

  for (const country of WORLD_COUNTRIES.features || []) {
    const geometry = country?.geometry
    if (!geometry) continue
    const polygons =
      geometry.type === "Polygon"
        ? [geometry.coordinates]
        : geometry.type === "MultiPolygon"
          ? geometry.coordinates
          : []

    for (const rings of polygons) {
      ctx.beginPath()
      for (const ring of rings) {
        drawCountryRing(ctx, ring, width, height)
      }
      ctx.fill()
      ctx.stroke()
    }
  }
}

function parseCoord(value) {
  if (value == null || String(value).trim() === "") return null
  const n = Number.parseFloat(value)
  return Number.isFinite(n) ? n : null
}

function isValidCoords(lat, lng) {
  if (lat == null || lng == null) return false
  if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return false
  if (lat === 0 && lng === 0) return false
  return true
}

function normalizeMapboxLngLat(lngLat) {
  if (!lngLat) return null
  const wrapped = typeof lngLat.wrap === "function" ? lngLat.wrap() : lngLat
  const lat = Number(wrapped.lat)
  let lng = Number(wrapped.lng)
  if (!Number.isFinite(lat) || !Number.isFinite(lng)) return null
  if (lng < -180 || lng > 180) {
    lng = ((((lng + 180) % 360) + 360) % 360) - 180
  }
  return {lat, lng}
}

function isDarkTheme() {
  const htmlTheme = document.documentElement.getAttribute("data-theme") || ""
  if (htmlTheme.includes("dark")) return true
  if (document.documentElement.classList.contains("dark")) return true
  return window.matchMedia?.("(prefers-color-scheme: dark)")?.matches || false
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
  } catch (_e) {
    return false
  }
}

function buildRasterFallbackStyle(tileUrl, attribution) {
  return {
    version: 8,
    sources: {
      "sr-fallback-tiles": {
        type: "raster",
        tiles: [tileUrl],
        tileSize: 256,
        attribution: attribution || "",
      },
    },
    layers: [
      {
        id: "sr-fallback-tiles-layer",
        type: "raster",
        source: "sr-fallback-tiles",
      },
    ],
  }
}

export default {
  mounted() {
    this._removeWheelZoomGate = installWheelZoomGate(this.el, MAPBOX_WHEEL_SURFACE)
    this._boundInputSync = () => this._syncFromLinkedInputs()
    this._attachLinkedInputs()
    this._observeResize()
    this._init()
    this.handleEvent?.("set_location_picker_point", ({latitude, longitude, zoom}) => {
      this._setPickerPoint(latitude, longitude, zoom)
    })
  },

  updated() {
    this._attachLinkedInputs()
    if (this._map) {
      this._syncMarkerFromDataset(true)
      try {
        this._map.resize()
      } catch (_e) {}
      return
    }

    if (this._fallbackCanvas) {
      this._syncFallbackFromDataset()
      return
    }

    this._init()
  },

  destroyed() {
    this._disconnectResizeObserver()
    this._detachLinkedInputs()
    this._removeWheelZoomGate()
    this._destroyMap()
    this._destroyFallback()
  },

  _observeResize() {
    if (typeof ResizeObserver === "undefined") return
    this._resizeObserver = new ResizeObserver(() => {
      if (this._map) {
        try {
          this._map.resize()
        } catch (_e) {}
      } else if (this._fallbackCanvas) {
        this._renderFallback()
      }
    })
    this._resizeObserver.observe(this.el)
  },

  _disconnectResizeObserver() {
    try {
      this._resizeObserver?.disconnect()
    } catch (_e) {}
    this._resizeObserver = null
  },

  _scheduleResize() {
    const raf =
      typeof requestAnimationFrame === "function"
        ? requestAnimationFrame
        : typeof window !== "undefined" && typeof window.requestAnimationFrame === "function"
          ? (cb) => window.requestAnimationFrame(cb)
          : null
    if (!raf) return
    raf(() => {
      try {
        this._map?.resize()
      } catch (_e) {}
    })
  },

  _setPickerPoint(latitude, longitude, zoom) {
    const lat = parseCoord(latitude)
    const lng = parseCoord(longitude)
    if (!isValidCoords(lat, lng)) return

    this._writeLinkedInputs(lat, lng)

    if (this._map) {
      this._setMarker(lng, lat)
      this._map.easeTo({center: [lng, lat], zoom: zoom || 13, duration: 350})
    } else if (this._fallbackCanvas) {
      this._fallbackPoint = {lat, lng}
      this._renderFallback()
    }
  },

  _pickEventName() {
    return this.el.dataset.pickEvent || "map_pick"
  },

  _attachLinkedInputs() {
    const latId = this.el.dataset.latInput || ""
    const lngId = this.el.dataset.lngInput || ""
    if (this._latInputId === latId && this._lngInputId === lngId) return

    this._detachLinkedInputs()
    this._latInputId = latId
    this._lngInputId = lngId
    this._latInputEl = latId ? document.getElementById(latId) : null
    this._lngInputEl = lngId ? document.getElementById(lngId) : null

    this._latInputEl?.addEventListener("input", this._boundInputSync)
    this._lngInputEl?.addEventListener("input", this._boundInputSync)
  },

  _detachLinkedInputs() {
    this._latInputEl?.removeEventListener("input", this._boundInputSync)
    this._lngInputEl?.removeEventListener("input", this._boundInputSync)
    this._latInputEl = null
    this._lngInputEl = null
    this._latInputId = ""
    this._lngInputId = ""
  },

  _syncFromLinkedInputs() {
    if (!this._latInputEl || !this._lngInputEl) return
    const lat = parseCoord(this._latInputEl.value)
    const lng = parseCoord(this._lngInputEl.value)
    if (!isValidCoords(lat, lng)) {
      if (lat == null && lng == null) {
        this._clearMarker()
      }
      return
    }

    if (this._map) {
      this._setMarker(lng, lat)
      this._map.easeTo({center: [lng, lat], duration: 250})
    } else if (this._fallbackCanvas) {
      this._fallbackPoint = {lat, lng}
      this._renderFallback()
    }
  },

  _writeLinkedInputs(lat, lng) {
    if (this._latInputEl) this._latInputEl.value = lat.toFixed(6)
    if (this._lngInputEl) this._lngInputEl.value = lng.toFixed(6)
  },

  _emitPick(lat, lng) {
    this._writeLinkedInputs(lat, lng)
    this.pushEvent(this._pickEventName(), {
      latitude: lat.toFixed(6),
      longitude: lng.toFixed(6),
    })
  },

  _resolveMapStyle() {
    const dark = isDarkTheme()
    const token = (this.el.dataset.accessToken || "").trim()
    const enabled = (this.el.dataset.enabled || "false") === "true"

    if (enabled && token) {
      const style =
        (dark && this.el.dataset.styleDark) ||
        this.el.dataset.styleLight ||
        this.el.dataset.style ||
        (dark ? "mapbox://styles/mapbox/dark-v11" : "mapbox://styles/mapbox/light-v11")
      return {mode: "mapbox", token, style}
    }

    const tileLight = (this.el.dataset.tileUrlLight || "").trim()
    const tileDark = (this.el.dataset.tileUrlDark || "").trim()
    const tileUrl = dark && isValidHttpsTileUrl(tileDark) ? tileDark : tileLight
    if (isValidHttpsTileUrl(tileUrl)) {
      return {
        mode: "raster",
        style: buildRasterFallbackStyle(tileUrl, this.el.dataset.tileAttribution || ""),
      }
    }

    return {mode: "fallback"}
  },

  _init() {
    const resolved = this._resolveMapStyle()
    if (resolved.mode === "fallback") {
      this._destroyMap()
      this._initFallbackBasemap()
      return
    }

    this._destroyFallback()
    const lat = parseCoord(this.el.dataset.lat)
    const lng = parseCoord(this.el.dataset.lng)
    const hasPoint = isValidCoords(lat, lng)

    mapboxgl.accessToken = resolved.token || "pk.sr-fallback-no-token"
    this._map = new mapboxgl.Map({
      container: this.el,
      style: resolved.style,
      center: hasPoint ? [lng, lat] : [-93.6258, 44.7633],
      zoom: hasPoint ? 10 : 2.2,
      attributionControl: false,
    })

    this._map.addControl(new mapboxgl.NavigationControl({showCompass: false}), "top-right")
    this._scheduleResize()
    this._map.on("load", () => {
      try {
        this._map.resize()
      } catch (_e) {}
      this._scheduleResize()
      this._syncMarkerFromDataset(false)
    })
    this._map.on("click", (event) => {
      const normalized = normalizeMapboxLngLat(event.lngLat)
      if (!normalized || !isValidCoords(normalized.lat, normalized.lng)) return
      this._setMarker(normalized.lng, normalized.lat)
      this._emitPick(normalized.lat, normalized.lng)
    })
  },

  _destroyMap() {
    try {
      this._marker?.remove()
    } catch (_e) {}
    try {
      this._map?.remove()
    } catch (_e) {}
    this._marker = null
    this._map = null
  },

  _clearMarker() {
    try {
      this._marker?.remove()
    } catch (_e) {}
    this._marker = null
    if (this._fallbackCanvas) {
      this._fallbackPoint = null
      this._renderFallback()
    }
  },

  _syncMarkerFromDataset(pan) {
    const lat = parseCoord(this.el.dataset.lat)
    const lng = parseCoord(this.el.dataset.lng)
    if (!isValidCoords(lat, lng)) {
      if (lat == null && lng == null) this._clearMarker()
      return
    }

    const prev = this._marker?.getLngLat?.()
    const changed = !prev || Math.abs(prev.lat - lat) > 1e-6 || Math.abs(prev.lng - lng) > 1e-6
    this._setMarker(lng, lat)
    if (pan && changed && this._map) {
      this._map.easeTo({center: [lng, lat], zoom: Math.max(this._map.getZoom(), 6), duration: 250})
    }
  },

  _setMarker(lng, lat) {
    if (!this._map) return

    if (!this._marker) {
      this._marker = new mapboxgl.Marker({color: "#2563eb", draggable: true})
        .setLngLat([lng, lat])
        .addTo(this._map)
      this._marker.on("dragend", () => {
        const normalized = normalizeMapboxLngLat(this._marker?.getLngLat?.())
        if (!normalized || !isValidCoords(normalized.lat, normalized.lng)) {
          this._syncMarkerFromDataset(false)
          return
        }
        this._marker.setLngLat([normalized.lng, normalized.lat])
        this._emitPick(normalized.lat, normalized.lng)
      })
      return
    }

    this._marker.setLngLat([lng, lat])
  },

  // Token-free interactive equirectangular fallback basemap so operators can
  // pick or drag a pin even when Mapbox is disabled or unconfigured.
  _initFallbackBasemap() {
    this.el.innerHTML = ""
    const wrapper = document.createElement("div")
    wrapper.className = "relative h-full w-full select-none"
    wrapper.dataset.fallbackBasemap = "true"

    const canvas = document.createElement("canvas")
    canvas.className = "h-full w-full cursor-crosshair block"
    wrapper.appendChild(canvas)

    const badge = document.createElement("div")
    badge.className =
      "pointer-events-none absolute bottom-2 left-2 rounded bg-black/60 px-2 py-0.5 text-[11px] text-white"
    badge.textContent = "Fallback basemap (click or drag to place pin)"
    wrapper.appendChild(badge)

    this.el.appendChild(wrapper)
    this._fallbackCanvas = canvas
    this._fallbackDragging = false

    const pickFromPointer = (ev, emit) => {
      const rect = canvas.getBoundingClientRect()
      if (!rect.width || !rect.height) return
      const x = Math.max(0, Math.min(rect.width, ev.clientX - rect.left))
      const y = Math.max(0, Math.min(rect.height, ev.clientY - rect.top))
      const lng = (x / rect.width) * 360 - 180
      const lat = 90 - (y / rect.height) * 180
      if (!isValidCoords(lat, lng)) return
      this._fallbackPoint = {lat, lng}
      this._renderFallback()
      this._writeLinkedInputs(lat, lng)
      if (emit) this._emitPick(lat, lng)
    }

    this._onFallbackDown = (ev) => {
      this._fallbackDragging = true
      pickFromPointer(ev, false)
    }
    this._onFallbackMove = (ev) => {
      if (!this._fallbackDragging) return
      pickFromPointer(ev, false)
    }
    this._onFallbackUp = (ev) => {
      if (!this._fallbackDragging) return
      this._fallbackDragging = false
      pickFromPointer(ev, true)
    }

    canvas.addEventListener("pointerdown", this._onFallbackDown)
    window.addEventListener("pointermove", this._onFallbackMove)
    window.addEventListener("pointerup", this._onFallbackUp)

    this._syncFallbackFromDataset()
  },

  _destroyFallback() {
    if (this._fallbackCanvas && this._onFallbackDown) {
      this._fallbackCanvas.removeEventListener("pointerdown", this._onFallbackDown)
    }
    if (this._onFallbackMove) window.removeEventListener("pointermove", this._onFallbackMove)
    if (this._onFallbackUp) window.removeEventListener("pointerup", this._onFallbackUp)
    this._fallbackCanvas = null
    this._fallbackPoint = null
    this._fallbackDragging = false
  },

  _syncFallbackFromDataset() {
    const lat = parseCoord(this.el.dataset.lat)
    const lng = parseCoord(this.el.dataset.lng)
    this._fallbackPoint = isValidCoords(lat, lng) ? {lat, lng} : null
    this._renderFallback()
  },

  _renderFallback() {
    const canvas = this._fallbackCanvas
    if (!canvas) return
    const rect = canvas.getBoundingClientRect()
    const width = Math.max(300, Math.round(rect.width || 600))
    const height = Math.max(150, Math.round(rect.height || 240))
    if (canvas.width !== width) canvas.width = width
    if (canvas.height !== height) canvas.height = height

    const ctx = canvas.getContext("2d")
    if (!ctx) return

    const dark = isDarkTheme()
    const palette = dark ? FALLBACK_MAP_PALETTE.dark : FALLBACK_MAP_PALETTE.light
    ctx.fillStyle = palette.sea
    ctx.fillRect(0, 0, width, height)

    drawWorldCountries(ctx, width, height, palette)

    // Lat/lon graticule every 30 degrees
    ctx.strokeStyle = dark ? "rgba(148, 163, 184, 0.18)" : "rgba(71, 85, 105, 0.16)"
    ctx.lineWidth = 1
    for (let lon = -150; lon <= 150; lon += 30) {
      const x = ((lon + 180) / 360) * width
      ctx.beginPath()
      ctx.moveTo(x, 0)
      ctx.lineTo(x, height)
      ctx.stroke()
    }
    for (let lat = -60; lat <= 60; lat += 30) {
      const y = ((90 - lat) / 180) * height
      ctx.beginPath()
      ctx.moveTo(0, y)
      ctx.lineTo(width, y)
      ctx.stroke()
    }

    // Equator & Prime Meridian highlights
    ctx.strokeStyle = dark ? "rgba(96, 165, 250, 0.35)" : "rgba(37, 99, 235, 0.35)"
    ctx.beginPath()
    ctx.moveTo(0, height / 2)
    ctx.lineTo(width, height / 2)
    ctx.moveTo(width / 2, 0)
    ctx.lineTo(width / 2, height)
    ctx.stroke()

    if (this._fallbackPoint) {
      const {lat, lng} = this._fallbackPoint
      const px = ((lng + 180) / 360) * width
      const py = ((90 - lat) / 180) * height

      ctx.strokeStyle = "#2563eb"
      ctx.lineWidth = 1.5
      ctx.beginPath()
      ctx.arc(px, py, 10, 0, Math.PI * 2)
      ctx.stroke()

      ctx.fillStyle = "#2563eb"
      ctx.beginPath()
      ctx.arc(px, py, 5, 0, Math.PI * 2)
      ctx.fill()

      ctx.fillStyle = "#ffffff"
      ctx.beginPath()
      ctx.arc(px, py, 2, 0, Math.PI * 2)
      ctx.fill()
    }
  },
}
