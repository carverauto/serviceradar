import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import {
  buildStackedSeriesGeometry,
  buildWallboardViewModel,
  decodeBackboneGroupSeriesResponse,
  decodeBackboneGroupsResponse,
  decodeDualAxisResponse,
  formatBps,
  formatBytes,
  gaugeArcPath,
  isInterfaceUp,
  selectPrimaryGroupPort,
} from "./model.js"

test("buildWallboardViewModel consumes canonical SRQL frames and API payloads, scopes capacity to group members, and builds stacked inbound/outbound geometry", () => {
  const fixture = JSON.parse(
    fs.readFileSync(new URL("./fixtures/synthetic.json", import.meta.url), "utf8"),
  )
  const frameById = (id) => fixture.frames.find((frame) => frame.id === id).results

  const groups = decodeBackboneGroupsResponse(fixture.backbone_groups)
  const group = groups[0]
  const backboneGroupSeries = decodeBackboneGroupSeriesResponse(fixture.backbone_group_series)
  const dualAxisSeries = decodeDualAxisResponse(fixture.dual_axis_series)

  assert.equal(groups.length, 1)
  assert.equal(group.name, "Core-Uplinks")
  assert.deepEqual(selectPrimaryGroupPort(group, frameById("interfaces")), {
    device_uid: "core-1.example.net",
    interface_uid: "et-0/0/0",
  })

  const vm = buildWallboardViewModel({
    accounts: frameById("billing_accounts"),
    billingPeriods: frameById("billing_periods"),
    interfaces: frameById("interfaces"),
    backboneGroup: group,
    backboneGroupSeries,
    dualAxisSeries,
    sensorRows: frameById("sensor_metrics"),
  })

  assert.equal(vm.activeAccounts, 2)
  assert.equal(vm.currentPeriodCount, 2)
  assert.equal(vm.overageCount, 2)
  assert.equal(vm.totalCommitmentBps, 10_000_000_000)
  assert.equal(vm.totalBillableP95Bps, 10_200_000_000)
  assert.equal(vm.totalOverageBps, 1_200_000_000)
  assert.equal(vm.cdrGauge.percent, 100.0)

  assert.equal(vm.interfaceCount, 3)
  assert.equal(vm.upInterfaces, 2)
  assert.equal(isInterfaceUp({ if_oper_status: 1 }), true)
  assert.equal(isInterfaceUp({ if_oper_status: 2 }), false)

  assert.equal(vm.displayedInterfaceCount, 2)
  assert.equal(vm.totalInterfaceCapacityBps, 20_000_000_000)
  assert.equal(vm.backbone.links.length, 2)
  assert.equal(vm.backbone.combined.nowInBps, 6_000_000_000)
  assert.equal(vm.backbone.combined.nowOutBps, 2_500_000_000)
  assert.equal(vm.backbone.combined.p95BillableBps, 6_000_000_000)
  assert.equal(vm.capacityGauge.percent, 30.0)

  assert.equal(vm.dualAxis.deviceUid, "core-1.example.net")
  assert.equal(vm.dualAxis.interfaceUid, "et-0/0/0")
  assert.equal(vm.dualAxis.points.length, 2)
  assert.equal(vm.dualAxis.points[1].errorsPerSec, 1.5)
  assert.equal(vm.dualAxis.points[1].discardsPerSec, 0.9)

  const geom = buildStackedSeriesGeometry(vm.backbone)
  assert.equal(geom.inboundPolygons.length, 2)
  assert.equal(geom.outboundPolygons.length, 2)
  assert.equal(geom.inboundPolygons[0].direction, "in")
  assert.equal(geom.outboundPolygons[0].direction, "out")
  assert.notEqual(geom.inboundPolygons[0].points, geom.outboundPolygons[0].points)

  assert.equal(vm.sensorTiles.length, 2)
  assert.equal(vm.sensorTiles[0].status, "warning")

  assert.equal(formatBps(vm.totalBillableP95Bps), "10.20 Gbps")
  assert.ok(formatBytes(vm.totalTransferBytes).endsWith("TiB"))
})

test("empty active accounts frame excludes suspended historical periods from current demand while keeping historical overages separate", () => {
  const vm = buildWallboardViewModel({
    accounts: [],
    billingPeriods: [
      {
        billing_account_id: "suspended-acct-1",
        account_name: "Suspended-Customer",
        period_start: "2026-10-01T00:00:00Z",
        period_end: "2026-11-01T00:00:00Z",
        p95_billable_bps: 6_500_000_000,
        commitment_bps: 5_000_000_000,
        overage_bps: 1_500_000_000,
        total_in_bytes: 2_000_000_000_000,
        total_out_bytes: 1_000_000_000_000,
      },
    ],
    interfaces: [
      { device_id: "core-1.example.net", interface_uid: "et-0/0/0", speed_bps: 10_000_000_000, if_oper_status: 1 },
    ],
  })

  assert.equal(vm.activeAccounts, 0)
  assert.equal(vm.currentPeriodCount, 0)
  assert.equal(vm.totalCommitmentBps, 0)
  assert.equal(vm.totalBillableP95Bps, 0)
  assert.equal(vm.totalOverageBps, 0)
  assert.equal(vm.totalTransferBytes, 0)
  assert.equal(vm.currentCdrBars.length, 0)
  assert.equal(vm.cdrGauge.percent, 0)
  assert.equal(vm.overageCount, 1)
  assert.equal(vm.overageBars.length, 1)
})

test("non-overage current period reports accurate non-zero CDR utilization without overage history", () => {
  const vm = buildWallboardViewModel({
    accounts: [{ id: "acct-1", name: "Customer-1", commitment_bps: 5_000_000_000, status: "active" }],
    billingPeriods: [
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
    interfaces: [
      { device_id: "core-1.example.net", interface_uid: "et-0/0/0", speed_bps: 10_000_000_000, if_oper_status: 1 },
    ],
  })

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
