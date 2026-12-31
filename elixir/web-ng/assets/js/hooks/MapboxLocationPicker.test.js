import {afterEach, describe, expect, it, vi} from "vitest"

const mapInstances = []
const markerInstances = []

vi.mock("mapbox-gl", () => {
  class FakeLngLat {
    constructor(lng, lat) {
      this.lng = lng
      this.lat = lat
    }

    wrap() {
      const wrappedLng = ((((this.lng + 180) % 360) + 360) % 360) - 180
      return new FakeLngLat(wrappedLng, this.lat)
    }
  }

  class FakeMap {
    constructor(opts) {
      this.opts = opts
      this.handlers = new Map()
      this.zoom = opts.zoom ?? 2.2
      mapInstances.push(this)
    }

    addControl() {}
    resize() {}
    remove() {}
    easeTo() {}
    getZoom() {
      return this.zoom
    }

    on(event, fn) {
      this.handlers.set(event, fn)
    }

    emit(event, payload) {
      this.handlers.get(event)?.(payload)
    }
  }

  class FakeMarker {
    constructor(opts) {
      this.opts = opts
      this.handlers = new Map()
      this.lngLat = new FakeLngLat(0, 0)
      this.setLngLatCalls = []
      markerInstances.push(this)
    }

    setLngLat([lng, lat]) {
      this.lngLat = new FakeLngLat(lng, lat)
      this.setLngLatCalls.push([lng, lat])
      return this
    }

    getLngLat() {
      return this.lngLat
    }

    addTo() {
      return this
    }

    on(event, fn) {
      this.handlers.set(event, fn)
    }

    emit(event) {
      this.handlers.get(event)?.()
    }

    remove() {}
  }

  class FakeNavigationControl {}

  return {
    default: {
      accessToken: "",
      LngLat: FakeLngLat,
      Map: FakeMap,
      Marker: FakeMarker,
      NavigationControl: FakeNavigationControl,
    },
  }
})

import mapboxgl from "mapbox-gl"
import MapboxLocationPicker from "./MapboxLocationPicker"

function makeInput(id, value = "") {
  return {
    id,
    value,
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
  }
}

function mountPicker({lat = "", lng = ""} = {}) {
  const latInput = makeInput("device-location-latitude", lat)
  const lngInput = makeInput("device-location-longitude", lng)

  vi.stubGlobal("document", {
    documentElement: {
      getAttribute: () => "light",
      classList: {contains: () => false},
    },
    getElementById: (id) => {
      if (id === latInput.id) return latInput
      if (id === lngInput.id) return lngInput
      return null
    },
  })
  vi.stubGlobal("window", {
    matchMedia: () => ({matches: false}),
  })

  const el = {
    dataset: {
      enabled: "true",
      accessToken: "pk.test-token",
      lat,
      lng,
      latInput: latInput.id,
      lngInput: lngInput.id,
      pickEvent: "map_pick",
    },
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
    querySelector: vi.fn(() => null),
  }

  const pushEvent = vi.fn()
  const hook = Object.assign(Object.create(MapboxLocationPicker), {el, pushEvent})
  hook.mounted()
  return {hook, el, latInput, lngInput, pushEvent, map: mapInstances.at(-1)}
}

afterEach(() => {
  mapInstances.length = 0
  markerInstances.length = 0
  vi.unstubAllGlobals()
})

describe("MapboxLocationPicker antimeridian longitude normalization", () => {
  it("wraps unwrapped click longitudes into [-180, 180] and syncs marker, inputs, and event", () => {
    const {latInput, lngInput, pushEvent, map} = mountPicker()

    map.emit("click", {lngLat: new mapboxgl.LngLat(181.25, 35.5)})

    const marker = markerInstances.at(-1)
    expect(marker).toBeDefined()
    expect(marker.getLngLat().lng).toBeCloseTo(-178.75, 6)
    expect(marker.getLngLat().lat).toBeCloseTo(35.5, 6)
    expect(latInput.value).toBe("35.500000")
    expect(lngInput.value).toBe("-178.750000")
    expect(pushEvent).toHaveBeenCalledWith("map_pick", {
      latitude: "35.500000",
      longitude: "-178.750000",
    })
  })

  it("wraps unwrapped marker dragend longitudes and snaps marker to the normalized position", () => {
    const {el, latInput, lngInput, pushEvent, map} = mountPicker({lat: "35.500000", lng: "179.000000"})
    map.emit("load")

    const marker = markerInstances.at(-1)
    marker.lngLat = new mapboxgl.LngLat(-181.5, 36.25)
    marker.emit("dragend")

    expect(marker.getLngLat().lng).toBeCloseTo(178.5, 6)
    expect(marker.getLngLat().lat).toBeCloseTo(36.25, 6)
    expect(latInput.value).toBe("36.250000")
    expect(lngInput.value).toBe("178.500000")
    expect(pushEvent).toHaveBeenCalledWith("map_pick", {
      latitude: "36.250000",
      longitude: "178.500000",
    })

    // Dragging onto a world copy of Null Island (0, 360) must reject and snap marker back to dataset.
    pushEvent.mockClear()
    el.dataset.lat = "36.250000"
    el.dataset.lng = "178.500000"
    marker.lngLat = new mapboxgl.LngLat(360, 0)
    marker.emit("dragend")

    expect(pushEvent).not.toHaveBeenCalled()
    expect(marker.getLngLat().lng).toBeCloseTo(178.5, 6)
    expect(marker.getLngLat().lat).toBeCloseTo(36.25, 6)
  })
})
