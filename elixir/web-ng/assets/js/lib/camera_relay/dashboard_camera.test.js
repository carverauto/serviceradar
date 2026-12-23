import {afterEach, beforeEach, describe, expect, test, vi} from "vitest"

import {
  CAMERA_API_ERRORS,
  CAMERA_HANDLE_STATES,
  DashboardCameraError,
  createDashboardCameraApi,
} from "./dashboard_camera"

const SOURCE = "11111111-1111-4111-8111-111111111111"
const PROFILE = "22222222-2222-4222-8222-222222222222"

function fakeElement(tagName) {
  const element = {
    tagName,
    style: {},
    children: [],
    listeners: {},
    parent: null,
    appendChild(child) {
      child.parent = element
      element.children.push(child)
    },
    addEventListener(type, listener) {
      element.listeners[type] = listener
    },
    remove() {
      if (element.parent) element.parent.children = element.parent.children.filter((child) => child !== element)
      element.parent = null
    },
  }
  return element
}

function fakeDocument() {
  return {createElement: (tagName) => fakeElement(tagName)}
}

function fakeContainer({width = 320, height = 180} = {}) {
  return {...fakeContainerElement(), getBoundingClientRect: () => ({width, height})}
}

function fakeContainerElement() {
  return {
    children: [],
    appendChild(child) {
      child.parent = this
      this.children.push(child)
    },
  }
}

function jsonResponse(status, body) {
  return {ok: status >= 200 && status < 300, status, json: async () => body}
}

function relaySession(id = "relay-1") {
  return {
    id,
    viewer_stream_path: `/v1/camera-relay-sessions/${id}/stream`,
    webrtc_signaling_path: `/api/camera-relay-sessions/${id}/webrtc/session`,
    webrtc_ice_servers: [{urls: ["stun:stun.example.com:3478"]}],
    webrtc_playback_transport: "membrane_webrtc",
    available_playback_transports: ["websocket_h264_annexb_webcodecs"],
  }
}

function fakeViewerFactory() {
  const viewers = []
  const createViewer = (options) => {
    const viewer = {options, start: vi.fn(), close: vi.fn()}
    viewers.push(viewer)
    return viewer
  }
  return {viewers, createViewer}
}

async function flush() {
  for (let i = 0; i < 20; i += 1) await Promise.resolve()
}

function fakeTimers() {
  const pending = new Map()
  let next = 1
  return {
    pending,
    setTimer: vi.fn((callback, delayMs) => {
      const id = next++
      pending.set(id, {callback, delayMs})
      return id
    }),
    clearTimer: vi.fn((id) => pending.delete(id)),
    fireAll() {
      const due = [...pending.values()]
      pending.clear()
      due.forEach(({callback}) => callback())
    },
  }
}

function build({
  allowed = true,
  permitted = true,
  fetchImpl,
  liveLimit,
  hiddenReleaseGraceMs,
  timers,
  IntersectionObserverImpl,
} = {}) {
  const factory = fakeViewerFactory()
  const api = createDashboardCameraApi({
    capabilityAllowed: (capability) => allowed && capability === "camera.stream.view",
    permitted,
    liveLimit,
    IntersectionObserverImpl,
    fetchImpl: fetchImpl || vi.fn(async (url) => (url.endsWith("/close") ? jsonResponse(200, {}) : jsonResponse(201, {data: relaySession()}))),
    createViewer: factory.createViewer,
    documentRef: fakeDocument(),
    hiddenReleaseGraceMs,
    ...(timers ? {setTimer: timers.setTimer, clearTimer: timers.clearTimer} : {}),
  })
  return {api, ...factory}
}

function openError(api, request = {camera_source_id: SOURCE, stream_profile_id: PROFILE}) {
  try {
    api.open(request)
  } catch (error) {
    return error
  }
  return null
}

describe("dashboard camera API", () => {
  beforeEach(() => {
    globalThis.document = {querySelector: () => null}
  })

  afterEach(() => {
    delete globalThis.document
  })

  test("rejects packages without the camera capability before any request", () => {
    const fetchImpl = vi.fn()
    const {api} = build({allowed: false, fetchImpl})

    const error = openError(api)

    expect(error).toBeInstanceOf(DashboardCameraError)
    expect(error.code).toBe(CAMERA_API_ERRORS.CAPABILITY_DENIED)
    expect(fetchImpl).not.toHaveBeenCalled()
  })

  test("rejects users without camera permission before any request", () => {
    const fetchImpl = vi.fn()
    const {api} = build({permitted: false, fetchImpl})

    expect(openError(api).code).toBe(CAMERA_API_ERRORS.PERMISSION_DENIED)
    expect(fetchImpl).not.toHaveBeenCalled()
    expect(api.publicApi().allowed()).toBe(false)
  })

  test("requires a camera source id", () => {
    const {api} = build()

    expect(openError(api, {stream_profile_id: PROFILE}).code).toBe(CAMERA_API_ERRORS.INVALID_REQUEST)
  })

  test("asks for a profile that fits the tile when the package names none", async () => {
    const fetchImpl = vi.fn(async () => jsonResponse(201, {data: {...relaySession(), stream_profile_id: PROFILE}}))
    const {api} = build({fetchImpl})

    const handle = api.open({camera_source_id: SOURCE})
    expect(fetchImpl).not.toHaveBeenCalled()

    handle.attach(fakeContainer({width: 640, height: 360}))
    await flush()

    expect(JSON.parse(fetchImpl.mock.calls[0][1].body)).toEqual({
      camera_source_id: SOURCE,
      tile: {width: 640, height: 360},
    })
    expect(handle.stream_profile_id).toBe(PROFILE)
  })

  describe("live budget", () => {
    const request = {camera_source_id: SOURCE, stream_profile_id: PROFILE}
    const opens = (fetchImpl) => fetchImpl.mock.calls.filter(([url]) => url === "/api/camera-relay-sessions")
    const placeholderOf = (container) => container.children.find((child) => child.tagName === "div")

    function server({refuse = () => false, budget = {limit: 16, in_use: 0, available: 16}} = {}) {
      let next = 0
      return vi.fn(async (url) => {
        if (url.endsWith("/close")) return jsonResponse(200, {})
        if (url === "/api/camera-live-budget") return jsonResponse(200, {data: budget})
        if (refuse()) return jsonResponse(409, {error: "live_budget_exhausted", message: "limit reached"})
        next += 1
        return jsonResponse(201, {data: relaySession(`relay-${next}`)})
      })
    }

    test("tiles over the host's limit wait with a placeholder while the others play", async () => {
      const fetchImpl = server()
      const {api} = build({fetchImpl, liveLimit: 16})
      const containers = Array.from({length: 64}, () => fakeContainer())

      const handles = containers.map((container) => api.open(request).attach(container))
      await flush()

      expect(opens(fetchImpl)).toHaveLength(16)
      expect(handles[15].relaySessionId).toBe("relay-16")
      expect(placeholderOf(containers[15])).toBeUndefined()

      const states = []
      handles[16].onState((event) => states.push(event))
      expect(states).toEqual([{state: "suspended", reason: "live_budget_exhausted"}])
      expect(placeholderOf(containers[16]).children[0].textContent).toBe("Live camera limit reached")
    })

    test("falls back to nine when the host issues no budget", async () => {
      const fetchImpl = server()
      const {api} = build({fetchImpl})

      for (let i = 0; i < 10; i += 1) api.open(request).attach(fakeContainer())
      await flush()

      expect(opens(fetchImpl)).toHaveLength(9)
    })

    test("choosing to watch a waiting tile swaps it with the live one", async () => {
      const fetchImpl = server()
      const {api} = build({fetchImpl, liveLimit: 1})
      const container = fakeContainer()

      const first = api.open(request).attach(fakeContainer())
      const second = api.open(request).attach(container)
      await flush()
      placeholderOf(container).children.find((child) => child.tagName === "button").listeners.click()
      await flush()

      expect(first.state).toBe(CAMERA_HANDLE_STATES.SUSPENDED)
      expect(second.relaySessionId).toBe("relay-2")
      expect(placeholderOf(container)).toBeUndefined()
    })

    test("a server refusal waits for the viewer's budget instead of failing", async () => {
      let full = true
      const budget = {limit: 12, in_use: 12, available: 0}
      const fetchImpl = server({refuse: () => full, budget})
      const timers = fakeTimers()
      const {api} = build({fetchImpl, timers, liveLimit: 16})

      const handle = api.open(request).attach(fakeContainer())
      await flush()
      expect(handle.state).toBe(CAMERA_HANDLE_STATES.SUSPENDED)

      timers.fireAll()
      await flush()
      expect(opens(fetchImpl)).toHaveLength(1)
      expect(api.publicApi().maxSessions).toBe(12)

      full = false
      budget.available = 1
      timers.fireAll()
      await flush()
      expect(handle.relaySessionId).toBe("relay-1")
    })

    test("a tile goes live when it scrolls into view", async () => {
      const observers = []
      class IntersectionObserverImpl {
        constructor(callback) {
          this.callback = callback
          this.disconnect = vi.fn()
          observers.push(this)
        }
        observe() {}
      }
      const fetchImpl = server()
      const {api} = build({fetchImpl, IntersectionObserverImpl})

      const handle = api.open({camera_source_id: SOURCE}).attach(fakeContainer())
      await flush()
      expect(opens(fetchImpl)).toHaveLength(0)

      observers[0].callback([{isIntersecting: true}])
      await flush()
      expect(handle.relaySessionId).toBe("relay-1")

      handle.close()
      expect(observers[0].disconnect).toHaveBeenCalled()
    })

    test("a camera that fails gives its place to the next tile", async () => {
      const fetchImpl = vi
        .fn(server())
        .mockImplementationOnce(async () => jsonResponse(409, {error: "agent_offline", message: "assigned agent is offline"}))
      const {api} = build({fetchImpl, liveLimit: 1})

      const failed = api.open(request).attach(fakeContainer())
      const next = api.open(request).attach(fakeContainer())
      await flush()
      await flush()

      expect(failed.state).toBe(CAMERA_HANDLE_STATES.FAILED)
      expect(next.relaySessionId).toBe("relay-1")
    })

    test("reads the viewer's budget for the package", async () => {
      const budget = {limit: 20, in_use: 3, available: 17}
      const {api} = build({fetchImpl: server({budget})})

      await expect(api.publicApi().budget()).resolves.toEqual(budget)
      expect(api.publicApi().maxSessions).toBe(20)
    })
  })

  test("opens no relay session until the tile is in view, then requests the named profile", async () => {
    const observers = []
    class IntersectionObserverImpl {
      constructor(callback) {
        this.callback = callback
        this.disconnect = vi.fn()
        observers.push(this)
      }
      observe() {}
    }
    const fetchImpl = vi.fn(async () => jsonResponse(201, {data: relaySession()}))
    const {api, viewers} = build({fetchImpl, IntersectionObserverImpl})
    const states = []

    const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE})
    handle.onState((event) => states.push(event.state))
    await flush()
    expect(fetchImpl).not.toHaveBeenCalled()

    const container = fakeContainer()
    handle.attach(container)
    await flush()
    expect(fetchImpl).not.toHaveBeenCalled()

    observers[0].callback([{isIntersecting: true}])
    await flush()

    expect(fetchImpl).toHaveBeenCalledTimes(1)
    expect(fetchImpl).toHaveBeenCalledWith(
      "/api/camera-relay-sessions",
      expect.objectContaining({method: "POST", body: JSON.stringify({camera_source_id: SOURCE, stream_profile_id: PROFILE})})
    )
    expect(viewers).toHaveLength(1)
    expect(viewers[0].start).toHaveBeenCalled()
    expect(viewers[0].options.streamPath).toBe("/v1/camera-relay-sessions/relay-1/stream")
    expect(viewers[0].options.webrtcSignalingPath).toBe("/api/camera-relay-sessions/relay-1/webrtc/session")
    expect(viewers[0].options.getVideo()).toBe(container.children[0])

    viewers[0].options.onStateChange("playing", {transport: "membrane_webrtc"})
    expect(handle.state).toBe(CAMERA_HANDLE_STATES.PLAYING)
    expect(states).toEqual(["suspended", "requesting", "playing"])
  })

  test("reports unauthorized when the API refuses the user", async () => {
    const {api, viewers} = build({fetchImpl: vi.fn(async () => jsonResponse(403, {message: "forbidden"}))})

    const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
    await flush()

    expect(handle.state).toBe(CAMERA_HANDLE_STATES.UNAUTHORIZED)
    expect(viewers).toHaveLength(0)
  })

  test("close releases the relay session softly and frees the slot", async () => {
    const fetchImpl = vi.fn(async (url) => (url.endsWith("/close") ? jsonResponse(200, {}) : jsonResponse(201, {data: relaySession()})))
    const {api, viewers} = build({fetchImpl})

    const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
    await flush()
    handle.close()
    await flush()

    expect(viewers[0].close).toHaveBeenCalled()
    expect(fetchImpl).toHaveBeenLastCalledWith(
      "/api/camera-relay-sessions/relay-1/close",
      expect.objectContaining({method: "POST", keepalive: true, body: JSON.stringify({reason: "dashboard viewer closed"})})
    )
    expect(handle.state).toBe(CAMERA_HANDLE_STATES.CLOSED)
    expect(api.activeCount()).toBe(0)
  })

  test("closeAll closes every session the renderer opened", async () => {
    const fetchImpl = vi.fn(async (url) => (url.endsWith("/close") ? jsonResponse(200, {}) : jsonResponse(201, {data: relaySession()})))
    const {api} = build({fetchImpl})

    api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
    api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
    await flush()
    api.closeAll()
    await flush()

    const closeCalls = fetchImpl.mock.calls.filter(([url]) => url.endsWith("/close"))
    expect(closeCalls).toHaveLength(2)
    expect(api.activeCount()).toBe(0)
  })

  test("a session that arrives after close is released, not played", async () => {
    let resolveOpen
    const fetchImpl = vi.fn((url) =>
      url.endsWith("/close")
        ? Promise.resolve(jsonResponse(200, {}))
        : new Promise((resolve) => {
            resolveOpen = resolve
          })
    )
    const {api, viewers} = build({fetchImpl})

    const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
    handle.close()
    resolveOpen(jsonResponse(201, {data: relaySession("late")}))
    await flush()

    expect(viewers).toHaveLength(0)
    expect(fetchImpl.mock.calls.some(([url]) => url === "/api/camera-relay-sessions/late/close")).toBe(true)
  })

  test("suspend releases the session and resume requests a new one", async () => {
    const fetchImpl = vi.fn(async (url) => (url.endsWith("/close") ? jsonResponse(200, {}) : jsonResponse(201, {data: relaySession()})))
    const {api, viewers} = build({fetchImpl})

    const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
    await flush()
    api.suspendAll()
    await flush()

    expect(handle.state).toBe(CAMERA_HANDLE_STATES.SUSPENDED)
    expect(viewers[0].close).toHaveBeenCalled()
    expect(api.activeCount()).toBe(1)

    api.resumeAll()
    await flush()

    expect(viewers).toHaveLength(2)
    expect(fetchImpl.mock.calls.filter(([url]) => url === "/api/camera-relay-sessions")).toHaveLength(2)
  })

  describe("page visibility", () => {
    const closeCalls = (fetchImpl) => fetchImpl.mock.calls.filter(([url]) => url.endsWith("/close"))
    const openCalls = (fetchImpl) => fetchImpl.mock.calls.filter(([url]) => url === "/api/camera-relay-sessions")

    function setup(hiddenReleaseGraceMs) {
      const fetchImpl = vi.fn(async (url) => (url.endsWith("/close") ? jsonResponse(200, {}) : jsonResponse(201, {data: relaySession()})))
      const timers = fakeTimers()
      const built = build({fetchImpl, timers, hiddenReleaseGraceMs})
      return {fetchImpl, timers, ...built}
    }

    test("a hidden page keeps its sessions for the default 30 second grace period", async () => {
      const {api, fetchImpl, timers, viewers} = setup(undefined)
      const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
      await flush()

      api.pageHidden()
      await flush()

      expect(timers.setTimer).toHaveBeenCalledWith(expect.any(Function), 30_000)
      expect(handle.state).not.toBe(CAMERA_HANDLE_STATES.SUSPENDED)
      expect(viewers[0].close).not.toHaveBeenCalled()
      expect(closeCalls(fetchImpl)).toHaveLength(0)
    })

    test("sessions are released once the page stays hidden past the grace period", async () => {
      const {api, fetchImpl, timers, viewers} = setup(5_000)
      const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
      await flush()

      api.pageHidden()
      timers.fireAll()
      await flush()

      expect(handle.state).toBe(CAMERA_HANDLE_STATES.SUSPENDED)
      expect(viewers[0].close).toHaveBeenCalled()
      expect(closeCalls(fetchImpl)).toHaveLength(1)
    })

    test("becoming visible within the grace period keeps the original session", async () => {
      const {api, fetchImpl, timers, viewers} = setup(5_000)
      const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
      await flush()

      api.pageHidden()
      api.pageVisible()
      timers.fireAll()
      await flush()

      expect(timers.clearTimer).toHaveBeenCalled()
      expect(handle.state).not.toBe(CAMERA_HANDLE_STATES.SUSPENDED)
      expect(viewers).toHaveLength(1)
      expect(closeCalls(fetchImpl)).toHaveLength(0)
      expect(openCalls(fetchImpl)).toHaveLength(1)
    })

    test("becoming visible after release reopens the sessions", async () => {
      const {api, fetchImpl, timers, viewers} = setup(5_000)
      api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
      await flush()

      api.pageHidden()
      timers.fireAll()
      await flush()
      api.pageVisible()
      await flush()

      expect(viewers).toHaveLength(2)
      expect(openCalls(fetchImpl)).toHaveLength(2)
    })

    test("a zero grace period releases immediately", async () => {
      const {api, timers, viewers} = setup(0)
      const handle = api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
      await flush()

      api.pageHidden()
      await flush()

      expect(timers.setTimer).not.toHaveBeenCalled()
      expect(handle.state).toBe(CAMERA_HANDLE_STATES.SUSPENDED)
      expect(viewers[0].close).toHaveBeenCalled()
    })

    test("closing every session cancels a pending hidden release", async () => {
      const {api, timers} = setup(5_000)
      api.open({camera_source_id: SOURCE, stream_profile_id: PROFILE}).attach(fakeContainer())
      await flush()

      api.pageHidden()
      api.closeAll()

      expect(timers.pending.size).toBe(0)
    })
  })
})

