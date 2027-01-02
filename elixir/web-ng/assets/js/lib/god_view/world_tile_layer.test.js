import {Window} from "happy-dom"
import {describe, expect, it, vi} from "vitest"
import {AttributeManager, Deck, OrthographicViewport} from "@deck.gl/core"
import ViewManager from "../../../node_modules/@deck.gl/core/dist/lib/view-manager.js"
import {AnimationLoop} from "@luma.gl/engine"
import {luma} from "@luma.gl/core"
import {godViewLifecycleDomSetupMethods} from "./lifecycle_dom_setup_methods"
import WorldTileLayer from "./world_tile_layer"
import WorldMapRenderer from "./WorldMapRenderer"
import {WorldSceneTraffic} from "./world_scene_traffic"
import {decodeWorldTile} from "./world_tile_decode"
import {worldTileIpc, worldTileKey} from "./fixtures/world_tile_ipc"
import {telemetryFrame} from "./fixtures/world_overlay_frame"
import {decodeWorldOverlay} from "./world_overlay_frame"

vi.mock("../GodViewRenderer", () => ({default: class {}}))

function tile() {
  return {...decodeWorldTile(worldTileIpc(), worldTileKey), generation: 1}
}

const measuredForward = {status: "measured", animate: true, packets_per_second: 120, octets_per_second: 12000}

// Decoded from synthetic SRTO bytes, exactly as the overlay owner admits them.
function overlay(geometry, {health = [[70000, 0, 0, 70000, 70000]], flows = [{forward: measuredForward}]} = {}) {
  return decodeWorldOverlay(telemetryFrame(geometry, {complete: true, health, flows}), geometry)
}

function layers(geometry, telemetry, controls = {}) {
  const layer = new WorldTileLayer({id: "synthetic-world", ...controls, overlays: new Map([["1/1/0", telemetry]])})
  return layer.renderSubLayers({id: "synthetic-tile", data: geometry}).filter(Boolean)
}

function groveTraffic() {
  const servedAt = Date.UTC(2001, 3, 5, 6, 7, 8)
  const revision = "d".repeat(64)
  const fetcher = vi.fn().mockImplementation(async () => new globalThis.Response(JSON.stringify({
    layout_version: "synthetic-layout", generation: 2, level_id: "grove", revision,
    rates: [[null, null, 9, null]], fresh_until: [[null, null, servedAt + 30_000, null]],
  }), {headers: {"x-sr-topology-server-time": String(servedAt)}}))
  vi.stubGlobal("fetch", fetcher)
  const page = {setSceneTraffic: vi.fn()}
  const traffic = new WorldSceneTraffic({layout_version: "synthetic-layout", generation: 2},
    new globalThis.Headers({"x-sr-topology-traffic-revision": revision, "x-sr-topology-level-id": "grove"}), page, "")
  return {page, traffic, fetcher}
}

describe("world tile rendering contract", () => {
  it("keeps the overview current behind a detail page and clears detail rates if the manifest fails", async () => {
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.channel = {}
    const refresh = vi.spyOn(renderer, "refreshManifest").mockResolvedValue()
    const poll = vi.spyOn(renderer.overlays, "poll").mockResolvedValue()
    const page = {poll: vi.fn().mockResolvedValue()}
    renderer.sceneTraffic = page
    await renderer.poll()
    expect(page.poll).toHaveBeenLastCalledWith(true)
    expect(poll).toHaveBeenCalledTimes(1)
    refresh.mockRejectedValueOnce(new Error("unavailable"))
    await renderer.poll()
    expect(page.poll).toHaveBeenLastCalledWith(false)
    expect(poll).toHaveBeenCalledTimes(2)
    renderer.sceneTraffic = null
    await renderer.poll()
    expect(page.poll).toHaveBeenCalledTimes(2)
    expect(poll).toHaveBeenCalledTimes(3)
  })

  it("expires detail rates while an overview refresh is stalled", async () => {
    vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout", "performance"]})
    const {page, traffic} = groveTraffic()
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    try {
      renderer.channel = {}
      vi.spyOn(renderer, "refreshManifest").mockResolvedValue()
      let finish
      const stalled = vi.spyOn(renderer.overlays, "poll").mockReturnValue(new Promise(resolve => {finish = resolve}))
      renderer.sceneTraffic = traffic
      const polling = renderer.poll()
      await vi.waitFor(() => expect(stalled).toHaveBeenCalledTimes(1))
      expect(page.setSceneTraffic).toHaveBeenLastCalledWith([[null, null, 9, null]])
      vi.advanceTimersByTime(30_000)
      expect(page.setSceneTraffic).toHaveBeenLastCalledWith([[null, null, null, null]])
      finish()
      await polling
    } finally {
      vi.useRealTimers()
      vi.unstubAllGlobals()
    }
  })

  it("keeps the detail sample when only other layers change and reads again when Traffic is enabled", async () => {
    vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval", "performance"]})
    const domNode = () => ({style: {}, append(...children) {this.firstChild ??= children[0]}, replaceChildren() {}, querySelectorAll() {return []}, setAttribute() {}, addEventListener() {}, removeEventListener() {}, remove() {}})
    vi.stubGlobal("document", {createElement: domNode, addEventListener() {}})
    vi.stubGlobal("window", {location: {pathname: "/topology"}, addEventListener() {}, removeEventListener() {}})
    vi.stubGlobal("ResizeObserver", class {observe() {} disconnect() {}})
    vi.stubGlobal("MutationObserver", class {observe() {} disconnect() {}})
    vi.spyOn(luma, "createDevice").mockReturnValue(new Promise(() => {}))
    vi.spyOn(Deck.prototype, "_createAnimationLoop").mockReturnValue({start() {}, stop() {}, destroy() {}, setProps() {}})
    const {page, traffic, fetcher} = groveTraffic()
    const handlers = new Map()
    const renderer = new WorldMapRenderer({...domNode(), clientWidth: 800, clientHeight: 600}, vi.fn(),
      (name, handler) => handlers.set(name, handler))
    vi.spyOn(renderer, "poll").mockResolvedValue()
    try {
      await renderer.mount()
      const redraw = vi.spyOn(renderer, "render").mockImplementation(() => {})
      const forwarded = vi.fn()
      renderer.detailHandlers = new Map([["god_view:set_layers", forwarded]])
      renderer.sceneTraffic = traffic
      const setLayers = layers => handlers.get("god_view:set_layers")({layers})
      await traffic.poll(true)
      expect(page.setSceneTraffic.mock.calls).toEqual([[[[null, null, 9, null]]]])

      setLayers({mantle: false, atmosphere: true})
      await vi.advanceTimersByTimeAsync(29_999)
      expect(fetcher).toHaveBeenCalledTimes(1)
      expect(page.setSceneTraffic).toHaveBeenCalledTimes(1)
      expect(forwarded).toHaveBeenLastCalledWith({layers: {mantle: false, atmosphere: true}})
      expect(renderer.links).toBe(false)
      expect(redraw).toHaveBeenCalledTimes(1)
      await vi.advanceTimersByTimeAsync(1)
      expect(page.setSceneTraffic).toHaveBeenLastCalledWith([[null, null, null, null]])

      setLayers({mantle: false, atmosphere: false})
      expect(page.setSceneTraffic).toHaveBeenLastCalledWith(null)
      expect(fetcher).toHaveBeenCalledTimes(1)
      setLayers({mantle: false, atmosphere: true})
      await vi.advanceTimersByTimeAsync(0)
      await vi.waitFor(() => expect(page.setSceneTraffic).toHaveBeenLastCalledWith([[null, null, 9, null]]))
      expect(fetcher).toHaveBeenCalledTimes(2)
    } finally {
      renderer.destroy()
      vi.restoreAllMocks()
      vi.unstubAllGlobals()
      vi.useRealTimers()
    }
  })

  it("keeps renderer failure visible and stops manifest polling after later topology status updates", () => {
    vi.useFakeTimers()
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    const poll = vi.spyOn(renderer, "poll").mockResolvedValue()
    renderer.summary = {textContent: ""}
    renderer.deck = {device: {submit() {}}, setProps: vi.fn()}
    renderer.timer = setInterval(() => void renderer.poll(), 5000)
    try {
      renderer.failRenderer(new Error("synthetic GPU failure"))
      renderer.status("4096 devices")
      vi.advanceTimersByTime(15_000)
      expect(poll).not.toHaveBeenCalled()
      expect(renderer.summary.textContent).toContain("synthetic GPU failure")
      expect(renderer.summary.textContent).toContain("Reload to try again")
      expect(renderer.deck.setProps).toHaveBeenLastCalledWith({_animate: false, layers: []})
    } finally {
      clearInterval(renderer.timer)
      vi.useRealTimers()
    }
  })

  it("adopts container viewport size, re-renders, and updates the URL when Deck finishes loading after manifest", async () => {
    vi.useFakeTimers()
    const domNode = () => ({style: {}, append(...children) {this.firstChild ??= children[0]}, replaceChildren() {}, querySelectorAll() {return []}, setAttribute() {}, addEventListener() {}, removeEventListener() {}, remove() {}})
    const replaceState = vi.fn()
    const location = {href: "https://example.org/topology", pathname: "/topology"}
    vi.stubGlobal("document", {createElement: domNode, documentElement: {getAttribute: () => "dark"}, addEventListener() {}})
    vi.stubGlobal("window", {location, history: {state: null, replaceState}, addEventListener() {}, removeEventListener() {}})
    let onResize
    vi.stubGlobal("ResizeObserver", class {
      constructor(callback) {onResize = callback}
      observe() {}
      disconnect() {}
    })
    vi.stubGlobal("MutationObserver", class {observe() {} disconnect() {}})
    vi.spyOn(luma, "createDevice").mockReturnValue(new Promise(() => {}))
    vi.spyOn(Deck.prototype, "_createAnimationLoop").mockReturnValue({start() {}, stop() {}, destroy() {}, setProps() {}})
    const el = {...domNode(), clientWidth: 0, clientHeight: 0}
    const renderer = new WorldMapRenderer(el, vi.fn(), vi.fn())
    vi.spyOn(renderer, "poll").mockResolvedValue()
    try {
      await renderer.mount()
      const canvasContext = {
        cssWidth: 0,
        cssHeight: 0,
        getCSSSize() {return [this.cssWidth, this.cssHeight]},
        _getDevicePixelSizeFromCSSSize: (w, h) => [w, h],
        _setDevicePixelSize() {},
        _updateDrawingBufferSize() {},
      }
      const deck = renderer.deck
      deck.device = {canvasContext, submit() {}}
      deck.viewManager = {setProps: vi.fn(), finalize() {}}
      deck.width = 0
      deck.height = 0
      Object.defineProperty(deck, "isInitialized", {get: () => true, configurable: true})
      deck._updateCanvasSize = vi.fn(() => {
        deck.width = canvasContext.cssWidth
        deck.height = canvasContext.cssHeight
      })
      deck.getViewports = () => [{target: [256, 256, 0], zoom: 0}]
      const setProps = vi.spyOn(deck, "setProps").mockImplementation(props => {
        if (props.width !== undefined) deck.props.width = props.width
        if (props.height !== undefined) deck.props.height = props.height
      })
      renderer.cache.observe({
        layout_version: worldTileKey.layout_version, generation: 1, zmax: 16,
        extent: 2 ** 24, node_count: 10, relation_count: 4,
      })
      setProps.mockClear()

      // Hidden/collapsed layout passes must not push a 0x0 viewport into Deck.
      onResize()
      expect(setProps).not.toHaveBeenCalled()
      expect(deck.viewManager.setProps).not.toHaveBeenCalled()

      // Manifest arrived before Deck onLoad; container now has a real size.
      el.clientWidth = 800
      el.clientHeight = 600
      expect(typeof deck.props.onLoad).toBe("function")
      deck.props.onLoad()
      expect(canvasContext.cssWidth).toBe(800)
      expect(canvasContext.cssHeight).toBe(600)
      expect(setProps).toHaveBeenCalledWith({width: 800, height: 600})
      expect(setProps.mock.calls.some(([props]) => Array.isArray(props.layers) && props.layers.length === 1)).toBe(true)
      vi.advanceTimersByTime(250)
      expect(replaceState).toHaveBeenCalledTimes(1)
      expect(replaceState.mock.calls[0][2]).toContain(`layout=${worldTileKey.layout_version}`)

      // A mismatched deck size during render() must also sync before passing layers.
      setProps.mockClear()
      deck.width = 0
      deck.height = 0
      renderer.render()
      expect(setProps.mock.calls[0][0]).toEqual({width: 800, height: 600})
      expect(setProps.mock.calls[1][0].layers).toHaveLength(1)

      // Positive ResizeObserver with a manifest and no loaded tiles kicks off render + URL update.
      setProps.mockClear()
      replaceState.mockClear()
      renderer.visibleTileCount = null
      el.clientWidth = 1024
      el.clientHeight = 768
      onResize()
      expect(setProps).toHaveBeenCalledWith({width: 1024, height: 768})
      expect(setProps.mock.calls.some(([props]) => Array.isArray(props.layers) && props.layers.length === 1)).toBe(true)
      vi.advanceTimersByTime(250)
      expect(replaceState).toHaveBeenCalledTimes(1)
    } finally {
      renderer.destroy()
      vi.restoreAllMocks()
      vi.unstubAllGlobals()
      vi.useRealTimers()
    }
  })

  it("keeps admitted geometry while hiding pending, excluded and expired membership", () => {
    const geometry = tile()
    geometry.nodes[1] = {...geometry.nodes[1], kind: "device", count: 1}
    const telemetry = overlay(geometry)
    const entry = {revision: geometry.revision, mask: new Uint8Array([1, 1]), counts: new Uint32Array([7, 1]), availability: new Uint8Array([1, 2])}
    const layer = new WorldTileLayer({id: "filtered-world", membershipEnabled: true,
      membership: new Map([["1/1/0", entry]]), overlays: new Map([["1/1/0", telemetry]])})
    const draw = candidate => candidate.renderSubLayers({id: "filtered-tile", data: geometry}).filter(Boolean)
    const selected = draw(layer)
    const pending = draw(layer.clone({membershipPending: true}))
    const nodes = items => items.find(item => item.id.endsWith("-nodes"))
    const edges = items => items.find(item => item.id.endsWith("-edges"))
    expect(nodes(selected).props.getRadius(null, {index: 0})).toBe(9)
    expect(nodes(selected).props.getFillColor(null, {index: 0})).toEqual([245, 117, 88, 240])
    expect(selected.some(item => item.id.endsWith("-packets"))).toBe(false)
    expect(edges(selected).props.getWidth(null, {index: 0})).toBe(0)
    // Exact relation membership can prove a connection even when the endpoint
    // aggregates also represent devices excluded by the active query.
    const exact = draw(layer.clone({membership: new Map([["1/1/0", {...entry,
      edgeCounts: new Uint32Array([1])}]])}))
    expect(edges(exact).props.getWidth(null, {index: 0})).toBeGreaterThan(0)
    expect(exact.some(item => item.id.endsWith("-packets"))).toBe(false)
    const allRelations = draw(layer.clone({membership: new Map([["1/1/0", {...entry,
      edgeCounts: new Uint32Array([geometry.edges[0].count])}]])}))
    expect(allRelations.some(item => item.id.endsWith("-packets"))).toBe(true)
    const disconnected = draw(layer.clone({membership: new Map([["1/1/0", {...entry,
      edgeCounts: new Uint32Array([0])}]])}))
    expect(edges(disconnected).props.getWidth(null, {index: 0})).toBe(0)
    const complete = draw(layer.clone({membership: new Map([["1/1/0", {...entry,
      counts: Uint32Array.from(geometry.nodes.map(node => node.count))}]])}))
    expect(complete.some(item => item.id.endsWith("-packets"))).toBe(true)
    expect(edges(complete).props.getWidth(null, {index: 0})).toBeGreaterThan(0)
    expect(nodes(pending).props.getRadius(null, {index: 0})).toBe(0)
    expect(edges(pending).props.getWidth(null, {index: 0})).toBe(0)
    expect(pending.some(item => item.id.endsWith("-packets"))).toBe(false)
    expect(nodes(pending).props.data).toBe(nodes(selected).props.data)
    const excluded = draw(layer.clone({membership: new Map([["1/1/0", {...entry, mask: new Uint8Array([1, 0])}]])}))
    expect(edges(excluded).props.getWidth(null, {index: 0})).toBe(0)
    expect(excluded.some(item => item.id.endsWith("-packets"))).toBe(false)
    const stale = draw(layer.clone({membership: new Map([["1/1/0", {...entry, revision: "old-tile"}]])}))
    expect(nodes(stale).props.getRadius(null, {index: 0})).toBe(0)
    // A zero-radius stroked point can still rasterize a subpixel dot.
    for (const [items, index] of [[pending, 0], [excluded, 1], [stale, 0]]) {
      expect(nodes(items).props.getFillColor(null, {index})[3]).toBe(0)
      expect(nodes(items).props.getLineColor(null, {index})[3]).toBe(0)
      expect(nodes(items).props.getLineWidth(null, {index})).toBe(0)
      expect(items.find(item => item.id.endsWith("-node-glow")).props.getFillColor(null, {index})[3]).toBe(0)
    }
  })

  it.each([1, 4])("reports %i matching devices when picking a filtered cluster without changing its base label", count => {
    const geometry = decodeWorldTile(worldTileIpc({metadata: {device_count: 12}, edges: [], nodes: [
      {x: 0, y: 0, label: "12 devices", details: {id: "aggregate:synthetic", type: "aggregate", cluster_member_count: 12}},
    ]}), worldTileKey)
    const entry = {revision: geometry.revision, mask: new Uint8Array([1]), counts: new Uint32Array([count]), availability: new Uint8Array([1])}
    const layer = new WorldTileLayer({id: "picked-world", membershipEnabled: true, membership: new Map([["1/1/0", entry]])})
    const pick = candidate => {
      const sourceLayer = candidate.renderSubLayers({id: "picked-tile", data: geometry})
        .filter(Boolean).find(item => item.id.endsWith("-nodes")).clone({tile: {content: geometry}})
      return candidate.getPickingInfo({info: {picked: true, index: 0}, sourceLayer}).object
    }
    expect(pick(layer)).toMatchObject({count, label: `${count} matching ${count === 1 ? "device" : "devices"}`})
    expect(pick(layer.clone({membershipEnabled: false, membership: null}))).toMatchObject({count: 12, label: "12 devices"})
    expect(geometry.nodes[0]).toMatchObject({count: 12, label: "12 devices"})
  })

  it("preserves base-view boundary links until a query explicitly requests membership", () => {
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.membershipEnabled = true
    renderer.cache.manifest = {layout_version: worldTileKey.layout_version, zmax: 16, node_count: 70000}
    renderer.deck = {device: {submit() {}}, setProps: vi.fn()}
    renderer.channel = {state: "joined", push: vi.fn(() => ({receive() {return this}}))}
    renderer.invalidateMembership()
    renderer.syncMembership({layout_version: worldTileKey.layout_version, tiles: []})
    expect(renderer.membership.pending).toBe(false)
    expect(renderer.channel.push).not.toHaveBeenCalled()
    renderer.render()
    const layer = renderer.deck.setProps.mock.calls.at(-1)[0].layers[0]
    const edge = layer.renderSubLayers({id: "base-tile", data: tile()}).find(item => item?.id.endsWith("-edges"))
    expect(edge.props.getWidth(null, {index: 0})).toBeGreaterThan(0)
    renderer.bitmapQuery = {all: []}
    renderer.invalidateMembership()
    renderer.syncMembership({layout_version: worldTileKey.layout_version, tiles: []})
    expect(renderer.membership.pending).toBe(true)
    expect(renderer.channel.push).toHaveBeenCalledWith("membership:watch", expect.any(Object))
    renderer.bitmapQuery = null
    renderer.invalidateMembership()
    expect(renderer.channel.push).toHaveBeenLastCalledWith("membership:unwatch", {})
    expect(renderer.membership.pending).toBe(false)
    renderer.destroyed = true
    renderer.membership.clear()
  })

  it("submits queued GPU work before replacing the visible tile layers", () => {
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    const pending = {destroyed: false}
    const device = {
      submit: vi.fn(() => {
        if (pending.destroyed) throw new Error("queued draw used a retired tile buffer")
      }),
    }
    renderer.cache.manifest = {layout_version: "synthetic-layout", zmax: 16}
    renderer.deck = {
      device,
      setProps: vi.fn(() => {
        pending.destroyed = true
      }),
    }

    renderer.render()

    expect(device.submit).toHaveBeenCalledTimes(1)
    expect(renderer.deck.setProps).toHaveBeenCalledTimes(1)
  })

  it("submits queued GPU work before applying a camera zoom", () => {
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    const pending = {destroyed: false}
    const device = {
      submit: vi.fn(() => {
        if (pending.destroyed) throw new Error("queued draw used a retired tile buffer")
      }),
    }
    renderer.deck = {
      device,
      setProps: vi.fn(() => {
        pending.destroyed = true
      }),
    }
    renderer.scheduleLocationUpdate = vi.fn()

    renderer.setView({zoom: 4})

    expect(device.submit).toHaveBeenCalledTimes(1)
    expect(renderer.deck.setProps).toHaveBeenCalledWith({viewState: {zoom: 4}})
  })

  it.each(["world", "detail"])("submits %s draws before camera updates retire attribute buffers", async mode => {
    vi.useFakeTimers()
    const domNode = () => ({style: {}, append(...children) {this.firstChild ??= children[0]}, replaceChildren() {}, querySelectorAll() {return []}, setAttribute() {}, addEventListener() {}, removeEventListener() {}, remove() {}})
    vi.stubGlobal("document", {createElement: domNode, addEventListener() {}})
    vi.stubGlobal("window", {location: {pathname: "/topology"}, addEventListener() {}, removeEventListener() {}})
    vi.stubGlobal("ResizeObserver", class {observe() {} disconnect() {}})
    vi.stubGlobal("MutationObserver", class {observe() {} disconnect() {}})
    vi.spyOn(luma, "createDevice").mockReturnValue(new Promise(() => {}))
    vi.spyOn(Deck.prototype, "_createAnimationLoop").mockReturnValue({start() {}, stop() {}, destroy() {}, setProps() {}})
    const renderer = new WorldMapRenderer({...domNode(), clientWidth: 800, clientHeight: 600}, vi.fn(), vi.fn())
    vi.spyOn(renderer, "poll").mockResolvedValue()
    let deck
    let attributes
    try {
      if (mode === "world") {
        await renderer.mount()
        deck = renderer.deck
      } else {
        deck = godViewLifecycleDomSetupMethods.createDeckInstance.call({state: {canvas: domNode()}}, 800, 600)
      }
      let pending = []
      let submitted = 0
      const retired = []
      const device = {
        type: "webgpu",
        createBuffer: props => ({...props, destroyed: false, write() {},
          destroy() {this.destroyed = true; retired.push(this)}, delete() {this.destroy()},
        }),
        submit() {
          for (const buffer of pending) {
            if (buffer.destroyed) throw new Error("instanceIconDefs submitted after destruction")
          }
          submitted += pending.length
          pending = []
        },
      }
      attributes = new AttributeManager(device, {id: "dynamic-icons"})
      attributes.addInstanced({instanceIconDefs: {size: 4, accessor: "getIcon"}})
      const resize = count => {
        attributes.invalidateAll()
        attributes.update({data: Array.from({length: count}, () => [0, 0, 8, 8]), numInstances: count, props: {getIcon: row => row}})
      }
      resize(1)
      deck.setProps({_animate: true})
      deck.layerManager = {context: {device}, updateLayers() {}, getLayers: () => [], finalize() {}}
      deck.effectManager = {getEffects: () => [], finalize() {}}
      deck.widgetManager = {onRedraw() {}, finalize() {}}
      deck.deckRenderer = {renderLayers() {pending.push(attributes.getAttributes().instanceIconDefs.getBuffer())}, finalize() {}}
      deck.viewManager = {getViewports: () => [], getViews: () => ({}), updateViewStates: () => resize(256), finalize() {}}
      for (const method of ["_getFrameStats", "_getMetrics", "_updateCursor", "_pickAndCallback"]) vi.spyOn(deck, method).mockImplementation(() => {})
      // Run pinned Deck/Luma ordering and real attribute allocation. GPU draws,
      // queue validation and the camera-triggered layer refresh are simulated.
      const loop = {device, props: {onRender: () => deck._onRenderFrame()}, _getAnimationProps: () => ({})}
      AnimationLoop.prototype._renderFrame.call(loop, {})
      expect(retired.length).toBeGreaterThan(0)
      expect(submitted).toBe(1)
      // An explicit redraw also has to finish its commands before layer teardown.
      deck.redraw("selection")
      attributes.finalize()
      attributes = null
      device.submit()
      expect(submitted).toBe(2)
    } finally {
      attributes?.finalize()
      if (mode === "world") renderer.destroy()
      else deck?.finalize()
      vi.restoreAllMocks()
      vi.unstubAllGlobals()
      vi.useRealTimers()
    }
  })

  it("waits for the displayed camera before sharing its location and resets after pan and zoom", async () => {
    vi.useFakeTimers()
    const handlers = new Map()
    const domNode = () => ({style: {}, append(...children) {this.firstChild ??= children[0]}, replaceChildren() {}, querySelectorAll() {return []}, setAttribute() {}, addEventListener() {}, removeEventListener() {}, remove() {}})
    vi.stubGlobal("document", {createElement: domNode, addEventListener() {}})
    const replaceState = vi.fn()
    vi.stubGlobal("window", {location: {pathname: "/topology", href: "https://atlas.example.com/topology"},
      history: {state: null, replaceState}, addEventListener() {}, removeEventListener() {}})
    vi.stubGlobal("ResizeObserver", class {observe() {} disconnect() {}})
    vi.stubGlobal("MutationObserver", class {observe() {} disconnect() {}})
    // Keep Deck's real camera lifecycle; only GPU startup and drawing are absent.
    vi.spyOn(luma, "createDevice").mockReturnValue(new Promise(() => {}))
    vi.spyOn(Deck.prototype, "_createAnimationLoop").mockReturnValue({start() {}, stop() {}, destroy() {}, setProps() {}})
    const renderer = new WorldMapRenderer({...domNode(), clientWidth: 800, clientHeight: 600}, vi.fn(),
      (name, handler) => handlers.set(name, handler))
    vi.spyOn(renderer, "poll").mockResolvedValue()
    try {
      await renderer.mount()
      const deck = renderer.deck
      renderer.cache.manifest = {layout_version: worldTileKey.layout_version, bounds: [[0, 0], [8388608, 8388608]], zmax: 16}
      renderer.setView({target: [300, 200, 0], zoom: 4})
      expect(deck.isInitialized).toBe(false)
      // Real Deck asserts if getViewports is called while its device is pending.
      await vi.advanceTimersByTimeAsync(500)
      expect(replaceState).not.toHaveBeenCalled()
      const showLink = vi.spyOn(renderer, "showLink").mockImplementation(() => {})
      renderer.shareMap()
      expect(showLink).not.toHaveBeenCalled()
      Object.assign(deck, {width: 800, height: 600})
      deck.viewManager = new ViewManager({
        views: deck._getViews(), width: 800, height: 600,
        viewState: deck._getViewState(), eventManager: null,
        onViewStateChange: params => deck._onViewStateChange(params),
      })
      deck.layerManager = {activateViewport() {}, setProps() {}, finalize() {}}
      deck.effectManager = {setProps() {}, finalize() {}}
      deck.deckRenderer = {setProps() {}, finalize() {}}
      deck.deckPicker = {setProps() {}, finalize() {}}
      deck.widgetManager = {setProps() {}, finalize() {}}
      await vi.advanceTimersByTimeAsync(250)
      expect(replaceState).toHaveBeenCalledOnce()
      const location = new URL(replaceState.mock.calls[0][2])
      expect(location.searchParams.get("x")).toBe("9830400")
      expect(location.searchParams.get("y")).toBe("6553600")
      expect(location.searchParams.get("z")).toBe("4")
      renderer.shareMap()
      expect(showLink).toHaveBeenCalledWith(expect.objectContaining({href: location.href}), "Map link")
      // An invented occupied world fits to target [128, 128].
      handlers.get("god_view:reset_view")()
      for (const zoom of [4, 6]) {
        deck._onViewStateChange({viewId: "god-view-world", viewState: {target: [300, 200, 0], zoom}})
        expect(deck.getViewports()[0].zoom).toBe(zoom)
        expect(deck.getViewports()[0].target).toEqual([300, 200, 0])
        handlers.get("god_view:reset_view")()
        const viewport = deck.getViewports()[0]
        expect(viewport.target).toEqual([128, 128, 0])
        expect(viewport.zoom).toBeCloseTo(Math.log2(460 / 256))
      }
      renderer.destroy()
      const writes = replaceState.mock.calls.length
      await vi.advanceTimersByTimeAsync(1000)
      expect(replaceState).toHaveBeenCalledTimes(writes)
    } finally {
      if (!renderer.destroyed) renderer.destroy()
      vi.restoreAllMocks()
      vi.unstubAllGlobals()
      vi.useRealTimers()
    }
  })

  it("admits nonoverlapping labels across tile seams and readmits them on zoom", async () => {
    const layer = new WorldTileLayer({id: "label-seams", maxZoom: 1})
    const viewport = zoom => new OrthographicViewport({width: 1024, height: 512, target: [256, 100, 0], zoom})
    const tileset = new layer.props.TilesetClass({
      tileSize: 512, extent: layer.props.extent, minZoom: 1, maxZoom: 1,
      refinementStrategy: layer.props.refinementStrategy,
      getTileData: ({index}) => {
        const xs = index.y === 0 ? (index.x === 0 ? [250, 252, 254] : [256, 258, 260]) : []
        return {...tile(), key: {...worldTileKey, ...index}, edges: [],
          positions: new Float64Array(xs.flatMap(x => [x, 100])),
          nodes: xs.map((x, index) => ({id: `sr:label-${x}.example.test`, label: `host-${x}.example.test`, kind: "device", index, count: 1})),
        }
      },
    })
    layer.state = {tileset}
    try {
      layer.context = {viewport: viewport(1)}
      // No glyph atlas should be initialized before any labels are admitted.
      expect(layer.renderLayers().flat(Infinity).filter(item => item?.id.endsWith("-labels"))).toHaveLength(0)
      const rendered = async zoom => {
        layer.context = {viewport: viewport(zoom)}
        tileset.update(layer.context.viewport)
        await vi.waitFor(() => expect(tileset.isLoaded).toBe(true))
        tileset.update(layer.context.viewport)
        const labels = layer.renderLayers().flat(Infinity).filter(item => item?.id.endsWith("-labels") && layer.filterSubLayer({layer: item}))
        const boxes = []
        for (const label of labels) {
          // Consume the label offset through deck's actual attribute allocator.
          // Zoom must retain a single broadcast row, not resize this buffer.
          const device = {type: "webgpu", createBuffer: vi.fn(props => ({...props, delete: vi.fn(), destroy: vi.fn(), write: vi.fn()}))}
          const attributes = new AttributeManager(device, {id: "label-offset"})
          attributes.addInstanced({instancePixelOffset: {size: 2, accessor: "getPixelOffset"}})
          try {
            attributes.update({data: label.props.data, numInstances: label.props.data.length, props: label.props})
            expect(attributes.getAttributes().instancePixelOffset.isConstant).toBe(true)
            for (const numInstances of [128, 1]) {
              attributes.invalidateAll()
              attributes.update({data: label.props.data, numInstances, props: label.props})
            }
            expect(device.createBuffer).toHaveBeenCalledTimes(1)
            expect(device.createBuffer.mock.calls[0][0].byteLength).toBe(8)
          } finally {
            attributes.finalize()
          }
          const value = (key, row) => typeof label.props[key] === "function" ? label.props[key](row) : label.props[key]
          for (const row of label.props.data) {
            const text = value("getText", row)
            if (!text) continue
            const [x, y] = layer.context.viewport.project(value("getPosition", row))
            const [dx, dy] = value("getPixelOffset", row)
            const width = text.length * 11
            const height = Math.ceil(11 * 1.25)
            const left = x + dx - ({start: 0, middle: width / 2, end: width}[value("getTextAnchor", row)])
            const top = y + dy - ({top: 0, center: height / 2, bottom: height}[value("getAlignmentBaseline", row)])
            const box = {left, top, right: left + width, bottom: top + height}
            for (const other of boxes) {
              expect(Math.min(box.right, other.right) <= Math.max(box.left, other.left) ||
                Math.min(box.bottom, other.bottom) <= Math.max(box.top, other.top)).toBe(true)
            }
            boxes.push(box)
          }
        }
        return boxes.length
      }
      const dense = await rendered(1)
      expect(dense).toBeGreaterThan(0)
      expect(dense).toBeLessThan(6)
      const hidden = layer.clone({filters: {unknown: false}})
      hidden.state = {tileset}
      hidden.context = layer.context
      expect(hidden.renderLayers().flat(Infinity).filter(item => item?.id.endsWith("-labels"))).toHaveLength(0)
      expect(await rendered(6)).toBe(6)
      expect(await rendered(1)).toBe(dense)
    } finally {
      tileset.finalize()
    }
  })

  it("prioritizes backbone labels using measured font bounds", async () => {
    const layer = new WorldTileLayer({
      id: "measured-labels", maxZoom: 0,
      measureText: () => ({width: 24, height: 12}),
    })
    const viewport = new OrthographicViewport({width: 160, height: 80, target: [256, 256, 0], zoom: 0})
    const tileset = new layer.props.TilesetClass({
      tileSize: 512, extent: layer.props.extent, minZoom: 0, maxZoom: 0,
      getTileData: () => ({...tile(),
        positions: new Float64Array([256, 256, 256, 256, 512, 256]),
        nodes: [
          {id: "sr:a-member.example.test", label: "member.example.test", kind: "device", index: 0, count: 1},
          {id: "sr:z-router.example.test", label: "router.example.test", kind: "device", index: 1, count: 1},
          {id: "boundary", kind: "boundary", index: 2, count: 0},
        ],
        edges: [{id: "physical", index: 0, source: 1, target: 2, topologyClass: "backbone"}],
      }),
    })
    layer.state = {tileset}
    layer.context = {viewport}
    try {
      tileset.update(viewport)
      await vi.waitFor(() => expect(tileset.isLoaded).toBe(true))
      tileset.update(viewport)
      const labels = layer.renderLayers().flat(Infinity).find(item => item?.id.endsWith("-labels"))
      expect(labels).toBeDefined()
      expect(labels.props.data[0].id).toBe("sr:z-router.example.test")
      expect(labels.props.data[0].box.right - labels.props.data[0].box.left).toBe(32)
      expect(labels.props.fontFamily).toBe("Inter, system-ui, sans-serif")
      expect(labels.props.fontWeight).toBe(600)
    } finally {
      tileset.finalize()
    }
  })

  it("retires cached parents during geometry invalidation while refinement is loading", async () => {
    const layer = new WorldTileLayer({id: "refinement", maxZoom: 16})
    const pending = new Map()
    const tileset = new layer.props.TilesetClass({
      tileSize: layer.props.tileSize, extent: layer.props.extent,
      minZoom: 0, maxZoom: 16, maxRequests: 0, maxCacheSize: 64,
      refinementStrategy: layer.props.refinementStrategy,
      getTileData: ({id}) => new Promise(resolve => pending.set(id, resolve)),
    })
    const viewport = zoom => new OrthographicViewport({width: 512, height: 512, target: [256, 256, 0], zoom})
    const finish = async selected => {
      await vi.waitFor(() => expect(selected.every(item => pending.has(item.id))).toBe(true))
      for (const item of selected) {pending.get(item.id)({byteLength: 1}); pending.delete(item.id)}
      await Promise.all(selected.map(item => item.data))
    }
    try {
      tileset.update(viewport(0))
      await finish(tileset.selectedTiles)
      tileset.update(viewport(0))
      const parents = tileset.tiles.filter(item => item.isVisible)
      expect(parents).toHaveLength(1)
      tileset.update(viewport(1))
      const children = [...tileset.selectedTiles]
      expect(children).toHaveLength(4)
      expect(tileset.tiles.filter(item => item.isVisible)).toEqual(parents)
      // A generation update reloads selected tiles while a cached parent is
      // still providing coverage. Exercise deck.gl's real invalidation path.
      tileset.reloadAll()
      tileset.update(viewport(1))
      expect(tileset.tiles.filter(item => tileset.isTileVisible(item))).toEqual(parents)
      await finish(children)
      tileset.update(viewport(1))
      const visible = tileset.tiles.filter(item => tileset.isTileVisible(item))
      expect(visible.map(item => item.id).sort()).toEqual(children.map(item => item.id).sort())
      expect(visible.length).toBeLessThanOrEqual(64)
      for (const child of children) {
        expect(visible.some(item => item !== child && item.index.z < child.index.z)).toBe(false)
      }
      // Settled reloads must preserve the selected representation as well.
      tileset.reloadAll()
      tileset.update(viewport(1))
      await finish(children)
      tileset.update(viewport(1))
      expect(tileset.tiles.filter(item => tileset.isTileVisible(item)).map(item => item.id).sort())
        .toEqual(children.map(item => item.id).sort())
    } finally {
      for (const resolve of pending.values()) resolve(null)
      tileset.finalize()
    }
  })

  it("shows current inferred connections on first paint and lets the operator hide both strokes", () => {
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.cache.manifest = {layout_version: worldTileKey.layout_version, zmax: 16}
    renderer.deck = {setProps: vi.fn()}
    const detailControl = vi.fn()
    renderer.detailHandlers = new Map([["god_view:set_topology_layers", detailControl]])
    const geometry = tile()
    geometry.edges[0].topologyClass = "inferred"
    const measured = overlay(geometry)
    expect(layers(geometry, measured, {inferred: true}).some(item => item.id.endsWith("-packets"))).toBe(false)
    renderer.render()
    for (const enabled of [null, false, true]) {
      if (enabled !== null) {
        renderer.setSceneControl("god_view:set_topology_layers", {layers: {inferred: enabled}})
        expect(detailControl).toHaveBeenLastCalledWith({layers: {inferred: enabled}})
      }
      const layer = renderer.deck.setProps.mock.lastCall[0].layers[0]
      const passes = layer.renderSubLayers({id: "inferred-tile", data: geometry}).filter(Boolean)
      const edges = passes.filter(item => /-edges$|-edge-mantle$/.test(item.id))
      expect(edges).toHaveLength(2)
      for (const edge of edges) {
        expect(edge.props.getWidth(null, {index: 0}) > 0).toBe(enabled !== false)
        expect(edge.props.getColor(null, {index: 0})[3] > 0).toBe(enabled !== false)
      }
      expect(passes.some(item => item.id.endsWith("-packets"))).toBe(false)
    }
  })

  it("coarsens a large orthographic viewport without omitting any of its coverage", () => {
    const layer = new WorldTileLayer({id: "coverage", maxZoom: 16})
    const tileset = new layer.props.TilesetClass({tileSize: 512, extent: [0, 0, 512, 512]})
    const viewport = new OrthographicViewport({width: 10000, height: 10000, target: [256, 256, 0], zoom: 8})
    const indices = tileset.getTileIndices({viewport, maxZoom: 16, minZoom: 0})
    expect(indices.length).toBeGreaterThan(0)
    expect(indices.length).toBeLessThanOrEqual(64)
    expect(new Set(indices.map(index => index.z)).size).toBe(1)
    const z = indices[0].z
    const width = 512 / 2 ** z
    const requested = new Set(indices.map(index => `${index.x}/${index.y}`))
    // The viewport covers [236.46875, 275.53125] on both world axes.
    for (let x = Math.floor(236.46875 / width); x <= Math.floor(275.53125 / width); x += 1) {
      for (let y = Math.floor(236.46875 / width); y <= Math.floor(275.53125 / width); y += 1) {
        expect(requested.has(`${x}/${y}`)).toBe(true)
      }
    }
  })

  it("reuses geometry attributes across health refreshes and animates only complete measured flow", () => {
    const geometry = tile()
    const firstOverlay = overlay(geometry)
    const first = layers(geometry, firstOverlay)
    const changed = overlay(geometry, {health: [[0, 1, 0, 1, 70000]]})
    const next = layers(geometry, changed)
    const nodeLayer = list => list.find(layer => layer.id.endsWith("-nodes"))
    expect(nodeLayer(next).props.data).toBe(nodeLayer(first).props.data)
    expect(nodeLayer(first).props.getFillColor(null, {index: 0})).toEqual([65, 195, 156, 240])
    expect(nodeLayer(next).props.getFillColor(null, {index: 0})).toEqual([245, 117, 88, 240])
    expect(nodeLayer(next).props.data.length).toBe(1) // The boundary endpoint is not a pickable device.
    const packets = first.find(layer => layer.id.endsWith("-packets"))
    expect(packets.props.periodsPerUnit).toBe(2 ** geometry.key.z / 1024)
    expect(packets.props.data.length).toBe(1)
    expect(Array.from(packets.props.data.attributes.instancePhase)).toEqual([0.25, 0.75])
    expect(Array.from(packets.props.data.attributes.instanceEndpoints)).toEqual([256, 0, 512, 256])
    const incomplete = overlay(geometry, {flows: [{selected: 89999, forward: measuredForward}]})
    expect(layers(geometry, incomplete).some(layer => layer.id.endsWith("-packets"))).toBe(false)
    expect(layers(geometry, {...firstOverlay, generation: 2}).some(layer => layer.id.endsWith("-packets"))).toBe(false)
  })

  it("draws dark ink and opaque packets on the light canvas", () => {
    const geometry = tile()
    const drawn = layers(geometry, overlay(geometry), {theme: "light"})
    const brightness = color => color[0] + color[1] + color[2]
    const nodes = drawn.find(layer => layer.id.endsWith("-nodes"))
    const edge = drawn.find(layer => layer.id.endsWith("-edges"))
    const packets = drawn.find(layer => layer.id.endsWith("-packets"))
    const dark = layers(geometry, overlay(geometry))
    // A light canvas needs darker, denser strokes than the glowing dark set.
    expect(brightness(nodes.props.getLineColor(null, {index: 0})))
      .toBeLessThan(brightness(dark.find(layer => layer.id.endsWith("-nodes")).props.getLineColor(null, {index: 0})))
    expect(edge.props.getColor(null, {index: 0})[3])
      .toBeGreaterThan(dark.find(layer => layer.id.endsWith("-edges")).props.getColor(null, {index: 0})[3])
    // Additive blending adds light, so packets would vanish on a light canvas.
    expect(packets.props.parameters).not.toEqual(dark.find(layer => layer.id.endsWith("-packets")).props.parameters)
    expect(brightness(packets.props.cyan)).toBeLessThan(brightness(dark.find(layer => layer.id.endsWith("-packets")).props.cyan))
  })

  it("requires Last known for retained links and never animates them", () => {
    const geometry = tile()
    geometry.edges[0].stale = true
    const telemetry = overlay(geometry)
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.cache.manifest = {layout_version: worldTileKey.layout_version, zmax: 16}
    renderer.deck = {setProps: vi.fn()}
    renderer.render()
    const check = (visible) => {
      const layer = renderer.deck.setProps.mock.lastCall[0].layers[0]
      const drawn = layers(geometry, telemetry, {inferred: layer.props.inferred, lastKnown: layer.props.lastKnown})
      expect(drawn.some(item => item.id.endsWith("-packets"))).toBe(false)
      const strokes = drawn.filter(item => /-edges$|-edge-mantle$/.test(item.id))
      expect(strokes).toHaveLength(2)
      for (const stroke of strokes) {
        const color = stroke.props.getColor(null, {index: 0})
        expect(color[3] > 0).toBe(visible)
        expect(stroke.props.getWidth(null, {index: 0}) > 0).toBe(visible)
        if (visible) expect(color.slice(0, 3)).toEqual([148, 163, 184])
      }
    }
    check(false)
    renderer.setSceneControl("god_view:set_topology_layers", {layers: {horizon_egress: true}})
    renderer.setSceneControl("god_view:set_topology_layers", {layers: {last_known: true, inferred: false}})
    expect(renderer.horizonEgressEnabled).toBe(true)
    expect(renderer.sceneControls.get("god_view:set_topology_layers").layers).toEqual({
      horizon_egress: true, last_known: true, inferred: false,
    })
    check(true)
    geometry.edges[0].topologyClass = "inferred"
    check(false)
    renderer.setSceneControl("god_view:set_topology_layers", {layers: {inferred: true}})
    check(true)
    renderer.setSceneControl("god_view:set_topology_layers", {layers: {last_known: false}})
    check(false)
  })

  it("forwards publication time, camera tier, and source counts", async () => {
    vi.useFakeTimers()
    const browser = new Window({url: "https://example.org/topology"})
    vi.stubGlobal("document", browser.document)
    const domNode = () => document.createElement("div")
    vi.stubGlobal("window", {location: {pathname: "/topology"}, addEventListener() {}, removeEventListener() {}})
    vi.stubGlobal("ResizeObserver", class {observe() {} disconnect() {}})
    vi.stubGlobal("MutationObserver", class {observe() {} disconnect() {}})
    vi.spyOn(luma, "createDevice").mockReturnValue(new Promise(() => {}))
    vi.spyOn(Deck.prototype, "_createAnimationLoop").mockReturnValue({start() {}, stop() {}, destroy() {}, setProps() {}})
    const handlers = new Map()
    const pushEvent = vi.fn()
    const renderer = new WorldMapRenderer(domNode(), pushEvent, (name, callback) => handlers.set(name, callback))
    vi.spyOn(renderer, "poll").mockResolvedValue()
    const visible = [{index: {z: 1, x: 0, y: 0}, content: {nodes: [{}, {}], edges: [{}], byteLength: 32}}]
    const title = () => renderer.panel.querySelector("h3").textContent
    const notes = () => [...renderer.panel.querySelectorAll("p, button:not([aria-label])")].map(node => node.textContent)
    let responseBody = null
    vi.stubGlobal("fetch", () => responseBody
      ? Promise.resolve({ok: true, headers: {get() { return null }}, arrayBuffer: async () => responseBody, body: null})
      : Promise.reject(new Error("stopped")))
    try {
      await renderer.mount()
      renderer.scheduleLocationUpdate = () => {}
      renderer.cache = {
        manifest: {
          layout_version: worldTileKey.layout_version, generation: 4, zmax: 16, node_count: 12, relation_count: 9,
          generated_at: "2026-03-01T00:00:00Z",
          pipeline_stats: {raw_links: 4, note: "unmeasured"},
        },
        setVisible() {}, prefetch() {},
      }
      renderer.overlays = {setVisible() {}, poll() {}}
      renderer.scheduleWatch = () => {}
      renderer.status = () => {}
      renderer.render = () => {}
      renderer.deviceType = "webgpu"
      renderer.viewportLoaded(visible)
      const payload = pushEvent.mock.calls.at(-1)[1]
      expect(payload.generated_at).toBe("2026-03-01T00:00:00Z")
      expect(payload.zoom_mode).toBe("auto")
      expect(payload.zoom_tier).toBe("global")
      expect(payload.pipeline_stats).toEqual({raw_links: 4})
      expect(payload.rendered_node_count).toBe(2)
      expect(payload.pipeline_stats.rendered_node_count).toBeUndefined()
      const select = mode => {
        handlers.get("god_view:set_zoom_mode")({mode})
        renderer.viewportLoaded(visible)
        return pushEvent.mock.calls.at(-1)[1]
      }
      expect(select("global")).toMatchObject({zoom_mode: "global", zoom_tier: "global"})
      expect(renderer.viewState.zoom).toBe(0)
      expect(select("regional")).toMatchObject({zoom_mode: "regional", zoom_tier: "regional"})
      expect(renderer.viewState.zoom).toBe(4)
      expect(select("local")).toMatchObject({zoom_mode: "local", zoom_tier: "local"})
      expect(renderer.viewState.zoom).toBe(10)
      renderer.viewState.zoom = 3
      renderer.viewportLoaded(visible)
      expect(pushEvent.mock.calls.at(-1)[1]).toMatchObject({zoom_mode: "local", zoom_tier: "regional"})
      renderer.viewState.zoom = 8
      renderer.viewportLoaded(visible)
      expect(pushEvent.mock.calls.at(-1)[1]).toMatchObject({zoom_mode: "local", zoom_tier: "local"})
      renderer.showHorizonEgressSelection({kind: "asn", asn: 64512, label: "Example Transit"})
      const {panel} = renderer
      let offset = 0
      Object.defineProperty(panel, "scrollTop", {
        get() { return offset },
        set(value) { if (!panel.hidden) offset = value },
      })
      panel.scrollTop = 120
      expect(panel.scrollTop).toBe(120)
      panel.querySelector('[aria-label="Close map popup"]').click()
      expect(panel.hidden).toBe(true)
      const pendingSelection = renderer.showSelection({kind: "device", label: "access", id: "sr:access"}, {layout_version: "layout", generation: "1", kind: "device", id: "sr:access"})
      expect(panel.hidden).toBe(false)
      expect(panel.scrollTop).toBe(0)
      expect(title()).toBe("access")
      await pendingSelection
      const json = value => {
        const bytes = new TextEncoder().encode(JSON.stringify(value))
        return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
      }
      const bundle = (id, extra) => json({details: {bundle: {id, relation_count: 2, ...extra}, scene: {kind: "bundle_members", id}}})
      responseBody = bundle("bundle:shared", {last_seen: "2020-01-01T00:00:00Z"})
      await renderer.showSelection({kind: "bundle", count: 2, stale: true, id: "bundle:shared"}, {layout_version: "layout", generation: "1", kind: "bundle", id: "bundle:shared"})
      expect(title()).toBe("2 relations · last known · 2020-01-01T00:00:00Z")
      expect(notes()).toEqual(["Selected topology connection", "last known · 2020-01-01T00:00:00Z", "Show members"])
      responseBody = bundle("bundle:mixed", {last_seen: null})
      await renderer.showSelection({kind: "bundle", count: 2, stale: true, id: "bundle:mixed"}, {layout_version: "layout", generation: "1", kind: "bundle", id: "bundle:mixed"})
      expect(title()).toBe("2 relations · last known")
      expect(notes()).toEqual(["Selected topology connection", "last known", "Show members"])
      responseBody = bundle("bundle:one", {relation_count: 1, last_seen: "2024-06-01T00:00:00Z"})
      await renderer.showSelection({kind: "bundle", count: 1, topologyClass: "inferred", id: "bundle:one"}, {layout_version: "layout", generation: "1", kind: "bundle", id: "bundle:one"})
      expect(title()).toBe("1 relation · inferred · 2024-06-01T00:00:00Z")
      expect(notes()).toEqual(["Selected topology connection", "2024-06-01T00:00:00Z", "Show members"])
      responseBody = json({details: {relation: {stale: true, last_seen: "2020-01-01T00:00:00Z"}, device: {label: "access"}}})
      await renderer.showSelection({kind: "device", label: "access", id: "sr:access"}, {layout_version: "layout", generation: "1", kind: "device", id: "sr:access"})
      expect(notes()).toEqual(["last known · 2020-01-01T00:00:00Z", "Open neighborhood", "Share device"])
      responseBody = json({details: {relation: {last_seen: "2024-02-01T00:00:00Z"}, device: {label: "fresh"}}})
      await renderer.showSelection({kind: "device", label: "fresh", id: "sr:fresh"}, {layout_version: "layout", generation: "1", kind: "device", id: "sr:fresh"})
      expect(notes()).toEqual(["2024-02-01T00:00:00Z", "Open neighborhood", "Share device"])
      responseBody = json({details: {relation: {}, device: {label: "current"}, scene: {kind: "device", id: "sr:neighborhood"}}})
      await renderer.showSelection({kind: "device", label: "current", id: "sr:current"}, {layout_version: "layout", generation: "1", kind: "device", id: "sr:current"})
      expect(notes()).toEqual(["Open neighborhood", "Share device"])
      const [open, share] = panel.querySelectorAll('[role="group"] button')
      expect(open.type).toBe("button")
      expect(share.type).toBe("button")
      const openScene = vi.spyOn(renderer, "openScene").mockResolvedValue()
      const shareDevice = vi.spyOn(renderer, "shareDevice").mockImplementation(() => {})
      open.click()
      expect(openScene).toHaveBeenCalledWith(expect.objectContaining({kind: "device", id: "sr:neighborhood"}))
      expect(shareDevice).not.toHaveBeenCalled()
      share.click()
      expect(shareDevice).toHaveBeenCalledWith("sr:current")
      expect(openScene).toHaveBeenCalledTimes(1)
    } finally {
      clearInterval(renderer.timer)
      await browser.happyDOM.close()
      vi.useRealTimers()
      vi.unstubAllGlobals()
      vi.restoreAllMocks()
    }
  })

  it("keeps graph classification stable when telemetry pages change or disappear", () => {
    const geometry = tile()
    let telemetry = overlay(geometry)
    const edgeLayer = () => layers(geometry, telemetry, {inferred: false}).find(layer => layer.id.endsWith("-edges"))
    expect(edgeLayer().props.getWidth(null, {index: 0})).toBe(1.5)
    geometry.edges[0].topologyClass = "endpoints"
    expect(edgeLayer().props.getWidth(null, {index: 0})).toBe(1.5 * 0.74)
    geometry.edges[0].topologyClass = "inferred"
    expect(edgeLayer().props.getWidth(null, {index: 0})).toBe(0)
    for (const layer of layers(geometry, telemetry, {inferred: false}).filter(item => /-edges$|-edge-mantle$/.test(item.id))) {
      expect(layer.props.getColor(null, {index: 0})[3]).toBe(0)
    }
    telemetry = overlay(geometry, {flows: [{selected: 1, forward: measuredForward}]})
    expect(edgeLayer().props.getWidth(null, {index: 0})).toBe(0)
    const unavailable = layers(geometry, null, {inferred: false}).find(layer => layer.id.endsWith("-edges"))
    expect(unavailable.props.getWidth(null, {index: 0})).toBe(0)
  })

  it.each(["forward", "reverse"])("keeps the %s packet lane when its peer only reports octets", side => {
    const geometry = tile()
    const packets = {status: "partial", animate: true, observed_packets_per_second: 7}
    const octets = {status: "unknown", animate: true, observed_octets_per_second: 160}
    const weights = (packetSide, byteSide) => {
      const flow = side === "forward" ? {forward: packetSide, reverse: byteSide} : {forward: byteSide, reverse: packetSide}
      const telemetry = overlay(geometry, {flows: [flow]})
      const layer = layers(geometry, telemetry).find(item => item.id.endsWith("-packets"))
      return Array.from(layer.props.data.attributes.instanceFlow).slice(1, 3)
    }

    // Different units cannot establish a rate ratio. Both directions still have traffic.
    expect(weights(packets, octets)).toEqual([0.5, 0.5])
    expect(weights({...packets, observed_octets_per_second: 480}, octets))
      .toEqual(side === "forward" ? [0.75, 0.25] : [0.25, 0.75])
    expect(weights(packets, {...octets, animate: false})).toEqual(side === "forward" ? [1, 0] : [0, 1])
  })

  it("retains lane shares when a tile reports less than one packet per second", () => {
    const geometry = tile()
    const forward = {...measuredForward, packets_per_second: 0.125}
    const reverse = {...measuredForward, packets_per_second: 0.375}
    for (const [flow, expected] of [[{forward}, [1, 0]], [{reverse}, [0, 1]], [{forward, reverse}, [0.25, 0.75]]]) {
      const packets = layers(geometry, overlay(geometry, {flows: [flow]})).find(layer => layer.id.endsWith("-packets"))
      expect(Array.from(packets.props.data.attributes.instanceFlow.slice(1, 3))).toEqual(expected)
    }
  })

  it("keeps canonical packet seeds across tile segments despite local row reordering", () => {
    const geometry = tile()
    const first = layers(geometry, overlay(geometry)).find(layer => layer.id.endsWith("-packets")).props.data
    const other = {...tile(), edges: [{...geometry.edges[0], start: 0.75, end: 1}]}
    // An unmeasured edge preceding the clipped edge must not change its phase seed.
    other.edges.unshift({...other.edges[0], id: "invented-unmeasured-relation", index: 1})
    const second = layers(other, overlay(geometry)).find(layer => layer.id.endsWith("-packets")).props.data
    expect(second.attributes.instanceShape[3]).toBe(first.attributes.instanceShape[3])
    expect(Array.from(second.attributes.instancePhase)).toEqual([0.75, 1])
  })

  it.each([
    {status: "partial", animate: true, observed_packets_per_second: 17, packets_per_second: null},
    {status: "unknown", animate: true, packets_per_second: null, octets_per_second: 250},
    {status: "partial", animate: true, observed_octets_per_second: 250, octets_per_second: null},
  ])("renders directional measured traffic without requiring a complete packet total: %j", direction => {
    const geometry = tile()
    const telemetry = overlay(geometry, {flows: [{forward: direction}]})
    const packets = layers(geometry, telemetry).find(layer => layer.id.endsWith("-packets"))
    expect(packets?.props.data.length).toBe(1)
    expect(Array.from(packets.props.data.attributes.instanceFlow).slice(1, 3)).toEqual([1, 0])

    const stopped = overlay(geometry, {flows: [{forward: {...direction, animate: false}}]})
    expect(layers(geometry, stopped).some(layer => layer.id.endsWith("-packets"))).toBe(false)
  })
})
