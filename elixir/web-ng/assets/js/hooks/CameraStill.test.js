// @vitest-environment happy-dom
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import {announceVideoState} from "../lib/camera_relay/stage"
import CameraStill from "./CameraStill"

const CAPTURED_AT = "2026-03-02T15:30:00.000000Z"

function stillResponse(headers = {"x-camera-captured-at": CAPTURED_AT}) {
  return new Response(new Blob(["invented-jpeg"], {type: "image/jpeg"}), {status: 200, headers})
}

function noStill(reason, retryAfter) {
  return new Response(JSON.stringify({error: "snapshot_not_available", reason}), {
    status: 404,
    headers: {"content-type": "application/json", "retry-after": retryAfter},
  })
}

function mountStill({playing = false} = {}) {
  document.body.innerHTML = `
    <div>
      <figure data-src="/api/cameras/camera-a/snapshot" data-timezone="America/Chicago" data-relay-session="session-1">
        <img alt=""><figcaption hidden>Still from <time></time></figcaption>
      </figure>
      <div id="player"></div>
    </div>`
  const el = document.querySelector("figure")
  const image = el.querySelector("img")
  const player = document.querySelector("#player")
  // The test DOM loads any source at once; here the test says when it loaded.
  const sources = []
  Object.defineProperty(image, "src", {set: (source) => sources.push(source)})
  const play = () => announceVideoState(player, true)
  const lose = () => announceVideoState(player, false)
  if (playing) play()

  const hook = Object.assign(Object.create(CameraStill), {el})
  hook.mounted()
  return {
    el,
    hook,
    play,
    lose,
    image,
    sources,
    caption: el.querySelector("figcaption"),
    shown: () => el.classList.contains("is-loaded"),
  }
}

async function imageRequested(still) {
  await vi.waitFor(() => expect(still.sources).toEqual([expect.stringMatching(/^data:image\/jpeg/)]))
}

async function loadImage(still) {
  await imageRequested(still)
  still.image.dispatchEvent(new Event("load"))
}

describe("CameraStill hook", () => {
  let fetchMock

  beforeEach(() => {
    vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout", "Date"]})
    fetchMock = vi.fn()
    vi.stubGlobal("fetch", fetchMock)
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.unstubAllGlobals()
  })

  it("shows the still with its time in the viewer's timezone only once the image has loaded", async () => {
    fetchMock.mockResolvedValue(stillResponse())
    const still = mountStill()

    await imageRequested(still)
    expect(still.shown()).toBe(false)
    expect(still.caption.hidden).toBe(true)

    await loadImage(still)
    expect(still.shown()).toBe(true)
    expect(still.caption.hidden).toBe(false)
    expect(still.caption.textContent).toMatch(/^Still from .*09:30/)
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual(["/api/cameras/camera-a/snapshot"])
  })

  it("never shows an image whose time is unknown", async () => {
    fetchMock.mockResolvedValue(stillResponse({}))
    const still = mountStill()
    await vi.advanceTimersByTimeAsync(60_000)

    expect(still.sources).toEqual([])
    expect(still.shown()).toBe(false)
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it("asks again after retry-after while the still is pending, then shows it", async () => {
    fetchMock.mockResolvedValueOnce(noStill("pending", "7")).mockResolvedValueOnce(stillResponse())
    const still = mountStill()

    await vi.advanceTimersByTimeAsync(6_900)
    expect(fetchMock).toHaveBeenCalledTimes(1)
    await vi.advanceTimersByTimeAsync(200)
    expect(fetchMock).toHaveBeenCalledTimes(2)

    await loadImage(still)
    expect(still.shown()).toBe(true)
  })

  it("waits the whole retry-after however long the server asks", async () => {
    fetchMock.mockResolvedValueOnce(noStill("pending", "120")).mockResolvedValueOnce(stillResponse())
    mountStill()

    await vi.advanceTimersByTimeAsync(119_000)
    expect(fetchMock).toHaveBeenCalledTimes(1)
    await vi.advanceTimersByTimeAsync(1_100)
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })

  it("stops asking for a still that stays pending", async () => {
    fetchMock.mockImplementation(async () => noStill("pending", "5"))
    mountStill()

    await vi.advanceTimersByTimeAsync(10 * 60_000)
    const asked = fetchMock.mock.calls.length
    expect(asked).toBeGreaterThan(1)
    expect(asked).toBeLessThanOrEqual(10)
  })

  it.each([
    ["the camera cannot give one", async () => noStill("unsupported", "60")],
    ["the server fails", async () => new Response("", {status: 503})],
    ["the network fails", async () => Promise.reject(new TypeError("network down"))],
  ])("keeps the placeholder and does not ask again when %s", async (_case, respond) => {
    fetchMock.mockImplementation(respond)
    const still = mountStill()
    await vi.advanceTimersByTimeAsync(10 * 60_000)

    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(still.shown()).toBe(false)
    expect(still.caption.hidden).toBe(true)
  })

  it("asks for no still while the camera plays, and asks once its video fails", async () => {
    fetchMock.mockImplementation(async () => stillResponse())
    const still = mountStill({playing: true})
    await vi.advanceTimersByTimeAsync(60_000)
    expect(fetchMock).not.toHaveBeenCalled()

    still.lose()
    await loadImage(still)
    expect(still.shown()).toBe(true)
    expect(still.caption.hidden).toBe(false)
  })

  it("stops waiting for a pending still when video plays", async () => {
    fetchMock.mockImplementation(async () => noStill("pending", "5"))
    const still = mountStill()
    await vi.advanceTimersByTimeAsync(1_000)

    still.play()
    await vi.advanceTimersByTimeAsync(60_000)
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it("waits out the rest of retry-after when video stops soon after it started", async () => {
    fetchMock.mockResolvedValueOnce(noStill("pending", "5")).mockResolvedValueOnce(stillResponse())
    const still = mountStill()
    await vi.advanceTimersByTimeAsync(1_000)

    still.play()
    await vi.advanceTimersByTimeAsync(1_000)
    still.lose()
    await vi.advanceTimersByTimeAsync(2_900)
    expect(fetchMock).toHaveBeenCalledTimes(1)
    await vi.advanceTimersByTimeAsync(200)
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })

  it("drops the time while video plays and brings the same still back when it fails or its session is replaced", async () => {
    fetchMock.mockImplementation(async () => stillResponse())
    const still = mountStill()
    await loadImage(still)

    still.play()
    expect(still.caption.hidden).toBe(true)
    still.lose()
    expect(still.caption.hidden).toBe(false)

    still.play()
    document.querySelector("#player").remove()
    still.el.dataset.relaySession = "session-2"
    still.hook.updated()
    expect(still.caption.hidden).toBe(false)
    expect(still.shown()).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it("aborts its request when the camera leaves the page", async () => {
    fetchMock.mockReturnValue(new Promise(() => {}))
    const still = mountStill()
    const {signal} = fetchMock.mock.calls[0][1]

    still.hook.destroyed()
    expect(signal.aborted).toBe(true)
  })
})
