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

// camera-walls spec: an open beyond the viewer's live budget is refused with
// live_budget_exhausted; only a host without a budget keeps the nine-session cap.
test("an issued budget is the only cap; a host without one throws session_limit on the tenth open", async () => {
  const budgeted = createHarnessCameraApi({budget: 4, documentRef: fakeDocument()})
  assert.equal((await budgeted.budget()).limit, 4)
  for (let i = 0; i < 4; i += 1) assert.equal(openAndWatch(budgeted, request).handle.state, "playing")
  const fifth = openAndWatch(budgeted, request)
  const retired = openAndWatch(budgeted, {...request, camera_source_id: "harness-cam-017"})

  const empty = createHarnessCameraApi({budget: 0, documentRef: fakeDocument()})
  const first = openAndWatch(empty, request)
  await settle()

  assert.equal(fifth.states.at(-1).reason, CAMERA_API_ERRORS.LIVE_BUDGET_EXHAUSTED)
  assert.equal(retired.states.at(-1).reason, CAMERA_API_ERRORS.CAMERA_RETIRED)
  assert.equal(first.states.at(-1).reason, CAMERA_API_ERRORS.LIVE_BUDGET_EXHAUSTED)
  assert.equal(budgeted.activeCount(), 4)

  const unbudgeted = createHarnessCameraApi({budget: null, documentRef: fakeDocument()})
  assert.equal(unbudgeted.budget, undefined)
  for (let i = 0; i < 9; i += 1) unbudgeted.open(request)
  assert.throws(() => unbudgeted.open(request), (error) => error.code === CAMERA_API_ERRORS.SESSION_LIMIT)
  const retiredAtCap = openAndWatch(unbudgeted, {...request, camera_source_id: "harness-cam-017"})
  await settle()
  assert.equal(retiredAtCap.states.at(-1).reason, CAMERA_API_ERRORS.CAMERA_RETIRED)

  unbudgeted.closeAll()
  assert.equal(unbudgeted.activeCount(), 0)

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

// The synthetic estate (README): three cameras per gate across terminals A, B
// and C, every 11th camera missing and every 17th retired. Of the default 60,
// harness-cam-017, -034 and -051 are retired and never listed.
const id = (n) => `harness-cam-${String(n).padStart(3, "0")}`
const ids = (pages) => pages.flatMap((page) => page.cameras.map((entry) => entry.camera_source_id))

test("camera sets page by cursor over every non-retired camera, missing ones flagged", async () => {
  const camera = createHarnessCameraApi({cameras: 60})
  const pages = await allPages(camera, {query: "in:cameras"}, 25)
  const listed = ids(pages)
  const retired = [17, 34, 51].map(id)
  const expected = Array.from({length: 60}, (_, index) => id(index + 1)).filter((entry) => !retired.includes(entry))

  assert.equal(pages.length, 3)
  assert.ok(pages.every((page) => page.cameras.length <= 25 && page.total_count === 57))
  assert.deepEqual(listed, expected)
  assert.deepEqual(
    pages.flatMap((page) => page.cameras).filter((entry) => entry.lifecycle_state === "missing").map((entry) => entry.camera_source_id),
    [11, 22, 33, 44, 55].map(id)
  )
  assert.ok(pages.flatMap((page) => page.cameras).every((entry) => entry.lifecycle_state !== "missing" || entry.missing_since))
})

test("camera sets resolve group queries and wall panels to that terminal's cameras", async () => {
  const camera = createHarnessCameraApi()
  const [firstB] = await allPages(camera, {query: "in:cameras group:B"}, 9)
  const [panelB] = await allPages(camera, {wall_id: "concourses", panel_id: "b"}, 9)
  const [firstPanel] = await allPages(camera, {wall_id: "concourses"}, 9)

  const terminalB = [4, 5, 6, 13, 14, 15, 22, 23, 24].map(id)
  assert.deepEqual(ids([firstB]), terminalB)
  assert.deepEqual(ids([panelB]), terminalB)
  assert.deepEqual(ids([firstPanel]), [1, 2, 3, 10, 11, 12, 19, 20, 21].map(id))

  for (const bad of [
    {query: "in:devices", page: {limit: 9, cursor: null}},
    {query: "in:cameras lifecycle_state:missing", page: {limit: 9, cursor: null}},
    {query: "in:cameras group:B label:Gate", page: {limit: 9, cursor: null}},
    {query: "in:cameras group:A group:B", page: {limit: 9, cursor: null}},
    {query: "in:cameras group:D", page: {limit: 9, cursor: null}},
    {query: "in:cameras group:b", page: {limit: 9, cursor: null}},
    {wall_id: "no-such-wall", page: {limit: 9, cursor: null}},
    {query: "in:cameras", wall_id: "concourses", page: {limit: 9, cursor: null}},
    {query: "in:cameras", page: {limit: 9, cursor: "not-a-cursor"}},
    {query: "in:cameras", page: {limit: 0, cursor: null}},
    {query: "in:cameras", page: {limit: true, cursor: null}},
    {query: "in:cameras", page: {limit: 9, cursor: ""}},
    {query: "in:cameras", page: {limit: 9, cursor: "harness:"}},
    {query: "in:cameras", page: {limit: 9, cursor: "harness:0x10"}},
    {query: "in:cameras", page: {limit: 9, cursor: true}},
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

test("a live handle closed by its first listener delivers closed once and never the superseded state", () => {
  const camera = createHarnessCameraApi({documentRef: fakeDocument()})
  const handle = camera.open(request)
  const first = []
  const second = []
  handle.onState((event) => {
    first.push(event.state)
    if (event.state === "playing") handle.close()
  })
  handle.onState((event) => second.push(event.state))
  handle.attach(fakeElement())

  assert.deepEqual(first, ["requesting", "playing", "closed"])
  assert.deepEqual(second, ["requesting", "closed"])
  assert.equal(camera.activeCount(), 0)
})

test("closeAll closes refused opens before their failure arrives, and no failure follows", async () => {
  const camera = createHarnessCameraApi({budget: 4, heldElsewhere: 3, documentRef: fakeDocument()})
  const live = openAndWatch(camera, {...request, camera_source_id: "cam-1"})
  const refused = {
    retired: openAndWatch(camera, {...request, camera_source_id: "harness-cam-017"}),
    missing: openAndWatch(camera, {...request, camera_source_id: "harness-cam-011"}),
    overBudget: openAndWatch(camera, {...request, camera_source_id: "cam-2"}),
  }

  camera.closeAll()
  await settle()

  assert.deepEqual(live.states.map((event) => event.state), ["requesting", "playing", "closed"])
  for (const [kind, {states}] of Object.entries(refused)) {
    assert.deepEqual(states.map((event) => event.state), ["requesting", "closed"], kind)
  }
  assert.equal(camera.activeCount(), 0)
})

test("a refused open never reports a relay session, from requesting through close", async () => {
  const camera = createHarnessCameraApi({budget: 1, heldElsewhere: 1, documentRef: fakeDocument()})
  const refused = {
    retired: openAndWatch(camera, {...request, camera_source_id: "harness-cam-017"}),
    missing: openAndWatch(camera, {...request, camera_source_id: "harness-cam-011"}),
    overBudget: openAndWatch(camera, {...request, camera_source_id: "cam-1"}),
  }
  const ids = Object.values(refused).map(({handle}) => handle.relaySessionId)
  await settle()
  for (const {handle} of Object.values(refused)) handle.close()

  assert.deepEqual(ids, [null, null, null])
  for (const [kind, {handle, states}] of Object.entries(refused)) {
    assert.deepEqual(states.map((event) => event.state), ["requesting", "failed", "closed"], kind)
    assert.ok(states.every((event) => event.relay_session_id === null), kind)
    assert.equal(handle.relaySessionId, null, kind)
  }
})
