import {afterEach, describe, expect, it, vi} from "vitest"

import {
  CAMERA_RELAY_WEBRTC_TRANSPORT,
  CAMERA_RELAY_MSE_TRANSPORT,
  CAMERA_RELAY_WEBCODECS_TRANSPORT,
  codecStringFromAnnexB,
  detectBrowserPlaybackCapabilities,
  parseRelayChunkFrame,
  selectRelayPlaybackTransport,
  CameraRelayCanvasPlayer,
  CameraRelayMsePlayer,
} from "./player"
import {encodeFrame, fakeVideoDecoder} from "./test_media"
import {CameraRelayViewer} from "./viewer"

const muxers = vi.hoisted(() => [])

vi.mock("jmuxer", () => ({
  default: class {
    constructor(options) {
      this.options = options
      muxers.push(this)
    }
    feed() {}
    destroy() {}
  },
}))

describe("camera relay player framing", () => {
  it("prefers the WebRTC relay transport when advertised and browser support is present", () => {
    const selection = selectRelayPlaybackTransport(
      {
        preferred_playback_transport: CAMERA_RELAY_WEBRTC_TRANSPORT,
        available_playback_transports: [
          CAMERA_RELAY_WEBRTC_TRANSPORT,
          CAMERA_RELAY_WEBCODECS_TRANSPORT,
        ],
      },
      {
        webrtc: true,
        rtc_peer_connection: true,
        websocket: true,
        webcodecs: true,
        video_decoder: true,
      }
    )

    expect(selection.supported).toBe(true)
    expect(selection.selectedTransport).toBe(CAMERA_RELAY_WEBRTC_TRANSPORT)
  })

  it("parses camera relay binary frames", () => {
    const frame = parseRelayChunkFrame(encodeFrame())

    expect(frame.sequence).toBe(3)
    expect(frame.pts).toBe(33_000_000)
    expect(frame.dts).toBe(33_000_000)
    expect(frame.keyframe).toBe(true)
    expect(frame.codec).toBe("h264")
    expect(frame.payloadFormat).toBe("annexb")
    expect(frame.trackId).toBe("video")
    expect(frame.payload).toBeInstanceOf(Uint8Array)
    expect(frame.payload.byteLength).toBeGreaterThan(0)
  })

  it("derives an avc1 codec string from annexb payloads", () => {
    const frame = parseRelayChunkFrame(encodeFrame())

    expect(codecStringFromAnnexB(frame.payload)).toBe("avc1.64001f")
  })

  it("selects the current websocket WebCodecs transport when browser capabilities are present", () => {
    const selection = selectRelayPlaybackTransport(
      {
        preferred_playback_transport: CAMERA_RELAY_WEBCODECS_TRANSPORT,
        available_playback_transports: [CAMERA_RELAY_WEBCODECS_TRANSPORT],
      },
      {
        websocket: true,
        webcodecs: true,
        video_decoder: true,
      }
    )

    expect(selection.supported).toBe(true)
    expect(selection.selectedTransport).toBe(CAMERA_RELAY_WEBCODECS_TRANSPORT)
  })

  it("falls back to the MSE transport when WebCodecs is unavailable", () => {
    const selection = selectRelayPlaybackTransport(
      {
        preferred_playback_transport: CAMERA_RELAY_WEBCODECS_TRANSPORT,
        available_playback_transports: [
          CAMERA_RELAY_WEBCODECS_TRANSPORT,
          CAMERA_RELAY_MSE_TRANSPORT,
        ],
      },
      {
        websocket: true,
        webcodecs: false,
        video_decoder: false,
        media_source: true,
        mse_h264: true,
      }
    )

    expect(selection.supported).toBe(true)
    expect(selection.selectedTransport).toBe(CAMERA_RELAY_MSE_TRANSPORT)
  })

  it("reports missing browser capabilities when no playback transport is usable", () => {
    const selection = selectRelayPlaybackTransport(
      {
        preferred_playback_transport: CAMERA_RELAY_WEBCODECS_TRANSPORT,
        available_playback_transports: [CAMERA_RELAY_WEBCODECS_TRANSPORT],
      },
      {
        websocket: true,
        webcodecs: false,
        video_decoder: false,
      }
    )

    expect(selection.supported).toBe(false)
    expect(selection.selectedTransport).toBeNull()
    expect(selection.missingCapabilities).toEqual(["webcodecs", "video_decoder"])
  })

  it("detects WebCodecs support from a browser-like global object", () => {
    function MediaSource() {}
    MediaSource.isTypeSupported = () => true

    expect(
      detectBrowserPlaybackCapabilities({
        RTCPeerConnection: function RTCPeerConnection() {},
        WebSocket: function WebSocket() {},
        VideoDecoder: function VideoDecoder() {},
        MediaSource,
      })
    ).toEqual({
      webrtc: true,
      rtc_peer_connection: true,
      websocket: true,
      webcodecs: true,
      video_decoder: true,
      media_source: true,
      mse_h264: true,
    })
  })
})

describe("CameraRelayCanvasPlayer", () => {
  afterEach(() => vi.unstubAllGlobals())

  function mountPlayer() {
    const VideoDecoder = fakeVideoDecoder()
    vi.stubGlobal("VideoDecoder", VideoDecoder)
    vi.stubGlobal("window", {VideoDecoder})
    vi.stubGlobal("EncodedVideoChunk", class { constructor(init) { Object.assign(this, init) } })
    const drawn = []
    const canvas = {getContext: () => ({drawImage: (frame) => drawn.push(frame.sequence)})}
    const onFirstFrame = vi.fn()
    const onFailure = vi.fn()
    const player = new CameraRelayCanvasPlayer({canvas, onFirstFrame, onFailure})
    const feed = (sequence, keyframe = false) => player.consume(encodeFrame({sequence, keyframe, pts: sequence * 33_000_000}))
    return {player, feed, drawn, onFirstFrame, onFailure, decoders: VideoDecoder.instances}
  }

  it("decodes a whole replayed GOP but paints only its first picture and the live edge", () => {
    const {feed, drawn, onFirstFrame, decoders} = mountPlayer()
    feed(1, true)
    for (let sequence = 2; sequence <= 150; sequence += 1) expect(feed(sequence).decoded).toBe(true)

    decoders[0].outputAll()

    expect(drawn[0]).toBe(1)
    expect(drawn.at(-1)).toBe(150)
    expect(drawn.length).toBeLessThan(6)
    expect(onFirstFrame).toHaveBeenCalledTimes(1)
  })

  it("resumes at the next keyframe once the decoder falls behind, never across a gap", () => {
    const {feed, decoders} = mountPlayer()
    feed(1, true)
    let sequence = 2
    while (feed(sequence).decoded) sequence += 1
    decoders[0].outputAll()

    expect(feed(sequence + 1).decoded).toBe(false)
    expect(feed(sequence + 2, true).decoded).toBe(true)
    expect(feed(sequence + 3).decoded).toBe(true)
  })

  it("starts a new decoder at the next keyframe after a decode error", () => {
    const {feed, decoders, player} = mountPlayer()
    feed(1, true)
    decoders[0].fail()

    expect(feed(2).decoded).toBe(false)
    expect(feed(3, true).decoded).toBe(true)
    expect(decoders).toHaveLength(2)
    expect(() => player.close()).not.toThrow()
  })

  it("reports a frame it cannot read, and its next picture as a new one", () => {
    const {player, feed, decoders, onFirstFrame, onFailure} = mountPlayer()
    feed(1, true)
    decoders[0].outputAll()

    expect(player.consume(new Uint8Array([1, 2, 3]).buffer).decoded).toBe(false)
    expect(onFailure).toHaveBeenCalledWith("Browser playback error: camera relay media frame is truncated")

    feed(2, true)
    decoders[0].outputAll()
    expect(onFirstFrame).toHaveBeenCalledTimes(2)
  })

  it("reports a decode error before any picture", () => {
    const {feed, decoders, onFirstFrame, onFailure} = mountPlayer()
    feed(1, true)
    decoders[0].fail()

    expect(onFailure).toHaveBeenCalledWith(expect.stringMatching(/^Video decode error: /))
    expect(onFirstFrame).not.toHaveBeenCalled()
  })

  it("reports a decode error and a picture again on the new decoder's first picture", () => {
    const {feed, decoders, onFirstFrame, onFailure} = mountPlayer()
    feed(1, true)
    decoders[0].outputAll()
    expect(onFirstFrame).toHaveBeenCalledTimes(1)

    decoders[0].fail()
    expect(onFailure).toHaveBeenCalledTimes(1)

    feed(2, true)
    decoders[1].outputAll()
    expect(onFirstFrame).toHaveBeenCalledTimes(2)
  })
})

describe("CameraRelayMsePlayer", () => {
  afterEach(() => vi.unstubAllGlobals())

  function mountPlayer() {
    const video = Object.assign(new EventTarget(), {currentTime: 0})
    const onFirstFrame = vi.fn()
    const onFailure = vi.fn()
    const player = new CameraRelayMsePlayer({video, onFirstFrame, onFailure})
    const feed = (sequence, keyframe = false) => player.consume(encodeFrame({sequence, keyframe, pts: sequence * 33_000_000}))
    return {player, video, feed, onFirstFrame, onFailure}
  }

  it("reports mux, codec and media errors, before or after a picture, and the next play as a new picture", () => {
    const {video, feed, onFirstFrame, onFailure} = mountPlayer()
    feed(1, true)
    const muxer = muxers.at(-1)
    muxer.options.onUnsupportedCodec()
    expect(onFailure).toHaveBeenLastCalledWith("Browser MSE H264 playback is unsupported")

    video.dispatchEvent(new Event("playing"))
    muxer.options.onError(new Error("invented mux failure"))
    expect(onFailure).toHaveBeenLastCalledWith("MSE mux error: invented mux failure")

    video.dispatchEvent(new Event("playing"))
    expect(onFirstFrame).toHaveBeenCalledTimes(2)
    video.dispatchEvent(new Event("error"))
    expect(onFailure).toHaveBeenLastCalledWith("MSE video element error")
    expect(onFailure).toHaveBeenCalledTimes(3)
  })

  it("counts playback moving past a failed frame as a new picture without another playing event", () => {
    const {player, video, feed, onFirstFrame, onFailure} = mountPlayer()
    const timeupdate = (currentTime) => {
      video.currentTime = currentTime
      video.dispatchEvent(new Event("timeupdate"))
    }
    feed(1, true)
    video.dispatchEvent(new Event("playing"))
    timeupdate(4)

    player.consume(new Uint8Array([1, 2, 3]).buffer)
    expect(onFailure).toHaveBeenCalledWith("Browser playback error: camera relay media frame is truncated")
    timeupdate(4)
    expect(onFirstFrame).toHaveBeenCalledTimes(1)

    timeupdate(4.5)
    timeupdate(5)
    expect(onFirstFrame).toHaveBeenCalledTimes(2)
  })

  it("leaves no held error on the viewer once MSE playback moves past the failure", () => {
    vi.stubGlobal("window", {WebSocket: class {}, MediaSource: class { static isTypeSupported() { return true } }})
    const video = Object.assign(new EventTarget(), {currentTime: 0})
    const status = []
    const viewer = new CameraRelayViewer({
      streamPath: "/invented/stream",
      playbackMetadata: {
        preferred_playback_transport: CAMERA_RELAY_MSE_TRANSPORT,
        available_playback_transports: [CAMERA_RELAY_MSE_TRANSPORT],
      },
      getVideo: () => video,
      report: (role, text) => role === "player-status" && status.push(text),
    })
    viewer.socket = {}
    const player = viewer.buildPlayer()
    player.consume(encodeFrame({sequence: 1, keyframe: true, pts: 0}))
    video.dispatchEvent(new Event("playing"))
    video.currentTime = 4
    player.consume(new Uint8Array([1, 2, 3]).buffer)
    player.consume(encodeFrame({sequence: 2, pts: 33_000_000}))
    expect(status.at(-1)).toBe("Browser playback error: camera relay media frame is truncated")

    video.currentTime = 4.5
    video.dispatchEvent(new Event("timeupdate"))
    expect(status.at(-1)).toBe("Live video playing")
  })

  it("reports its first picture when the video element plays, not when media is fed", () => {
    const {video, feed, onFirstFrame} = mountPlayer()
    feed(1, true)
    feed(2)
    video.currentTime = 1
    video.dispatchEvent(new Event("timeupdate"))
    expect(onFirstFrame).not.toHaveBeenCalled()

    video.dispatchEvent(new Event("playing"))
    video.dispatchEvent(new Event("playing"))
    expect(onFirstFrame).toHaveBeenCalledTimes(1)
  })

  it("reports no picture after it is closed", () => {
    const {player, video, feed, onFirstFrame} = mountPlayer()
    feed(1, true)
    player.close()

    video.dispatchEvent(new Event("playing"))
    expect(onFirstFrame).not.toHaveBeenCalled()
  })

  it("pauses MSE video without overwriting paused status and jumps to buffered live edge on resume", () => {
    vi.stubGlobal("window", {WebSocket: class {}, MediaSource: class { static isTypeSupported() { return true } }})
    const video = Object.assign(new EventTarget(), {
      currentTime: 2.0,
      buffered: {
        length: 1,
        end: () => 5.5,
      },
      pause: vi.fn(),
      play: vi.fn(() => Promise.resolve()),
    })
    const status = []
    const pausedChanges = []
    const viewer = new CameraRelayViewer({
      streamPath: "/invented/stream",
      playbackMetadata: {
        preferred_playback_transport: CAMERA_RELAY_MSE_TRANSPORT,
        available_playback_transports: [CAMERA_RELAY_MSE_TRANSPORT],
      },
      getVideo: () => video,
      report: (role, text) => role === "player-status" && status.push(text),
      onPausedChange: (paused) => pausedChanges.push(paused),
    })
    viewer.socket = {}
    const player = viewer.buildPlayer()
    viewer.player = player

    player.consume(encodeFrame({sequence: 1, keyframe: true, pts: 0}))
    video.dispatchEvent(new Event("playing"))

    expect(viewer.togglePause()).toBe(true)
    expect(video.pause).toHaveBeenCalledTimes(1)
    expect(status.at(-1)).toBe("Live video paused")
    expect(pausedChanges).toEqual([true])

    // Subsequent incoming frames must not clobber the paused status text.
    player.consume(encodeFrame({sequence: 2, pts: 33_000_000}))
    expect(status.at(-1)).toBe("Live video paused")

    // Resuming jumps to the buffered live edge and resumes playback.
    expect(viewer.togglePause()).toBe(false)
    expect(video.currentTime).toBe(5.5)
    expect(video.play).toHaveBeenCalledTimes(1)
    expect(status.at(-1)).toBe("Live video playing")
    expect(pausedChanges).toEqual([true, false])
  })
})
