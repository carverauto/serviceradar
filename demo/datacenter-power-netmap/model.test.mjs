import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import { buildPowerNetMap } from "./model.js"

test("buildPowerNetMap uses latest normalized demand, excludes kWh counters, and distinguishes missing telemetry", () => {
  const frames = JSON.parse(fs.readFileSync(new URL("./fixtures/synthetic.json", import.meta.url), "utf8"))
  const graph = buildPowerNetMap(
    frames.find((frame) => frame.id === "power_topology").results,
    frames.find((frame) => frame.id === "power_metrics").results,
  )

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

test("buildPowerNetMap preserves per-phase demand on 3-phase edges and avoids attributing combined total to redundant feeds", () => {
  const edges = [
    { source_uid: "ups-1", source_kind: "ups", target_uid: "pdu-3p", target_kind: "pdu", phase: "A", rated_kw: 10 },
    { source_uid: "ups-1", source_kind: "ups", target_uid: "pdu-3p", target_kind: "pdu", phase: "B", rated_kw: 10 },
    { source_uid: "ups-1", source_kind: "ups", target_uid: "pdu-3p", target_kind: "pdu", phase: "C", rated_kw: 10 },
    { source_uid: "ups-a", source_kind: "ups", target_uid: "ats-1", target_kind: "ats", feed: "A", rated_kw: 20 },
    { source_uid: "ups-b", source_kind: "ups", target_uid: "ats-1", target_kind: "ats", feed: "B", rated_kw: 20 },
  ]

  const metrics = [
    { timestamp: "2026-11-01T12:00:00Z", device_id: "pdu-3p", metric_name: "rPDU2PhaseStatusPower", unit: "kW", value: 4.0, metadata: { power_phase: "A", power_unit: "kW" } },
    { timestamp: "2026-11-01T12:00:00Z", device_id: "pdu-3p", metric_name: "rPDU2PhaseStatusPower", unit: "kW", value: 4.0, metadata: { power_phase: "B", power_unit: "kW" } },
    { timestamp: "2026-11-01T12:00:00Z", device_id: "pdu-3p", metric_name: "rPDU2PhaseStatusPower", unit: "kW", value: 4.0, metadata: { power_phase: "C", power_unit: "kW" } },
    { timestamp: "2026-11-01T12:00:00Z", device_id: "ats-1", metric_name: "rPDU2DeviceStatusPower", unit: "kW", value: 18.0, metadata: { power_phase: "total", power_unit: "kW" } },
  ]

  const graph = buildPowerNetMap(edges, metrics)

  const pduNode = graph.nodes.find((n) => n.uid === "pdu-3p")
  assert.equal(pduNode.loadKw, 12)

  for (const phase of ["A", "B", "C"]) {
    const edge = graph.edges.find((e) => e.target_uid === "pdu-3p" && e.phase === phase)
    assert.equal(edge.loadKw, 4)
    assert.equal(edge.utilizationPct, 40)
    assert.equal(edge.state, "ok")
  }

  for (const feed of ["A", "B"]) {
    const edge = graph.edges.find((e) => e.target_uid === "ats-1" && e.feed === feed)
    assert.equal(edge.hasTelemetry, false)
    assert.equal(edge.loadKw, null)
    assert.equal(edge.utilizationPct, null)
    assert.equal(edge.state, "unknown")
  }
})

test("buildPowerNetMap selects canonical UPS output subsystem instead of summing input, output, and bypass power", () => {
  const edges = [
    {
      source_uid: "meter-1",
      source_kind: "utility_meter",
      target_uid: "ups-main",
      target_kind: "ups",
      rated_kw: 20,
    },
  ]

  const metrics = [
    {
      timestamp: "2026-11-01T12:00:00Z",
      device_id: "ups-main",
      metric_name: "upsInputTruePower",
      unit: "W",
      value: 11000,
      metadata: { power_subsystem: "input", power_phase: "total", power_unit: "W" },
    },
    {
      timestamp: "2026-11-01T12:00:00Z",
      device_id: "ups-main",
      metric_name: "upsOutputPower",
      unit: "W",
      value: 10000,
      metadata: { power_subsystem: "output", power_phase: "total", power_unit: "W" },
    },
    {
      timestamp: "2026-11-01T12:00:00Z",
      device_id: "ups-main",
      metric_name: "upsBypassPower",
      unit: "W",
      value: 0,
      metadata: { power_subsystem: "bypass", power_phase: "total", power_unit: "W" },
    },
  ]

  const graph = buildPowerNetMap(edges, metrics)
  const ups = graph.nodes.find((n) => n.uid === "ups-main")
  assert.equal(ups.loadKw, 10)
  assert.equal(graph.edges[0].loadKw, 10)
  assert.equal(graph.edges[0].utilizationPct, 50)
  assert.equal(graph.edges[0].state, "ok")
})

test("buildPowerNetMap preserves joint phase and feed attribution and marks edges unknown when joint telemetry is absent", () => {
  const edges = [
    { source_uid: "ups-a", source_kind: "ups", target_uid: "pdu-joint", target_kind: "pdu", phase: "A", feed: "A", rated_kw: 10 },
    { source_uid: "ups-b", source_kind: "ups", target_uid: "pdu-joint", target_kind: "pdu", phase: "A", feed: "B", rated_kw: 10 },
    { source_uid: "ups-a", source_kind: "ups", target_uid: "pdu-unfed", target_kind: "pdu", phase: "A", feed: "A", rated_kw: 10 },
    { source_uid: "ups-b", source_kind: "ups", target_uid: "pdu-unfed", target_kind: "pdu", phase: "A", feed: "B", rated_kw: 10 },
  ]

  const metrics = [
    {
      timestamp: "2026-11-01T12:00:00Z",
      device_id: "pdu-joint",
      metric_name: "rPDU2PhaseStatusPower",
      unit: "kW",
      value: 2.0,
      metadata: { power_phase: "A", power_feed: "A", power_unit: "kW" },
    },
    {
      timestamp: "2026-11-01T12:00:00Z",
      device_id: "pdu-joint",
      metric_name: "rPDU2PhaseStatusPower",
      unit: "kW",
      value: 6.0,
      metadata: { power_phase: "A", power_feed: "B", power_unit: "kW" },
    },
    {
      timestamp: "2026-11-01T12:00:00Z",
      device_id: "pdu-unfed",
      metric_name: "rPDU2PhaseStatusPower",
      unit: "kW",
      value: 8.0,
      metadata: { power_phase: "A", power_unit: "kW" },
    },
  ]

  const graph = buildPowerNetMap(edges, metrics)

  const jointNode = graph.nodes.find((n) => n.uid === "pdu-joint")
  assert.equal(jointNode.loadKw, 8)

  const edgeFeedA = graph.edges.find((e) => e.target_uid === "pdu-joint" && e.feed === "A")
  const edgeFeedB = graph.edges.find((e) => e.target_uid === "pdu-joint" && e.feed === "B")
  assert.equal(edgeFeedA.loadKw, 2)
  assert.equal(edgeFeedA.utilizationPct, 20)
  assert.equal(edgeFeedA.state, "ok")
  assert.equal(edgeFeedB.loadKw, 6)
  assert.equal(edgeFeedB.utilizationPct, 60)
  assert.equal(edgeFeedB.state, "ok")

  for (const feed of ["A", "B"]) {
    const edge = graph.edges.find((e) => e.target_uid === "pdu-unfed" && e.feed === feed)
    assert.equal(edge.hasTelemetry, false)
    assert.equal(edge.loadKw, null)
    assert.equal(edge.utilizationPct, null)
    assert.equal(edge.state, "unknown")
  }
})
