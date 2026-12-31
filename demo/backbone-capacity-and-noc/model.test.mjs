import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import { buildWallboardViewModel, formatBps, formatBytes, gaugeArcPath } from "./model.js"

test("buildWallboardViewModel derives utilization from real account commitment and interface capacity", () => {
  const fixture = JSON.parse(fs.readFileSync(new URL("./fixtures/synthetic.json", import.meta.url), "utf8"))
  const vm = buildWallboardViewModel(
    fixture.billing_accounts.rows,
    fixture.billing_overages.rows,
    fixture.interfaces.rows,
  )

  assert.equal(vm.activeAccounts, 2)
  assert.equal(vm.overageCount, 1)
  assert.equal(vm.totalCommitmentBps, 10_000_000_000)
  assert.equal(vm.totalInterfaceCapacityBps, 20_000_000_000)
  assert.equal(vm.upInterfaces, 2)
  assert.equal(vm.cdrGauge.percent, 62.0)
  assert.equal(vm.capacityGauge.percent, 31.0)
  assert.equal(vm.overageBars.length, 1)
  assert.equal(vm.overageBars[0].pctOfCommit, 124.0)
  assert.equal(formatBps(vm.totalBillableP95Bps), "6.20 Gbps")
  assert.ok(formatBytes(vm.totalTransferBytes).endsWith("TiB"))
})

test("gaugeArcPath clamps percent between 0 and 100 and emits an SVG arc path", () => {
  const over = gaugeArcPath(150)
  const under = gaugeArcPath(-10)
  assert.equal(over.percent, 100)
  assert.equal(under.percent, 0)
  assert.match(over.path, /^M 10 50 A 40 40 0 0 1 /)
})
