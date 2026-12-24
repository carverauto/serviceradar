import {afterEach, beforeEach, describe, expect, test, vi} from "vitest"

import {encodeFrame, fakeVideoDecoder} from "./test_media"
import {CameraRelayViewer} from "./viewer"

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

function endedRelay(fields) {
  return {
    data: JSON.stringify({
      type: "camera_relay_snapshot",
      status: "closed",
      playback_state: "closed",
      termination_kind: "manual_stop",
      ...fields,
    }),
  }
}

describe("a viewer whose relay ended", () => {
  let decoders
  let viewer

  beforeEach(() => {
    const VideoDecoder = fakeVideoDecoder()
    decoders = VideoDecoder.instances
    FakeSocket.instances = []
    vi.stubGlobal("WebSocket", FakeSocket)
    vi.stubGlobal("VideoDecoder", VideoDecoder)
    vi.stubGlobal("EncodedVideoChunk", class { constructor(init) { Object.assign(this, init) } })
    vi.stubGlobal(
      "window",
      Object.assign(new EventTarget(), {location: new URL("https://example.com/cameras"), VideoDecoder, WebSocket: FakeSocket})
    )
  })

  afterEach(() => {
    viewer?.close()
    vi.useRealTimers()
    vi.unstubAllGlobals()
  })

  function startPlaying(options = {recoversRelay: true}) {
    const seen = {playing: [], states: [], status: {}}
    const canvas = {getContext: () => ({drawImage() {}})}
    viewer = new CameraRelayViewer({
      streamPath: "/v1/camera-relay-sessions/relay-1/stream",
      playbackMetadata: {
        preferred_playback_transport: "websocket_h264_annexb_webcodecs",
        available_playback_transports: ["websocket_h264_annexb_webcodecs"],
      },
      getCanvas: () => canvas,
      getVideo: () => null,
      report: (role, value) => (seen.status[role] = value),
      onPlayingChange: (playing, failed = false) => seen.playing.push({playing, failed}),
      onStateChange: (state, detail) => seen.states.push({state, ...detail}),
      ...options,
    })
    viewer.start()

    const [socket] = FakeSocket.instances
    socket.emit("message", {data: encodeFrame({sequence: 1, keyframe: true, pts: 0})})
    decoders[0].outputAll()
    expect(seen.playing).toEqual([{playing: true, failed: false}])
    return {socket, seen}
  }

  test("holds its last picture under a reconnecting status when another relay can be asked for", () => {
    const {socket, seen} = startPlaying()

    socket.emit("message", endedRelay({close_reason: "relay lease expired", retryable: true}))
    socket.emit("close", {code: 1000})

    expect(seen.playing).toEqual([{playing: true, failed: false}])
    expect(seen.status["player-status"]).toBe("Live video interrupted. Reconnecting...")
    expect(seen.states.at(-1)).toMatchObject({state: "failed", retryable: true, message: "relay lease expired"})
  })

  test("ends a pause, and takes no new one while another relay is asked for", () => {
    const paused = []
    const {socket} = startPlaying({recoversRelay: true, onPausedChange: (value) => paused.push(value)})
    viewer.togglePause()

    socket.emit("message", endedRelay({close_reason: "relay lease expired", retryable: true}))
    viewer.togglePause()

    expect(paused).toEqual([true, false])
    expect(viewer.isPaused()).toBe(false)
  })

  test("gives the failure as the reason when the relay failed without a summary", () => {
    const {socket, seen} = startPlaying()

    const failed = {status: "failed", termination_kind: "failure", failure_reason: "relay dispatch failed"}
    socket.emit("message", endedRelay({...failed, retryable: true}))

    expect(seen.states.at(-1)).toMatchObject({state: "failed", retryable: true, message: "relay dispatch failed"})
  })

  test("says the video stopped on a page that does not ask for another relay", () => {
    const {socket, seen} = startPlaying({})

    socket.emit("message", endedRelay({close_reason: "relay lease expired", retryable: true}))
    socket.emit("close", {code: 1000})

    expect(seen.playing.at(-1)).toEqual({playing: false, failed: true})
    expect(seen.status["player-status"]).toBe("Live video stopped")
    expect(seen.states.some((state) => state.retryable)).toBe(false)
  })

  test("drops its picture when the relay ended for good", () => {
    const {socket, seen} = startPlaying()

    socket.emit("message", endedRelay({close_reason: "viewer disconnected", retryable: false}))
    socket.emit("close", {code: 1000})

    expect(seen.playing.at(-1)).toEqual({playing: false, failed: true})
    expect(seen.status["player-status"]).toBe("Live video stopped")
  })

  test("stops asking for a WebRTC session once the camera refused its credentials", async () => {
    vi.useFakeTimers()
    window.RTCPeerConnection = class {}
    const fetchMock = vi.fn(async () => ({
      ok: false,
      status: 404,
      json: async () => ({error: "relay_session_not_found", message: "relay session was not found"}),
    }))
    vi.stubGlobal("fetch", fetchMock)
    vi.stubGlobal("document", {querySelector: () => null})
    const states = []
    viewer = new CameraRelayViewer({
      streamPath: "/v1/camera-relay-sessions/relay-1/stream",
      webrtcSignalingPath: "/api/camera-relay-sessions/relay-1/webrtc/session",
      playbackMetadata: {
        preferred_playback_transport: "membrane_webrtc",
        available_playback_transports: ["membrane_webrtc", "websocket_h264_annexb_webcodecs"],
        webrtc_playback_transport: "membrane_webrtc",
      },
      getCanvas: () => null,
      getVideo: () => null,
      report: () => {},
      onStateChange: (state, detail) => states.push({state, ...detail}),
    })
    viewer.start()
    await vi.advanceTimersByTimeAsync(0)
    expect(fetchMock).toHaveBeenCalledTimes(1)

    FakeSocket.instances[0].emit(
      "message",
      endedRelay({
        status: "failed",
        playback_state: "failed",
        termination_kind: "failure",
        failure_reason: "authentication_failed: 401",
        failure_summary: "The camera refused the stream: authentication failed (401).",
        retryable: false,
      })
    )
    await vi.runOnlyPendingTimersAsync()
    await vi.advanceTimersByTimeAsync(60_000)

    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(FakeSocket.instances).toHaveLength(1)
    expect(states.at(-1)).toMatchObject({state: "failed", message: "The camera refused the stream: authentication failed (401)."})
  })
})
