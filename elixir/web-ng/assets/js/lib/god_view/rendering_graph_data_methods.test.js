import {describe, expect, it, vi} from "vitest"

import {bindApi, createStateBackedContext} from "./api_helpers"
import ELK from "elkjs/lib/elk.bundled.js"

import {applyTopologyOverviewToGraph, layoutTopologyOverview} from "./layout_elk_radial_overview"
import {LANDSCAPE_PROFILE, applyTopologySceneToGraph, layoutTopologyScene} from "./layout_elk_scene"
import {collapsedFarm01Graph, expandedFarm01Graph} from "./fixtures/farm01_topology_regression"
import {godViewLayoutClusterMethods} from "./layout_cluster_methods"
import {godViewLifecycleStreamDecodeMethods} from "./lifecycle_stream_decode_methods"
import {godViewRenderingGraphDataMethods, hasManagedTopologySceneRoutes} from "./rendering_graph_data_methods"
import {godViewRenderingSelectionMethods} from "./rendering_selection_methods"
import {godViewRenderingStyleEdgeParticleMethods} from "./rendering_style_edge_particle_methods"
import {godViewRenderingStyleEdgeTelemetryMethods} from "./rendering_style_edge_telemetry_methods"
import {godViewRenderingStyleEdgeTopologyMethods} from "./rendering_style_edge_topology_methods"
import {godViewRenderingTooltipMethods} from "./rendering_tooltip_methods"
import {topologyRelationId} from "./topology_relation_identity"
import {snapshotIpcBytes} from "./fixtures/snapshot_ipc"
import {prepareTopologyOverviewInput} from "./topology_overview_projection"
import {prepareTopologySceneInput} from "./topology_scene_graph"

function topologyScene(overrides = {}) {
  return {
    nodes: [],
    routes: [],
    bounds: {minX: 0, minY: 0, maxX: 0, maxY: 0},
    ...overrides,
  }
}

function baseContext({state = {}, deps = {}, overrides = {}} = {}) {
  const initialState = {
    selectedNodeIndex: null,
    hoveredEdgeKey: "stale-edge",
    selectedEdgeKey: "stale-edge",
    lastVisibleNodeCount: 0,
    lastVisibleEdgeCount: 0,
    ...state,
  }

  const runtime = createStateBackedContext(initialState, deps)
  const api = bindApi(runtime, godViewRenderingGraphDataMethods)
  Object.assign(runtime, api)

  Object.assign(runtime, {
    visibilityMask: vi.fn((states) => new Uint8Array(states.length).fill(1)),
    computeTraversalMask: vi.fn(() => null),
    edgeEnabledByTopologyLayer: vi.fn(() => true),
    edgeTopologyClass: vi.fn((edge) => {
      const normalized = String(edge?.topologyClass || "").trim().toLowerCase()
      if (normalized === "endpoint") return "endpoints"
      return normalized || "backbone"
    }),
    selectEdgeLabels: vi.fn((edges) => edges.map((e) => ({midpoint: e.midpoint, connectionLabel: e.connectionLabel}))),
    formatPps: vi.fn(() => "10 pps"),
    formatCapacity: vi.fn(() => "1G"),
    connectionKindFromLabel: vi.fn((l) => (String(l).split(" ")[0] || "LINK").toUpperCase()),
    normalizeDisplayLabel: vi.fn((label, fallback) => (String(label || "").trim() || fallback)),
    nodeMetricText: vi.fn(() => "metric"),
    nodeStatusIcon: vi.fn(() => "●"),
    stateReasonForNode: vi.fn(() => "reason"),
    ...overrides,
  })

  return runtime
}

function managedRouteGraph({nodes, edges, route}) {
  return {
    shape: "local",
    _layoutMode: "elk-scene-detail",
    _topologyScene: {
      key: "managed-filter-scene",
      nodes: [],
      bounds: {minX: 0, minY: 0, maxX: 100, maxY: 0},
      routes: [{
        id: route.id,
        sourceId: route.sourceId,
        targetId: route.targetId,
        points: route.points || [{x: 0, y: 0}, {x: 100, y: 0}],
        relationIds: route.relationIds,
        metadata: route.metadata || {},
      }],
    },
    nodes,
    edges,
  }
}

function topologyAwareContext(topologyLayers) {
  return baseContext({
    state: {
      topologyLayers,
      layoutEngine: {layout: vi.fn()},
    },
    overrides: {
      edgeTopologyClass: godViewRenderingStyleEdgeTopologyMethods.edgeTopologyClass,
      edgeEnabledByTopologyLayer: godViewRenderingStyleEdgeTopologyMethods.edgeEnabledByTopologyLayer,
    },
  })
}

describe("rendering_graph_data_methods", () => {
  it("excludes finite raw overview nodes that are absent from the managed scene", () => {
    const ctx = baseContext()
    const graph = {
      shape: "local",
      _layoutMode: "elk-radial-overview",
      _topologyScene: topologyScene({
        nodes: [{id: "placed", center: {x: 20, y: 30}, width: 40, height: 40}],
      }),
      nodes: [
        {id: "placed", x: 20, y: 30, state: 1, label: "Placed", operUp: 1, details: {}},
        {id: "raw-only", x: 80, y: 90, state: 1, label: "Raw only", operUp: 1, details: {}},
      ],
      edges: [],
    }

    const out = ctx.buildVisibleGraphData(graph)

    expect(out.nodeData.map((node) => node.id)).toEqual(["placed"])
    expect(out.nodeData.every((node) => node.position.every(Number.isFinite))).toBe(true)
    expect(ctx.state.lastVisibleNodeCount).toBe(1)
  })

  it("excludes managed overview scene members with non-finite graph coordinates", () => {
    const ctx = baseContext()
    const graph = {
      shape: "local",
      _layoutMode: "elk-radial-overview",
      _topologyScene: topologyScene({
        nodes: [
          {id: "placed", center: {x: 20, y: 30}, width: 40, height: 40},
          {id: "unplaced", center: {x: 80, y: 90}, width: 40, height: 40},
        ],
      }),
      nodes: [
        {id: "placed", x: 20, y: 30, state: 1, label: "Placed", operUp: 1, details: {}},
        {id: "unplaced", x: null, y: 90, state: 1, label: "Unplaced", operUp: 1, details: {}},
      ],
      edges: [],
    }

    const out = ctx.buildVisibleGraphData(graph)

    expect(out.nodeData.map((node) => node.id)).toEqual(["placed"])
    expect(out.nodeData.every((node) => node.position.every(Number.isFinite))).toBe(true)
    expect(ctx.state.lastVisibleNodeCount).toBe(1)
  })

  it("excludes finite overview scene nodes explicitly marked render false", () => {
    const ctx = baseContext()
    const graph = {
      shape: "local",
      _layoutMode: "elk-radial-overview",
      _topologyScene: topologyScene({
        nodes: [
          {id: "placed", center: {x: 20, y: 30}, width: 40, height: 40},
          {id: "hidden", center: {x: 80, y: 90}, width: 40, height: 40, render: false},
        ],
      }),
      nodes: [
        {id: "placed", x: 20, y: 30, state: 1, label: "Placed", operUp: 1, details: {}},
        {id: "hidden", x: 80, y: 90, state: 1, label: "Hidden", operUp: 1, details: {}},
      ],
      edges: [],
    }

    const out = ctx.buildVisibleGraphData(graph)

    expect(out.nodeData.map((node) => node.id)).toEqual(["placed"])
    expect(ctx.state.lastVisibleNodeCount).toBe(1)
  })

  it("renders an adapter-applied radial overview from semantic scene geometry only", async () => {
    const ctx = baseContext()
    const rawGraph = {
      shape: "local",
      nodes: [
        {
          id: "access",
          x: -800,
          y: -900,
          state: 2,
          label: "Access",
          operUp: 1,
          details: {type: "Switch", topology_plane: "backbone"},
        },
        {
          id: "core",
          x: -700,
          y: -600,
          state: 2,
          label: "Core",
          operUp: 1,
          details: {type: "Router", topology_plane: "backbone"},
        },
        {
          id: "stale-raw-endpoint",
          x: 777,
          y: 888,
          state: 3,
          label: "Stale raw endpoint",
          operUp: 0,
          details: {
            type: "unknown",
            identity_source: "endpoint_attachment_projection",
            topology_plane: "attachment",
          },
        },
      ],
      edges: [
        {
          id: "link:core-access",
          source: 1,
          target: 0,
          topologyClass: "backbone",
          evidenceClass: "direct",
          metadata: {relation_type: "CONNECTS_TO", topology_plane: "backbone"},
        },
        {
          id: "link:access-stale",
          source: 0,
          target: 2,
          topologyClass: "endpoints",
          evidenceClass: "endpoint-attachment",
          metadata: {relation_type: "ATTACHED_TO", topology_plane: "attachment"},
        },
      ],
    }
    const overviewInput = prepareTopologyOverviewInput(rawGraph)
    const scene = await layoutTopologyOverview(overviewInput, new ELK())
    const laidOut = applyTopologyOverviewToGraph(rawGraph, scene)

    const out = ctx.buildVisibleGraphData(laidOut)

    const renderableSceneNodes = scene.nodes.filter((node) => node.render !== false)
    const sceneNodeById = new Map(renderableSceneNodes.map((node) => [node.id, node]))
    const glyphIds = out.nodeData.map((node) => node.id)
    expect(glyphIds).toEqual(renderableSceneNodes.map((node) => node.id))
    expect(glyphIds).not.toContain("stale-raw-endpoint")
    expect(laidOut.nodes.find((node) => node.id === "stale-raw-endpoint")).toMatchObject({x: 777, y: 888})
    for (const glyph of out.nodeData) {
      const center = sceneNodeById.get(glyph.id).center
      expect(glyph.position).toEqual([center.x, center.y, 0])
    }

    const sceneRouteById = new Map(scene.routes.map((route) => [route.id, route]))
    expect(out.edgeData).toHaveLength(scene.routes.length)
    for (const edge of out.edgeData) {
      const route = sceneRouteById.get(edge.routeId)
      expect([edge.sourceId, edge.targetId]).toEqual([route.sourceId, route.targetId])
      expect(glyphIds).toContain(edge.sourceId)
      expect(glyphIds).toContain(edge.targetId)
      expect(edge.sourcePosition).toEqual(out.nodeData.find(node => node.id === edge.sourceId).position)
      expect(edge.targetPosition).toEqual(out.nodeData.find(node => node.id === edge.targetId).position)
      expect(edge.sourcePosition).toEqual([route.points[0].x, route.points[0].y, 0])
      expect(edge.targetPosition).toEqual([
        route.points.at(-1).x,
        route.points.at(-1).y,
        0,
      ])
    }
  })

  it("keeps endpoint census, selected details, and trunk parity across managed densities", () => {
    const topologyLayers = {backbone: true, inferred: false, endpoints: false}
    const ctx = topologyAwareContext(topologyLayers)
    Object.assign(ctx, bindApi(ctx, godViewLayoutClusterMethods))
    ctx.state.zoomMode = "local"
    ctx.state.zoomTier = "local"
    ctx.state.selectedNodeIndex = 1
    const graph = managedRouteGraph({
      nodes: [
        {
          id: "switch",
          x: 0,
          y: 0,
          state: 0,
          label: "Switch",
          operUp: 1,
          details: {cluster_id: "cluster-a", cluster_kind: "endpoint-anchor"},
        },
        {
          id: "census",
          x: 100,
          y: 0,
          state: 1,
          label: "24 endpoints",
          operUp: 1,
          details: {
            cluster_id: "cluster-a",
            cluster_kind: "endpoint-summary",
            cluster_anchor_id: "switch",
          },
        },
      ],
      edges: [{id: "census-endpoint", source: 0, target: 1, topologyClass: "endpoints"}],
      route: {
        id: "census-route",
        sourceId: "switch",
        targetId: "census",
        relationIds: ["census-endpoint"],
      },
    })

    const renderAtDensity = (managedTopologyVisualDensity) => {
      ctx.state.managedTopologyVisualDensity = managedTopologyVisualDensity
      const effective = ctx.reshapeGraph(graph)
      return {effective, visible: ctx.buildVisibleGraphData(effective)}
    }
    const overview = renderAtDensity("overview")
    const detail = renderAtDensity("detail")

    for (const frame of [overview, detail]) {
      expect(frame.effective.shape).toBe("local")
      expect(frame.visible.nodeData.map((node) => node.id)).toEqual(["switch", "census"])
      expect(frame.visible.edgeData.map((edge) => edge.relationIds)).toEqual([["census-endpoint"]])
      expect(frame.visible.selectedVisibleNode?.id).toBe("census")
    }
  })

  it("keeps accepted ELK scene routes authoritative at overview display shape", () => {
    const scene = topologyScene()
    expect(hasManagedTopologySceneRoutes({shape: "global", _layoutMode: "elk-radial-overview", _topologyScene: scene})).toBe(true)
    expect(hasManagedTopologySceneRoutes({shape: "local", _layoutMode: "elk-scene-detail", _topologyScene: scene})).toBe(true)
    expect(hasManagedTopologySceneRoutes({shape: "local", _layoutMode: "elk-scene", _topologyScene: scene})).toBe(false)
    expect(hasManagedTopologySceneRoutes({shape: "local", _layoutMode: "elk-scene-detail-error", _topologyScene: scene})).toBe(false)
  })

  it("uses pre-laid scene routes without post-layout aggregation", async () => {
    const collapseExpandedMemberTrunks = vi.fn()
    const aggregateVisibleEdges = vi.fn()
    const ctx = baseContext({overrides: {collapseExpandedMemberTrunks, aggregateVisibleEdges}})

    for (const graph of [collapsedFarm01Graph(), expandedFarm01Graph()]) {
      const input = prepareTopologySceneInput(graph)
      const scene = await layoutTopologyScene(input, {engine: new ELK(), profile: LANDSCAPE_PROFILE})
      const laidOut = applyTopologySceneToGraph(graph, scene)
      const out = ctx.buildVisibleGraphData({shape: "local", ...laidOut})

      expect(out.edgeData).toHaveLength(scene.physicalRoutes.length)
      expect(out.edgeData.filter((edge) => !edge.auxiliary).map((edge) => edge.interactionKey).sort()).toEqual(
        scene.routes.map((route) => `local:${route.id}`).sort(),
      )
      expect(out.edgeData.filter((edge) => edge.auxiliary)).toHaveLength(scene.manifolds.length * 2)
      expect(ctx.state.lastVisibleEdgeCount).toBe(32)
      for (const route of scene.routes) {
        const edge = out.edgeData.find((candidate) => candidate.interactionKey === `local:${route.id}`)
        expect(edge.path).toEqual(route.points.map((point) => [point.x, point.y, 0]))
        expect(edge.relationIds).toEqual([...route.relationIds].sort())
      }
      for (const route of scene.physicalRoutes.filter((candidate) => candidate.auxiliary)) {
        const edge = out.edgeData.find((candidate) => candidate.routeId === route.id)
        expect(edge?.path).toEqual(route.points.map((point) => [point.x, point.y, 0]))
        expect(edge?.interactionKey).toBeNull()
        expect(edge?.telemetryEligible).toBe(false)
      }
    }

    expect(collapseExpandedMemberTrunks).not.toHaveBeenCalled()
    expect(aggregateVisibleEdges).not.toHaveBeenCalled()
  })

  it.each([
    {name: "current-only", includeCurrent: true, includeStale: false, expectedEdges: 1},
    {name: "stale-only", includeCurrent: false, includeStale: true, expectedEdges: 1},
    {name: "mixed current and stale evidence", includeCurrent: true, includeStale: true, expectedEdges: 2},
  ])("keeps $name route membership separate through ELK rendering", async ({includeCurrent, includeStale, expectedEdges}) => {
    const nodes = [
      {id: "router-a", details: {type: "Router", topology_plane: "backbone"}},
      {id: "switch-b", details: {type: "Switch", topology_plane: "backbone"}},
    ]
    const edges = []
    if (includeCurrent) {
      edges.push({
        id: "current-backbone",
        source: 0,
        target: 1,
        topologyClass: "backbone",
        evidenceClass: "direct",
        flowPps: 9,
        metadata: {relation_type: "CONNECTS_TO", topology_plane: "backbone"},
      })
    }
    if (includeStale) {
      edges.push({
        id: "stale-attachment",
        source: 0,
        target: 1,
        topologyClass: "endpoints",
        evidenceClass: "endpoint-attachment",
        stale: true,
        flowPps: 400, weight: 8, capacityBps: 100_000_000_000,
        metadata: {relation_type: "ATTACHED_TO", topology_plane: "attachment"},
      })
    }

    const graph = {nodes, edges}
    const input = prepareTopologySceneInput(graph)
    const scene = await layoutTopologyScene(input, {engine: new ELK(), profile: LANDSCAPE_PROFILE})
    const effective = {shape: "local", ...applyTopologySceneToGraph(graph, scene)}
    const ctx = topologyAwareContext({backbone: true, endpoints: true, last_known: false})
    const live = ctx.buildVisibleGraphData(effective)
    expect(live.edgeData).toHaveLength(includeCurrent ? 1 : 0)
    expect(live.edgeData.every(edge => !edge.stale)).toBe(true)
    ctx.state.topologyLayers.last_known = true
    const out = ctx.buildVisibleGraphData(effective)

    expect(scene.physicalRoutes).toHaveLength(1)
    expect(out.edgeData).toHaveLength(expectedEdges)
    expect(out.edgeData.every((edge) => edge.path.length > 1)).toBe(true)
    if (includeCurrent && includeStale) {
      const current = out.edgeData.find((edge) => edge.relationIds.includes("current-backbone"))
      const stale = out.edgeData.find((edge) => edge.relationIds.includes("stale-attachment"))
      expect(current).toMatchObject({flowPps: 9, telemetryEligible: true})
      expect(current.stale).toBeUndefined()
      expect(stale).toMatchObject({stale: true, flowPps: 0, telemetryEligible: false, weight: 1, capacityBps: 0})
      expect(current.path).toEqual(scene.physicalRoutes[0].points.map((point) => [point.x, point.y, 0]))
      expect(stale.path).toEqual(current.path)
      expect(current.interactionKey).not.toEqual(stale.interactionKey)
    } else if (includeStale) {
      expect(out.edgeData[0]).toMatchObject({stale: true, flowPps: 0, telemetryEligible: false, weight: 1, capacityBps: 0})
    } else {
      expect(out.edgeData[0]).toMatchObject({flowPps: 9, telemetryEligible: true})
      expect(out.edgeData[0].stale).toBeUndefined()
    }
  })

  it.each([
    {name: "current-only", current: true, stale: false, expectedEdges: 1},
    {name: "stale-only", current: false, stale: true, expectedEdges: 1},
    {name: "mixed current and stale", current: true, stale: true, expectedEdges: 2},
  ])("keeps $name raw pair routes separate", ({current, stale, expectedEdges}) => {
    const ctx = topologyAwareContext({backbone: true, endpoints: true, last_known: true})
    const edges = []
    if (current) edges.push({id: "current", source: 0, target: 1, topologyClass: "backbone", flowPps: 5})
    if (stale) edges.push({id: "stale", source: 0, target: 1, topologyClass: "endpoints", stale: true, flowPps: 300, weight: 8, capacityBps: 100_000_000_000})
    const out = ctx.buildVisibleGraphData({
      shape: "local",
      nodes: [
        {id: "router-a", x: 0, y: 0, state: 0, label: "Router A", operUp: 1, details: {}},
        {id: "switch-b", x: 100, y: 0, state: 1, label: "Switch B", operUp: 1, details: {}},
      ],
      edges,
    })

    expect(out.edgeData).toHaveLength(expectedEdges)
    if (current && stale) {
      expect(new Set(out.edgeData.map((edge) => edge.interactionKey)).size).toBe(2)
      expect(out.edgeData.find((edge) => !edge.stale)).toMatchObject({flowPps: 5})
      expect(out.edgeData.find((edge) => edge.stale)).toMatchObject({stale: true, flowPps: 0, telemetryEligible: false, weight: 1, capacityBps: 0})
    } else if (stale) {
      expect(out.edgeData[0]).toMatchObject({stale: true, flowPps: 0, telemetryEligible: false, weight: 1, capacityBps: 0})
    } else {
      expect(out.edgeData[0]).toMatchObject({flowPps: 5})
      expect(out.edgeData[0].stale).toBeUndefined()
    }
  })

  it("samples a scene route midpoint by cumulative polyline distance", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      _layoutMode: "elk-scene-detail",
      _topologyScene: {
        nodes: [],
        bounds: {minX: 0, minY: 0, maxX: 10, maxY: 30},
        routes: [{
          id: "route:a-b",
          sourceId: "a",
          targetId: "b",
          points: [{x: 0, y: 0}, {x: 10, y: 0}, {x: 10, y: 30}],
          relationIds: ["a-b"],
          metadata: {},
        }],
      },
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 10, y: 30, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [{id: "a-b", source: 0, target: 1, topologyClass: "backbone"}],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.edgeData[0].midpoint).toEqual([10, 10, 0])
  })

  it("rejects a route with a non-finite intermediate point instead of shortcutting it", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      _layoutMode: "elk-scene-detail",
      _topologyScene: {
        nodes: [],
        bounds: {minX: 0, minY: 0, maxX: 10, maxY: 0},
        routes: [
          {
            id: "valid",
            sourceId: "a",
            targetId: "b",
            points: [{x: 0, y: 0}, {x: 10, y: 0}],
            relationIds: ["a-b"],
            metadata: {},
          },
          {
            id: "invalid-middle",
            sourceId: "a",
            targetId: "b",
            points: [{x: 0, y: 0}, {x: Number.NaN, y: 5}, {x: 10, y: 0}],
            relationIds: ["a-b"],
            metadata: {},
          },
        ],
      },
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 10, y: 0, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [{id: "a-b", source: 0, target: 1, topologyClass: "backbone"}],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.edgeData).toHaveLength(1)
    expect(out.edgeData[0].interactionKey).toEqual("local:valid")
  })

  it("fails closed with a deterministic diagnostic when a route has no relation bindings", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      _layoutMode: "elk-scene-detail",
      _topologyScene: {
        nodes: [],
        bounds: {minX: 0, minY: 0, maxX: 10, maxY: 0},
        routes: [{
          id: "orphan-route",
          sourceId: "a",
          targetId: "b",
          points: [{x: 0, y: 0}, {x: 10, y: 0}],
          relationIds: [],
          metadata: {flowPps: 999_999},
        }],
      },
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 10, y: 0, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.edgeData).toEqual([])
    expect(ctx.state.topologyRouteDiagnostics).toEqual([{
      routeId: "orphan-route",
      reason: "missing-relation-bindings",
      relationIds: [],
      missingRelationIds: [],
    }])
  })

  it("fails closed when even one contributing relation cannot be resolved", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      _layoutMode: "elk-scene-detail",
      _topologyScene: {
        nodes: [],
        bounds: {minX: 0, minY: 0, maxX: 10, maxY: 0},
        routes: [{
          id: "partial-route",
          sourceId: "a",
          targetId: "b",
          points: [{x: 0, y: 0}, {x: 10, y: 0}],
          relationIds: ["known", "missing"],
          metadata: {flowPps: 999_999},
        }],
      },
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 10, y: 0, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [{id: "known", source: 0, target: 1, topologyClass: "backbone", flowPps: 7}],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.edgeData).toEqual([])
    expect(ctx.state.topologyRouteDiagnostics).toEqual([{
      routeId: "partial-route",
      reason: "unresolved-relation-bindings",
      relationIds: ["known", "missing"],
      missingRelationIds: ["missing"],
    }])
  })

  it("ignores stale route metadata and derives semantic fields from current relations", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      _layoutMode: "elk-scene-detail",
      _topologyScene: {
        nodes: [],
        bounds: {minX: 0, minY: 0, maxX: 20, maxY: 0},
        routes: [{
          id: "route:a-b",
          sourceId: "a",
          targetId: "b",
          points: [{x: 0, y: 0}, {x: 20, y: 0}],
          relationIds: ["reverse", "forward"],
          metadata: {flowPps: 11, flowPpsAb: 7, label: "pre-aggregated route"},
        }],
      },
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 20, y: 0, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [
        {id: "forward", source: 0, target: 1, flowPps: 80, flowPpsAb: 60, flowPpsBa: 20, topologyClass: "backbone"},
        {id: "reverse", source: 1, target: 0, flowPps: 50, flowPpsAb: 35, flowPpsBa: 15, topologyClass: "logical"},
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.edgeData[0]).toMatchObject({
      flowPps: 130,
      flowPpsAb: 75,
      flowPpsBa: 55,
      label: "a -> b",
    })
    expect(out.edgeData[0].relationIds).toEqual(["forward", "reverse"])
  })

  it.each([
    {
      name: "backbone off",
      topologyLayers: {backbone: false, inferred: false, endpoints: false},
      topologyClass: "backbone",
      expectedRoutes: 0,
    },
    {
      name: "inferred off",
      topologyLayers: {backbone: true, inferred: false, endpoints: false},
      topologyClass: "inferred",
      expectedRoutes: 0,
    },
    {
      name: "inferred on",
      topologyLayers: {backbone: false, inferred: true, endpoints: false},
      topologyClass: "inferred",
      expectedRoutes: 1,
    },
  ])("filters managed scene routes when $name", ({topologyLayers, topologyClass, expectedRoutes}) => {
    const ctx = topologyAwareContext(topologyLayers)
    const scene = managedRouteGraph({
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 100, y: 0, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [{id: "relation", source: 0, target: 1, topologyClass}],
      route: {id: "route", sourceId: "a", targetId: "b", relationIds: ["relation"]},
    })

    const out = ctx.buildVisibleGraphData(scene)

    expect(out.edgeData).toHaveLength(expectedRoutes)
    expect(ctx.state.layoutEngine.layout).not.toHaveBeenCalled()
    expect(scene._topologyScene.routes[0].points).toEqual([{x: 0, y: 0}, {x: 100, y: 0}])
  })

  it("removes a managed route when a state filter hides either rendered endpoint", () => {
    const ctx = baseContext({
      overrides: {
        visibilityMask: vi.fn(() => Uint8Array.from([1, 0])),
      },
    })
    const graph = managedRouteGraph({
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 100, y: 0, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [{id: "a-b", source: 0, target: 1, topologyClass: "backbone"}],
      route: {id: "route:a-b", sourceId: "a", targetId: "b", relationIds: ["a-b"]},
    })

    const out = ctx.buildVisibleGraphData(graph)

    expect(out.nodeData.map((node) => node.id)).toEqual(["a"])
    expect(out.edgeData).toEqual([])
  })

  it("hides a normal managed endpoint route and node while retaining the attachment census trunk", () => {
    const topologyLayers = {backbone: true, inferred: false, endpoints: false}
    const normalCtx = topologyAwareContext(topologyLayers)
    const normal = managedRouteGraph({
      nodes: [
        {
          id: "switch",
          x: 0,
          y: 0,
          state: 0,
          label: "Switch",
          operUp: 1,
          details: {cluster_id: "cluster-a", cluster_kind: "endpoint-anchor", cluster_anchor_id: "switch"},
        },
        {id: "client", x: 100, y: 0, state: 1, label: "Client", operUp: 1, details: {}},
      ],
      edges: [{id: "normal-endpoint", source: 0, target: 1, topologyClass: "endpoints"}],
      route: {id: "normal-route", sourceId: "switch", targetId: "client", relationIds: ["normal-endpoint"]},
    })

    const normalOut = normalCtx.buildVisibleGraphData(normal)

    expect(normalOut.nodeData.map((node) => node.id)).toEqual(["switch"])
    expect(normalOut.edgeData).toEqual([])

    const censusCtx = topologyAwareContext(topologyLayers)
    const census = managedRouteGraph({
      nodes: [
        {
          id: "switch",
          x: 0,
          y: 0,
          state: 0,
          label: "Switch",
          operUp: 1,
          details: {cluster_id: "cluster-a", cluster_kind: "endpoint-anchor", cluster_anchor_id: "switch"},
        },
        {
          id: "census",
          x: 100,
          y: 0,
          state: 1,
          label: "12 endpoints",
          operUp: 1,
          details: {cluster_id: "cluster-a", cluster_kind: "endpoint-summary", cluster_anchor_id: "switch"},
        },
      ],
      edges: [{id: "census-endpoint", source: 0, target: 1, topologyClass: "endpoints"}],
      route: {id: "census-route", sourceId: "switch", targetId: "census", relationIds: ["census-endpoint"]},
    })

    const censusOut = censusCtx.buildVisibleGraphData(census)

    expect(censusOut.nodeData.map((node) => node.id)).toEqual(["switch", "census"])
    expect(censusOut.edgeData).toHaveLength(1)
    expect(censusOut.edgeData[0].relationIds).toEqual(["census-endpoint"])
    expect(censusCtx.state.layoutEngine.layout).not.toHaveBeenCalled()

    censusCtx.state.topologyLayers = {backbone: false, inferred: false, endpoints: false}
    expect(censusCtx.buildVisibleGraphData(census).edgeData).toEqual([])
  })

  it.each([
    {
      name: "summary points at another anchor",
      anchor: {cluster_id: "cluster-a", cluster_kind: "endpoint-anchor", cluster_anchor_id: "switch"},
      summary: {cluster_id: "cluster-a", cluster_kind: "endpoint-summary", cluster_anchor_id: "other-switch"},
    },
    {
      name: "summary belongs to another cluster",
      anchor: {cluster_id: "cluster-a", cluster_kind: "endpoint-anchor", cluster_anchor_id: "switch"},
      summary: {cluster_id: "cluster-b", cluster_kind: "endpoint-summary", cluster_anchor_id: "switch"},
    },
    {
      name: "summary is joined to an arbitrary node",
      anchor: {},
      summary: {cluster_id: "cluster-a", cluster_kind: "endpoint-summary", cluster_anchor_id: "switch"},
    },
  ])("does not retain a noncanonical managed census relation when $name", ({anchor, summary}) => {
    const ctx = topologyAwareContext({backbone: true, inferred: false, endpoints: false})
    const graph = managedRouteGraph({
      nodes: [
        {id: "switch", x: 0, y: 0, state: 0, label: "Switch", operUp: 1, details: anchor},
        {id: "census", x: 100, y: 0, state: 1, label: "Summary", operUp: 1, details: summary},
      ],
      edges: [{id: "invalid-census", source: 0, target: 1, topologyClass: "endpoints"}],
      route: {id: "invalid-route", sourceId: "switch", targetId: "census", relationIds: ["invalid-census"]},
    })

    const out = ctx.buildVisibleGraphData(graph)

    expect(out.edgeData).toEqual([])
  })

  it("keeps prepared expanded members layout-only when managed endpoint routes are hidden", async () => {
    const graph = expandedFarm01Graph()
    const input = prepareTopologySceneInput(graph)
    const memberRelationIds = input.layoutRelations.flatMap((relation) => relation.relationIds)

    expect(memberRelationIds).toHaveLength(24)
    expect(input.renderedRelations.flatMap((relation) => relation.relationIds)).not.toEqual(
      expect.arrayContaining(memberRelationIds),
    )

    const scene = await layoutTopologyScene(input, {engine: new ELK(), profile: LANDSCAPE_PROFILE})
    const effective = {shape: "local", ...applyTopologySceneToGraph(graph, scene)}
    const ctx = topologyAwareContext({backbone: true, inferred: false, endpoints: false})
    const out = ctx.buildVisibleGraphData(effective)

    const renderedRelationIds = out.edgeData.flatMap((edge) => edge.relationIds)
    expect(renderedRelationIds.some((relationId) => relationId.startsWith("farm01:attachment:member-"))).toEqual(false)
    expect(renderedRelationIds.some((relationId) => relationId.startsWith("farm01:attachment:device-"))).toEqual(false)
    expect(renderedRelationIds.some((relationId) => relationId.startsWith("farm01:attachment:summary-"))).toEqual(true)
    expect(ctx.state.layoutEngine.layout).not.toHaveBeenCalled()
  })

  it.each([
    ["raw", "first"], ["raw", "last"], ["managed", "first"], ["managed", "last"],
  ])("keeps measured traffic and sizing on a %s pair with inferred evidence %s", (mode, order) => {
    const inferredId = order === "first" ? "a-inferred" : "z-inferred"
    const ctx = topologyAwareContext({backbone: false, inferred: true, endpoints: false})
    const scene = managedRouteGraph({
      nodes: [
        {id: "a", x: 0, y: 0, state: 0, label: "A", operUp: 1, details: {}},
        {id: "b", x: 100, y: 0, state: 1, label: "B", operUp: 1, details: {}},
      ],
      edges: [
        {
          id: inferredId, source: 0, target: 1, topologyClass: "inferred", protocol: "ARP",
          weight: 9, capacityBps: 100_000_000_000,
          flowPps: 7, flowPpsAb: 5, flowPpsBa: 2, flowBps: 70, flowBpsAb: 50, flowBpsBa: 20,
          details: {source_interface: "port-a", telemetry_source: "excluded"},
        },
        {
          id: "backbone", source: 1, target: 0, topologyClass: "backbone", label: "LLDP link", protocol: "LLDP",
          weight: 3, capacityBps: 1_000_000_000,
          flowPps: 100, flowPpsAb: 60, flowPpsBa: 40, flowBps: 900, flowBpsAb: 700, flowBpsBa: 200,
          details: {telemetry_source: "counters"},
        },
      ],
      route: {
        id: "mixed-route",
        sourceId: "a",
        targetId: "b",
        relationIds: ["backbone", inferredId],
        metadata: {flowPps: 107},
      },
    })

    if (order === "last") scene.edges.reverse()
    const graph = mode === "managed" ? scene : {shape: "local", nodes: scene.nodes, edges: scene.edges}
    const inferredOnly = ctx.buildVisibleGraphData(graph)

    expect(inferredOnly.edgeData).toHaveLength(1)
    expect(inferredOnly.edgeData[0]).toMatchObject({
      telemetryEligible: false, capacityBps: 0, weight: 1,
      flowPps: 0, flowPpsAb: 0, flowPpsBa: 0, flowBps: 0, flowBpsAb: 0, flowBpsBa: 0,
      topologyClass: "inferred",
      topologyClassCounts: expect.objectContaining({backbone: 0, inferred: 1}),
    })

    const edge = inferredOnly.edgeData[0]
    if (mode === "managed") expect(edge.relationIds).toEqual([inferredId])
    ctx.state.hoveredEdgeKey = edge.interactionKey
    const [label] = godViewRenderingSelectionMethods.selectEdgeLabels.call(ctx, [edge], "local")
    expect(label.connectionLabel).toContain("Inferred")
    expect(label.connectionLabel).toContain("ARP")
    const tooltip = godViewRenderingTooltipMethods.getNodeTooltip.call(
      {escapeHtml: String, formatCapacity: String, formatPps: value => `${value} pps`},
      {object: edge, layer: {id: "god-view-edges-crust"}},
    )
    expect(tooltip.html).toContain("Inferred")
    expect(tooltip.html).toContain("ARP")
    expect(tooltip.html).toContain("port-a")
    expect(tooltip.html).not.toMatch(/pps|excluded/)

    ctx.state.topologyLayers.backbone = true
    const mixed = ctx.buildVisibleGraphData(graph)
    expect(mixed.edgeData).toHaveLength(1)
    expect(mixed.edgeData[0]).toMatchObject({
      weight: 3, capacityBps: 1_000_000_000, edgeCount: mode === "raw" ? 12 : 2,
      telemetryEligible: true, flowPps: 100, flowPpsAb: 40, flowPpsBa: 60,
      flowBps: 900, flowBpsAb: 200, flowBpsBa: 700,
      details: {telemetry_source: "counters"},
      connectionLabel: expect.stringContaining("Inferred"),
      topologyClassCounts: expect.objectContaining({backbone: 1, inferred: 1}),
    })

    if (mode === "managed") expect(mixed.edgeData[0].relationIds).toEqual(["backbone", inferredId].sort())
    ctx.state.topologyLayers.inferred = false
    const backboneOnly = ctx.buildVisibleGraphData(graph)
    if (mode === "managed") expect(backboneOnly.edgeData[0].relationIds).toEqual(["backbone"])
    expect(backboneOnly.edgeData[0]).toMatchObject({
      connectionLabel: "LLDP",
      flowPps: 100,
      topologyClass: "backbone",
      topologyClassCounts: expect.objectContaining({backbone: 1, inferred: 0}),
    })
    expect(ctx.state.layoutEngine.layout).not.toHaveBeenCalled()
  })

  it("buildVisibleGraphData creates visible node/edge data and clears stale edge keys", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      nodes: [
        {id: "n1", x: 1, y: 2, state: 0, label: "Node 1", pps: 10, operUp: 1, details: {}},
        {id: "n2", x: 3, y: 4, state: 1, label: "Node 2", pps: 20, operUp: 2, details: {}},
      ],
      edges: [{source: 0, target: 1, flowPps: 10, flowBps: 100, capacityBps: 1000, label: "mpls link"}],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.nodeData).toHaveLength(2)
    expect(out.edgeData).toHaveLength(1)
    expect(out.edgeLabelData).toHaveLength(1)
    expect(out.edgeData[0].sourceId).toEqual("n1")
    expect(out.edgeData[0].targetId).toEqual("n2")
    expect(out.edgeData[0].connectionLabel).toEqual("MPLS")
    expect(out.edgeData[0].telemetryEligible).toEqual(true)
    expect(out.edgeData[0].topologyClass).toEqual("backbone")
    expect(out.edgeData[0].flowPpsAb).toEqual(0)
    expect(out.edgeData[0].flowPpsBa).toEqual(0)
    expect(out.edgeData[0].flowBpsAb).toEqual(0)
    expect(out.edgeData[0].flowBpsBa).toEqual(0)
    expect(ctx.state.hoveredEdgeKey).toEqual(null)
    expect(ctx.state.selectedEdgeKey).toEqual(null)
    expect(ctx.state.lastVisibleNodeCount).toEqual(2)
    expect(ctx.state.lastVisibleEdgeCount).toEqual(1)
  })

  it("buildVisibleGraphData keeps the full graph visible when a node is selected", () => {
    const ctx = baseContext({
      state: {selectedNodeIndex: 1},
      overrides: {computeTraversalMask: vi.fn(() => Uint8Array.from([0, 1]))},
    })

    const effective = {
      shape: "local",
      nodes: [
        {id: "n1", x: 1, y: 2, state: 0, label: "Node 1", pps: 10, operUp: 1, details: {}},
        {id: "n2", x: 3, y: 4, state: 1, label: "Node 2", pps: 20, operUp: 2, details: {}},
      ],
      edges: [{source: 0, target: 1, flowPps: 10, flowBps: 100, capacityBps: 1000, label: "mpls link"}],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.nodeData).toHaveLength(2)
    expect(out.nodeData.map((node) => node.id)).toEqual(["n1", "n2"])
    expect(out.selectedVisibleNode?.id).toEqual("n2")
    expect(out.edgeData).toHaveLength(1)
    expect(ctx.computeTraversalMask).not.toHaveBeenCalled()
  })

  it("buildVisibleGraphData handles clustered shape via sourceCluster/targetCluster ids", () => {
    const ctx = baseContext()
    const effective = {
      shape: "global",
      nodes: [
        {id: "c1", x: 10, y: 20, state: 0, label: "Cluster 1", clusterCount: 3, operUp: 1, details: {}},
        {id: "c2", x: 30, y: 40, state: 2, label: "Cluster 2", clusterCount: 2, operUp: 1, details: {}},
      ],
      edges: [{sourceCluster: "c1", targetCluster: "c2", flowPps: 55, flowBps: 1000, capacityBps: 10_000}],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.edgeData).toHaveLength(1)
    expect(out.edgeData[0].sourceId).toEqual("c1")
    expect(out.edgeData[0].targetId).toEqual("c2")
    expect(out.selectedVisibleNode).toEqual(null)
  })

  it("buildVisibleGraphData preserves telemetry eligibility from either key style", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      nodes: [
        {id: "n1", x: 1, y: 2, state: 0, label: "Node 1", pps: 10, operUp: 1, details: {}},
        {id: "n2", x: 3, y: 4, state: 1, label: "Node 2", pps: 20, operUp: 2, details: {}},
      ],
      edges: [
        {
          source: 0,
          target: 1,
          flowPps: 10,
          flowPpsAb: 7,
          flowPpsBa: 3,
          flowBps: 100,
          flowBpsAb: 70,
          flowBpsBa: 30,
          capacityBps: 1000,
          telemetry_eligible: false,
        },
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)
    expect(out.edgeData).toHaveLength(1)
    expect(out.edgeData[0].telemetryEligible).toEqual(false)
    expect(out.edgeData[0].flowPpsAb).toEqual(7)
    expect(out.edgeData[0].flowPpsBa).toEqual(3)
    expect(out.edgeData[0].flowBpsAb).toEqual(70)
    expect(out.edgeData[0].flowBpsBa).toEqual(30)
  })

  it("buildVisibleGraphData collapses duplicate visual edges for identical endpoints", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      nodes: [
        {id: "n1", x: 1, y: 2, state: 0, label: "Node 1", pps: 10, operUp: 1, details: {}},
        {id: "n2", x: 3, y: 4, state: 1, label: "Node 2", pps: 20, operUp: 2, details: {}},
      ],
      edges: [
        {
          id: "edge-canonical-a",
          source: 0,
          target: 1,
          flowPps: 100,
          flowPpsAb: 70,
          flowPpsBa: 30,
          flowBps: 1000,
          flowBpsAb: 700,
          flowBpsBa: 300,
          capacityBps: 10_000,
          telemetryEligible: true,
        },
        {
          id: "edge-canonical-b",
          source: 0,
          target: 1,
          flowPps: 55,
          flowPpsAb: 50,
          flowPpsBa: 5,
          flowBps: 550,
          flowBpsAb: 500,
          flowBpsBa: 50,
          capacityBps: 10_000,
          telemetryEligible: true,
        },
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)
    expect(out.edgeData).toHaveLength(1)
    expect(out.edgeData[0].interactionKey).toEqual("local:pair:n1:n2")
    expect(out.edgeData[0].flowPpsAb).toEqual(120)
    expect(out.edgeData[0].flowPpsBa).toEqual(35)
    expect(out.edgeData[0].flowBpsAb).toEqual(1200)
    expect(out.edgeData[0].flowBpsBa).toEqual(350)
    expect(out.edgeData[0].edgeCount).toEqual(2)
    expect(out.edgeData[0].topologyClassCounts.backbone).toEqual(2)
  })

  it("buildVisibleGraphData collapses reverse-direction duplicates into one canonical pair", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      nodes: [
        {id: "a", x: 1, y: 2, state: 0, label: "A", pps: 10, operUp: 1, details: {}},
        {id: "b", x: 3, y: 4, state: 1, label: "B", pps: 20, operUp: 2, details: {}},
      ],
      edges: [
        {
          id: "forward",
          source: 0,
          target: 1,
          flowPps: 80,
          flowPpsAb: 60,
          flowPpsBa: 20,
          flowBps: 800,
          flowBpsAb: 600,
          flowBpsBa: 200,
          capacityBps: 10_000,
          telemetryEligible: true,
          topologyClass: "backbone",
        },
        {
          id: "reverse",
          source: 1,
          target: 0,
          flowPps: 50,
          flowPpsAb: 35,
          flowPpsBa: 15,
          flowBps: 500,
          flowBpsAb: 350,
          flowBpsBa: 150,
          capacityBps: 10_000,
          telemetryEligible: true,
          topologyClass: "logical",
        },
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.edgeData).toHaveLength(1)
    expect(out.edgeData[0].sourceId).toEqual("a")
    expect(out.edgeData[0].targetId).toEqual("b")
    expect(out.edgeData[0].flowPpsAb).toEqual(75)
    expect(out.edgeData[0].flowPpsBa).toEqual(55)
    expect(out.edgeData[0].flowBpsAb).toEqual(750)
    expect(out.edgeData[0].flowBpsBa).toEqual(550)
    expect(out.edgeData[0].topologyClassCounts.backbone).toEqual(1)
    expect(out.edgeData[0].topologyClassCounts.logical).toEqual(1)
    expect(out.edgeData[0].topologyClass).toEqual("")
  })

  it("buildVisibleGraphData hides endpoint-only nodes when the endpoint layer is disabled", () => {
    const ctx = baseContext({
      state: {
        topologyLayers: {backbone: true, inferred: false, endpoints: false},
      },
      overrides: {
        edgeEnabledByTopologyLayer: vi.fn((edge) => String(edge.topologyClass) !== "endpoints"),
      },
    })

    const effective = {
      shape: "local",
      nodes: [
        {id: "router", x: 1, y: 2, state: 0, label: "Router", pps: 10, operUp: 1, details: {}},
        {id: "switch", x: 3, y: 4, state: 1, label: "Switch", pps: 20, operUp: 2, details: {}},
        {id: "client", x: 5, y: 6, state: 1, label: "Client", pps: 5, operUp: 1, details: {}},
      ],
      edges: [
        {source: 0, target: 1, flowPps: 10, flowBps: 100, capacityBps: 1000, label: "router-switch", topologyClass: "backbone"},
        {source: 1, target: 2, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "switch-client", topologyClass: "endpoints"},
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.nodeData.map((node) => node.id)).toEqual(["router", "switch"])
    expect(out.edgeData).toHaveLength(1)
    expect(out.edgeData[0].sourceId).toEqual("router")
    expect(out.edgeData[0].targetId).toEqual("switch")
  })

  it("buildVisibleGraphData keeps attachment census summaries visible while raw endpoints stay hidden", () => {
    const ctx = baseContext({
      state: {
        topologyLayers: {backbone: true, inferred: false, endpoints: false},
      },
      overrides: {
        edgeEnabledByTopologyLayer: vi.fn((edge) => String(edge.topologyClass) !== "endpoints"),
      },
    })

    const effective = {
      shape: "local",
      nodes: [
        {id: "router", x: 1, y: 2, state: 0, label: "Router", pps: 10, operUp: 1, details: {}},
        {id: "switch", x: 3, y: 4, state: 1, label: "Switch", pps: 20, operUp: 2, details: {cluster_id: "cluster-a", cluster_kind: "endpoint-anchor", cluster_anchor_id: "switch"}},
        {id: "census", x: 5, y: 6, state: 1, label: "12 endpoints", pps: 5, operUp: 1, details: {cluster_id: "cluster-a", cluster_kind: "endpoint-summary", cluster_anchor_id: "switch"}},
        {id: "client", x: 7, y: 8, state: 1, label: "Client", pps: 5, operUp: 1, details: {cluster_kind: "endpoint-member"}},
      ],
      edges: [
        {source: 0, target: 1, flowPps: 10, flowBps: 100, capacityBps: 1000, label: "router-switch", topologyClass: "backbone"},
        {source: 1, target: 2, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "endpoint census", topologyClass: "endpoints"},
        {source: 2, target: 3, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "endpoint member", topologyClass: "endpoints"},
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.nodeData.map((node) => node.id)).toEqual(["router", "switch", "census"])
    expect(out.edgeData.map((edge) => [edge.sourceId, edge.targetId])).toEqual([
      ["census", "switch"],
      ["router", "switch"],
    ])
  })

  it("buildVisibleGraphData keeps expanded cluster members visible while the endpoint layer is off", () => {
    const ctx = baseContext({
      state: {
        topologyLayers: {backbone: true, inferred: false, endpoints: false},
      },
      overrides: {
        edgeEnabledByTopologyLayer: vi.fn((edge) => String(edge.topologyClass) !== "endpoints"),
      },
    })

    const effective = {
      shape: "local",
      nodes: [
        {id: "switch", x: 3, y: 4, state: 1, label: "Switch", pps: 20, operUp: 2, details: {cluster_id: "cluster-a", cluster_kind: "endpoint-anchor", cluster_anchor_id: "switch"}},
        {id: "census", x: 5, y: 6, state: 1, label: "12 endpoints", pps: 5, operUp: 1, details: {cluster_id: "cluster-a", cluster_kind: "endpoint-summary", cluster_expanded: true, cluster_anchor_id: "switch"}},
        {
          id: "client",
          x: 7,
          y: 8,
          state: 1,
          label: "Client",
          pps: 5,
          operUp: 1,
          details: {cluster_id: "cluster-a", cluster_kind: "endpoint-member", cluster_expanded: true, cluster_anchor_id: "switch"},
        },
      ],
      edges: [
        {source: 0, target: 1, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "endpoint census", topologyClass: "endpoints"},
        {source: 1, target: 2, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "endpoint member", topologyClass: "endpoints"},
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.nodeData.map((node) => node.id)).toEqual(["switch", "client"])
    expect(out.edgeData.map((edge) => [edge.sourceId, edge.targetId])).toEqual([["client", "switch"]])
  })

  it("buildVisibleGraphData preserves every member link from an expanded cluster", () => {
    const ctx = baseContext({
      state: {
        topologyLayers: {backbone: true, inferred: false, endpoints: true, last_known: true},
      },
    })

    const effective = {
      shape: "local",
      nodes: [
        {
          id: "switch",
          x: 0,
          y: 0,
          state: 1,
          label: "Switch",
          pps: 20,
          operUp: 2,
          details: {cluster_id: "cluster:endpoints:test", cluster_kind: "endpoint-anchor"},
        },
        {
          id: "census",
          x: 10,
          y: 0,
          state: 1,
          label: "4 endpoints",
          pps: 5,
          operUp: 1,
          details: {
            cluster_id: "cluster:endpoints:test",
            cluster_kind: "endpoint-summary",
            cluster_expanded: true,
            cluster_anchor_id: "switch",
          },
        },
        {
          id: "client-near",
          x: 40,
          y: 0,
          state: 1,
          label: "192.168.1.10",
          pps: 5,
          operUp: 1,
          details: {
            cluster_id: "cluster:endpoints:test",
            cluster_kind: "endpoint-member",
            cluster_expanded: true,
            cluster_anchor_id: "switch",
          },
        },
        {
          id: "client-far",
          x: 80,
          y: 40,
          state: 1,
          label: "192.168.1.11",
          pps: 5,
          operUp: 1,
          details: {
            cluster_id: "cluster:endpoints:test",
            cluster_kind: "endpoint-member",
            cluster_expanded: true,
            cluster_anchor_id: "switch",
          },
        },
        {
          id: "client-farther",
          x: 80,
          y: 80,
          state: 1,
          label: "192.168.1.12",
          pps: 5,
          operUp: 1,
          details: {
            cluster_id: "cluster:endpoints:test",
            cluster_kind: "endpoint-member",
            cluster_expanded: true,
            cluster_anchor_id: "switch",
          },
        },
      ],
      edges: [
        {source: 0, target: 1, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "census", topologyClass: "endpoints"},
        {source: 1, target: 2, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "near", topologyClass: "endpoints", id: "near-current"},
        {source: 1, target: 2, flowPps: 70, flowBps: 700, capacityBps: 1000, label: "near-stale", topologyClass: "endpoints", stale: true, id: "near-stale"},
        {source: 1, target: 3, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "far", topologyClass: "endpoints"},
        {source: 1, target: 4, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "farther", topologyClass: "endpoints"},
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.nodeData.map((node) => node.id).sort()).toEqual([
      "client-far",
      "client-farther",
      "client-near",
      "switch",
    ])
    expect(out.edgeData).toHaveLength(4)
    expect(out.edgeData.map((edge) => [edge.sourceId, edge.targetId]).sort()).toEqual([
      ["client-near", "switch"],
      ["client-near", "switch"],
      ["client-far", "switch"],
      ["client-farther", "switch"],
    ].sort())
    expect(out.edgeData.filter((edge) => edge.sourceId === "client-near" || edge.targetId === "client-near")).toHaveLength(2)
    expect(out.edgeData.some((edge) => edge.stale === true && edge.flowPps === 0 && edge.telemetryEligible === false)).toBe(true)

    ctx.state.topologyLayers.last_known = false
    const current = ctx.buildVisibleGraphData(effective)
    expect(current.edgeData).toHaveLength(3)
    expect(current.edgeData.every(edge => !edge.stale)).toBe(true)
    expect(current.nodeData.map(node => node.id).sort()).toEqual(out.nodeData.map(node => node.id).sort())
  })

  it("buildVisibleGraphData keeps endpoint nodes visible when the endpoint layer is enabled", () => {
    const ctx = baseContext({
      state: {
        topologyLayers: {backbone: true, inferred: false, endpoints: true},
      },
    })

    const effective = {
      shape: "local",
      nodes: [
        {id: "router", x: 1, y: 2, state: 0, label: "Router", pps: 10, operUp: 1, details: {}},
        {id: "switch", x: 3, y: 4, state: 1, label: "Switch", pps: 20, operUp: 2, details: {}},
        {id: "client", x: 5, y: 6, state: 1, label: "Client", pps: 5, operUp: 1, details: {}},
      ],
      edges: [
        {source: 0, target: 1, flowPps: 10, flowBps: 100, capacityBps: 1000, label: "router-switch", topologyClass: "backbone"},
        {source: 1, target: 2, flowPps: 5, flowBps: 50, capacityBps: 1000, label: "switch-client", topologyClass: "endpoint"},
      ],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(out.nodeData.map((node) => node.id)).toEqual(["router", "switch", "client"])
    expect(out.edgeData).toHaveLength(2)
    const endpointEdge = out.edgeData.find((edge) => edge.sourceId === "client" || edge.targetId === "client")
    expect(endpointEdge?.topologyClass).toEqual("endpoints")
  })

  it("keeps one record per node across filter, selection and hover renders", () => {
    const masks = [
      Uint8Array.from([1, 1, 1]),
      Uint8Array.from([1, 0, 1]),
    ]
    const ctx = baseContext({
      overrides: {visibilityMask: vi.fn(() => masks.shift() || Uint8Array.from([1, 0, 1]))},
    })
    const effective = {
      shape: "local",
      nodes: [
        {id: "a", x: 1, y: 2, state: 0, label: "A", details: {}},
        {id: "b", x: 3, y: 4, state: 1, label: "B", details: {}},
        {id: "c", x: 5, y: 6, state: 2, label: "C", details: {}},
      ],
      edges: [],
    }

    const first = ctx.buildVisibleGraphData(effective)
    // A filter hides "b"; the next render must not rebuild node objects.
    const filtered = ctx.buildVisibleGraphData(effective)
    ctx.state.selectedNodeIndex = 2
    const selected = ctx.buildVisibleGraphData(effective)

    expect(first.nodeData.map((node) => node.id)).toEqual(["a", "b", "c"])
    expect(filtered.nodeData.map((node) => node.id)).toEqual(["a", "c"])
    expect(filtered.nodeData[0]).toBe(first.nodeData[0])
    expect(filtered.nodeData[1]).toBe(first.nodeData[2])
    expect(first.nodeData[1].visible).toBe(false)
    expect(selected.nodeData[1]).toBe(first.nodeData[2])
    expect(selected.selectedVisibleNode).toBe(first.nodeData[2])
    expect(selected.nodeData[1].selected).toBe(true)
    expect(selected.nodeData[1].position).toEqual([5, 6, 0])

    // The Wasm/JS mask gets the same typed state column every time.
    const [firstStates] = ctx.visibilityMask.mock.calls[0]
    expect(firstStates).toBeInstanceOf(Uint8Array)
    expect(Array.from(firstStates)).toEqual([0, 1, 2])
    expect(ctx.visibilityMask.mock.calls.every(([states]) => states === firstStates)).toBe(true)
  })

  it("resolves a node's state reason on read against the latest render", () => {
    const ctx = baseContext()
    const effective = {
      shape: "local",
      nodes: [{id: "a", x: 0, y: 0, state: 1, label: "A", details: {}}],
      edges: [],
    }

    const out = ctx.buildVisibleGraphData(effective)

    expect(ctx.stateReasonForNode).not.toHaveBeenCalled()
    expect(out.nodeData[0].stateReason).toBe("reason")
    expect(ctx.stateReasonForNode).toHaveBeenCalledTimes(1)
    expect(ctx.stateReasonForNode.mock.calls[0][0]).toBe(out.nodeData[0])
  })
})

describe("bounded observation inspection", () => {
  it("maps fresh directional guest traffic onto a reversed route and clears it without changing the scene", () => {
    const decoder = createStateBackedContext({}, {normalizeDisplayLabel: (value, fallback) => value || fallback})
    Object.assign(decoder, bindApi(decoder, godViewLifecycleStreamDecodeMethods))
    const decoded = decoder.decodeArrowGraph(snapshotIpcBytes({
      metadataEntries: [["payload_kind", "detail"], ["layout_profile", "radial-overview"]],
      nodes: [{id: "host"}, {id: "guest"}, {id: "relay"}],
      edges: [
        {source: 2, target: 1, topologyClass: "inferred", details: {id: "observation"}},
        {source: 1, target: 0, topologyClass: "hosted", telemetryEligible: false, details: {id: "hosting"}},
        {source: 2, target: 0, topologyClass: "backbone", details: {id: "old", stale: true}},
      ],
    }))
    expect(decoded.sceneEdgeCount).toBe(3)
    const [observation, hosting, old] = decoded.edges
    const ctx = baseContext({state: {sceneTraffic: [[91, 92, 93, 94], [2, null, 5, 23], [101, 102, 103, 104]]}})
    const scene = {
      nodes: decoded.nodes, edges: [hosting, old, observation],
      _topologyScene: {routes: decoded.edges.map(edge => ({
        id: edge.details.id, relationIds: [edge.id], sourceId: decoded.nodes[edge.target].id,
        targetId: decoded.nodes[edge.source].id, points: [{x: 0, y: 0}, {x: 42, y: 0}],
      }))},
    }
    const render = () => ctx.buildTopologySceneEdgeData(scene, edge => edge.topologyClass)
    expect(render().map(e => [e.flowPpsAb, e.flowPpsBa, e.flowBpsAb, e.flowBpsBa])).toEqual([
      [0, 0, 0, 0], [null, 2, 184, 40], [0, 0, 0, 0],
    ])
    ctx.state.sceneTraffic = null
    expect(render().map(e => e.flowBps)).toEqual([0, null, 0])
    expect(decoded.columns.parsedDetailCounts()).toEqual({nodes: 0, edges: 0})
  })

  it.each([
    // [rows for a->b and b->a], grouped [ppsAb, ppsBa, bpsAb, bpsBa], total pps, animated, tooltip pps
    ["unknown", [[null, null, null, null], [null, null, null, null]], [null, null, null, null], null, false, null],
    ["measured zero", [[0, null, null, null], [null, null, null, null]], [0, null, null, null], 0, false, "0 pps"],
    ["fractional packets", [[null, 0.1, null, null], [0.2, 0, null, null]], [0, 0.1 + 0.2, null, null], 0.1 + 0.2, true, "&lt;1 pps"],
    ["octets without packets", [[null, null, 100, null], [null, null, null, 0]], [null, null, 800, null], null, true, null],
    ["packets from each member", [[3, null, null, null], [4, 0, null, 2]], [3, 4, 16, null], 7, true, "7 pps"],
  ])("keeps %s distinct through grouping, animation and the tooltip", (_name, sceneTraffic, rates, total, animated, pps) => {
    const ctx = baseContext({state: {sceneTraffic}, overrides: {
      formatPps: godViewRenderingStyleEdgeTelemetryMethods.formatPps,
      escapeHtml: godViewRenderingSelectionMethods.escapeHtml,
    }})
    const edge = (sceneRow, source, target) => ({id: `oak-${sceneRow}`, sceneRow, source, target, topologyClass: "backbone",
      telemetryEligible: false, flowPps: 0, flowPpsAb: 0, flowPpsBa: 0, flowBps: 0, flowBpsAb: 0, flowBpsBa: 0,
      details: {id: `oak-${sceneRow}`}})
    const edges = [edge(0, 0, 1), edge(1, 1, 0)]
    const nodes = [{id: "a"}, {id: "b"}]
    const [grouped] = ctx.buildTopologySceneEdgeData({nodes, edges, _topologyScene: {routes: [{
      id: "shared", relationIds: edges.map(item => topologyRelationId(item, nodes)), sourceId: "a", targetId: "b",
      points: [{x: 0, y: 0}, {x: 42, y: 0}],
    }]}}, item => item.topologyClass)
    expect([grouped.flowPpsAb, grouped.flowPpsBa, grouped.flowBpsAb, grouped.flowBpsBa]).toEqual(rates)
    expect(grouped.flowPps).toBe(total)
    expect(godViewRenderingStyleEdgeParticleMethods.buildPacketFlowEdges.call({}, [grouped]).length > 0).toBe(animated)
    const {html} = godViewRenderingTooltipMethods.getNodeTooltip.call(ctx, {object: grouped, layer: {id: "god-view-edges-mantle"}})
    expect(html.match(/<div>([^<]* pps)<\/div>/)?.[1] ?? null).toBe(pps)
  })

  it("shows a shared stored time only for the inspected bounded route", () => {
    const decoder = createStateBackedContext({}, {
      normalizeDisplayLabel: (value, fallback) => (typeof value === "string" && value.trim() !== "" ? value : fallback),
    })
    Object.assign(decoder, bindApi(decoder, godViewLifecycleStreamDecodeMethods))
    const decoded = decoder.decodeArrowGraph(snapshotIpcBytes({
      metadataEntries: [["payload_kind", "detail"], ["layout_profile", "radial-overview"]],
      nodes: [
        {id: "core", label: "core"},
        {id: "access", label: "access"},
        {id: "leaf", label: "leaf"},
      ],
      edges: [
        {source: 0, target: 1, details: {id: "shared-a", last_seen: "2020-01-01T00:00:00Z", source_if_index: 1, target_if_index: 1}},
        {source: 0, target: 1, details: {id: "shared-b", last_seen: "2020-01-01T00:00:00Z", source_if_index: 2, target_if_index: 2}},
        {source: 0, target: 2, details: {id: "mixed-a", last_seen: "2020-01-01T00:00:00Z", source_if_index: 3, target_if_index: 3}},
        {source: 0, target: 2, details: {id: "mixed-b", last_seen: "2021-05-01T00:00:00Z", source_if_index: 4, target_if_index: 4}},
        {source: 1, target: 2, details: {id: "only", last_seen: "2024-06-01T00:00:00Z", source_if_index: 5, target_if_index: 5}},
      ],
    }))
    expect(decoded.columns.parsedDetailCounts()).toEqual({nodes: 0, edges: 0})
    const relationId = (detailsId) => decoded.edges.find((edge) => edge.details.id === detailsId).id
    const ctx = baseContext({
      state: {selectedEdgeKey: "local:route-shared", hoveredEdgeKey: null},
      overrides: {selectEdgeLabels: godViewRenderingSelectionMethods.selectEdgeLabels},
    })
    const prepared = ctx.buildTopologySceneEdgeData({
      nodes: decoded.nodes,
      edges: decoded.edges,
      _topologyScene: {
        routes: [
          {id: "route-shared", sourceId: "core", targetId: "access", points: [{x: 0, y: 0}, {x: 40, y: 0}], relationIds: [relationId("shared-a"), relationId("shared-b")]},
          {id: "route-mixed", sourceId: "core", targetId: "leaf", points: [{x: 0, y: 0}, {x: 0, y: 40}], relationIds: [relationId("mixed-a"), relationId("mixed-b")]},
          {id: "route-only", sourceId: "access", targetId: "leaf", points: [{x: 40, y: 0}, {x: 0, y: 40}], relationIds: [relationId("only")]},
        ],
      },
    }, (edge) => edge.topologyClass || "backbone", () => true, () => true)
    expect(decoded.columns.parsedDetailCounts()).toEqual({nodes: 0, edges: 0})

    const shared = ctx.selectEdgeLabels(prepared, "local")
    expect(shared).toHaveLength(1)
    expect(shared[0].lastSeen).toBe("2020-01-01T00:00:00Z")
    expect(shared[0].connectionLabel).toContain("2020-01-01T00:00:00Z")
    expect(decoded.columns.parsedDetailCounts()).toEqual({nodes: 0, edges: 2})

    ctx.state.selectedEdgeKey = "local:route-mixed"
    const mixed = ctx.selectEdgeLabels(prepared, "local")
    expect(mixed).toHaveLength(1)
    expect(mixed[0].lastSeen).toBeUndefined()
    expect(mixed[0].connectionLabel).not.toContain("2020-01-01T00:00:00Z")
    expect(mixed[0].connectionLabel).not.toContain("2021-05-01T00:00:00Z")
    expect(decoded.columns.parsedDetailCounts()).toEqual({nodes: 0, edges: 4})

    ctx.state.selectedEdgeKey = "local:route-only"
    const only = ctx.selectEdgeLabels(prepared, "local")
    expect(only[0].lastSeen).toBe("2024-06-01T00:00:00Z")
    expect(only[0].connectionLabel).toContain("2024-06-01T00:00:00Z")
    expect(decoded.columns.parsedDetailCounts()).toEqual({nodes: 0, edges: 5})
  })
})
