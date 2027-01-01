import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import {
  buildWallboardViewModel,
  formatBps,
  formatBytes,
  gaugeArcPath,
  isInterfaceUp,
} from "./model.js"

test("buildWallboardViewModel separates current periods from historical overages, scopes backbone capacity, and parses numeric if_oper_status", () => {
  const frames = JSON.parse(fs.readFileSync(new URL("./fixtures/synthetic.json", import.meta.url), "utf8"))
  const vm = buildWallboardViewModel(
    frames.find((frame) => frame.id === "billing_accounts").results,
    frames.find((frame) => frame.id === "billing_periods").results,
    frames.find((frame) => frame.id === "interfaces").results,
    frames.find((frame) => frame.id === "backbone_series").results,
    frames.find((frame) => frame.id === "sensor_metrics").results,
  )

  assert.equal(vm.activeAccounts, 2)
  assert.equal(vm.currentPeriodCount, 2)
  // Historical overages includes both Nov and Oct overage rows for Customer-B.
  assert.equal(vm.overageCount, 2)
  // Current-period demand sums ONLY the latest period per active account (4G + 6.2G = 10.2G, never summing Oct 5.8G).
  assert.equal(vm.totalCommitmentBps, 10_000_000_000)
  assert.equal(vm.totalBillableP95Bps, 10_200_000_000)
  assert.equal(vm.totalOverageBps, 1_200_000_000)
  assert.equal(vm.cdrGauge.percent, 100.0)

  // Canonical numeric if_oper_status=1 is up, 2 is down.
  assert.equal(vm.interfaceCount, 3)
  assert.equal(vm.upInterfaces, 2)
  assert.equal(isInterfaceUp({ if_oper_status: 1 }), true)
  assert.equal(isInterfaceUp({ if_oper_status: 2 }), false)

  // Displayed backbone capacity scopes to core-1 + core-2 (20 Gbps), excluding unrelated 100 Gbps access-9.
  assert.equal(vm.displayedInterfaceCount, 2)
  assert.equal(vm.totalInterfaceCapacityBps, 20_000_000_000)
  // Backbone combined p95 across 5G and 6G buckets is 6 Gbps -> 6G / 20G = 30.0%.
  assert.equal(vm.backbone.links.length, 2)
  assert.equal(vm.backbone.combined.nowInBps, 6_000_000_000)
  assert.equal(vm.backbone.combined.nowOutBps, 2_500_000_000)
  assert.equal(vm.backbone.combined.p95BillableBps, 6_000_000_000)
  assert.equal(vm.capacityGauge.percent, 30.0)

  // Dual-axis traffic + error/discard series and sensor tiles are populated.
  assert.equal(vm.backbone.dualAxisPoints.length, 2)
  assert.equal(vm.backbone.dualAxisPoints[1].errorsPerSec, 1.5)
  assert.equal(vm.backbone.dualAxisPoints[1].discardsPerSec, 0.9)
  assert.equal(vm.sensorTiles.length, 2)
  assert.equal(vm.sensorTiles[0].status, "warning")

  assert.equal(formatBps(vm.totalBillableP95Bps), "10.20 Gbps")
  assert.ok(formatBytes(vm.totalTransferBytes).endsWith("TiB"))
})

test("non-overage current period reports accurate non-zero CDR utilization without overage history", () => {
  const vm = buildWallboardViewModel(
    [{ id: "acct-1", name: "Customer-1", commitment_bps: 5_000_000_000, status: "active" }],
    [
      {
        billing_account_id: "acct-1",
        account_name: "Customer-1",
        period_start: "2026-11-01T00:00:00Z",
        period_end: "2026-12-01T00:00:00Z",
        p95_billable_bps: 4_000_000_000,
        commitment_bps: 5_000_000_000,
        overage_bps: 0,
        total_in_bytes: 1_000_000_000,
        total_out_bytes: 500_000_000,
      },
    ],
    [{ device_id: "core-1.example.net", interface_uid: "et-0/0/0", speed_bps: 10_000_000_000, if_oper_status: 1 }],
  )

  assert.equal(vm.overageCount, 0)
  assert.equal(vm.totalBillableP95Bps, 4_000_000_000)
  assert.equal(vm.cdrGauge.percent, 80.0)
  assert.equal(vm.capacityGauge.percent, 40.0)
})

test("gaugeArcPath clamps percent between 0 and 100 and emits an SVG arc path", () => {
  const over = gaugeArcPath(150)
  const under = gaugeArcPath(-10)
  assert.equal(over.percent, 100)
  assert.equal(under.percent, 0)
  assert.match(over.path, /^M 10 50 A 40 40 0 0 1 /)
})
