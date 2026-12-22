import {Window} from "happy-dom"
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"
import WorldMapRenderer from "./WorldMapRenderer"
import {decodeWorldTile} from "./world_tile_decode"
import {decodeWorldOverlay} from "./world_overlay_frame"
import {worldTileIpc, worldTileKey} from "./fixtures/world_tile_ipc"
import {telemetryFrame} from "./fixtures/world_overlay_frame"
import {tileId} from "./world_tile_cache"
import {buildWorldEdgeSummary} from "./world_edge_tooltip"

vi.mock("../GodViewRenderer", () => ({default: class {}}))

function sampleTile() {
  return {...decodeWorldTile(worldTileIpc(), worldTileKey), generation: 1}
}

function deviceTile() {
  return {
    ...decodeWorldTile(worldTileIpc({
      nodes: [
        {x: 0, y: 0, label: "edge-rtr-01", details: {id: "sr:edge-rtr-01", type: "device", cluster_member_count: 1}},
        {x: 65535, y: 65535, label: "AS64512", details: {id: "asn:64512", type: "device", cluster_member_count: 1}},
      ],
      metadata: {device_count: 2},
    }), worldTileKey),
    generation: 1,
  }
}

function sampleOverlay(geometry, flows) {
  return decodeWorldOverlay(
    telemetryFrame(geometry, {
      complete: true,
      health: [[70000, 0, 0, 70000, 70000]],
      flows,
    }),
    geometry,
  )
}

function jsonResponse(payload) {
  const bytes = new TextEncoder().encode(JSON.stringify(payload))
  const buffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
  return new globalThis.Response(buffer, {
    status: 200,
    headers: {"content-type": "application/json"},
  })
}

beforeEach(() => {
  vi.stubGlobal("window", {
    location: {origin: "https://example.test", pathname: "/topology"},
    addEventListener() {},
    removeEventListener() {},
  })
})

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
})

describe("world atlas edge hover tooltip and connection panel", () => {
  it("shows endpoints, link type, and live measured rate instead of bare relation counts", () => {
    const geometry = sampleTile()
    const edge = {...geometry.edges[0], kind: "bundle"}
    const srcLabel = geometry.nodes[edge.source].label
    const dstLabel = geometry.nodes[edge.target].label
    const overlay = sampleOverlay(geometry, [
      {
        forward: {status: "measured", animate: true, packets_per_second: 400, octets_per_second: 375_000},
        reverse: {status: "measured", animate: true, packets_per_second: 100, octets_per_second: 125_000},
      },
    ])

    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.overlays.entries.set(tileId(geometry.key), overlay)
    renderer.bitmapQuery = {kind: "filtered"}

    const tip = renderer.worldTooltip({object: edge, sourceTile: {content: geometry}, x: 120, y: 80})
    expect(tip.html).toContain(`${srcLabel} ↔ ${dstLabel}`)
    expect(tip.html).not.toContain("1 relation")
    expect(tip.html).toContain("Physical Link")
    expect(tip.html).toContain("4.0 Mbps · 500 pps")
    expect(tip.html).toContain("↑ 3.0 Mbps · ↓ 1.0 Mbps")
    expect(tip.style.pointerEvents).toBe("none")

    // Stale and inferred links suppress live rate and label themselves explicitly.
    const staleInferred = {...edge, topologyClass: "inferred", stale: true}
    const staleTip = renderer.worldTooltip({object: staleInferred, sourceTile: {content: geometry}, x: 120, y: 80})
    expect(staleTip.html).toContain("Inferred L2 · Last known")
    expect(staleTip.html).not.toContain("Mbps")
    expect(staleTip.html).not.toContain("pps")

    // Multi-link bundles include the link count alongside endpoints and escape HTML in labels.
    geometry.nodes[edge.source].label = "edge<rtr>&1"
    const bundleTip = renderer.worldTooltip({
      object: {...edge, count: 3},
      sourceTile: {content: geometry},
      x: 120,
      y: 80,
    })
    expect(bundleTip.html).toContain("edge&lt;rtr&gt;&amp;1 ↔")
    expect(bundleTip.html).toContain("3 links")
    renderer.destroy()
  })

  it("shows Horizon egress metadata immediately on hover for external links", () => {
    const geometry = deviceTile()
    const edge = {...geometry.edges[0], kind: "bundle", topologyClass: "external"}
    const srcId = geometry.nodes[edge.source].id
    const dstId = geometry.nodes[edge.target].id

    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.bitmapQuery = {kind: "filtered"}
    renderer.setSceneControl("god_view:set_topology_layers", {layers: {horizon_egress: true}})
    renderer.setSceneControl("god_view:horizon_egress_data", {
      egress_devices: [
        {id: srcId, label: "edge-rtr-01", if_name: "eth9", egress_source: "manual", port_speed_mbps: 1000},
      ],
      external_nodes: [
        {id: dstId, kind: "ASN", asn: 64512, label: "Example Transit", health: "healthy"},
      ],
      edges: [
        {
          src_id: srcId,
          dst_id: dstId,
          kind: "EGRESSES_TO",
          if_name: "eth9",
          egress_source: "manual",
          egress_primary: true,
          port_speed_mbps: 1000,
          health: "healthy",
          avg_rtt_us: null,
          loss_pct: null,
        },
      ],
    })

    const tip = renderer.worldTooltip({object: edge, sourceTile: {content: geometry}, x: 50, y: 60})
    expect(tip.html).toContain("Internet Egress")
    expect(tip.html).toContain("AS64512 · Example Transit")
    expect(tip.html).toContain("1 Gbps")
    expect(tip.html).toContain("eth9")
    expect(tip.html).toContain("manual (primary)")
    expect(tip.html).toContain("healthy")
    expect(tip.html).not.toContain("0us")
    expect(tip.html).not.toContain("0.0%")
    renderer.destroy()
  })

  it("names off-tile endpoints from relation detail and never shows the boundary portal id", () => {
    const portalId = "boundary:00000000-0000-4000-8000-000000000478/1/4170000000000000/4059000000000000"
    const geometry = {
      nodes: [
        {id: "sr:edge-rtr-01", kind: "device", count: 1, index: 0, label: "edge-rtr-01"},
        {id: portalId, kind: "boundary", count: 0, index: 1, label: ""},
      ],
    }
    const object = {id: "bundle:seam", kind: "bundle", index: 0, source: 0, target: 1, count: 1, topologyClass: "external"}
    const horizonData = {
      egress_devices: [{id: "sr:edge-rtr-01", label: "edge-rtr-01", if_name: "eth9"}],
      external_nodes: [{id: "asn:64512", kind: "ASN", asn: 64512, label: "Example Transit", health: "healthy"}],
      edges: [{src_id: "sr:edge-rtr-01", dst_id: "asn:64512", if_name: "eth9", port_speed_mbps: 1000}],
    }
    const relation = target => ({
      topology_class: "external",
      source_id: "sr:edge-rtr-01",
      source_label: "edge-rtr-01",
      target_id: target,
      target_label: `${target}.example.com`,
    })
    const summary = (count, relations) => buildWorldEdgeSummary({
      object: {...object, count},
      geometry,
      horizonData,
      detail: relations && {bundle: {relation_count: count, target: geometry.nodes[1], relations}},
    })

    expect(summary(1, null).title).toBe("edge-rtr-01 ↔ Off-tile endpoint")

    const resolved = summary(1, [relation("asn:64512")])
    expect(resolved.title).toBe("edge-rtr-01 ↔ AS64512 · Example Transit")
    expect(resolved.rows).toContainEqual({label: "Speed", value: "1 Gbps"})
    expect(resolved.rows).toContainEqual({label: "Interface", value: "eth9"})

    expect(summary(1, [relation("host02")]).title).toBe("edge-rtr-01 ↔ host02.example.com")
    // One portal can carry links to several devices, so neither is the endpoint.
    expect(summary(2, [relation("host02"), relation("host03")]).title).toBe("edge-rtr-01 ↔ Off-tile endpoint · 2 links")
    expect(summary(9, [relation("host02")]).title).toBe("edge-rtr-01 ↔ Off-tile endpoint · 9 links")
  })

  it.each([
    ["repeated pairs that are all shown", 4, [1, 1, 2, 2], "eth1 ↔ eth1, eth2 ↔ eth2"],
    ["unsampled links behind one pair", 10, [1, 1, 1, 1], "eth1 ↔ eth1 (+6 more)"],
    ["hidden pairs and unsampled links", 10, [1, 2, 3, 4], "eth1 ↔ eth1, eth2 ↔ eth2 (+8 more)"],
  ])("counts remaining interfaces for %s", (_name, count, ports, value) => {
    const relations = ports.map(port => ({source_if_name: `eth${port}`, target_if_name: `eth${port}`}))
    const {rows} = buildWorldEdgeSummary({object: {kind: "bundle", count}, detail: {bundle: {relation_count: count, relations}}})
    expect(rows).toContainEqual({label: "Interfaces", value})
  })

  describe("bundle attributes", () => {
    const seen = "2026-01-02T03:04:05Z"
    const tunnel = {topology_class: "logical", role: "wireguard", evidence_class: "direct-logical", last_seen: seen}
    const summary = (count, relations, last_seen = null) => {
      const {rows} = buildWorldEdgeSummary({
        object: {kind: "bundle", count, topologyClass: relations[0].topology_class},
        detail: {bundle: {relation_count: count, last_seen, relations}},
      })
      return Object.fromEntries(rows.map(row => [row.label, row.value]))
    }

    it("omits the observation time when members disagree on it", () => {
      const members = [tunnel, {...tunnel, last_seen: "2026-01-01T00:00:00Z"}]
      expect(summary(2, members)).not.toHaveProperty("Last seen")
      expect(summary(2, [tunnel, tunnel], seen)["Last seen"]).toBe(seen)
    })

    it.each([
      ["every member is a tunnel", 2, [tunnel, tunnel], "WireGuard Tunnel"],
      ["only some members are tunnels", 2, [tunnel, {...tunnel, role: null}], "Logical Link · Direct logical"],
      ["some members were not sampled", 5, [tunnel, tunnel], "Logical Link"],
      ["members have different evidence", 2, [
        {topology_class: "endpoints", evidence_class: "direct-physical"},
        {topology_class: "endpoints", evidence_class: "endpoint-attachment"},
      ], "Endpoint Link"],
      ["evidence spellings mean the same thing", 2, [
        {topology_class: "endpoints", evidence_class: "direct"},
        {topology_class: "endpoints", evidence_class: "direct-physical"},
      ], "Endpoint Link · Direct physical"],
    ])("labels the type when %s", (_name, count, relations, type) => {
      expect(summary(count, relations).Type).toBe(type)
    })

    it("says how many links a speed covers when some are unknown", () => {
      const gigabit = {...tunnel, speed_bps: 1_000_000_000}
      expect(summary(2, [gigabit, gigabit]).Speed).toBe("1 Gbps")
      expect(summary(10, [gigabit, gigabit, tunnel]).Speed).toBe("1 Gbps (2 of 10 links)")
    })
  })

  it.each([
    ["the camera moves", renderer => renderer.setView({target: [1, 1, 0], zoom: 2})],
    ["a topology layer toggles", renderer => renderer.setSceneControl("god_view:set_topology_layers", {layers: {horizon_egress: true}})],
  ])("does not restore a tooltip after %s during the detail fetch", async (_name, change) => {
    vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout"]})
    const geometry = sampleTile()
    let respond
    vi.stubGlobal("fetch", vi.fn(() => new Promise(resolve => {respond = resolve})))
    const setTooltip = vi.fn()
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.deck = {
      widgetManager: {getWidgets: () => [{id: "default-tooltip", setTooltip}], getCanvasBounds: () => ({x: 0, y: 0})},
      setProps() {},
      finalize() {},
    }
    vi.spyOn(renderer, "render").mockImplementation(() => {})
    vi.spyOn(renderer, "scheduleLocationUpdate").mockImplementation(() => {})

    renderer.worldTooltip({object: {...geometry.edges[0], kind: "bundle"}, sourceTile: {content: geometry}, x: 10, y: 20})
    await vi.advanceTimersByTimeAsync(150)
    expect(respond).toBeTypeOf("function")
    change(renderer)
    respond(jsonResponse({details: {bundle: {relation_count: 1, relations: []}}}))
    await vi.advanceTimersByTimeAsync(50)
    expect(setTooltip).not.toHaveBeenCalled()
    renderer.destroy()
  })

  it("debounces hover detail fetches, updates the deck tooltip in place, caches, and aborts on hover-out", async () => {
    vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout"]})
    const geometry = sampleTile()
    const edge = {...geometry.edges[0], kind: "bundle"}
    const fetcher = vi.fn().mockImplementation(async () =>
      jsonResponse({
        details: {
          bundle: {
            id: edge.id,
            relation_count: 1,
            relations: [
              {
                id: "rel:uplink-1",
                topology_class: "backbone",
                evidence_class: "direct-physical",
                source_if_name: "eth10",
                source_if_index: 10,
                target_if_name: "0/8",
                target_if_index: 8,
                speed_bps: 1_000_000_000,
                stale: false,
                last_seen: null,
              },
            ],
          },
        },
      }),
    )
    vi.stubGlobal("fetch", fetcher)

    const setTooltip = vi.fn()
    const renderer = new WorldMapRenderer({}, vi.fn(), vi.fn())
    renderer.deck = {
      widgetManager: {getWidgets: () => [{id: "default-tooltip", setTooltip}], getCanvasBounds: () => ({x: 0, y: 0})},
      finalize() {},
    }

    // Hovering off before debounce expires cancels the request.
    renderer.worldTooltip({object: edge, sourceTile: {content: geometry}, x: 10, y: 20})
    renderer.worldTooltip({object: null})
    await vi.advanceTimersByTimeAsync(200)
    expect(fetcher).not.toHaveBeenCalled()

    // Sustained hover fetches once and updates the active tooltip in place.
    const initial = renderer.worldTooltip({object: edge, sourceTile: {content: geometry}, x: 40, y: 55})
    expect(initial.html).toContain("Physical Link")
    expect(initial.html).not.toContain("eth10")

    await vi.advanceTimersByTimeAsync(150)
    expect(fetcher).toHaveBeenCalledTimes(1)
    expect(setTooltip).toHaveBeenCalledTimes(1)
    const [updatedTip, tipX, tipY] = setTooltip.mock.calls[0]
    expect(tipX).toBe(40)
    expect(tipY).toBe(55)
    expect(updatedTip.html).toContain("1 Gbps")
    expect(updatedTip.html).toContain("eth10 ↔ 0/8")

    // Re-hovering the same edge uses the cache without issuing another network request.
    const cached = renderer.worldTooltip({object: edge, sourceTile: {content: geometry}, x: 42, y: 58})
    expect(cached.html).toContain("1 Gbps")
    expect(cached.html).toContain("eth10 ↔ 0/8")
    await vi.advanceTimersByTimeAsync(200)
    expect(fetcher).toHaveBeenCalledTimes(1)
    renderer.destroy()
  })

  it("renders enriched connection metadata in the click selection panel", async () => {
    const browser = new Window({url: "https://example.test/topology"})
    vi.stubGlobal("window", browser.window)
    vi.stubGlobal("document", browser.document)
    const geometry = sampleTile()
    const edge = {...geometry.edges[0], kind: "bundle"}
    const srcLabel = geometry.nodes[edge.source].label
    const dstLabel = geometry.nodes[edge.target].label
    const fetcher = vi.fn().mockResolvedValue(
      jsonResponse({
        details: {
          bundle: {
            id: edge.id,
            relation_count: 1,
            source: geometry.nodes[edge.source],
            target: geometry.nodes[edge.target],
            relations: [
              {
                id: "rel:uplink-1",
                topology_class: "logical",
                role: "wireguard",
                evidence_class: "direct-logical",
                source_if_name: "wg0",
                target_if_name: "wg0",
                speed_bps: 2_500_000_000,
                stale: false,
                last_seen: null,
              },
            ],
          },
          scene: {kind: "bundle_members", id: edge.id},
        },
      }),
    )
    vi.stubGlobal("fetch", fetcher)

    const root = browser.document.createElement("div")
    const renderer = new WorldMapRenderer(root, vi.fn(), vi.fn())
    renderer.toolbar = browser.document.createElement("div")
    renderer.panel = browser.document.createElement("div")
    renderer.canvas = browser.document.createElement("canvas")
    root.append(renderer.toolbar, renderer.panel, renderer.canvas)

    try {
      await renderer.showSelection(
        edge,
        {...geometry.key, generation: geometry.generation, tile_revision: geometry.revision, kind: "bundle", id: edge.id},
        {geometry},
      )
      expect(renderer.panel.querySelector("h3").textContent).toBe(`${srcLabel} ↔ ${dstLabel}`)
      expect(renderer.panel.textContent).toContain("WireGuard Tunnel")
      expect(renderer.panel.textContent).toContain("2.5 Gbps")
      expect(renderer.panel.textContent).toContain("wg0 ↔ wg0")
      expect(renderer.panel.textContent).not.toContain("Selected topology connection")
    } finally {
      renderer.destroy()
      await browser.happyDOM.close()
    }
  })
})
