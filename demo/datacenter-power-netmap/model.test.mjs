import test from "node:test"
import assert from "node:assert/strict"
import { buildPowerNetMap, phaseImbalancePct } from "./model.js"

test("buildPowerNetMap layers nodes and flags high utilization edges", () => {
  const graph = buildPowerNetMap(
    [
      {
        source_uid: "meter-1",
        source_kind: "utility_meter",
        target_uid: "ups-1",
        target_kind: "ups",
        rated_kw: 100,
      },
      {
        source_uid: "ups-1",
        source_kind: "ups",
        target_uid: "pdu-1",
        target_kind: "pdu",
        rated_kw: 20,
      },
    ],
    [
      { device_id: "ups-1", metric_name: "outputKw", value: 80 },
      { device_id: "pdu-1", metric_name: "outputKw", value: 19 },
    ],
  )
  assert.equal(graph.nodes[0].uid, "meter-1")
  assert.equal(graph.edges[0].state, "warning")
  assert.equal(graph.edges[1].state, "critical")
})

test("phaseImbalancePct computes deviation from mean", () => {
  assert.equal(phaseImbalancePct([10, 10, 10]), 0)
  assert.equal(phaseImbalancePct([10, 10, 13]), 18.18)
})
