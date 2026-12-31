import test from "node:test"
import assert from "node:assert/strict"
import { exactP95, formatBps, gaugeArcPath, summarizeBackboneSeries } from "./model.js"

test("exactP95 selects discrete nearest-rank ceil(0.95 * N)", () => {
  const buckets = [...Array(19).fill(1_000_000_000), 10_000_000_000]
  assert.equal(exactP95(buckets), 1_000_000_000)
  assert.equal(exactP95([]), 0)
})

test("summarizeBackboneSeries reports now, avg, max, p95, and transfer bytes", () => {
  const summary = summarizeBackboneSeries([
    { in_bps: 1_000_000_000, out_bps: 500_000_000 },
    { in_bps: 2_000_000_000, out_bps: 500_000_000 },
  ])
  assert.equal(summary.nowInBps, 2_000_000_000)
  assert.equal(summary.avgInBps, 1_500_000_000)
  assert.equal(summary.maxInBps, 2_000_000_000)
  assert.ok(summary.totalBytes > 0)
  assert.equal(formatBps(summary.nowInBps), "2.00 Gbps")
})

test("gaugeArcPath clamps percent between 0 and 100", () => {
  assert.equal(gaugeArcPath(150).percent, 100)
  assert.equal(gaugeArcPath(-10).percent, 0)
})
