import assert from "node:assert/strict"
import test from "node:test"

import {CAMERA_API_ERRORS, createHarnessCameraApi} from "../harness/camera.js"
import {fakeDocument, fakeElement, settle} from "./harness-dom-fake.mjs"

const request = {camera_source_id: "cam-1", stream_profile_id: "main"}

function openAndWatch(camera, ref) {
  const states = []
  const handle = camera.open(ref)
  handle.onState((event) => states.push(event))
  handle.attach(fakeElement())
  return {handle, states}
}

async function allPages(camera, selector, limit) {
  const pages = []
  let cursor = null
  do {
    const page = await camera.resolveSet({...selector, page: {limit, cursor}})
    pages.push(page)
    cursor = page.pagination.next_cursor
  } while (cursor)
  return pages
}

test("harness camera mock plays attached tiles and logs open and close", () => {
  const calls = []
  const camera = createHarnessCameraApi({onCall: (line) => calls.push(line), documentRef: fakeDocument()})
  const states = []

  const handle = camera.open(request)
  handle.onState((event) => states.push(event.state))
  const element = fakeElement()
  handle.attach(element)

  assert.equal(element.children.length, 1)
  assert.equal(handle.state, "playing")

  handle.close()

  assert.deepEqual(states, ["requesting", "playing", "closed"])
  assert.deepEqual(calls, ["camera open cam-1", "camera close cam-1"])
  assert.equal(camera.activeCount(), 0)
})

test("the per-renderer cap follows the live budget, and is nine on a host without one", async () => {
  for (const [options, cap, limit] of [[{}, 16, 16], [{budget: 4}, 4, 4], [{budget: null}, 9, undefined]]) {
    const camera = createHarnessCameraApi({...options, documentRef: fakeDocument()})
    assert.equal(await camera.budget?.().then((budget) => budget.limit), limit)

    for (let i = 0; i < cap; i += 1) camera.open(request)
    assert.throws(() => camera.open(request), (error) => error.code === CAMERA_API_ERRORS.SESSION_LIMIT)

    camera.closeAll()
    assert.equal(camera.activeCount(), 0)
  }

  assert.throws(
    () => createHarnessCameraApi().open({camera_source_id: "cam-1"}),
    (error) => error.code === CAMERA_API_ERRORS.INVALID_REQUEST
  )
})

test("opens past the budget left by other tabs are refused with live_budget_exhausted", async () => {
  const camera = createHarnessCameraApi({budget: 4, heldElsewhere: 2, documentRef: fakeDocument()})
  const first = openAndWatch(camera, {...request, camera_source_id: "cam-1"})
  openAndWatch(camera, {...request, camera_source_id: "cam-2"})
  const refused = openAndWatch(camera, {...request, camera_source_id: "cam-3"})
  await settle()

  assert.equal(first.handle.state, "playing")
  assert.deepEqual(
    refused.states.map(({state, reason}) => [state, reason]),
    [["requesting", undefined], ["failed", "live_budget_exhausted"]]
  )
  assert.equal(camera.activeCount(), 2)

  first.handle.close()
  assert.equal(openAndWatch(camera, {...request, camera_source_id: "cam-3"}).handle.state, "playing")
})

test("camera sets page by cursor over every non-retired camera, missing ones flagged", async () => {
  const camera = createHarnessCameraApi({cameras: 60})
  const pages = await allPages(camera, {query: "in:cameras"}, 25)
  const cameras = pages.flatMap((page) => page.cameras)

  assert.ok(pages.length > 1)
  assert.ok(pages.every((page) => page.cameras.length <= 25 && page.total_count === cameras.length))
  assert.equal(new Set(cameras.map((entry) => entry.camera_source_id)).size, cameras.length)
  assert.ok(cameras.length < 60, "retired cameras are never returned")
  assert.ok(cameras.every((entry) => ["active", "missing"].includes(entry.lifecycle_state)))
  assert.ok(cameras.some((entry) => entry.lifecycle_state === "missing" && entry.missing_since))
  assert.ok(cameras.every((entry) => /^Terminal [ABC] Gate \d+ Cam [123]$/.test(entry.label)))
})

test("camera sets resolve group queries and wall panels to the same cameras", async () => {
  const camera = createHarnessCameraApi()
  const ids = (pages) => pages.flatMap((page) => page.cameras.map((entry) => entry.camera_source_id))
  const byQuery = await allPages(camera, {query: "in:cameras group:B"}, 9)
  const byPanel = await allPages(camera, {wall_id: "concourses", panel_id: "b"}, 9)

  assert.ok(byQuery.flatMap((page) => page.cameras).every((entry) => entry.label.startsWith("Terminal B ")))
  assert.deepEqual(ids(byPanel), ids(byQuery))

  for (const bad of [
    {query: "in:devices", page: {limit: 9, cursor: null}},
    {wall_id: "no-such-wall", page: {limit: 9, cursor: null}},
    {query: "in:cameras", wall_id: "concourses", page: {limit: 9, cursor: null}},
    {query: "in:cameras", page: {limit: 9, cursor: "not-a-cursor"}},
    {query: "in:cameras", page: {limit: 0, cursor: null}},
  ]) {
    await assert.rejects(camera.resolveSet(bad), (error) => error.code === CAMERA_API_ERRORS.INVALID_REQUEST)
  }
})

test("retired cameras refuse with camera_retired and missing ones fail without taking a session", async () => {
  const camera = createHarnessCameraApi({documentRef: fakeDocument()})
  const [missing] = (await allPages(camera, {query: "in:cameras"}, 100))
    .flatMap((page) => page.cameras)
    .filter((entry) => entry.lifecycle_state === "missing")

  // Every 17th camera of the synthetic estate is retired (README).
  const retired = openAndWatch(camera, {...request, camera_source_id: "harness-cam-017"})
  const unreachable = openAndWatch(camera, missing)
  await settle()

  assert.equal(retired.states.at(-1).reason, "camera_retired")
  assert.equal(unreachable.handle.state, "failed")
  assert.equal(unreachable.states.at(-1).reason, undefined)
  assert.equal(camera.activeCount(), 0)
})
