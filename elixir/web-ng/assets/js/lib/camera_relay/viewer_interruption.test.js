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
    vi.unstubAllGlobals()
  })

  function startPlaying() {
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

  test("drops its picture when the relay ended for good", () => {
    const {socket, seen} = startPlaying()

    socket.emit("message", endedRelay({close_reason: "viewer disconnected", retryable: false}))
    socket.emit("close", {code: 1000})

    expect(seen.playing.at(-1)).toEqual({playing: false, failed: true})
    expect(seen.status["player-status"]).toBe("Live video stopped")
  })
})
