import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import test from "node:test"

import {
  CHECK_MODES,
  buildSparklineGeometry,
  buildSrqlQuery,
  extractDeviceLabel,
  extractHost,
  extractTags,
  parseEffectiveFilters,
  summarizeAsteriskTelemetry,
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
    attributes: {check: "custom_mode", host: "alias-host"},
    tags: {check: "custom_mode", pbx: "legacy-pbx"},
    value: 1,
  }

  assert.deepEqual(extractTags(rowWithAliases), {check: "custom_mode", pbx: "legacy-pbx"})
  assert.equal(extractHost(rowWithAliases), "")
  assert.equal(extractDeviceLabel(rowWithAliases), "pbx03.example.com")

  const summary = summarizeAsteriskTelemetry({probeRows: [rowWithAliases]})
  assert.deepEqual(summary.hostOptions, [])
  assert.deepEqual(summary.checkOptions, CHECK_MODES)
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
})
