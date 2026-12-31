import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import { buildPowerNetMap } from "./model.js"

test("buildPowerNetMap uses latest normalized demand, excludes kWh counters, and distinguishes missing telemetry", () => {
  const fixture = JSON.parse(fs.readFileSync(new URL("./fixtures/synthetic.json", import.meta.url), "utf8"))
  const graph = buildPowerNetMap(fixture.power_topology.rows, fixture.power_metrics.rows)

  assert.equal(graph.nodes.length, 3)
  assert.equal(graph.edges.length, 2)

  const meter = graph.nodes.find((n) => n.uid === "meter-dc1-a")
  const ups = graph.nodes.find((n) => n.uid === "ups-dc1-a1")
  const pdu = graph.nodes.find((n) => n.uid === "pdu-dc1-r01")

  assert.equal(meter.hasTelemetry, false)
  assert.equal(meter.state, "unknown")
  assert.equal(meter.loadKw, null)

  // Two consecutive polls (150 kW then 162.5 kW) must report latest 162.5 kW, not 312.5 kW.
  assert.equal(ups.hasTelemetry, true)
  assert.equal(ups.loadKw, 162.5)

  // 18400 W converts to 18.4 kW and cumulative kWh counter (9421.5 kWh) is ignored.
  assert.equal(pdu.hasTelemetry, true)
  assert.equal(pdu.loadKw, 18.4)

  const upsEdge = graph.edges.find((e) => e.target_uid === "ups-dc1-a1")
  const pduEdge = graph.edges.find((e) => e.target_uid === "pdu-dc1-r01")
  assert.equal(upsEdge.utilizationPct, 65.0)
  assert.equal(upsEdge.state, "ok")
  assert.equal(pduEdge.utilizationPct, 92.0)
  assert.equal(pduEdge.state, "critical")
})

test("buildPowerNetMap flags fault telemetry even when load is low", () => {
  const graph = buildPowerNetMap(
    [
      {
        source_uid: "meter-1",
        source_kind: "utility_meter",
        target_uid: "ups-1",
        target_kind: "ups",
        rated_kw: 100,
      },
    ],
    [
      { timestamp: "2026-11-01T12:00:00Z", device_id: "ups-1", metric_name: "upsOutputPower", unit: "W", value: 10000 },
      { timestamp: "2026-11-01T12:00:00Z", device_id: "ups-1", metric_name: "upsOutputSource", value: 5 },
    ],
  )

  const ups = graph.nodes.find((n) => n.uid === "ups-1")
  assert.equal(ups.fault, true)
  assert.equal(ups.state, "critical")
  assert.equal(graph.edges[0].state, "critical")
})
