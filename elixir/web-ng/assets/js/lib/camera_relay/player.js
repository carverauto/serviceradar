import JMuxer from "jmuxer"

const FRAME_MAGIC = "SRCM"
const FRAME_VERSION = 1
const FRAME_HEADER_SIZE = 36
const FRAME_KEYFRAME_FLAG = 0x01
const ANNEXB_START_CODE_3 = [0x00, 0x00, 0x01]
const ANNEXB_START_CODE_4 = [0x00, 0x00, 0x00, 0x01]
const H264_SPS_NAL_TYPE = 7
const DEFAULT_FRAME_DURATION_US = 33_333
// The relay opens with everything since the last keyframe, up to 150 frames, so
// the queue has to hold a full replay. Beyond that the decoder is too slow for
// the stream, and it skips to the next keyframe rather than decode across a gap.
const MAX_DECODE_QUEUE_SIZE = 180
// The replay has been worked through once no more than this is still queued.
const LIVE_DECODE_QUEUE_SIZE = 2

export const CAMERA_RELAY_WEBCODECS_TRANSPORT = "websocket_h264_annexb_webcodecs"
export const CAMERA_RELAY_MSE_TRANSPORT = "websocket_h264_annexb_jmuxer_mse"
export const CAMERA_RELAY_WEBRTC_TRANSPORT = "membrane_webrtc"

const TRANSPORT_REQUIREMENTS = {
  [CAMERA_RELAY_WEBRTC_TRANSPORT]: ["webrtc", "rtc_peer_connection"],
  [CAMERA_RELAY_WEBCODECS_TRANSPORT]: ["websocket", "webcodecs", "video_decoder"],
  [CAMERA_RELAY_MSE_TRANSPORT]: ["websocket", "media_source", "mse_h264"],
}

function decodeUtf8(bytes) {
  return new TextDecoder().decode(bytes)
}

function hexByte(value) {
  return value.toString(16).padStart(2, "0")
}

function startCodeLength(bytes, offset) {
  if (
    offset + 3 < bytes.length &&
    bytes[offset] === ANNEXB_START_CODE_4[0] &&
    bytes[offset + 1] === ANNEXB_START_CODE_4[1] &&
    bytes[offset + 2] === ANNEXB_START_CODE_4[2] &&
    bytes[offset + 3] === ANNEXB_START_CODE_4[3]
  ) {
    return 4
  }

  if (
    offset + 2 < bytes.length &&
    bytes[offset] === ANNEXB_START_CODE_3[0] &&
    bytes[offset + 1] === ANNEXB_START_CODE_3[1] &&
    bytes[offset + 2] === ANNEXB_START_CODE_3[2]
  ) {
    return 3
  }

  return 0
}

export function parseRelayChunkFrame(data) {
  const bytes = data instanceof Uint8Array ? data : new Uint8Array(data)

  if (bytes.byteLength < FRAME_HEADER_SIZE) {
    throw new Error("camera relay media frame is truncated")
  }

  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const magic = decodeUtf8(bytes.subarray(0, 4))
  const version = view.getUint8(4)

  if (magic !== FRAME_MAGIC) {
    throw new Error("camera relay media frame magic mismatch")
  }

  if (version !== FRAME_VERSION) {
    throw new Error(`camera relay media frame version ${version} is unsupported`)
  }

  const flags = view.getUint8(5)
  const sequence = Number(view.getBigUint64(6, false))
  const pts = Number(view.getBigInt64(14, false))
  const dts = Number(view.getBigInt64(22, false))
  const codecLength = view.getUint16(30, false)
  const payloadFormatLength = view.getUint16(32, false)
  const trackIdLength = view.getUint16(34, false)

  let offset = FRAME_HEADER_SIZE
  const metadataLength = codecLength + payloadFormatLength + trackIdLength

  if (offset + metadataLength > bytes.byteLength) {
    throw new Error("camera relay media frame metadata is truncated")
  }

  const codec = decodeUtf8(bytes.subarray(offset, offset + codecLength))
  offset += codecLength

  const payloadFormat = decodeUtf8(bytes.subarray(offset, offset + payloadFormatLength))
  offset += payloadFormatLength

  const trackId = decodeUtf8(bytes.subarray(offset, offset + trackIdLength))
  offset += trackIdLength

  return {
    sequence,
    pts,
    dts,
    keyframe: (flags & FRAME_KEYFRAME_FLAG) !== 0,
    codec,
    payloadFormat,
    trackId,
    payload: bytes.subarray(offset),
  }
}

export function findAnnexBNalUnits(payload) {
  const bytes = payload instanceof Uint8Array ? payload : new Uint8Array(payload)
  const units = []
  let offset = 0

  while (offset < bytes.length) {
    const codeLength = startCodeLength(bytes, offset)

    if (codeLength === 0) {
      offset += 1
      continue
    }

    const nalStart = offset + codeLength
    let nalEnd = nalStart

    while (nalEnd < bytes.length && startCodeLength(bytes, nalEnd) === 0) {
      nalEnd += 1
    }

    if (nalEnd > nalStart) {
      units.push(bytes.subarray(nalStart, nalEnd))
    }

    offset = nalEnd
  }

  return units
}

export function codecStringFromAnnexB(payload) {
  const units = findAnnexBNalUnits(payload)

  for (const unit of units) {
    if (unit.length < 4) {
      continue
    }

    const nalType = unit[0] & 0x1f

    if (nalType === H264_SPS_NAL_TYPE) {
      return `avc1.${hexByte(unit[1])}${hexByte(unit[2])}${hexByte(unit[3])}`
    }
  }

  return null
}

function frameTimestampUs(frame, lastTimestampUs) {
  if (Number.isFinite(frame.pts) && frame.pts > 0) {
    return Math.floor(frame.pts / 1000)
  }

  if (Number.isFinite(frame.dts) && frame.dts > 0) {
    return Math.floor(frame.dts / 1000)
  }

  if (Number.isFinite(lastTimestampUs) && lastTimestampUs >= 0) {
    return lastTimestampUs + DEFAULT_FRAME_DURATION_US
  }

  return 0
}

function normalizeTransportList(value) {
  if (!Array.isArray(value)) {
    return []
  }

  return value
    .map((transport) => (typeof transport === "string" ? transport.trim() : ""))
    .filter((transport) => transport.length > 0)
}

export function detectBrowserPlaybackCapabilities(browser = globalThis) {
  const target = browser || {}
  const websocketAvailable =
    typeof target.WebSocket === "function" ||
    (typeof globalThis !== "undefined" && typeof globalThis.WebSocket === "function")

  const videoDecoderAvailable =
    typeof target.VideoDecoder === "function" ||
    (typeof globalThis !== "undefined" && typeof globalThis.VideoDecoder === "function")

  const mediaSource =
    target.MediaSource ||
    (typeof globalThis !== "undefined" ? globalThis.MediaSource : undefined)
  const rtcPeerConnection =
    target.RTCPeerConnection ||
    (typeof globalThis !== "undefined" ? globalThis.RTCPeerConnection : undefined)

  const mediaSourceAvailable = typeof mediaSource === "function"
  const rtcPeerConnectionAvailable = typeof rtcPeerConnection === "function"
  const mseH264Available =
    mediaSourceAvailable &&
    typeof mediaSource.isTypeSupported === "function" &&
    mediaSource.isTypeSupported('video/mp4; codecs="avc1.42E01E"')

  return {
    webrtc: rtcPeerConnectionAvailable,
    rtc_peer_connection: rtcPeerConnectionAvailable,
    websocket: websocketAvailable,
    webcodecs: videoDecoderAvailable,
    video_decoder: videoDecoderAvailable,
    media_source: mediaSourceAvailable,
    mse_h264: mseH264Available,
  }
}

export function playbackRequirementsForTransport(transport) {
  return TRANSPORT_REQUIREMENTS[transport] || []
}

export function playbackTransportLabel(transport) {
  switch (transport) {
    case CAMERA_RELAY_WEBRTC_TRANSPORT:
      return "WebRTC relay"
    case CAMERA_RELAY_WEBCODECS_TRANSPORT:
      return "WebCodecs websocket"
    case CAMERA_RELAY_MSE_TRANSPORT:
      return "MSE websocket fallback"
    default:
      return transport || "unknown transport"
  }
}

export function selectRelayPlaybackTransport(metadata = {}, capabilities = detectBrowserPlaybackCapabilities()) {
  const preferredTransport =
    typeof metadata.preferredPlaybackTransport === "string"
      ? metadata.preferredPlaybackTransport
      : typeof metadata.preferred_playback_transport === "string"
        ? metadata.preferred_playback_transport
        : CAMERA_RELAY_WEBCODECS_TRANSPORT

  const camelCaseAvailable = normalizeTransportList(metadata.availablePlaybackTransports)
  const snakeCaseAvailable = normalizeTransportList(metadata.available_playback_transports)

  const availablePlaybackTransports = camelCaseAvailable.length > 0 ? camelCaseAvailable : snakeCaseAvailable

  const availableTransports =
    availablePlaybackTransports.length > 0 ? availablePlaybackTransports : [preferredTransport]

  const orderedTransports = [preferredTransport, ...availableTransports.filter((transport) => transport !== preferredTransport)]

  for (const transport of orderedTransports) {
    const missingCapabilities = playbackRequirementsForTransport(transport).filter(
      (requirement) => capabilities[requirement] !== true
    )

    if (missingCapabilities.length === 0) {
      return {
        supported: true,
        selectedTransport: transport,
        preferredTransport,
        availableTransports,
        missingCapabilities: [],
      }
    }
  }

  return {
    supported: false,
    selectedTransport: null,
    preferredTransport,
    availableTransports,
    missingCapabilities: playbackRequirementsForTransport(preferredTransport).filter(
      (requirement) => capabilities[requirement] !== true
    ),
  }
}

// onFailure(message) reports a playback error, including a frame that could not
// be consumed; onFirstFrame runs on the first picture, and again on the first
// picture after each failure.
class CameraRelayPlayer {
  constructor({setStatus, onFirstFrame, onFailure}) {
    this.setStatus = typeof setStatus === "function" ? setStatus : () => {}
    this.onFirstFrame = typeof onFirstFrame === "function" ? onFirstFrame : () => {}
    this.onFailure = typeof onFailure === "function" ? onFailure : () => {}
    this.pictured = false
  }

  consume(data) {
    try {
      return this.feed(data)
    } catch (error) {
      this.fail(`Browser playback error: ${error.message}`)
      return {decoded: false, reason: "playback_error"}
    }
  }

  fail(message) {
    this.pictured = false
    this.onFailure(message)
  }

  showPicture() {
    if (this.pictured) return
    this.pictured = true
    this.onFirstFrame()
  }
}

export class CameraRelayCanvasPlayer extends CameraRelayPlayer {
  constructor({canvas, ...callbacks}) {
    super(callbacks)
    this.canvas = canvas
    this.skippingToKeyframe = false
    this.catchingUp = true
    this.decoder = null
    this.context = null
    this.codec = null
    this.lastTimestampUs = null
    this.decodedFrameCount = 0
    this.droppedFrameCount = 0
    this.paused = false
  }

  setPaused(paused) {
    this.paused = Boolean(paused)
  }

  close() {
    if (this.decoder) {
      this.decoder.close()
      this.decoder = null
    }
  }

  feed(data) {
    if (!window.VideoDecoder) {
      this.setStatus("Browser video decoder unavailable")
      return {decoded: false, reason: "video_decoder_unavailable"}
    }

    const frame = parseRelayChunkFrame(data)

    if (frame.trackId && frame.trackId !== "video") {
      return {decoded: false, reason: "non_video_track"}
    }

    if (frame.codec && frame.codec !== "h264") {
      this.fail(`Unsupported camera codec ${frame.codec}`)
      return {decoded: false, reason: "unsupported_codec"}
    }

    if (frame.payloadFormat && frame.payloadFormat !== "annexb") {
      this.fail(`Unsupported camera payload format ${frame.payloadFormat}`)
      return {decoded: false, reason: "unsupported_payload_format"}
    }

    if (!this.ensureDecoder(frame)) {
      return {decoded: false, reason: "decoder_not_ready"}
    }

    if (frame.keyframe) {
      this.skippingToKeyframe = false
    } else if (this.decoder.decodeQueueSize > MAX_DECODE_QUEUE_SIZE) {
      this.skippingToKeyframe = true
    }

    if (this.skippingToKeyframe) {
      this.droppedFrameCount += 1
      this.setStatus(`Dropping delayed video frames (${this.droppedFrameCount})`)
      return {decoded: false, reason: "decoder_backpressure"}
    }

    const timestamp = frameTimestampUs(frame, this.lastTimestampUs)
    const duration =
      Number.isFinite(this.lastTimestampUs) && timestamp > this.lastTimestampUs
        ? timestamp - this.lastTimestampUs
        : DEFAULT_FRAME_DURATION_US

    this.lastTimestampUs = timestamp

    this.decoder.decode(
      new EncodedVideoChunk({
        type: frame.keyframe ? "key" : "delta",
        timestamp,
        duration,
        data: frame.payload,
      })
    )

    return {decoded: true, frame}
  }

  ensureDecoder(frame) {
    const codec = frame.keyframe ? codecStringFromAnnexB(frame.payload) : null

    if (!this.decoder) {
      if (!codec) {
        this.setStatus("Waiting for H264 keyframe and SPS")
        return false
      }

      this.context = this.canvas?.getContext("2d", {alpha: false, desynchronized: true})
      this.codec = codec
      const decoder = new VideoDecoder({
        output: (videoFrame) => this.render(videoFrame),
        // An error closes the decoder for good; the next keyframe starts a new one.
        error: (error) => {
          if (this.decoder === decoder) this.decoder = null
          this.fail(`Video decode error: ${error.message}`)
        },
      })
      this.decoder = decoder
      this.decoder.configure({
        codec,
        optimizeForLatency: true,
      })
      this.setStatus(`Decoding ${codec} video`)
      return true
    }

    if (codec && codec !== this.codec) {
      this.close()
      this.codec = null
      this.lastTimestampUs = null
      return this.ensureDecoder(frame)
    }

    return true
  }

  render(videoFrame) {
    try {
      if (!this.context || !this.canvas) {
        this.setStatus("Video surface unavailable")
        return
      }

      // Replayed frames are decoded for the ones after them, not to be watched.
      if (this.catchingUp && this.decodedFrameCount > 0) {
        if (this.decoder?.decodeQueueSize > LIVE_DECODE_QUEUE_SIZE) return
        this.catchingUp = false
      }

      this.decodedFrameCount += 1
      if (this.paused) {
        this.showPicture()
        return
      }

      if (this.canvas.width !== videoFrame.codedWidth || this.canvas.height !== videoFrame.codedHeight) {
        this.canvas.width = videoFrame.codedWidth
        this.canvas.height = videoFrame.codedHeight
      }

      this.context.drawImage(videoFrame, 0, 0, this.canvas.width, this.canvas.height)
      this.setStatus(`Rendering live video (${this.decodedFrameCount} frames)`)
      this.showPicture()
    } finally {
      videoFrame.close()
    }
  }
}

// Its picture is the video element playing, or after a failure its playback
// position moving past where it failed, as playback may continue without
// another playing event.
export class CameraRelayMsePlayer extends CameraRelayPlayer {
  constructor({video, ...callbacks}) {
    super(callbacks)
    this.video = video
    this.failedAt = Infinity
    this.muxer = null
    this.lastTimestampUs = null
    this.fedFrameCount = 0
    this.playingHandler = null
    this.errorHandler = null
    this.paused = false
  }

  setPaused(paused) {
    this.paused = Boolean(paused)
  }

  close() {
    this.stopWatchingPlayback()

    if (this.muxer && typeof this.muxer.destroy === "function") {
      this.muxer.destroy()
    }

    this.muxer = null
  }

  watchPlayback() {
    this.playingHandler = (event) => {
      if (this.pictured || (event.type === "timeupdate" && !(this.video.currentTime > this.failedAt))) return
      this.showPicture()
    }
    this.errorHandler = () => this.fail("MSE video element error")
    this.video.addEventListener("playing", this.playingHandler)
    this.video.addEventListener("timeupdate", this.playingHandler)
    this.video.addEventListener("error", this.errorHandler)
  }

  stopWatchingPlayback() {
    if (this.playingHandler) {
      this.video.removeEventListener("playing", this.playingHandler)
      this.video.removeEventListener("timeupdate", this.playingHandler)
    }
    if (this.errorHandler) this.video.removeEventListener("error", this.errorHandler)
    this.playingHandler = null
    this.errorHandler = null
  }

  fail(message) {
    this.failedAt = this.video?.currentTime ?? 0
    super.fail(message)
  }

  feed(data) {
    const frame = parseRelayChunkFrame(data)

    if (frame.trackId && frame.trackId !== "video") {
      return {decoded: false, reason: "non_video_track"}
    }

    if (frame.codec && frame.codec !== "h264") {
      this.fail(`Unsupported camera codec ${frame.codec}`)
      return {decoded: false, reason: "unsupported_codec"}
    }

    if (frame.payloadFormat && frame.payloadFormat !== "annexb") {
      this.fail(`Unsupported camera payload format ${frame.payloadFormat}`)
      return {decoded: false, reason: "unsupported_payload_format"}
    }

    if (!this.ensureMuxer(frame)) {
      return {decoded: false, reason: "muxer_not_ready"}
    }

    const timestampUs = frameTimestampUs(frame, this.lastTimestampUs)
    const durationUs =
      Number.isFinite(this.lastTimestampUs) && timestampUs > this.lastTimestampUs
        ? timestampUs - this.lastTimestampUs
        : DEFAULT_FRAME_DURATION_US

    this.lastTimestampUs = timestampUs
    this.fedFrameCount += 1

    const compositionTimeOffsetMs =
      Number.isFinite(frame.pts) && Number.isFinite(frame.dts) ? Math.max(Math.round((frame.pts - frame.dts) / 1_000_000), 0) : 0

    this.muxer.feed({
      video: frame.payload,
      duration: Math.max(Math.round(durationUs / 1000), 1),
      compositionTimeOffset: compositionTimeOffsetMs,
    })

    if (!this.paused) this.setStatus(`Streaming live video via MSE (${this.fedFrameCount} frames)`)
    return {decoded: true, frame}
  }

  ensureMuxer(frame) {
    if (this.muxer) {
      return true
    }

    if (!frame.keyframe || !codecStringFromAnnexB(frame.payload)) {
      this.setStatus("Waiting for H264 keyframe and SPS for MSE fallback")
      return false
    }

    if (!this.video) {
      this.setStatus("Video surface unavailable")
      return false
    }

    this.video.autoplay = true
    this.video.muted = true
    this.video.playsInline = true
    this.watchPlayback()

    this.muxer = new JMuxer({
      node: this.video,
      mode: "video",
      videoCodec: "H264",
      flushingTime: 0,
      clearBuffer: true,
      fps: 30,
      onError: (error) => this.fail(`MSE mux error: ${error?.message || error}`),
      onUnsupportedCodec: () => this.fail("Browser MSE H264 playback is unsupported"),
    })

    this.setStatus("Muxing H264 relay stream for MSE playback")
    return true
  }
}
