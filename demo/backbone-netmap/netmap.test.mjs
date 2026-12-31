import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import test from "node:test"

import {
  SUPPORTED_SRQL_ENTITIES,
  aggregateSites,
  buildNetmapViewModel,
  createReplayState,
  deviceDrilldownUrl,
  edgeStyle,
  extractSrqlEntities,
  interfaceDrilldownUrl,
  isValidCoordinate,
  linkStrokeWidth,
  selectReplayFrame,
  stepReplayFrame,
  toggleReplayPlayback,
  utilizationBand,
} from "./src/netmap.js"

function loadFixture(name) {
  return JSON.parse(readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8"))
}

function readConfigText() {
  return readFileSync(new URL("./dashboard.config.mjs", import.meta.url), "utf8")
}

test("manifest uses supported SRQL entities and never references interface_rates", () => {
  const source = readConfigText()
  assert.match(source, /id:\s*"dev\.serviceradar\.backbone-netmap"/)
  assert.match(source, /version:\s*"0\.1\.0"/)
  assert.match(source, /"srql\.execute"/)
  assert.match(source, /"map\.render"/)
  assert.match(source, /\/api\/v1\/topology\/replay/)
  assert.doesNotMatch(source, /in:interface_rates/)

  const entityMatches = Array.from(source.matchAll(/\bin:([a-z0-9_]+)/gi)).map((m) => m[1])
  assert.ok(entityMatches.length >= 3, "manifest must declare SRQL data frames")
  for (const entity of entityMatches) {
    assert.ok(
      SUPPORTED_SRQL_ENTITIES.includes(entity),
      `unsupported SRQL entity in manifest: ${entity}`,
    )
  }

  const fakeManifest = {
    data_frames: entityMatches.map((entity, idx) => ({id: `f${idx}`, query: `in:${entity}`})),
  }
  assert.deepEqual(extractSrqlEntities(fakeManifest), entityMatches)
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

test("edge styling highlights packet errors and discards and switches lenses", () => {
  const cleanEdge = {
    capacity_bps: 100_000_000_000,
    rx_bps: 25_000_000_000,
    tx_bps: 10_000_000_000,
    errors_per_sec: 0,
    discards_per_sec: 0,
    latency_ms: 18,
    status: "up",
  }
  const errorEdge = {
    ...cleanEdge,
    rx_bps: 85_000_000_000,
    errors_per_sec: 3.5,
    discards_per_sec: 8.0,
    latency_ms: 95,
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
  assert.equal(edgeStyle(errorEdge, "latency").hex, "#ef4444")
})

test("coordinate validation accepts equator and prime meridian while rejecting null island", () => {
  assert.equal(isValidCoordinate(0, 30.25), true)
  assert.equal(isValidCoordinate(51.5, 0), true)
  assert.equal(isValidCoordinate(0, 0), false)
  assert.equal(isValidCoordinate(95, -10), false)
  assert.equal(isValidCoordinate(35, 190), false)
})

test("site aggregation combines CPU, memory, uptime, availability, and alert counts", () => {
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
      {device_uid: "sr:dev-a", metric_name: "cpu_pct", value: 20},
      {device_uid: "sr:dev-b", metric_name: "cpu_pct", value: 60},
      {device_uid: "sr:dev-a", metric_name: "memory_pct", value: 40},
      {device_uid: "sr:dev-b", metric_name: "memory_pct", value: 80},
      {device_uid: "sr:dev-a", metric_name: "uptime_seconds", value: 90_000},
      {device_uid: "sr:dev-b", metric_name: "uptime_seconds", value: 3_600},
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
})

test("replay scrubber state transitions and view-model build from steady and degraded fixtures", () => {
  const steady = loadFixture("backbone-steady.json")
  const degraded = loadFixture("backbone-degraded.json")

  let state = createReplayState(degraded.replay_frames, 0)
  assert.equal(state.index, 0)
  assert.equal(state.playing, false)
  state = toggleReplayPlayback(state)
  assert.equal(state.playing, true)
  state = stepReplayFrame(state, 1)
  assert.equal(state.index, 1)
  state = stepReplayFrame(state, 1)
  assert.equal(state.index, 0)
  state = selectReplayFrame(state, 1)
  assert.equal(state.currentFrame.captured_at, "2026-12-31T12:15:00Z")

  const steadyModel = buildNetmapViewModel({
    devices: steady.frames.find((f) => f.id === "devices").results,
    interfaces: steady.frames.find((f) => f.id === "interfaces").results,
    replayFrames: steady.replay_frames,
    lens: "utilization",
  })
  assert.equal(steadyModel.summary.siteCount, 3)
  assert.equal(steadyModel.summary.erroredLinks, 0)

  const degradedModel = buildNetmapViewModel({
    devices: degraded.frames.find((f) => f.id === "devices").results,
    interfaces: degraded.frames.find((f) => f.id === "interfaces").results,
    replayFrames: degraded.replay_frames,
    lens: "utilization",
  })
  assert.equal(degradedModel.summary.erroredLinks, 2)
  assert.equal(degradedModel.summary.totalAlerts, 9)
  assert.equal(deviceDrilldownUrl("sr:bb-east-1"), "/devices/sr%3Abb-east-1")
  assert.equal(interfaceDrilldownUrl("sr:bb-east-1:et-0/0/1"), "/interfaces/sr%3Abb-east-1%3Aet-0%2F0%2F1")
})
