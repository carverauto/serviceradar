import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import test from "node:test"

import {
  buildSparklineGeometry,
  buildSrqlQuery,
  extractDeviceLabel,
  extractHost,
  extractTags,
  parseEffectiveFilters,
  summarizeAsteriskTelemetry,
  summarizeFrameHealth,
} from "./src/asterisk.js"

test("probe status table never attaches stale RTT metadata from an earlier attempt to a timed-out probe", () => {
  const summary = summarizeAsteriskTelemetry({
    probeRows: [
      {
        timestamp: "2027-01-02T11:55:00Z",
        uid: "pbx01.example.com",
        target_device_ip: "192.0.2.10",
        value: 1,
        tags: {check: "sip_wss", host: "pbx01.example.com"},
      },
      {
        timestamp: "2027-01-02T12:00:00Z",
        uid: "pbx01.example.com",
        target_device_ip: "192.0.2.10",
        value: 0,
        tags: {check: "sip_wss", host: "pbx01.example.com"},
      },
    ],
    rttRows: [
      {
        timestamp: "2027-01-02T11:55:00Z",
        uid: "pbx01.example.com",
        target_device_ip: "192.0.2.10",
        value: 24.5,
        tags: {check: "sip_wss", transport: "wss", status_code: "200", host: "pbx01.example.com"},
      },
    ],
  })

  assert.equal(summary.tableRows.length, 1)
  const [row] = summary.tableRows
  assert.equal(row.up, false)
  assert.equal(row.timestamp, "2027-01-02T12:00:00Z")
  assert.equal(row.transport, "--")
  assert.equal(row.statusCode, "--")
  assert.equal(row.rttMs, null)
  assert.equal(row.rttState, "normal")
  assert.equal("overallState" in summary, false)
})

test("probe status table pairs RTT fields only when timestamps match the latest probe observation", () => {
  const summary = summarizeAsteriskTelemetry({
    probeRows: [
      {
        timestamp: "2027-01-02T12:00:00Z",
        uid: "pbx01.example.com",
        target_device_ip: "192.0.2.10",
        value: 1,
        tags: {check: "sip_wss", host: "pbx01.example.com"},
      },
    ],
    rttRows: [
      {
        timestamp: "2027-01-02T12:00:00Z",
        uid: "pbx01.example.com",
        target_device_ip: "192.0.2.10",
        value: 185.0,
        tags: {check: "sip_wss", transport: "wss", status_code: "200", host: "pbx01.example.com"},
      },
    ],
    warnMs: 150,
    critMs: 500,
  })

  const [row] = summary.tableRows
  assert.equal(row.up, true)
  assert.equal(row.transport, "wss")
  assert.equal(row.statusCode, "200")
  assert.equal(row.rttMs, 185.0)
  assert.equal(row.rttState, "warning")
})

test("sparkline domain includes both warning and critical thresholds for non-empty low-RTT data", () => {
  const geom = buildSparklineGeometry(
    [
      {ts: Date.parse("2027-01-02T11:50:00Z"), timestamp: "2027-01-02T11:50:00Z", value: 24.5, host: "192.0.2.10", check: "sip_wss"},
      {ts: Date.parse("2027-01-02T12:00:00Z"), timestamp: "2027-01-02T12:00:00Z", value: 168.4, host: "192.0.2.11", check: "sip_wss"},
    ],
    760,
    210,
    150,
    500,
  )

  assert.equal(geom.empty, false)
  assert.ok(geom.maxY >= 500, `expected maxY >= 500, got ${geom.maxY}`)
  assert.equal(typeof geom.warnY, "number")
  assert.equal(typeof geom.critY, "number")
  assert.ok(geom.critY < geom.warnY, "expected crit line above warn line")
})

test("effective controls round-trip from accepted SRQL frame queries", () => {
  const defaultFilters = parseEffectiveFilters(
    'in:timeseries_metrics metric_name:"asterisk.probe.up" time:last_1h sort:timestamp:desc limit:200',
  )
  assert.deepEqual(defaultFilters, {timeRange: "last_1h", hostFilter: "all", checkFilter: "all"})

  const built = buildSrqlQuery("asterisk.probe.up", "last_24h", "192.0.2.10", "sip_tcp")
  assert.deepEqual(parseEffectiveFilters(built), {
    timeRange: "last_24h",
    hostFilter: "192.0.2.10",
    checkFilter: "sip_tcp",
  })
})

test("published SRQL contract rejects alternate attributes, device_id, tags.pbx, and non-plugin check modes", () => {
  const rowWithAliases = {
    timestamp: "2027-01-02T12:00:00Z",
    uid: "pbx03.example.com",
    device_id: "legacy-device-id",
    target_device_ip: "192.0.2.30",
    attributes: {check: "custom_mode", host: "alias-host"},
    tags: {check: "custom_mode", pbx: "legacy-pbx"},
    value: 1,
  }
  const unsupportedRtt = {
    timestamp: "2027-01-02T12:01:00Z",
    uid: "pbx03.example.com",
    target_device_ip: "192.0.2.30",
    tags: {check: "custom_mode", transport: "udp", status_code: "200"},
    value: 999,
  }
  const validProbe = {
    timestamp: "2027-01-02T12:00:00Z",
    uid: "pbx01.example.com",
    target_device_ip: "192.0.2.10",
    tags: {check: "sip_wss", host: "pbx01.example.com"},
    value: 1,
  }
  const validRtt = {
    timestamp: "2027-01-02T12:00:00Z",
    uid: "pbx01.example.com",
    target_device_ip: "192.0.2.10",
    tags: {check: "sip_wss", transport: "wss", status_code: "200", host: "pbx01.example.com"},
    value: 22.5,
  }

  assert.deepEqual(extractTags(rowWithAliases), {check: "custom_mode", pbx: "legacy-pbx"})
  assert.equal(extractHost({...rowWithAliases, target_device_ip: undefined}), "")
  assert.equal(extractDeviceLabel({...rowWithAliases, target_device_ip: undefined}), "pbx03.example.com")

  const summary = summarizeAsteriskTelemetry({
    probeRows: [validProbe, rowWithAliases],
    rttRows: [validRtt, unsupportedRtt],
    checkFilter: "all",
  })
  assert.deepEqual(summary.checkOptions, ["sip_wss", "sip_tcp", "ari", "prometheus"])
  assert.deepEqual(summary.hostOptions, ["192.0.2.10"])
  assert.equal(summary.probesUp, 1)
  assert.equal(summary.probesTotal, 1)
  assert.equal(summary.latestRtt, 22.5)
  assert.equal(summary.avgRtt, 22.5)
  assert.equal(summary.rttPoints.length, 1)
  assert.equal(summary.tableRows.length, 1)
  assert.equal(summary.tableRows[0].check, "sip_wss")
  assert.equal("modeStatus" in summary, false)
})

test("probe status table omits RTT-only samples that have no probe observation", () => {
  const summary = summarizeAsteriskTelemetry({
    probeRows: [
      {
        timestamp: "2027-01-02T12:00:00Z",
        uid: "pbx01.example.com",
        target_device_ip: "192.0.2.10",
        value: 1,
        tags: {check: "sip_wss", host: "pbx01.example.com"},
      },
    ],
    rttRows: [
      {
        timestamp: "2027-01-02T12:00:00Z",
        uid: "pbx01.example.com",
        target_device_ip: "192.0.2.10",
        value: 25.0,
        tags: {check: "sip_wss", transport: "wss", status_code: "200", host: "pbx01.example.com"},
      },
      {
        timestamp: "2027-01-02T12:00:00Z",
        uid: "pbx02.example.com",
        target_device_ip: "192.0.2.12",
        value: 42.0,
        tags: {check: "sip_wss", transport: "wss", status_code: "200", host: "pbx02.example.com"},
      },
    ],
  })

  assert.equal(summary.probesTotal, 1)
  assert.equal(summary.probesUp, 1)
  assert.equal(summary.tableRows.length, summary.probesTotal)
  assert.equal(summary.tableRows[0].host, "192.0.2.10")
  assert.equal(summary.tableRows[0].up, true)
  assert.equal(summary.rttPoints.length, 2)
})

test("frame health distinguishes loading, healthy, initial query failure, and stale retained rows", () => {
  const pending = summarizeFrameHealth({
    probe_health: {id: "probe_health", status: "loading", results: []},
    sip_rtt: {id: "sip_rtt", status: "loading", results: []},
  })
  assert.equal(pending.hasLoading, true)
  assert.equal(pending.hasIssue, false)
  assert.deepEqual(pending.loadingFrames, [
    {id: "probe_health", hasRows: false},
    {id: "sip_rtt", hasRows: false},
  ])

  const healthy = summarizeFrameHealth({
    probe_health: {id: "probe_health", status: "ok", results: [{value: 1}]},
    sip_rtt: {id: "sip_rtt", status: "ok", results: []},
    ari_endpoints: {id: "ari_endpoints", status: "ok", results: []},
    ari_endpoints_total: {id: "ari_endpoints_total", status: "ok", results: []},
  })
  assert.equal(healthy.hasLoading, false)
  assert.deepEqual(healthy.loadingFrames, [])
  assert.equal(healthy.hasIssue, false)
  assert.deepEqual(healthy.staleFrames, [])
  assert.deepEqual(healthy.errorFrames, [])

  const initialError = summarizeFrameHealth({
    probe_health: {id: "probe_health", status: "error", error: "srql_timeout", results: []},
    sip_rtt: {id: "sip_rtt", status: "error", error: "backend_unavailable", results: []},
    ari_endpoints: {id: "ari_endpoints", status: "ok", results: []},
    ari_endpoints_total: {id: "ari_endpoints_total", status: "ok", results: []},
  })
  assert.equal(initialError.hasStale, false)
  assert.equal(initialError.hasErrors, true)
  assert.deepEqual(
    initialError.errorFrames.map((f) => ({id: f.id, reason: f.reason})),
    [
      {id: "probe_health", reason: "srql_timeout"},
      {id: "sip_rtt", reason: "backend_unavailable"},
    ],
  )

  const staleRetained = summarizeFrameHealth({
    probe_health: {
      id: "probe_health",
      status: "error",
      stale: true,
      stale_reason: "frame_refresh_failed",
      refreshed_at: "2027-01-02T11:55:00Z",
      results: [{value: 1}],
    },
    sip_rtt: {
      id: "sip_rtt",
      status: "error",
      error: "srql_timeout",
      results: [{value: 24.5}],
    },
    ari_endpoints: {id: "ari_endpoints", status: "ok", results: []},
    ari_endpoints_total: {id: "ari_endpoints_total", status: "ok", results: []},
  })
  assert.equal(staleRetained.hasStale, true)
  assert.equal(staleRetained.hasErrors, false)
  assert.deepEqual(
    staleRetained.staleFrames.map((f) => ({id: f.id, reason: f.reason, hasRows: f.hasRows})),
    [
      {id: "probe_health", reason: "frame_refresh_failed", hasRows: true},
      {id: "sip_rtt", reason: "srql_timeout", hasRows: true},
    ],
  )
})

test("synthetic sample-frames.json produces matched UP RTT rows and empty RTT on DOWN sip_tcp", () => {
  const sample = JSON.parse(readFileSync(new URL("./sample-frames.json", import.meta.url), "utf8"))
  const byId = Object.fromEntries(sample.frames.map((f) => [f.id, f.results]))
  const summary = summarizeAsteriskTelemetry({
    probeRows: byId.probe_health,
    rttRows: byId.sip_rtt,
    onlineRows: byId.ari_endpoints,
    totalRows: byId.ari_endpoints_total,
  })

  const downTcp = summary.tableRows.find((r) => r.host === "192.0.2.11" && r.check === "sip_tcp")
  assert.equal(downTcp.up, false)
  assert.equal(downTcp.rttMs, null)
  assert.equal(downTcp.statusCode, "--")
  assert.equal(downTcp.transport, "--")

  const upWss = summary.tableRows.find((r) => r.host === "192.0.2.10" && r.check === "sip_wss")
  assert.equal(upWss.up, true)
  assert.equal(upWss.rttMs, 27.8)
  assert.equal(upWss.statusCode, "200")
  assert.equal(upWss.transport, "wss")
  assert.equal(summary.tableRows.length, summary.probesTotal)
  assert.equal(summary.endpointsOnline, 24)
  assert.equal(summary.endpointsTotal, 28)
})
