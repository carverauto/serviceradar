import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {register} from "node:module"
import test from "node:test"

import {
  LENSES,
  aggregateSites,
  buildNetmapViewModel,
  createReplayState,
  decodeTopologyReplayResponse,
  deviceDrilldownUrl,
  edgeStyle,
  interfaceDrilldownUrl,
  isValidCoordinate,
  linkStrokeWidth,
  returnToLiveMode,
  selectReplayFrame,
  stepReplayFrame,
  toggleReplayPlayback,
  utilizationBand,
} from "./src/netmap.js"

const SDK_CONFIG_STUB_LOADER = `
export async function resolve(specifier, context, nextResolve) {
  if (specifier === "@carverauto/serviceradar-dashboard-sdk/config") {
    return {
      shortCircuit: true,
      url: "data:text/javascript,export function defineDashboardConfig(config){return config}",
    }
  }
  return nextResolve(specifier, context)
}
`

register(`data:text/javascript,${encodeURIComponent(SDK_CONFIG_STUB_LOADER)}`, import.meta.url)

function loadFixture(name) {
  return JSON.parse(readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8"))
}

const SRQL_SUPPORTED_ENTITIES = new Set([
  "devices",
  "interfaces",
  "timeseries_metrics",
  "snmp_metrics",
  "gnmi_metrics",
])

const ALLOWED_MANIFEST_CAPABILITIES = new Set([
  "srql.execute",
  "saved_queries.read",
  "dashboard.preferences.read",
  "dashboard.preferences.write",
  "navigation.open",
  "popup.open",
  "details.open",
  "map.basemap.read",
  "map.deck.render",
  "camera.stream.view",
  "actions.invoke",
  "events.subscribe",
  "api.proxy",
])

test("exported dashboard.config.mjs manifest satisfies SRQL and capability contracts", async () => {
  const {default: config} = await import("./dashboard.config.mjs")
  const manifest = config?.manifest

  assert.equal(manifest.id, "dev.serviceradar.backbone-netmap")
  assert.equal(manifest.version, "0.1.0")
  assert.equal(manifest.metadata?.replay_endpoint, "/api/v1/topology/replay")
  assert.ok(Array.isArray(manifest.capabilities) && manifest.capabilities.length > 0)

  for (const cap of manifest.capabilities) {
    assert.ok(ALLOWED_MANIFEST_CAPABILITIES.has(cap), `unsupported manifest capability: ${cap}`)
  }
  assert.ok(manifest.capabilities.includes("srql.execute"))
  assert.ok(manifest.capabilities.includes("map.deck.render"))
  assert.ok(manifest.capabilities.includes("navigation.open"))

  assert.ok(Array.isArray(manifest.data_frames) && manifest.data_frames.length >= 3)
  for (const frame of manifest.data_frames) {
    assert.equal(typeof frame.query, "string")
    const entityMatch = frame.query.match(/\bin:([a-z0-9_]+)/i)
    assert.ok(entityMatch, `frame ${frame.id} missing in:<entity>`)
    assert.ok(
      SRQL_SUPPORTED_ENTITIES.has(entityMatch[1]),
      `frame ${frame.id} references unsupported SRQL entity ${entityMatch[1]}`,
    )
    assert.doesNotMatch(frame.query, /\blatest:/i, `frame ${frame.id} uses unsupported latest: filter`)
    assert.doesNotMatch(frame.query, /\blatency_ms\b/i, `frame ${frame.id} requests unused latency_ms`)
  }

  const interfacesFrame = manifest.data_frames.find((f) => f.id === "interfaces")
  assert.ok(interfacesFrame, "interfaces frame must be declared")
  assert.ok(interfacesFrame.fields.includes("uid"), "interfaces frame must project uid")
  assert.ok(interfacesFrame.fields.includes("interface_uid"), "interfaces frame must project interface_uid")
  assert.ok(!interfacesFrame.fields.includes("device_uid"), "interfaces frame must not request nonexistent device_uid")

  const metricsFrame = manifest.data_frames.find((f) => f.id === "device_metrics")
  assert.ok(metricsFrame, "device_metrics frame must be declared")
  assert.match(metricsFrame.query, /\bcpu\.usage_percent\b/)
  assert.match(metricsFrame.query, /\bmemory\.used_percent\b/)
  assert.match(metricsFrame.query, /\bsysUpTime\b/)
  assert.doesNotMatch(metricsFrame.query, /\b(cpu_pct|memory_pct|uptime_seconds)\b/)
})

test("utilization bands and speed-scaled stroke widths map accurately across tiers", () => {
  assert.equal(utilizationBand(0).id, "idle")
  assert.equal(utilizationBand(19.9).id, "low")
  assert.equal(utilizationBand(20).id, "moderate")
  assert.equal(utilizationBand(39.9).id, "moderate")
  assert.equal(utilizationBand(40).id, "elevated")
  assert.equal(utilizationBand(59.9).id, "elevated")
  assert.equal(utilizationBand(60).id, "high")
  assert.equal(utilizationBand(79.9).id, "high")
  assert.equal(utilizationBand(80).id, "critical")
  assert.equal(utilizationBand(100).id, "critical")

  const w1g = linkStrokeWidth(1_000_000_000)
  const w10g = linkStrokeWidth(10_000_000_000)
  const w40g = linkStrokeWidth(40_000_000_000)
  const w100g = linkStrokeWidth(100_000_000_000)
  const w400g = linkStrokeWidth(400_000_000_000)
  assert.ok(w1g < w10g && w10g < w40g && w40g < w100g && w100g < w400g)
})

test("edge styling highlights packet errors and discards and switches supported lenses", () => {
  assert.deepEqual(LENSES, ["utilization", "errors", "availability"])

  const cleanEdge = {
    capacity_bps: 100_000_000_000,
    rx_bps: 25_000_000_000,
    tx_bps: 10_000_000_000,
    errors_per_sec: 0,
    discards_per_sec: 0,
    status: "up",
  }
  const errorEdge = {
    ...cleanEdge,
    rx_bps: 85_000_000_000,
    errors_per_sec: 3.5,
    discards_per_sec: 8.0,
    status: "error",
  }

  const cleanUtil = edgeStyle(cleanEdge, "utilization")
  assert.equal(cleanUtil.band, "moderate")
  assert.equal(cleanUtil.hasErrors, false)
  assert.equal(cleanUtil.outlineColor, null)

  const errUtil = edgeStyle(errorEdge, "utilization")
  assert.equal(errUtil.band, "critical")
  assert.equal(errUtil.hasErrors, true)
  assert.ok(Array.isArray(errUtil.outlineColor))
  assert.ok(errUtil.outlineWidth > errUtil.strokeWidth)

  assert.equal(edgeStyle(errorEdge, "errors").hex, "#dc2626")
  assert.equal(edgeStyle(cleanEdge, "availability").hex, "#10b981")
  assert.equal(edgeStyle(errorEdge, "availability").hex, "#f59e0b")
})

test("coordinate validation accepts equator and prime meridian while rejecting null island", () => {
  assert.equal(isValidCoordinate(0, 30.25), true)
  assert.equal(isValidCoordinate(51.5, 0), true)
  assert.equal(isValidCoordinate(0, 0), false)
  assert.equal(isValidCoordinate(95, -10), false)
  assert.equal(isValidCoordinate(35, 190), false)
})

test("site aggregation averages per-core sysmon CPU, uses newest producer samples, and exposes member drilldowns", () => {
  const sites = aggregateSites(
    [
      {
        uid: "sr:dev-a",
        hostname: "rtr-a.example.net",
        site_name: "west-pop",
        latitude: 37.77,
        longitude: -122.41,
        is_available: true,
        alert_count: 1,
      },
      {
        uid: "sr:dev-b",
        hostname: "rtr-b.example.net",
        site_name: "west-pop",
        latitude: 37.79,
        longitude: -122.43,
        is_available: false,
        alert_count: 2,
      },
      {
        uid: "sr:dev-bad",
        hostname: "rtr-bad.example.net",
        site_name: "bad-pop",
        latitude: 0,
        longitude: 0,
      },
    ],
    [
      // Device A: 2 cores at 12:00 (10% and 30% -> 20% avg) plus stale 11:30 sample (99%).
      {device_id: "sr:dev-a", metric_name: "cpu.usage_percent", value: 10, tags: {core_id: "0"}, timestamp: "2026-12-31T12:00:00Z"},
      {device_id: "sr:dev-a", metric_name: "cpu.usage_percent", value: 30, tags: {core_id: "1"}, timestamp: "2026-12-31T12:00:00Z"},
      {device_id: "sr:dev-a", metric_name: "cpu.usage_percent", value: 99, tags: {core_id: "0"}, timestamp: "2026-12-31T11:30:00Z"},
      // Device B: 2 cores at 12:00 (50% and 70% -> 60% avg).
      {device_id: "sr:dev-b", metric_name: "cpu.usage_percent", value: 50, tags: {core_id: "0"}, timestamp: "2026-12-31T12:00:00Z"},
      {device_id: "sr:dev-b", metric_name: "cpu.usage_percent", value: 70, tags: {core_id: "1"}, timestamp: "2026-12-31T12:00:00Z"},
      {device_id: "sr:dev-a", metric_name: "memory.used_percent", value: 40, timestamp: "2026-12-31T12:00:00Z"},
      {device_id: "sr:dev-a", metric_name: "memory.used_percent", value: 95, timestamp: "2026-12-31T11:30:00Z"},
      {device_id: "sr:dev-b", metric_name: "memory.used_percent", value: 80, timestamp: "2026-12-31T12:00:00Z"},
      {device_id: "sr:dev-a", metric_name: "sysUpTime", value: 90_000, timestamp: "2026-12-31T12:00:00Z"},
      {device_id: "sr:dev-b", metric_name: "sysUpTime", value: 3_600, timestamp: "2026-12-31T12:00:00Z"},
    ],
  )

  assert.equal(sites.length, 1)
  assert.equal(sites[0].site_name, "west-pop")
  assert.equal(sites[0].device_count, 2)
  assert.equal(sites[0].cpu_pct, 40)
  assert.equal(sites[0].memory_pct, 60)
  assert.equal(sites[0].uptime_seconds, 3_600)
  assert.equal(sites[0].is_available, false)
  assert.equal(sites[0].alert_count, 3)
  assert.equal(sites[0].drilldown_url, "/devices/sr%3Adev-a")
  assert.deepEqual(
    sites[0].devices.map((d) => d.drilldown_url),
    ["/devices/sr%3Adev-a", "/devices/sr%3Adev-b"],
  )
})

test("decodes /api/v1/topology/replay envelope and isolates historical frames from live state", () => {
  const steady = loadFixture("backbone-steady.json")
  const degraded = loadFixture("backbone-degraded.json")

  const apiEnvelope = {
    data: {
      live: {captured_at: "2026-12-31T12:00:00Z", edge_count: steady.live_edges.length, edges: steady.live_edges},
      frames: degraded.replay_frames,
      meta: {count: degraded.replay_frames.length, limit: 120},
    },
  }
  const decoded = decodeTopologyReplayResponse(apiEnvelope)
  assert.equal(decoded.frames.length, 2)
  assert.equal(decoded.live.edges.length, 2)
  assert.deepEqual(decodeTopologyReplayResponse({frames: degraded.replay_frames}), {
    frames: [],
    live: null,
    meta: null,
  })

  // Live mode joins live edges with in:interfaces by real uid + interface_uid
  // and combines sysmon/SNMP producer metrics across device_metrics and snmp_metrics.
  const steadyMetrics = [
    ...steady.frames.find((f) => f.id === "device_metrics").results,
    ...steady.frames.find((f) => f.id === "snmp_metrics").results,
    ...steady.frames.find((f) => f.id === "gnmi_metrics").results,
  ]
  const liveModel = buildNetmapViewModel({
    devices: steady.frames.find((f) => f.id === "devices").results,
    interfaces: steady.frames.find((f) => f.id === "interfaces").results,
    metrics: steadyMetrics,
    edges: decoded.live.edges,
    replayFrames: decoded.frames,
    mode: "live",
    lens: "utilization",
  })
  assert.equal(liveModel.mode, "live")
  assert.equal(liveModel.summary.siteCount, 3)
  assert.equal(liveModel.summary.linkCount, 2)
  assert.equal(liveModel.summary.erroredLinks, 0)
  const westSite = liveModel.sites.find((s) => s.site_code === "WEST")
  assert.equal(westSite.cpu_pct, 24.5)
  assert.equal(westSite.memory_pct, 41.2)
  assert.equal(westSite.uptime_seconds, 1_209_600)
  assert.equal(
    liveModel.links[0].source_drilldown_url,
    "/devices/sr%3Abb-west-1/interfaces/ifindex%3A1",
  )

  // Selecting an empty historical frame renders 0 sites/0 links (never leaks live devices/edges/metrics).
  const emptyHistoryFrame = {
    id: "00000000-0000-0000-0000-000000000999",
    captured_at: "2026-12-31T10:00:00Z",
    nodes: [],
    edges: [],
  }
  const missingMetricsFrame = {
    id: "00000000-0000-0000-0000-000000000998",
    captured_at: "2026-12-31T10:05:00Z",
    nodes: [
      {
        uid: "sr:bb-west-1",
        hostname: "bb-rtr-west-1.example.net",
        site_name: "west-pop",
        latitude: 37.7749,
        longitude: -122.4194,
        is_available: true,
      },
    ],
    edges: [],
  }

  const emptyHistoryModel = buildNetmapViewModel({
    devices: steady.frames.find((f) => f.id === "devices").results,
    interfaces: steady.frames.find((f) => f.id === "interfaces").results,
    metrics: steady.frames.find((f) => f.id === "device_metrics").results,
    edges: decoded.live.edges,
    replayFrames: [emptyHistoryFrame, missingMetricsFrame],
    replayIndex: 0,
    mode: "replay",
  })
  assert.equal(emptyHistoryModel.mode, "replay")
  assert.equal(emptyHistoryModel.summary.siteCount, 0)
  assert.equal(emptyHistoryModel.summary.linkCount, 0)

  const missingMetricsModel = buildNetmapViewModel({
    devices: steady.frames.find((f) => f.id === "devices").results,
    metrics: steady.frames.find((f) => f.id === "device_metrics").results,
    edges: decoded.live.edges,
    replayFrames: [emptyHistoryFrame, missingMetricsFrame],
    replayIndex: 1,
    mode: "replay",
  })
  assert.equal(missingMetricsModel.sites.length, 1)
  assert.equal(missingMetricsModel.sites[0].cpu_pct, null)
  assert.equal(missingMetricsModel.sites[0].memory_pct, null)
  assert.equal(missingMetricsModel.sites[0].uptime_seconds, null)

  // Scrubber state transitions + explicit Live toggle.
  let state = createReplayState(degraded.replay_frames, 0, "live")
  assert.equal(state.mode, "live")
  assert.equal(state.playing, false)
  state = toggleReplayPlayback(state)
  assert.equal(state.mode, "replay")
  assert.equal(state.playing, true)
  state = stepReplayFrame(state, 1)
  assert.equal(state.index, 1)
  state = stepReplayFrame(state, 1)
  assert.equal(state.index, 0)
  state = selectReplayFrame(state, 1)
  assert.equal(state.currentFrame.captured_at, "2026-12-31T12:15:00Z")
  state = returnToLiveMode(state)
  assert.equal(state.mode, "live")
  assert.equal(state.playing, false)
  assert.equal(state.currentFrame, null)

  const degradedReplayModel = buildNetmapViewModel({
    replayFrames: degraded.replay_frames,
    replayIndex: 1,
    mode: "replay",
    lens: "utilization",
  })
  assert.equal(degradedReplayModel.summary.erroredLinks, 2)
  assert.equal(degradedReplayModel.summary.totalAlerts, 9)
  assert.equal(deviceDrilldownUrl("sr:bb-east-1"), "/devices/sr%3Abb-east-1")
  assert.equal(
    interfaceDrilldownUrl("sr:bb-east-1", "ifindex:1"),
    "/devices/sr%3Abb-east-1/interfaces/ifindex%3A1",
  )
  assert.equal(interfaceDrilldownUrl("sr:bb-east-1", null), null)
})

test("single historical frame can enter replay at index 0, return to live, and re-enter replay", () => {
  const singleFrame = {
    id: "00000000-0000-0000-0000-000000000101",
    captured_at: "2026-12-31T12:00:00Z",
    nodes: [
      {
        uid: "sr:bb-hist-1",
        hostname: "bb-hist-1.example.net",
        site_code: "HIST1",
        site_name: "Historic POP",
        latitude: 39.7392,
        longitude: -104.9903,
        is_available: true,
      },
    ],
    edges: [],
  }

  let state = createReplayState([singleFrame], null, "live")
  assert.equal(state.mode, "live")
  assert.equal(state.index, 0)
  assert.equal(state.currentFrame, null)

  // Entering replay at the already-current index 0 switches mode without needing a slider delta.
  state = selectReplayFrame(state, state.index)
  assert.equal(state.mode, "replay")
  assert.equal(state.index, 0)
  assert.equal(state.currentFrame.id, singleFrame.id)

  const replayModel = buildNetmapViewModel({
    devices: [
      {
        uid: "sr:bb-live-1",
        hostname: "bb-live-1.example.net",
        site_code: "LIVE1",
        site_name: "Live POP",
        latitude: 40.7128,
        longitude: -74.006,
      },
    ],
    replayFrames: state.frames,
    replayIndex: state.index,
    mode: state.mode,
  })
  assert.equal(replayModel.mode, "replay")
  assert.deepEqual(
    replayModel.sites.map((s) => s.site_code),
    ["HIST1"],
  )

  state = returnToLiveMode(state)
  assert.equal(state.mode, "live")
  assert.equal(state.index, 0)
  assert.equal(state.currentFrame, null)

  state = selectReplayFrame(state, state.index)
  assert.equal(state.mode, "replay")
  assert.equal(state.index, 0)
  assert.equal(state.currentFrame.id, singleFrame.id)
})

test("site aggregation keys by stable site_code first and keeps identity namespaces distinct", () => {
  const devices = [
    {
      uid: "sr:rtr-east-1",
      hostname: "rtr-east-1.example.net",
      site_code: "EAST",
      site_name: "Main",
      latitude: 40.7128,
      longitude: -74.006,
      is_available: true,
    },
    {
      uid: "sr:rtr-west-1",
      hostname: "rtr-west-1.example.net",
      site_code: "WEST",
      site_name: "Main",
      latitude: 37.7749,
      longitude: -122.4194,
      is_available: false,
    },
    {
      uid: "sr:rtr-name-only",
      hostname: "rtr-name-only.example.net",
      site_name: "EAST",
      latitude: 51.5074,
      longitude: -0.1278,
      is_available: true,
    },
  ]

  const sites = aggregateSites(devices, [])
  assert.equal(sites.length, 3)

  const byId = new Map(sites.map((site) => [site.site_id, site]))
  assert.ok(byId.has("code:EAST"))
  assert.ok(byId.has("code:WEST"))
  assert.ok(byId.has("name:EAST"))

  assert.equal(byId.get("code:EAST").latitude, 40.7128)
  assert.equal(byId.get("code:EAST").is_available, true)
  assert.equal(byId.get("code:EAST").primary_device_uid, "sr:rtr-east-1")

  assert.equal(byId.get("code:WEST").latitude, 37.7749)
  assert.equal(byId.get("code:WEST").is_available, false)
  assert.equal(byId.get("code:WEST").primary_device_uid, "sr:rtr-west-1")

  assert.equal(byId.get("name:EAST").latitude, 51.5074)
  assert.equal(byId.get("name:EAST").site_code, null)

  const model = buildNetmapViewModel({
    devices,
    edges: [
      {
        source_uid: "sr:rtr-east-1",
        target_uid: "sr:rtr-west-1",
        capacity_bps: 100_000_000_000,
        rx_bps: 40_000_000_000,
        tx_bps: 35_000_000_000,
        status: "up",
      },
    ],
    mode: "live",
  })
  assert.equal(model.sites.length, 3)
  assert.equal(model.links.length, 1)
})
