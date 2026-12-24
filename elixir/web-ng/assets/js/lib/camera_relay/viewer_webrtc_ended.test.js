import {afterEach, beforeEach, describe, expect, test, vi} from "vitest"

import {encodeFrame, fakeVideoDecoder} from "./test_media"
import {CameraRelayViewer} from "./viewer"

const SIGNALING_PATH = "/api/camera-relay-sessions/relay-1/webrtc/session"

class FakeSocket {
  static instances = []
  static OPEN = 1

  constructor() {
    this.handlers = {}
    this.readyState = FakeSocket.OPEN
    FakeSocket.instances.push(this)
  }

  addEventListener(event, callback) {
    this.handlers[event] = callback
  }

  emit(event, payload) {
    this.handlers[event]?.(payload)
  }

  send() {}
  close() {}
}

class FakePeerConnection {
  static instances = []

  static remoteDescription = null

  constructor() {
    this.connectionState = "new"
    this.listeners = {}
    this.closed = false
    FakePeerConnection.instances.push(this)
  }

  addEventListener(event, callback) {
    this.listeners[event] = callback
  }

  emit(event, payload) {
    this.listeners[event]?.(payload)
  }

  async setRemoteDescription() {
    await FakePeerConnection.remoteDescription
  }
  async createAnswer() {
    return {type: "answer", sdp: "v=0 answer"}
  }
  async setLocalDescription() {}
  async addIceCandidate() {}
  close() {
    this.closed = true
  }
}

function controlled() {
  let resolve
  const promise = new Promise((done) => (resolve = done))
  return {promise, resolve}
}

function response(status, body) {
  return {ok: status < 300, status, json: async () => body}
}

async function flush() {
  for (let turn = 0; turn < 20; turn += 1) await Promise.resolve()
}

function ended(fields = {}) {
  return {
    data: JSON.stringify({
      type: "camera_relay_snapshot",
      status: "failed",
      playback_state: "failed",
      termination_kind: "failure",
      failure_summary: "The agent went offline.",
      retryable: false,
      ...fields,
    }),
  }
}

const offer = {viewer_session_id: "viewer-1", offer_sdp: "v=0 offer", relay_session_id: "relay-1", ice_gathering_state: "complete"}

describe("a WebRTC viewer whose relay ends during setup", () => {
  let viewer
  let seen
  let fetchMock

  beforeEach(() => {
    FakeSocket.instances = []
    FakePeerConnection.instances = []
    FakePeerConnection.remoteDescription = null
    fetchMock = vi.fn()
    vi.stubGlobal("WebSocket", FakeSocket)
    vi.stubGlobal("fetch", fetchMock)
    vi.stubGlobal("document", {querySelector: () => null})
    vi.stubGlobal(
      "window",
      Object.assign(new EventTarget(), {
        location: new URL("https://example.com/cameras"),
        WebSocket: FakeSocket,
        RTCPeerConnection: FakePeerConnection,
      })
    )
  })

  afterEach(() => {
    viewer?.close()
    vi.useRealTimers()
    vi.unstubAllGlobals()
  })

  function startViewer(options = {}) {
    seen = {states: [], status: {}, playing: []}
    viewer = new CameraRelayViewer({
      streamPath: "/v1/camera-relay-sessions/relay-1/stream",
      webrtcSignalingPath: SIGNALING_PATH,
      playbackMetadata: {
        preferred_playback_transport: "membrane_webrtc",
        available_playback_transports: ["membrane_webrtc", "websocket_h264_annexb_webcodecs"],
        webrtc_playback_transport: "membrane_webrtc",
      },
      getCanvas: () => ({getContext: () => ({drawImage() {}})}),
      onPlayingChange: (playing, failed = false) => seen.playing.push({playing, failed}),
      getVideo: () => null,
      report: (role, value) => (seen.status[role] = value),
      onStateChange: (state, detail) => seen.states.push({state, ...detail}),
      ...options,
    })
    return viewer
  }

  function statesAfterEnd() {
    const endedAt = seen.states.findIndex(({state}) => state === "failed")
    return seen.states.slice(endedAt + 1)
  }

  test("does not wait for activation when the relay ended while it asked for a session", async () => {
    const create = controlled()
    fetchMock.mockReturnValueOnce(create.promise)
    startViewer().start()
    await flush()

    FakeSocket.instances[0].emit("message", ended())
    create.resolve(response(404, {error: "relay_session_not_found", message: "relay session was not found"}))
    await flush()

    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(statesAfterEnd()).toEqual([])
    expect(seen.status["transport-status"]).toBe("Relay session ended")
  })

  test("releases a session the server created for a relay that ended meanwhile", async () => {
    const create = controlled()
    fetchMock.mockReturnValueOnce(create.promise).mockResolvedValue(response(204, {}))
    startViewer().start()
    await flush()

    FakeSocket.instances[0].emit("message", ended())
    create.resolve(response(201, {data: offer}))
    await flush()

    expect(FakePeerConnection.instances).toHaveLength(0)
    expect(fetchMock).toHaveBeenLastCalledWith(`${SIGNALING_PATH}/viewer-1`, expect.objectContaining({method: "DELETE"}))
    expect(seen.status["transport-status"]).toBe("Relay session ended")
  })

  test("reports the relay ended when it ends during the wait for activation", async () => {
    fetchMock.mockResolvedValueOnce(response(409, {error: "relay_session_activating", message: "relay session is activating"}))
    startViewer().start()
    await flush()
    expect(seen.states.at(-1)).toMatchObject({state: "activating"})

    FakeSocket.instances[0].emit("message", ended())
    await flush()

    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(seen.status["transport-status"]).toBe("Relay session ended")
  })

  test("does not reopen the status socket of a relay that ended while its last picture is held", async () => {
    vi.useFakeTimers()
    const view = startViewer({recoversRelay: true, sendWebRtcAnswer: async () => ({data: {}})})
    view.setPreloadedWebRtcSession(offer)
    view.start()
    await flush()
    expect(FakePeerConnection.instances).toHaveLength(1)

    const [statusSocket] = FakeSocket.instances
    statusSocket.emit("message", ended({retryable: true}))
    statusSocket.emit("close", {code: 1006})
    await vi.runOnlyPendingTimersAsync()

    expect(seen.states.at(-1)).toMatchObject({state: "failed", retryable: true})
    expect(FakeSocket.instances).toHaveLength(1)
  })

  test("releases its peer connection and viewer session when the relay ends while the offer is applied", async () => {
    const remoteDescription = controlled()
    FakePeerConnection.remoteDescription = remoteDescription.promise
    fetchMock.mockResolvedValue(response(204, {}))
    const view = startViewer({sendWebRtcAnswer: vi.fn(async () => ({data: {}}))})
    view.setPreloadedWebRtcSession(offer)
    view.start()
    await flush()
    const [peerConnection] = FakePeerConnection.instances

    FakeSocket.instances[0].emit("message", ended())
    remoteDescription.resolve()
    await flush()

    expect(peerConnection.closed).toBe(true)
    expect(fetchMock).toHaveBeenCalledWith(`${SIGNALING_PATH}/viewer-1`, expect.objectContaining({method: "DELETE"}))
    expect(FakeSocket.instances).toHaveLength(1)
    expect(seen.status["transport-status"]).toBe("Relay session ended")
    expect(seen.status["player-status"]).toBe("Live video stopped")
  })

  test("does not fall back to a websocket for a relay that someone closed", async () => {
    const view = startViewer({sendWebRtcAnswer: async () => ({data: {}})})
    view.setPreloadedWebRtcSession(offer)
    view.start()
    await flush()
    const [peerConnection] = FakePeerConnection.instances

    FakeSocket.instances[0].emit("message", ended({status: "closed", playback_state: "closed", termination_kind: "manual_stop"}))
    peerConnection.connectionState = "failed"
    peerConnection.emit("connectionstatechange")

    expect(FakeSocket.instances).toHaveLength(1)
    expect(peerConnection.closed).toBe(true)
    expect(seen.status["player-status"]).toBe("Live video stopped")
  })

  test("releases WebRTC while it holds the early picture of a relay that ended during setup", async () => {
    const VideoDecoder = fakeVideoDecoder()
    vi.stubGlobal("VideoDecoder", VideoDecoder)
    vi.stubGlobal("EncodedVideoChunk", class { constructor(init) { Object.assign(this, init) } })
    window.VideoDecoder = VideoDecoder
    const remoteDescription = controlled()
    FakePeerConnection.remoteDescription = remoteDescription.promise
    fetchMock.mockResolvedValue(response(204, {}))
    const view = startViewer({recoversRelay: true, sendWebRtcAnswer: async () => ({data: {}})})
    view.setPreloadedWebRtcSession(offer)
    view.start()
    await flush()
    const [statusSocket] = FakeSocket.instances
    statusSocket.emit("message", {data: encodeFrame({sequence: 1, keyframe: true, pts: 0})})
    VideoDecoder.instances[0].outputAll()
    expect(seen.playing).toEqual([{playing: true, failed: false}])

    statusSocket.emit("message", ended({retryable: true}))
    remoteDescription.resolve()
    await flush()

    expect(FakePeerConnection.instances[0].closed).toBe(true)
    expect(fetchMock).toHaveBeenCalledWith(`${SIGNALING_PATH}/viewer-1`, expect.objectContaining({method: "DELETE"}))
    expect(seen.playing).toEqual([{playing: true, failed: false}])
  })

  test("releases a preloaded offer that arrives after the relay ended", async () => {
    fetchMock.mockReturnValueOnce(controlled().promise).mockResolvedValue(response(204, {}))
    const view = startViewer()
    view.start()
    await flush()

    FakeSocket.instances[0].emit("message", ended())
    view.setPreloadedWebRtcSession({...offer, viewer_session_id: "viewer-late"})

    expect(fetchMock).toHaveBeenLastCalledWith(`${SIGNALING_PATH}/viewer-late`, expect.objectContaining({method: "DELETE"}))
  })

  test("does not send gathered candidates once the relay ended", async () => {
    vi.useFakeTimers()
    const sendWebRtcCandidates = vi.fn()
    const view = startViewer({sendWebRtcAnswer: async () => ({data: {}}), sendWebRtcCandidates})
    view.setPreloadedWebRtcSession(offer)
    view.start()
    await flush()
    const [peerConnection] = FakePeerConnection.instances
    peerConnection.emit("icecandidate", {candidate: {toJSON: () => ({candidate: "candidate:1 1 udp 1 192.0.2.10 50000 typ host"})}})

    FakeSocket.instances[0].emit("message", ended())
    await vi.runOnlyPendingTimersAsync()

    expect(sendWebRtcCandidates).not.toHaveBeenCalled()
  })
})
