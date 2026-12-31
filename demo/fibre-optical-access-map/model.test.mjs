import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import { buildOpticalDistrictFeatures, classifyRxPower, rxStatusColor } from "./model.js"

test("classifyRxPower maps optical RX dBm thresholds and missing values", () => {
  assert.equal(classifyRxPower(-18.5), "ok")
  assert.equal(classifyRxPower(-24.0), "warning")
  assert.equal(classifyRxPower(-28.5), "critical")
  assert.equal(classifyRxPower(null), "unknown")
  assert.equal(classifyRxPower(undefined), "unknown")
})

test("buildOpticalDistrictFeatures joins access_devices coordinates with latest optical SNMP readings", () => {
  const fixture = JSON.parse(fs.readFileSync(new URL("./fixtures/synthetic.json", import.meta.url), "utf8"))
  const features = buildOpticalDistrictFeatures(
    fixture.access_devices.rows,
    fixture.optical_metrics.rows,
  )

  assert.equal(features.length, 4)

  const byId = new Map(features.map((f) => [f.properties.id, f]))

  assert.deepEqual(byId.get("olt-north.example.net").geometry.coordinates, [0.1, 0.1])
  assert.equal(byId.get("olt-north.example.net").properties.rx_dbm, -18.5)
  assert.equal(byId.get("olt-north.example.net").properties.status, "ok")

  assert.equal(byId.get("olt-west.example.net").properties.status, "warning")
  assert.equal(byId.get("olt-south.example.net").properties.status, "critical")

  // Device with only non-optical SNMP rows must report unknown, never ok.
  assert.equal(byId.get("olt-east.example.net").properties.rx_dbm, null)
  assert.equal(byId.get("olt-east.example.net").properties.status, "unknown")

  assert.deepEqual(rxStatusColor("critical"), [239, 68, 68, 230])
})
