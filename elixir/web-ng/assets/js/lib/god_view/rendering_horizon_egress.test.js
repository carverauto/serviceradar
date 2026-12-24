// @vitest-environment happy-dom
import {describe, expect, it, vi} from "vitest"
import {LineLayer, ScatterplotLayer, TextLayer} from "@deck.gl/layers"

import {bindApi, createStateBackedContext} from "./api_helpers"
import {
  buildHorizonEgressGraphLayout,
  formatHorizonHealthSources,
  formatLossPct,
  formatPortSpeedMbps,
  formatRttUs,
  horizonDeviceClusterKey,
  horizonEdgeColor,
  horizonEdgeHealth,
  horizonEdgePathLabel,
  horizonEntityBadges,
  horizonInspectUrl,
  horizonSeverity,
  horizonTierClusterKey,
  selectVisibleHorizonLabels,
} from "./horizon_egress_shared"
import {godViewRenderingHorizonEgressMethods} from "./rendering_horizon_egress_methods"
import {godViewRenderingGraphCoreMethods} from "./rendering_graph_core_methods"
import {godViewRenderingSelectionMethods} from "./rendering_selection_methods"
import {godViewRenderingTooltipMethods} from "./rendering_tooltip_methods"
import {godViewLifecycleDomSetupMethods} from "./lifecycle_dom_setup_methods"
import {godViewLifecycleBootstrapEventLayerMethods} from "./lifecycle_bootstrap_event_layer_methods"
import {visualForTheme} from "./lifecycle_bootstrap_state_defaults_methods"
import WorldMapRenderer from "./WorldMapRenderer"
import {decodeWorldTile, WORLD_EXTENT, WORLD_TILE_SIZE} from "./world_tile_decode"
import {worldTileIpc, worldTileKey} from "./fixtures/world_tile_ipc"

vi.mock("../GodViewRenderer", () => ({default: class {}}))
vi.mock("./topology_deck", () => ({
  TopologyDeck: class {
    constructor(props) {
      this.props = props
    }
    setProps() {}
    finalize() {}
  },
}))

function sampleEgressPayload() {
  return {
    max_hops: 1,
    truncated: false,
    egress_devices: [
      {
        id: "sr:edge-rtr-01",
        kind: "Device",
        label: "edge-rtr-01",
        ip: "192.0.2.1",
        if_name: "et-0/0/0",
        if_index: 12,
        egress_source: "bmp",
        port_speed_mbps: 10000,
      },
    ],
    external_nodes: [
      {
        id: "asn:64512",
        kind: "ASN",
        label: "Example Transit",
        asn: 64512,
        region: "us-east",
        rpki_state: "valid",
        rtbh_active: true,
        outage_state: "confirmed_outage",
        port_speed_mbps: 100000,
        health: "down",
        has_bmp_session_data: true,
        last_transition_at: "2026-11-27T12:15:00Z",
        health_sources: [
          {
            kind: "bmp",
            state: "down",
            live_count: 1,
            up_count: 0,
            down_count: 1,
            total_count: 1,
            last_transition_at: "2026-11-27T12:15:00Z",
          },
          {kind: "horizon_outage", state: "confirmed_outage"},
        ],
      },
      {
        id: "asn:64513",
        kind: "ASN",
        label: "Backup Transit",
        asn: 64513,
        outage_state: "confirmed_outage",
        health: "degraded",
        has_bmp_session_data: false,
        health_sources: [{kind: "horizon_outage", state: "confirmed_outage"}],
      },
      // Nodes beyond upstream ASN must never be drawn by Atlas
      {
        id: "198.51.100.0/24",
        kind: "Prefix",
        label: "198.51.100.0/24",
        asn: 64512,
      },
      {
        id: "ixp:iad-01",
        kind: "IXP",
        label: "Example IXP",
      },
      {
        id: "saas:cloud-app-east",
        kind: "SaasTarget",
        label: "Example SaaS East",
        outage_state: "up",
      },
      {
        id: "vantage:probe-01",
        kind: "Vantage",
        label: "Horizon Probe 1",
      },
      {
        id: "asn:64599",
        kind: "ASN",
        label: "Second Hop Provider",
        asn: 64599,
      },
    ],
    edges: [
      {
        src_id: "sr:edge-rtr-01",
        dst_id: "asn:64512",
        kind: "EGRESSES_TO",
        border_asn: 64512,
        egress_source: "bmp",
        egress_primary: true,
        if_name: "et-0/0/0",
        port_speed_mbps: 10000,
        avg_rtt_us: 4200,
        loss_pct: 0.0,
        health: "down",
        bmp_state: "down",
        has_bmp_session_data: true,
        last_transition_at: "2026-11-27T12:15:00Z",
        health_sources: [
          {
            kind: "bmp",
            state: "down",
            live_count: 1,
            up_count: 0,
            down_count: 1,
            total_count: 1,
            last_transition_at: "2026-11-27T12:15:00Z",
          },
          {kind: "horizon_outage", state: "confirmed_outage"},
        ],
      },
      {
        src_id: "sr:edge-rtr-01",
        dst_id: "asn:64512",
        kind: "EGRESSES_TO",
        border_asn: 64512,
        egress_source: "bmp",
        egress_primary: true,
        if_name: "et-0/0/1",
        port_speed_mbps: 10000,
        health: "degraded",
        bmp_state: "partial",
        has_bmp_session_data: true,
        last_transition_at: "2026-11-27T12:10:00Z",
        health_sources: [
          {
            kind: "bmp",
            state: "partial",
            live_count: 2,
            up_count: 1,
            down_count: 1,
            total_count: 2,
            last_transition_at: "2026-11-27T12:10:00Z",
          },
        ],
      },
      {
        src_id: "sr:edge-rtr-01",
        dst_id: "asn:64513",
        kind: "EGRESSES_TO",
        border_asn: 64513,
        egress_source: "manual",
        egress_primary: false,
        if_name: "et-0/0/2",
        port_speed_mbps: 10000,
        health: "degraded",
        bmp_state: "none",
        has_bmp_session_data: false,
        health_sources: [{kind: "horizon_outage", state: "confirmed_outage"}],
      },
      // Beyond-upstream edges must not be drawn in Atlas
      {src_id: "asn:64599", dst_id: "asn:64512", kind: "AS_REL_PROVIDER"},
      {src_id: "asn:64512", dst_id: "ixp:iad-01", kind: "IXP_MEMBER"},
      {src_id: "asn:64512", dst_id: "saas:cloud-app-east", kind: "ANYCAST_SERVES"},
      {src_id: "sr:edge-rtr-01", dst_id: "198.51.100.0/24", kind: "INTERFACE_PREFIX"},
    ],
  }
}

describe("horizon_egress_shared & rendering_horizon_egress_methods", () => {
  it("formats port speeds, health badges, health sources, and /dashboards/horizon drill-down URLs", () => {
    expect(formatPortSpeedMbps(10000)).toBe("10G")
    expect(formatPortSpeedMbps(100000)).toBe("100G")
    expect(formatPortSpeedMbps(2500)).toBe("2.5G")
    expect(formatPortSpeedMbps(500)).toBe("500M")

    expect(
      horizonEntityBadges({
        health: "down",
        outage_state: "confirmed_outage",
        rpki_state: "invalid",
        rtbh_active: true,
        port_speed_mbps: 100000,
      }),
    ).toEqual(["[DOWN]", "[OUTAGE]", "[RPKI INVALID]", "[RTBH]", "100G"])

    expect(horizonEntityBadges({outage_state: "uncertain"})).toEqual([])
    expect(horizonEntityBadges({outage_state: "up"})).toEqual([])

    expect(horizonEdgeHealth({outage_state: "confirmed_outage"})).toBe("degraded")
    expect(horizonEdgeHealth({outage_state: "up"})).toBe("unknown")
    expect(horizonEdgeHealth({outage_state: "uncertain"})).toBe("unknown")

    expect(horizonSeverity({outage_state: "confirmed_outage"})).toBe("outage")
    expect(horizonSeverity({outage_state: "up"})).toBe("healthy")
    expect(horizonSeverity({outage_state: "uncertain"})).toBe("neutral")

    expect(
      horizonEdgePathLabel({
        src_id: "sr:edge-rtr-01",
        dst_id: "asn:64512",
        if_name: "et-0/0/0",
        srcNode: {label: "edge-rtr-01"},
        dstNode: {kind: "ASN", asn: 64512, label: "Example Transit"},
      }),
    ).toBe("edge-rtr-01 → et-0/0/0 → AS64512 · Example Transit")

    expect(
      formatHorizonHealthSources({
        health: "degraded",
        has_bmp_session_data: false,
        health_sources: [{kind: "horizon_outage", state: "confirmed_outage"}],
      }),
    ).toEqual(["Horizon upstream outage: confirmed_outage", "No BGP session data available"])

    expect(
      horizonInspectUrl({id: "asn:64512", kind: "ASN", asn: 64512}),
    ).toBe("/dashboards/horizon#tab=bgp_sankey&origin_asn=64512")

    expect(
      horizonInspectUrl({id: "198.51.100.0/24", kind: "Prefix", asn: 64512}),
    ).toBe("/dashboards/horizon#tab=bgp_sankey&origin_asn=64512&prefix=198.51.100.0%2F24")

    expect(horizonEdgeColor({health: "down"}).slice(0, 3)).toEqual([255, 42, 122])
    expect(horizonEdgeColor({health: "degraded"}).slice(0, 3)).toEqual([255, 154, 0])
    expect(horizonEdgeColor({health: "healthy"}).slice(0, 3)).toEqual([0, 230, 118])
    expect(horizonEdgeColor({health: "unknown"}).slice(0, 3)).toEqual([148, 163, 184])
  })

  it("does not coerce null/undefined/empty avg_rtt_us or loss_pct to 0us / 0.0%", () => {
    expect(formatRttUs(null)).toBe("")
    expect(formatRttUs(undefined)).toBe("")
    expect(formatRttUs("")).toBe("")
    expect(formatRttUs("   ")).toBe("")
    expect(formatRttUs(0)).toBe("0us")
    expect(formatRttUs(4200)).toBe("4.2ms")

    expect(formatLossPct(null)).toBe("")
    expect(formatLossPct(undefined)).toBe("")
    expect(formatLossPct("")).toBe("")
    expect(formatLossPct("   ")).toBe("")
    expect(formatLossPct(0)).toBe("0.0%")
    expect(formatLossPct(4.5)).toBe("4.5%")
  })

  it("renders only router -> egress interface -> upstream ASN (no nodes beyond upstream) with one edge per (interface, ASN)", () => {
    const internalNodes = [
      {id: "sr:edge-rtr-01", position: [120, 200, 0], details: {device_uid: "sr:edge-rtr-01"}},
      {id: "sr:core-sw-01", position: [280, 320, 0], details: {device_uid: "sr:core-sw-01"}},
    ]

    const layout = buildHorizonEgressGraphLayout(sampleEgressPayload(), internalNodes, {
      mode: "cartesian",
    })

    // Only the two directly connected upstream ASNs are drawn (no Prefix, IXP, SaaS, Vantage, or 2nd-hop ASN).
    expect(layout.nodes.map((n) => n.id).sort()).toEqual(["asn:64512", "asn:64513"])
    // All 3 per-interface edges render (et-0/0/0 -> 64512, et-0/0/1 -> 64512, et-0/0/2 -> 64513).
    expect(layout.edges).toHaveLength(3)
    expect(layout.edges.map((e) => `${e.if_name}:${e.dst_id}:${e.health}`).sort()).toEqual([
      "et-0/0/0:asn:64512:down",
      "et-0/0/1:asn:64512:degraded",
      "et-0/0/2:asn:64513:degraded",
    ])
    expect(layout.pulseNodes.map((n) => n.id)).toEqual(["asn:64512"])

    for (const node of layout.nodes) {
      expect(node.position[1]).toBeLessThan(200)
      expect(node.hopDepth).toBe(1)
    }

    const asnNode = layout.nodes.find((n) => n.id === "asn:64512")
    expect(asnNode.labelText).toContain("[DOWN]")
    expect(asnNode.labelText).toContain("[OUTAGE]")
    expect(asnNode.labelText).toContain("100G")

    const state = {
      topologyLayers: {backbone: true, inferred: false, endpoints: true, mtr_paths: true, horizon_egress: true},
      horizonEgressData: sampleEgressPayload(),
      selectedHorizonEntity: null,
      hoveredHorizonKey: null,
      animationPhase: 0.25,
      visual: visualForTheme("dark"),
    }
    const ctx = createStateBackedContext(state, {})
    Object.assign(ctx, bindApi(ctx, godViewRenderingHorizonEgressMethods))

    const layers = ctx.buildHorizonEgressLayers(internalNodes)
    expect(layers.map((l) => l.id)).toEqual([
      "god-view-horizon-egress-edges",
      "god-view-horizon-egress-pulse",
      "god-view-horizon-egress-nodes-halo",
      "god-view-horizon-egress-nodes-ring",
      "god-view-horizon-egress-nodes",
      "god-view-horizon-egress-labels",
    ])
    expect(layers[0]).toBeInstanceOf(LineLayer)
    expect(layers[0].props.pickable).toBe(true)
    expect(layers[1]).toBeInstanceOf(ScatterplotLayer)
    expect(layers[5]).toBeInstanceOf(TextLayer)

    // Graceful empty when disabled or unmatched
    state.topologyLayers.horizon_egress = false
    expect(ctx.buildHorizonEgressLayers(internalNodes)).toEqual([])
    state.topologyLayers.horizon_egress = true
    expect(ctx.buildHorizonEgressLayers([{id: "sr:unrelated", position: [0, 0, 0]}])).toEqual([])
  })

  it("renders BMP session down with transition time and Horizon-only 'No BGP session data available' in tooltips and inspector", () => {
    const details = {
      className: "hidden",
      innerHTML: "",
      textContent: "",
      style: {},
      classList: {
        add(name) {
          if (!details.className.split(" ").includes(name)) details.className = `${details.className} ${name}`.trim()
        },
        remove(name) {
          details.className = details.className.split(" ").filter((t) => t && t !== name).join(" ")
        },
        contains(name) {
          return details.className.split(" ").includes(name)
        },
      },
    }
    const state = {
      details,
      el: {dataset: {timezone: "Etc/UTC"}},
      lastGraph: {nodes: []},
      selectedNodeIndex: null,
      selectedEdgeKey: null,
      selectedHorizonEntity: null,
      hoveredEdgeKey: null,
      hoveredHorizonKey: null,
      topologyLayers: {horizon_egress: true},
      horizonEgressData: sampleEgressPayload(),
      visual: visualForTheme("dark"),
    }
    const ctx = createStateBackedContext(state, {})
    Object.assign(
      ctx,
      bindApi(ctx, godViewRenderingHorizonEgressMethods),
      bindApi(ctx, godViewRenderingGraphCoreMethods),
      bindApi(ctx, godViewRenderingSelectionMethods),
      bindApi(ctx, godViewRenderingTooltipMethods),
      bindApi(ctx, godViewLifecycleDomSetupMethods),
      {
        nodeIndexLookup: () => new Map(),
        defaultStateReason: () => "Healthy",
        stateDisplayName: () => "Healthy",
        nodeReferenceAction: () => "",
        refreshGraphLayersForViewState: vi.fn(),
        formatPps: () => "0 pps",
        formatCapacity: () => "0 bps",
      },
    )

    const layout = buildHorizonEgressGraphLayout(sampleEgressPayload(), [
      {id: "sr:edge-rtr-01", position: [100, 200, 0], details: {device_uid: "sr:edge-rtr-01"}},
    ])
    const asnNode = layout.nodes.find((n) => n.id === "asn:64512")
    const downEdge = layout.edges.find((e) => e.if_name === "et-0/0/0")
    const partialEdge = layout.edges.find((e) => e.if_name === "et-0/0/1")
    const horizonOnlyEdge = layout.edges.find((e) => e.if_name === "et-0/0/2")

    const nodeTooltip = ctx.getNodeTooltip({layer: {id: "god-view-horizon-egress-nodes"}, object: asnNode})
    expect(nodeTooltip.html).toContain("AS64512 · Example Transit")
    expect(nodeTooltip.html).toContain("Health: down")
    expect(nodeTooltip.html).toContain("2026-11-27T12:15:00Z")

    // Scenario: Upstream session down -> edge renders as down, tooltip shows BMP source + last transition
    const downTooltip = ctx.getNodeTooltip({layer: {id: "god-view-horizon-egress-edges"}, object: downEdge})
    expect(downTooltip.html).toContain("edge-rtr-01 → et-0/0/0 → AS64512 · Example Transit")
    expect(downTooltip.html).toContain("Health: down")
    expect(downTooltip.html).toContain("BMP session: down")
    expect(downTooltip.html).toContain("2026-11-27T12:15:00Z")
    expect(downTooltip.html).toContain("10G")
    expect(downTooltip.html).toContain("4.2ms")

    // Scenario: One of two sessions down -> edge renders as degraded
    const partialTooltip = ctx.getNodeTooltip({layer: {id: "god-view-horizon-egress-edges"}, object: partialEdge})
    expect(partialTooltip.html).toContain("Health: degraded")
    expect(partialTooltip.html).toContain("BMP session: partial (1/2 live up)")

    // Scenario: Health from Horizon only -> degraded + explicitly states no BGP session data is available
    const horizonOnlyTooltip = ctx.getNodeTooltip({
      layer: {id: "god-view-horizon-egress-edges"},
      object: horizonOnlyEdge,
    })
    expect(horizonOnlyTooltip.html).toContain("Health: degraded")
    expect(horizonOnlyTooltip.html).toContain("Horizon upstream outage: confirmed_outage")
    expect(horizonOnlyTooltip.html).toContain("No BGP session data available")

    // Pick external node -> populates details with hash drill-down link
    state.lastGraph = null
    ctx.handlePick({layer: {id: "god-view-horizon-egress-nodes"}, object: asnNode})
    expect(state.selectedHorizonEntity).toBe(asnNode)
    expect(details.classList.contains("hidden")).toBe(false)
    expect(details.innerHTML).toContain('data-horizon-href="/dashboards/horizon#tab=bgp_sankey&amp;origin_asn=64512"')
    expect(details.innerHTML).toContain("[DOWN]")

    // handleDetailsPanelClick delegates [data-horizon-href] to navigateToHref
    ctx.navigateToHref = vi.fn()
    const horizonLink = {
      getAttribute: (name) =>
        name === "data-horizon-href" ? "/dashboards/horizon#tab=bgp_sankey&origin_asn=64512" : null,
    }
    ctx.handleDetailsPanelClick({
      target: {closest: (selector) => (selector === "[data-horizon-href]" ? horizonLink : null)},
      preventDefault: vi.fn(),
      stopPropagation: vi.fn(),
    })
    expect(ctx.navigateToHref).toHaveBeenCalledWith("/dashboards/horizon#tab=bgp_sankey&origin_asn=64512")

    // Internal Device inspector enrichment shows router -> interface -> upstream ASN + health
    ctx.renderSelectionDetails({
      id: "sr:edge-rtr-01",
      label: "edge-rtr-01",
      state: 2,
      details: {id: "sr:edge-rtr-01", ip: "192.0.2.1", type: "router"},
    })
    expect(details.innerHTML).toContain("Internet Egress / Horizon")
    expect(details.innerHTML).toContain("et-0/0/0")
    expect(details.innerHTML).toContain("No BGP session data available")
    expect(details.innerHTML).toContain("data-horizon-href")
  })

  it("refits Horizon after resizing Home in either direction and preserves manual focus", async () => {
    const el = document.createElement("div")
    Object.defineProperties(el, {clientWidth: {value: 900, writable: true}, clientHeight: {value: 600, writable: true}})
    const handlers = {}
    const renderer = new WorldMapRenderer(el, vi.fn(), (name, fn) => {handlers[name] = fn})
    renderer.poll = vi.fn()
    renderer.scheduleLocationUpdate = vi.fn()
    renderer.scheduleWatch = vi.fn()
    vi.stubGlobal("MutationObserver", class {observe() {} disconnect() {}})
    vi.stubGlobal("ResizeObserver", class {
      observe() {}
      disconnect() {}
    })
    try {
      await renderer.mount()
      renderer.cache.manifest = {layout_version: worldTileKey.layout_version, zmax: 16,
        bounds: [[0, 0], [WORLD_EXTENT / 4, WORLD_EXTENT / 4]]}
      const toggle = enabled => handlers["god_view:set_topology_layers"]({layers: {horizon_egress: enabled}})
      handlers["god_view:reset_view"]()
      const local = renderer.viewState
      renderer.setView({...local, zoom: Number(local.zoom.toFixed(3))})
      el.clientHeight = 480
      toggle(true)
      const {target, zoom} = renderer.viewState
      expect(Math.abs(WORLD_TILE_SIZE * 0.9 - target[0]) * 2 ** zoom).toBeLessThan(el.clientWidth / 2)
      expect(Math.abs(WORLD_TILE_SIZE * 0.9 - target[1]) * 2 ** zoom).toBeLessThan(el.clientHeight / 2)
      el.clientHeight = 600
      el.clientWidth = 620
      toggle(false)
      expect(renderer.viewState).toEqual(local)
      const focused = {target: [42, 64, 0], zoom: 5}
      renderer.setView(focused)
      toggle(true)
      expect(renderer.viewState).toEqual(focused)
    } finally {
      renderer.destroy()
      vi.unstubAllGlobals()
    }
  })

  it("caches and replays god_view:horizon_egress_data in WorldMapRenderer and toggles native WorldTileLayer external layer", () => {
    const handlers = {}
    const detailHandlers = new Map()
    const el = document.createElement("div")
    const renderer = new WorldMapRenderer(el, vi.fn(), (name, fn) => {
      handlers[name] = fn
    })
    renderer.el = el
    renderer.deck = {device: {submit() {}}, setProps: vi.fn()}
    renderer.horizonEgressPanel = document.createElement("section")
    renderer.panel = document.createElement("div")
    renderer.toolbar = document.createElement("form")
    renderer.detailHandlers = detailHandlers

    const geometry = decodeWorldTile(
      worldTileIpc({
        metadata: {device_count: 1},
        edges: [],
        nodes: [{x: 1000, y: 1000, label: "edge-rtr-01", details: {id: "sr:edge-rtr-01", type: "device", cluster_member_count: 1}}],
      }),
      worldTileKey,
    )
    renderer.cache.manifest = {layout_version: worldTileKey.layout_version, zmax: 16, node_count: 1}
    renderer.cache.visible.set("1/1/0", worldTileKey)
    renderer.cache.entries.set("1/1/0", {geometry, dirty: false})

    const payload = sampleEgressPayload()
    const layersSpy = vi.fn()
    const egressSpy = vi.fn()
    detailHandlers.set("god_view:set_topology_layers", layersSpy)
    detailHandlers.set("god_view:horizon_egress_data", egressSpy)

    renderer.setSceneControl("god_view:set_topology_layers", {layers: {horizon_egress: true}})
    renderer.setSceneControl("god_view:horizon_egress_data", payload)

    expect(renderer.sceneControls.get("god_view:horizon_egress_data")).toEqual(payload)
    expect(layersSpy).toHaveBeenCalledWith({layers: {horizon_egress: true}})
    expect(egressSpy).toHaveBeenCalledWith(payload)
    expect(renderer.cache.externalLayer).toBe(true)
    expect(renderer.horizonEgressPanel.hidden).toBe(false)
    expect(renderer.horizonEgressPanel.textContent).toContain("Internet Egress / Horizon")
    expect(renderer.horizonEgressPanel.textContent).toContain("edge-rtr-01")
    expect(renderer.horizonEgressPanel.textContent).toContain("et-0/0/0 → AS64512 · Example Transit")
    expect(renderer.horizonEgressPanel.textContent).toContain("et-0/0/1 → AS64512 · Example Transit")
    expect(renderer.horizonEgressPanel.textContent).toContain("No BGP session data available")
    expect(renderer.horizonEgressPanel.innerHTML).toContain("/dashboards/horizon#tab=bgp_sankey")

    const lastCall = renderer.deck.setProps.mock.calls.at(-1)[0]
    expect(lastCall.layers).toHaveLength(1)
    expect(lastCall.layers[0].props.horizonSeverityById?.get("asn:64512")).toBe("outage")
    expect(lastCall.layers[0].props.horizonSeverityById?.get("asn:64513")).toBe("degraded")

    const asnTip = renderer.worldTooltip({object: {id: "asn:64512", kind: "device", label: "Example Transit"}})
    expect(asnTip.text).toContain("AS64512 · Example Transit")
    expect(asnTip.text).toContain("[DOWN]")

    // Unmeasured edge with no BMP session data omits fake 0us/0.0% and states no BGP session data
    const unmeasuredEdge = {
      horizonEntityType: "edge",
      src_id: "sr:edge-rtr-01",
      dst_id: "asn:64513",
      if_name: "et-0/0/2",
      kind: "EGRESSES_TO",
      health: "unknown",
      has_bmp_session_data: false,
      avg_rtt_us: null,
      loss_pct: null,
    }
    renderer.showHorizonEgressSelection(unmeasuredEdge)
    expect(renderer.panel.hidden).toBe(false)
    expect(renderer.panel.textContent).toContain("Health: unknown")
    expect(renderer.panel.textContent).toContain("No BGP session data available")
    expect(renderer.panel.textContent).not.toContain("0us")
    expect(renderer.panel.textContent).not.toContain("0.0%")

    // Toggling horizon_egress off resets externalLayer and dismisses active Horizon selection panel.
    renderer.setSceneControl("god_view:set_topology_layers", {layers: {horizon_egress: false}})
    expect(renderer.cache.externalLayer).toBe(false)
    expect(renderer.panel.hidden).toBe(true)
    expect(renderer.horizonEgressPanel.hidden).toBe(true)
  })

  it("omits null avg_rtt_us/loss_pct from selection/tooltip and clears Horizon selection when horizon_egress toggles off", () => {
    const details = {
      className: "hidden",
      innerHTML: "",
      textContent: "",
      style: {},
      classList: {
        add(name) {
          if (!details.className.split(" ").includes(name)) details.className = `${details.className} ${name}`.trim()
        },
        remove(name) {
          details.className = details.className.split(" ").filter((t) => t && t !== name).join(" ")
        },
        contains(name) {
          return details.className.split(" ").includes(name)
        },
      },
    }
    const handlers = {}
    const state = {
      details,
      el: {dataset: {timezone: "Etc/UTC"}},
      deck: {setProps: vi.fn()},
      lastGraph: {nodes: [], edges: []},
      selectedNodeIndex: null,
      selectedEdgeKey: null,
      selectedHorizonEntity: null,
      hoveredEdgeKey: null,
      hoveredHorizonKey: null,
      topologyLayers: {backbone: true, inferred: false, endpoints: false, mtr_paths: true, horizon_egress: true},
      horizonEgressData: sampleEgressPayload(),
      visual: visualForTheme("dark"),
      handleEvent(name, fn) {
        handlers[name] = fn
      },
    }
    const ctx = createStateBackedContext(state, {
      ensureDeck: vi.fn(),
      reshapeGraph: (g) => ({...g, shape: "local"}),
      renderGraph: (g) => ctx.renderGraph(g),
    })
    Object.assign(
      ctx,
      bindApi(ctx, godViewLifecycleBootstrapEventLayerMethods),
      bindApi(ctx, godViewRenderingHorizonEgressMethods),
      bindApi(ctx, godViewRenderingGraphCoreMethods),
      bindApi(ctx, godViewRenderingSelectionMethods),
      bindApi(ctx, godViewRenderingTooltipMethods),
      bindApi(ctx, godViewLifecycleDomSetupMethods),
      {
        autoFitViewState: vi.fn(),
        buildVisibleGraphData: () => ({
          edgeData: [],
          edgeLabelData: [],
          nodeData: [],
          rootPulseNodes: [],
          selectedVisibleNode: null,
          nodeFrame: {records: [], selectedNodeIndex: null},
        }),
        buildGraphLayers: () => [],
      },
    )

    const unmeasuredEdge = {
      horizonEntityType: "edge",
      src_id: "sr:edge-rtr-01",
      dst_id: "asn:64513",
      if_name: "et-0/0/2",
      kind: "EGRESSES_TO",
      health: "unknown",
      has_bmp_session_data: false,
      avg_rtt_us: null,
      loss_pct: null,
    }
    const edgeTooltip = ctx.getHorizonEgressEdgeTooltip(unmeasuredEdge)
    expect(edgeTooltip.html).not.toContain("Avg RTT:")
    expect(edgeTooltip.html).not.toContain("Loss:")

    ctx.renderHorizonSelectionDetails(unmeasuredEdge)
    expect(details.innerHTML).not.toContain("Avg RTT:")
    expect(details.innerHTML).not.toContain("Loss:")
    expect(details.classList.contains("hidden")).toBe(false)

    ctx.registerLayerEvents()
    state.selectedHorizonEntity = unmeasuredEdge
    state.hoveredHorizonKey = "horizon-edge:sr%3Aedge-rtr-01:et-0%2F0%2F2:asn%3A64513:EGRESSES_TO"

    handlers["god_view:set_topology_layers"]({layers: {horizon_egress: false}})
    expect(state.topologyLayers.horizon_egress).toBe(false)
    expect(state.selectedHorizonEntity).toBeNull()
    expect(state.hoveredHorizonKey).toBeNull()
    expect(details.classList.contains("hidden")).toBe(true)
  })

  it("consolidates zoomed-out upstream ASNs into expandable cluster bubbles and caps sibling fans at 6", () => {
    const internalNodes = [
      {id: "sr:edge-gw-01", position: [200, 300, 0], details: {device_uid: "sr:edge-gw-01"}},
    ]
    const externalNodes = []
    const edges = []
    for (let i = 0; i < 8; i += 1) {
      const asn = 64600 + i
      const id = `asn:${asn}`
      externalNodes.push({
        id,
        kind: "ASN",
        label: `Upstream ${i}`,
        asn,
        health: i === 7 ? "down" : "healthy",
        outage_state: i === 7 ? "confirmed_outage" : "up",
      })
      edges.push({
        src_id: "sr:edge-gw-01",
        dst_id: id,
        kind: "EGRESSES_TO",
        if_name: `et-0/0/${i}`,
        egress_source: "bmp",
        egress_primary: true,
        health: i === 7 ? "down" : "healthy",
      })
    }
    const payload = {
      max_hops: 1,
      truncated: false,
      egress_devices: [{id: "sr:edge-gw-01", kind: "Device", label: "edge-gw-01", egress_source: "bmp", port_speed_mbps: 10000}],
      external_nodes: externalNodes,
      edges,
    }

    const globalLayout = buildHorizonEgressGraphLayout(payload, internalNodes, {
      mode: "world",
      zoomTier: "global",
      worldOffset: 42,
    })
    expect(globalLayout.nodes).toHaveLength(1)
    expect(globalLayout.nodes[0].isCluster).toBe(true)
    expect(globalLayout.nodes[0].clusterCount).toBe(8)
    expect(globalLayout.nodes[0].severity).toBe("outage")
    expect(globalLayout.nodes[0].labelText).toContain("Internet (AS64600 · +7)")
    expect(globalLayout.edges).toHaveLength(1)

    const clusterKey = horizonDeviceClusterKey("sr:edge-gw-01")
    const expandedLayout = buildHorizonEgressGraphLayout(payload, internalNodes, {
      mode: "world",
      zoomTier: "global",
      worldOffset: 42,
      expandedClusters: [clusterKey],
      maxNodesPerTier: 6,
    })
    expect(expandedLayout.nodes).toHaveLength(7) // 6 prioritized + "+2 more"
    expect(expandedLayout.nodes.some((n) => n.id === "asn:64607")).toBe(true) // down ASN prioritized into top 6
    const overflowBubble = expandedLayout.nodes.find((n) => n.id === horizonTierClusterKey(1))
    expect(overflowBubble?.isCluster).toBe(true)
    expect(overflowBubble?.label).toBe("+2 more")

    const fullyExpanded = buildHorizonEgressGraphLayout(payload, internalNodes, {
      mode: "world",
      zoomTier: "local",
      worldOffset: 42,
      expandedClusters: [clusterKey, horizonTierClusterKey(1)],
      maxNodesPerTier: 6,
    })
    expect(fullyExpanded.nodes).toHaveLength(8)
  })

  it("culls overlapping labels cleanly (including negative zoom) and mounts WorldMapRenderer panel at bottom-left", async () => {
    const overlappingNodes = [
      {id: "asn:64501", hopDepth: 1, position: [100, 100, 0], labelText: "AS64501 · Primary ISP", severity: "healthy", interactionKey: "k1"},
      {id: "asn:64502", hopDepth: 1, position: [105, 102, 0], labelText: "AS64502 · Overlapping Peer", severity: "neutral", interactionKey: "k2"},
      {id: "asn:64503", hopDepth: 1, position: [300, 100, 0], labelText: "AS64503 · Outage Transit", severity: "outage", interactionKey: "k3"},
      {id: "asn:64505", hopDepth: 1, position: [305, 102, 0], labelText: "AS64505 · Healthy Neighbor", severity: "healthy", interactionKey: "k5"},
      {id: "asn:64504", hopDepth: 1, position: [560, 100, 0], labelText: "AS64504 · Far Transit", severity: "neutral", interactionKey: "k4"},
    ]

    const visible = selectVisibleHorizonLabels(overlappingNodes, {
      mode: "world",
      zoomTier: "local",
      zoom: 0,
      hoveredKey: "k2",
    })
    const visibleIds = visible.map((n) => n.id)
    expect(visibleIds).toContain("asn:64502")
    expect(visibleIds).toContain("asn:64503")
    expect(visibleIds).toContain("asn:64504")
    expect(visibleIds).not.toContain("asn:64501")
    expect(visibleIds).not.toContain("asn:64505")

    const cartesianZoomOut = selectVisibleHorizonLabels(
      [
        {id: "asn:64510", hopDepth: 1, position: [0, 0, 0], labelText: "AS64510 · Alpha", severity: "healthy", interactionKey: "ka"},
        {id: "asn:64511", hopDepth: 1, position: [250, 0, 0], labelText: "AS64511 · Beta", severity: "neutral", interactionKey: "kb"},
      ],
      {mode: "cartesian", zoomTier: "local", zoom: -2},
    )
    expect(cartesianZoomOut.map((n) => n.id)).toEqual(["asn:64510"])

    const autoState = {
      zoomMode: "auto",
      zoomTier: "global",
      topologyLayers: {horizon_egress: true},
      horizonEgressData: sampleEgressPayload(),
      selectedHorizonEntity: null,
      hoveredHorizonKey: null,
      animationPhase: 0,
      visual: visualForTheme("dark"),
    }
    const autoCtx = createStateBackedContext(autoState, {})
    Object.assign(autoCtx, bindApi(autoCtx, godViewRenderingHorizonEgressMethods))
    expect(autoCtx.horizonEgressZoomTier()).toBe("global")
    const autoData = autoCtx.buildHorizonEgressRenderData([
      {id: "sr:edge-rtr-01", position: [120, 200, 0], details: {device_uid: "sr:edge-rtr-01"}},
    ])
    expect(autoData.nodes).toHaveLength(1)
    expect(autoData.nodes[0].isCluster).toBe(true)
    expect(autoData.nodes[0].labelText).toContain("Internet (AS64512 · +1)")

    vi.stubGlobal("MutationObserver", class {observe() {} disconnect() {}})

    vi.stubGlobal("ResizeObserver", class {
      observe() {}
      disconnect() {}
    })
    try {
      const el = document.createElement("div")
      const renderer = new WorldMapRenderer(el, vi.fn(), vi.fn())
      renderer.poll = vi.fn().mockResolvedValue(undefined)
      await renderer.mount()

      expect(renderer.horizonEgressPanel.className).toContain("bottom-10")
      expect(renderer.horizonEgressPanel.className).toContain("left-3")
      expect(renderer.horizonEgressPanel.className).not.toContain("right-3")

      renderer.setSceneControl("god_view:set_topology_layers", {layers: {horizon_egress: true}})
      renderer.setSceneControl("god_view:horizon_egress_data", sampleEgressPayload())

      await renderer.pick({
        sourceTile: {content: {key: worldTileKey, generation: 1, revision: "a".repeat(64)}},
        object: {id: "asn:64512", kind: "device", label: "Example Transit"},
      })
      expect(renderer.panel.hidden).toBe(false)
      expect(renderer.panel.textContent).toContain("AS64512 · Example Transit")
      expect(renderer.panel.innerHTML).toContain("/dashboards/horizon#tab=bgp_sankey&amp;origin_asn=64512")
      renderer.destroy()
    } finally {
      vi.unstubAllGlobals()
    }
  })
})
