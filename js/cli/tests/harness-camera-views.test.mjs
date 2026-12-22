import assert from "node:assert/strict"
import test from "node:test"

import {CAMERA_API_ERRORS, createHarnessCameraApi} from "../harness/camera.js"
import {descendants, fakeDocument, fakeElement, settle} from "./harness-dom-fake.mjs"

const ALL_CAPABILITIES = new Set(["camera.stream.view", "camera.recordings.view", "camera.snapshot.view"])

function cameraApi(options = {}, capabilities = ALL_CAPABILITIES) {
  return createHarnessCameraApi({
    documentRef: fakeDocument(),
    capabilityAllowed: (capability) => capabilities.has(capability),
    ...options,
  })
}

function watch(handle) {
  const events = []
  handle.onState((event) => events.push(event))
  return events
}

const range = {start: "2026-01-05T10:00:00.000Z", end: "2026-01-05T10:15:00.000Z"}

test("each view refuses without its capability and loads nothing", () => {
  const camera = cameraApi({}, new Set(["camera.stream.view"]))
  const element = fakeElement()

  for (const call of [() => camera.playback(element, "harness-cam-001", range), () => camera.snapshot(element, "harness-cam-001")]) {
    assert.throws(call, (error) => error.code === CAMERA_API_ERRORS.CAPABILITY_DENIED)
  }
  assert.equal(element.children.length, 0)
})

test("posters report their capture time and a retired camera's poster is refused", async () => {
  const capturedAt = new Date("2026-01-05T12:00:00.000Z")
  const camera = cameraApi({now: () => capturedAt})
  const element = fakeElement()
  const poster = watch(camera.snapshot(element, "harness-cam-001"))
  const retired = watch(camera.snapshot(fakeElement(), "harness-cam-017"))
  await settle()

  assert.deepEqual(poster.map((event) => event.state), ["loading", "ready"])
  assert.equal(poster.at(-1).captured_at, capturedAt.toISOString())
  assert.equal(descendants(element, "canvas").length, 1)
  assert.deepEqual(retired.at(-1), {state: "failed", reason: "camera_retired", message: "camera harness-cam-017 is retired"})
})

test("playback plays a valid range, rejects others, and close releases the element", async () => {
  const camera = cameraApi()
  const element = fakeElement()
  const handle = camera.playback(element, "harness-cam-001", range)
  const events = watch(handle)
  await settle()

  assert.deepEqual(events.map((event) => event.state), ["loading", "playing"])
  for (const bad of [
    {start: range.end, end: range.start},
    {start: "01/05/2026", end: "01/06/2026"},
    {start: 2025, end: range.end},
    {start: "2026-01-05T10:00:00", end: range.end},
    {start: range.start, end: "2026-01-05T10:15:00"},
    {start: "2026-02-30T10:00:00Z", end: "2026-03-03T10:00:00Z"},
    {start: "2026-02-28T10:00:00Z", end: "2026-02-29T10:00:00Z"},
    {start: "2026-04-31T10:00:00Z", end: "2026-05-01T10:00:00Z"},
  ]) {
    assert.throws(
      () => camera.playback(fakeElement(), "harness-cam-001", bad),
      (error) => error.code === CAMERA_API_ERRORS.INVALID_REQUEST,
      JSON.stringify(bad)
    )
  }

  const leapDay = watch(camera.playback(fakeElement(), "harness-cam-001", {start: "2028-02-29T10:00:00Z", end: "2028-03-01T10:00:00Z"}))
  await settle()
  assert.equal(leapDay.at(-1).state, "playing")

  handle.close()
  assert.equal(events.at(-1).state, "closed")
  assert.equal(element.children.length, 0)
})

test("recordings of a retired camera still play", async () => {
  const events = watch(cameraApi().playback(fakeElement(), "harness-cam-017", range))
  await settle()

  assert.deepEqual(events.map((event) => event.state), ["loading", "playing"])
})

test("a wall plays its first page within the live budget, pages, and closes every session it opened", async () => {
  const camera = cameraApi({budget: 4})
  const element = fakeElement()
  const handle = camera.wall(element, "all-cameras")
  const events = watch(handle)
  await settle()

  assert.equal(events.at(-1).state, "playing")
  assert.equal(events.at(-1).page_index, 0)
  assert.equal(camera.activeCount(), 4)
  assert.equal(descendants(element, "canvas").length, 9, "every tile shows a picture: live, poster or missing card")

  const [prev, next] = descendants(element, "button")
  assert.equal(prev.disabled, true)
  next.click()

  assert.equal(events.at(-1).page_index, 1)
  assert.equal(camera.activeCount(), 4)

  handle.close()
  assert.equal(camera.activeCount(), 0)
  assert.equal(element.children.length, 0)
})

test("an unknown wall fails and closeAll closes open views", async () => {
  const camera = cameraApi()
  const unknown = watch(camera.wall(fakeElement(), "no-such-wall"))
  const wall = watch(camera.wall(fakeElement(), "concourses"))
  await settle()

  assert.equal(unknown.at(-1).state, "failed")
  assert.ok(camera.activeCount() > 0)

  camera.closeAll()
  assert.equal(wall.at(-1).state, "closed")
  assert.equal(camera.activeCount(), 0)
})

test("a listener that closes its view on the closed event hears it exactly once", async () => {
  const camera = cameraApi()
  const handles = [
    camera.wall(fakeElement(), "all-cameras"),
    camera.playback(fakeElement(), "harness-cam-001", range),
    camera.snapshot(fakeElement(), "harness-cam-001"),
  ]
  await settle()

  const closedEvents = handles.map((handle) => {
    let count = 0
    handle.onState((event) => {
      if (event.state !== "closed") return
      count += 1
      handle.close()
    })
    return () => count
  })

  handles[0].close()
  camera.closeAll()

  assert.deepEqual(closedEvents.map((count) => count()), [1, 1, 1])
  assert.equal(camera.activeCount(), 0)
})

test("a view closed by its first listener delivers closed once and never the superseded state", async () => {
  const camera = cameraApi()
  const cases = [
    {handle: camera.snapshot(fakeElement(), "harness-cam-001"), state: "ready"},
    {handle: camera.playback(fakeElement(), "harness-cam-001", range), state: "playing"},
    {handle: camera.wall(fakeElement(), "all-cameras"), state: "playing"},
  ].map(({handle, state}) => {
    const first = []
    const second = []
    handle.onState((event) => {
      first.push(event.state)
      if (event.state === state) handle.close()
    })
    handle.onState((event) => second.push(event.state))
    return {state, first, second}
  })
  await settle()

  for (const {state, first, second} of cases) {
    assert.deepEqual(first, ["loading", state, "closed"])
    assert.deepEqual(second, ["loading", "closed"])
  }
  assert.equal(camera.activeCount(), 0)
})
