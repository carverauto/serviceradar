import test from "node:test"
import assert from "node:assert/strict"
import { buildOpticalDistrictFeatures, classifyRxPower } from "./model.js"

test("classifyRxPower applies warning and critical optical RX thresholds", () => {
  assert.equal(classifyRxPower(-18.5), "ok")
  assert.equal(classifyRxPower(-24.0), "warning")
  assert.equal(classifyRxPower(-28.4), "critical")
  assert.equal(classifyRxPower("n/a"), "unknown")
})

test("buildOpticalDistrictFeatures emits GeoJSON Feature entries", () => {
  const features = buildOpticalDistrictFeatures([
    { id: "dist-1", name: "District 1", lat: 0.1, lon: -0.2, rx_dbm: -25.0 },
  ])
  assert.equal(features.length, 1)
  assert.equal(features[0].type, "Feature")
  assert.deepEqual(features[0].geometry.coordinates, [-0.2, 0.1])
  assert.equal(features[0].properties.status, "warning")
})
