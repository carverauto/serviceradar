import {afterEach, beforeEach, describe, expect, test, vi} from "vitest"

import {createDashboardCameraApi} from "./dashboard_camera"
import {fakeContainerElement, fakeDocument} from "./test_dom"

const SOURCE = "11111111-1111-4111-8111-111111111111"
const PROFILE = "22222222-2222-4222-8222-222222222222"
const INTERRUPTED = {reason: "relay_interrupted", retryable: true, message: "relay lease expired"}

function response(status, body) {
  return {ok: status < 300, status, json: async () => body}
}

const opened = (id) => response(201, {data: {id, viewer_stream_path: `/v1/camera-relay-sessions/${id}/stream`}})
const agentOffline = () => response(409, {error: "agent_offline", message: "assigned agent is offline"})

async function flush() {
  for (let i = 0; i < 20; i += 1) await Promise.resolve()
}

// Opens one tile whose relay requests are answered by `answers` in order; the last
// answer repeats. Timers run only when the test fires them.
async function openTile(answers) {
  const timers = []
  const viewers = []
  const clock = {ms: 0}
  const requests = vi.fn()
  const events = []
  const api = createDashboardCameraApi({
    capabilityAllowed: () => true,
    permitted: true,
    IntersectionObserverImpl: null,
    fetchImpl: async (url) => {
      if (url.endsWith("/close")) return response(200, {})
      requests()
      return answers.length > 1 ? answers.shift() : answers[0]
    },
    createViewer: (options) => {
      const viewer = {options, start: vi.fn(), close: vi.fn()}
      viewers.push(viewer)
      return viewer
    },
    documentRef: fakeDocument(),
    setTimer: (callback, delayMs) => timers.push({callback, delayMs}),
    clearTimer: (id) => (timers[id - 1] = null),
    random: () => 0,
    now: () => clock.ms,
  })
  const container = fakeContainerElement()
  const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE})
  handle.onState((event) => events.push(event))
  handle.attach(container)
  await flush()

  const fireTimer = async () => {
    const timer = timers.at(-1)
    timer.callback()
    await flush()
  }
  return {handle, viewers, timers, requests, events, clock, fireTimer, video: container.children.find(({tagName}) => tagName === "video")}
}

async function playingTile(answers) {
  const tile = await openTile(answers)
  tile.viewers[0].options.setSurfaceVisibility("membrane_webrtc")
  tile.viewers[0].options.onStateChange("playing")
  return tile
}

describe("a dashboard camera that lost or was refused its relay", () => {
  beforeEach(() => vi.stubGlobal("document", {querySelector: () => null}))
  afterEach(() => vi.unstubAllGlobals())

  test("asks for another relay and holds the last picture until it opens", async () => {
    const {handle, viewers, timers, events, fireTimer, video} = await playingTile([
      opened("relay-1"),
      agentOffline(),
      opened("relay-2"),
    ])

    viewers[0].options.onStateChange("failed", INTERRUPTED)
    expect(events.at(-1)).toMatchObject({state: "requesting", message: "relay lease expired"})

    await fireTimer()
    expect(viewers).toHaveLength(1)
    expect(viewers[0].close).not.toHaveBeenCalled()
    expect(video.style.display).toBe("block")

    await fireTimer()
    expect(viewers[0].close).toHaveBeenCalled()
    expect(viewers).toHaveLength(2)
    expect(viewers[1].start).toHaveBeenCalled()
    expect(handle.relaySessionId).toBe("relay-2")
    expect(timers.map(({delayMs}) => delayMs)).toEqual([2_000, 10_000])
  })

  test("a tile opened while its agent is offline plays once the agent is back", async () => {
    const {handle, viewers, events, fireTimer} = await openTile([agentOffline(), agentOffline(), opened("relay-1")])
    expect(events.at(-1)).toMatchObject({state: "requesting", reason: "agent_offline"})

    await fireTimer()
    expect(viewers).toHaveLength(0)
    await fireTimer()

    expect(viewers[0].start).toHaveBeenCalled()
    expect(handle.relaySessionId).toBe("relay-1")
  })

  test("stops asking after a bounded number of attempts and says why", async () => {
    const {handle, viewers, timers, requests, events, fireTimer} = await playingTile([opened("relay-1"), agentOffline()])

    viewers[0].options.onStateChange("failed", INTERRUPTED)
    for (let i = 0; i < 20; i += 1) await fireTimer()

    expect(timers).toHaveLength(20)
    expect(requests).toHaveBeenCalledTimes(21)
    expect(handle.state).toBe("failed")
    expect(events.at(-1)).toMatchObject({reason: "agent_offline"})
    expect(viewers[0].close).toHaveBeenCalled()
  })

  test.each([
    ["unauthorized", response(403, {message: "forbidden"})],
    ["failed", response(409, {error: "camera_retired", message: "This camera was removed"})],
    ["failed", response(409, {error: "camera_unavailable", message: "This camera is offline"})],
    ["failed", response(404, {error: "not_found"})],
  ])("a refusal that is final ends the tile as %s", async (state, refusal) => {
    const {handle, viewers, timers, fireTimer} = await playingTile([opened("relay-1"), refusal])

    viewers[0].options.onStateChange("failed", INTERRUPTED)
    await fireTimer()

    expect(handle.state).toBe(state)
    expect(timers).toHaveLength(1)
  })

  test("a relay that ended for good is not replaced", async () => {
    const {handle, viewers, timers} = await playingTile([opened("relay-1")])

    viewers[0].options.onStateChange("failed", {reason: "relay_failure", message: "authentication failed"})

    expect(handle.state).toBe("failed")
    expect(timers).toHaveLength(0)
  })

  test("video that lasted starts the waits over; video that did not continues them", async () => {
    const {viewers, timers, clock, fireTimer} = await playingTile([opened("relay-1"), opened("relay-2")])

    viewers[0].options.onStateChange("failed", INTERRUPTED)
    await fireTimer()
    viewers[1].options.onStateChange("playing")
    clock.ms += 5_000
    viewers[1].options.onStateChange("failed", INTERRUPTED)
    await fireTimer()
    viewers[2].options.onStateChange("playing")
    clock.ms += 120_000
    viewers[2].options.onStateChange("failed", INTERRUPTED)

    expect(timers.map(({delayMs}) => delayMs)).toEqual([2_000, 10_000, 2_000])
  })

  test("a closed tile asks for nothing more", async () => {
    const {handle, viewers, timers} = await playingTile([opened("relay-1")])

    viewers[0].options.onStateChange("failed", INTERRUPTED)
    handle.close()

    expect(timers).toEqual([null])
  })
})
