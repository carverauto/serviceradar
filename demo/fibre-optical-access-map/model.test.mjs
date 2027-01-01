import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import {
  buildOpticalDistrictFeatures,
  classifyRxPower,
  computeInitialViewState,
  rxStatusColor,
} from "./model.js"

test("classifyRxPower maps optical RX dBm thresholds and missing values", () => {
  assert.equal(classifyRxPower(-18.5), "ok")
  assert.equal(classifyRxPower(-24.0), "warning")
  assert.equal(classifyRxPower(-28.5), "critical")
  assert.equal(classifyRxPower(null), "unknown")
  assert.equal(classifyRxPower(undefined), "unknown")
})

test("buildOpticalDistrictFeatures joins access_devices coordinates with latest optical SNMP readings", () => {
  const frames = JSON.parse(fs.readFileSync(new URL("./fixtures/synthetic.json", import.meta.url), "utf8"))
  const features = buildOpticalDistrictFeatures(
    frames.find((frame) => frame.id === "access_devices").results,
    frames.find((frame) => frame.id === "optical_metrics").results,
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

test("buildOpticalDistrictFeatures ignores optical TX power, generic optical metrics, and incompatible units", () => {
  const devices = [
    { uid: "olt-rx.example.net", hostname: "RX Guard OLT", ip: "198.51.100.20", lat: 0.3, lon: 0.4 },
    { uid: "olt-tx-only.example.net", hostname: "TX Only OLT", ip: "198.51.100.21", lat: 0.35, lon: 0.45 },
  ]
  const metrics = [
    { timestamp: "2026-11-01T12:00:00Z", device_id: "olt-rx.example.net", metric_name: "opticalRxPower", unit: "dBm", value: -30.0 },
    { timestamp: "2026-11-01T12:05:00Z", device_id: "olt-rx.example.net", metric_name: "opticalTxPower", unit: "dBm", value: 2.0 },
    { timestamp: "2026-11-01T12:06:00Z", device_id: "olt-rx.example.net", metric_name: "opticalTemperature", unit: "C", value: 42.0 },
    { timestamp: "2026-11-01T12:07:00Z", device_id: "olt-rx.example.net", metric_name: "opticalRxPower", unit: "mA", value: 12.0 },
    { timestamp: "2026-11-01T12:05:00Z", device_id: "olt-tx-only.example.net", metric_name: "opticalTxPower", unit: "dBm", value: 1.5 },
    { timestamp: "2026-11-01T12:06:00Z", device_id: "olt-tx-only.example.net", metric_name: "wifiSignal", unit: "dBm", value: -15.0 },
  ]

  const features = buildOpticalDistrictFeatures(devices, metrics)
  const byId = new Map(features.map((f) => [f.properties.id, f]))

  assert.equal(byId.get("olt-rx.example.net").properties.rx_dbm, -30.0)
  assert.equal(byId.get("olt-rx.example.net").properties.status, "critical")

  assert.equal(byId.get("olt-tx-only.example.net").properties.rx_dbm, null)
  assert.equal(byId.get("olt-tx-only.example.net").properties.status, "unknown")
})

test("computeInitialViewState centers on valid feature coordinates and falls back only when empty", () => {
  const emptyView = computeInitialViewState([])
  assert.deepEqual(emptyView.center, [0, 0])
  assert.equal(emptyView.zoom, 9)

  const remoteFeatures = buildOpticalDistrictFeatures(
    [
      { uid: "olt-a.example.net", lat: 37.75, lon: -122.45 },
      { uid: "olt-b.example.net", lat: 37.85, lon: -122.25 },
    ],
    [],
  )
  const remoteView = computeInitialViewState(remoteFeatures)
  assert.deepEqual(remoteView.center, [-122.35, 37.8])
  assert.ok(remoteView.zoom >= 8 && remoteView.zoom <= 11)

  const singleView = computeInitialViewState([remoteFeatures[0]])
  assert.deepEqual(singleView.center, [-122.45, 37.75])
  assert.equal(singleView.zoom, 12)
})
