// Transport logic for one camera relay viewer: WebRTC signaling with retry while
// the relay activates, websocket WebCodecs/MSE playback, fallback from WebRTC to
// websocket, stream reconnects and keepalives.
//
// WebRTC needs several round trips before its first picture. The status websocket
// carries the relay's media from its last keyframe the moment it opens, so that
// plays first; once WebRTC plays, the server is told to stop sending it and its
// decoder is closed. If WebRTC fails, that picture simply stays.
// It owns no DOM: callers supply the
// playback surfaces and receive status text through `report`. The LiveView hook
// (CameraRelayStatusStream) and the dashboard host camera API both drive it.

import {
  CAMERA_RELAY_WEBRTC_TRANSPORT,
  CAMERA_RELAY_MSE_TRANSPORT,
  CAMERA_RELAY_WEBCODECS_TRANSPORT,
  CameraRelayCanvasPlayer,
  CameraRelayMsePlayer,
  detectBrowserPlaybackCapabilities,
  playbackTransportLabel,
  selectRelayPlaybackTransport,
} from "./player"

const WEBRTC_MEDIA_DEADLINE_MS = 8000
// core-elx pushes trickled ICE candidates over the status WebSocket. Keep a
// gentle backup HTTP poll while the socket is open in case a candidate arrived
// before viewer_session_id was assigned, and fall back to fast adaptive polling
// when the socket is unavailable.
const WEBRTC_REMOTE_CANDIDATE_WS_FALLBACK_POLL_MS = 500
const WEBRTC_REMOTE_CANDIDATE_POLL_FAST_MS = 50
const WEBRTC_REMOTE_CANDIDATE_POLL_MEDIUM_MS = 100
const WEBRTC_REMOTE_CANDIDATE_POLL_SLOW_MS = 250
const WEBRTC_REMOTE_CANDIDATE_FAST_POLLS = 10
const WEBRTC_REMOTE_CANDIDATE_MEDIUM_POLLS = 20
const WEBRTC_CREATE_RETRY_DELAY_MS = 150
const WEBRTC_CREATE_MAX_RETRY_DELAY_MS = 500
const WEBRTC_CREATE_RETRY_STEP_MS = 50
const WEBRTC_CREATE_MAX_ATTEMPTS = 60
const WEBRTC_LOCAL_CANDIDATE_BATCH_MS = 25
const STREAM_RECONNECT_DELAY_MS = 1000
const STREAM_RECONNECT_MAX_ATTEMPTS = 60
const WEBSOCKET_KEEPALIVE_INTERVAL_MS = 20_000

// While WebRTC media lives, a dropped status socket is reopened after this long.
const STATUS_RECONNECT_DELAY_MS = 2_000

export const CAMERA_VIEWER_STATES = Object.freeze({
  CONNECTING: "connecting",
  ACTIVATING: "activating",
  PLAYING: "playing",
  FAILED: "failed",
  CLOSED: "closed",
})

function websocketUrl(path) {
  const url = new URL(path, window.location.href)
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:"
  return url.toString()
}

function parseTransportList(value) {
  if (typeof value !== "string") {
    return []
  }

  return value
    .split(",")
    .map((transport) => transport.trim())
    .filter((transport) => transport.length > 0)
}

// Playback metadata from the data-* attributes the camera relay component renders.
export function playbackMetadataFromDataset(dataset) {
  const availablePlaybackTransports = parseTransportList(dataset.availablePlaybackTransports)
  const webrtcTransport = dataset.webrtcPlaybackTransport

  if (webrtcTransport && !availablePlaybackTransports.includes(webrtcTransport)) {
    availablePlaybackTransports.unshift(webrtcTransport)
  }

  return {
    preferred_playback_transport: webrtcTransport || dataset.preferredPlaybackTransport,
    available_playback_transports: availablePlaybackTransports,
    playback_codec_hint: dataset.playbackCodecHint,
    playback_container_hint: dataset.playbackContainerHint,
  }
}

// Playback metadata from a relay session payload (REST response or relay snapshot).
export function playbackMetadataFromSnapshot(payload, previous) {
  const snapshotTransports = payload.available_playback_transports || previous?.available_playback_transports || []
  const webrtcTransport = payload.webrtc_playback_transport || previous?.webrtc_playback_transport || null
  const availablePlaybackTransports = Array.isArray(snapshotTransports) ? [...snapshotTransports] : []

  if (webrtcTransport && !availablePlaybackTransports.includes(webrtcTransport)) {
    availablePlaybackTransports.unshift(webrtcTransport)
  }

  return {
    preferred_playback_transport:
      payload.webrtc_playback_transport ||
      payload.preferred_playback_transport ||
      previous?.preferred_playback_transport ||
      null,
    available_playback_transports: availablePlaybackTransports,
    webrtc_playback_transport: webrtcTransport,
    playback_codec_hint: payload.playback_codec_hint || previous?.playback_codec_hint || "h264",
    playback_container_hint:
      payload.playback_container_hint || previous?.playback_container_hint || "annexb",
  }
}

function compatibilityStatus(selection, playbackMetadata) {
  if (!selection?.supported) {
    const missing = selection?.missingCapabilities?.join(", ") || "browser media support"
    return `Unsupported browser transport for ${playbackMetadata?.playback_codec_hint || "camera"} playback (${missing})`
  }

  return `Browser playback transport: ${playbackTransportLabel(selection.selectedTransport)}`
}

export function jsonHeaders() {
  const csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content")

  return {
    Accept: "application/json",
    "Content-Type": "application/json",
    ...(csrfToken ? {"x-csrf-token": csrfToken} : {}),
  }
}

// The relay's offer declares its track without a media stream (`a=msid:- <track>`),
// so the browser reports `streams` empty; wrap the track itself in that case.
function webRtcTrackStream(event) {
  if (event.streams?.[0]) return event.streams[0]
  if (event.track && window.MediaStream) return new window.MediaStream([event.track])
  return null
}

function terminationLabel(kind) {
  switch (kind) {
    case "failure":
      return "Failure"
    case "viewer_idle":
      return "Viewer idle stop"
    case "transport_drain":
      return "Transport drain"
    case "manual_stop":
      return "Manual stop"
    case "source_complete":
      return "Source complete"
    case "closed":
      return "Closed"
    default:
      return ""
  }
}

const noop = () => {}

function isSocketOpen(socket) {
  if (!socket) return false
  return socket.readyState === (socket.constructor?.OPEN ?? globalThis.WebSocket?.OPEN ?? 1)
}

function extractRelaySessionId(signalingPath) {
  if (typeof signalingPath !== "string") return null
  const match = signalingPath.match(/\/camera-relay-sessions\/([^/]+)\/webrtc\/session/)
  return match ? match[1] : null
}

export class CameraRelayViewer {
  // options:
  //   relaySessionId, streamPath, webrtcSignalingPath, iceServers, playbackMetadata
  //   sendWebRtcAnswer({relaySessionId, viewerSessionId, sdp})
  //   sendWebRtcCandidates({relaySessionId, viewerSessionId, candidates})
  //   getCanvas(), getVideo()   playback surfaces, looked up when needed
  //   report(role, text)        status text for a named role
  //   reportState(role, value)  machine-readable state for a named role
  //   setSurfaceVisibility(transport)
  //   onStateChange(state, detail) one of CAMERA_VIEWER_STATES
  //   onPlayingChange(playing, failed) whether a playback surface shows live
  //                                 media; failed when playback failed or ended
  //   recoversRelay                 the page asks for another relay once one
  //                                 ended for a passing reason
  constructor(options = {}) {
    this.relaySessionId = options.relaySessionId || extractRelaySessionId(options.webrtcSignalingPath)
    this.streamPath = options.streamPath
    this.webrtcSignalingPath = options.webrtcSignalingPath
    this.webrtcIceServers = options.iceServers || []
    this.sendWebRtcAnswer = typeof options.sendWebRtcAnswer === "function" ? options.sendWebRtcAnswer : null
    this.sendWebRtcCandidates =
      typeof options.sendWebRtcCandidates === "function" ? options.sendWebRtcCandidates : null
    this.getCanvas = options.getCanvas || (() => null)
    this.getVideo = options.getVideo || (() => null)
    this.report = options.report || noop
    this.reportState = options.reportState || noop
    this.setSurfaceVisibility = options.setSurfaceVisibility || noop
    this.onStateChange = options.onStateChange || noop
    this.onPlayingChange = options.onPlayingChange || noop
    this.onPausedChange = options.onPausedChange || noop
    this.recoversRelay = Boolean(options.recoversRelay)
    this.paused = false

    this.socket = null
    this.statusSocket = null
    this.socketKeepaliveTimer = null
    this.statusSocketKeepaliveTimer = null
    this.statusReconnectTimer = null
    this.peerConnection = null
    this.webrtcViewerSessionId = null
    this.webrtcMediaTimer = null
    this.webrtcCandidatePollTimer = null
    this.webrtcActivationWake = null
    this.webrtcRemoteCandidates = new Set()
    this.webrtcPendingRemoteCandidates = []
    this.webrtcOutboundCandidates = []
    this.webrtcOutboundCandidateTimer = null
    this.preloadedWebRtcSession = options.preloadedWebRtcSession || null
    this.awaitPreloadedWebRtcOffer = Boolean(options.awaitPreloadedWebRtcOffer)
    this.webrtcRemoteDescriptionApplied = false
    this.webrtcIceGatheringComplete = false
    this.webrtcVideo = null
    this.webrtcPlayingHandler = null
    this.chunkCount = 0
    this.byteCount = 0
    this.destroyedFlag = false
    // A reload or tab close skips the hook's destroyed(), so the viewer would
    // never release its WebRTC session; core would only notice when ICE times
    // out. Closing on pagehide sends the release (a keepalive request).
    this.pageHideHandler = () => this.close()
    this.receivedRelaySnapshot = false
    this.receivedMediaChunk = false
    this.streamReconnectAttempts = 0
    this.streamReconnectTimer = null
    this.playbackMetadata = options.playbackMetadata || {}
    this.transportSelection = selectRelayPlaybackTransport(
      this.playbackMetadata,
      detectBrowserPlaybackCapabilities(window)
    )
    this.player = null
    this.earlyPlayer = null
    this.earlyMediaDone = false
    this.startedAt = null
    this.picturedTransports = new Set()
    this.pictureSource = null
    this.holdPlayerStatus = false
    this.interrupted = false
    this.relayEnded = false
    this.state = null
  }

  setState(state, detail = {}) {
    if (this.state === state || this.state === CAMERA_VIEWER_STATES.CLOSED) {
      return
    }

    this.state = state
    if (state === CAMERA_VIEWER_STATES.FAILED && this.pictureSource) this.reportPlayerStatus("Live video stopped")
    if (state === CAMERA_VIEWER_STATES.FAILED || state === CAMERA_VIEWER_STATES.CLOSED) this.losePicture()
    this.onStateChange(state, detail)
  }

  losePicture() {
    this.clearPause()
    if (!this.pictureSource || (this.interrupted && !this.destroyedFlag)) return
    this.pictureSource = null
    this.onPlayingChange(false)
  }

  clearPause() {
    if (!this.paused) return
    this.paused = false
    this.player?.setPaused?.(false)
    this.earlyPlayer?.setPaused?.(false)
    if (!this.destroyedFlag) this.onPausedChange(false)
  }

  isPaused() {
    return this.paused
  }

  togglePause() {
    return this.setPaused(!this.paused)
  }

  setPaused(nextPaused) {
    const paused = Boolean(nextPaused)
    if (paused && (this.destroyedFlag || this.interrupted || !this.pictureSource)) {
      return false
    }
    if (this.paused === paused) {
      return this.paused
    }

    this.paused = paused
    this.player?.setPaused?.(paused)
    this.earlyPlayer?.setPaused?.(paused)

    const webrtcShowing = Boolean(this.pictureSource) && this.pictureSource === this.peerConnection && Boolean(this.webrtcVideo)
    const video = webrtcShowing ? this.webrtcVideo : this.player instanceof CameraRelayMsePlayer ? this.getVideo() : null
    if (video) {
      if (paused) {
        video.pause?.()
      } else {
        // For buffered MSE playback, jump back to the live edge on resume.
        if (this.player instanceof CameraRelayMsePlayer && video.buffered?.length > 0) {
          const liveEdge = video.buffered.end(video.buffered.length - 1)
          if (Number.isFinite(liveEdge) && liveEdge > video.currentTime) {
            try {
              video.currentTime = liveEdge
            } catch (_error) {
              // Ignore seek errors while MediaSource updates.
            }
          }
        }
        video.play?.()?.catch?.(() => {})
      }
    }

    this.reportPlayerStatus(
      paused
        ? "Live video paused"
        : webrtcShowing
          ? "WebRTC live media playing"
          : "Live video playing"
    )
    this.onPausedChange(this.paused)
    return this.paused
  }

  // A playback error on a source fails the player, picture or not, and its
  // message stays until the next picture. Early media that has shown nothing
  // is not a failure while WebRTC may still play, nor is a source whose
  // picture another source already replaced.
  failSource(source, message) {
    if (this.destroyedFlag || !this.isLiveSource(source)) return
    if (this.pictureSource ? this.pictureSource !== source : source === this.statusSocket && !this.player) {
      this.reportPlayerStatus(message)
      return
    }
    this.report("player-status", message)
    if (this.holdPlayerStatus) return
    this.holdPlayerStatus = true
    this.pictureSource = null
    this.clearPause()
    this.onPlayingChange(false, true)
  }

  reportPlayerStatus(value) {
    if (!this.holdPlayerStatus) this.report("player-status", value)
  }

  // The viewer's last media source closed: nothing will take over, so the
  // player is failed whether or not it had shown a picture.
  endStream(source) {
    if (this.destroyedFlag || this.interrupted) return
    if (this.pictureSource === source) this.pictureSource = null
    if (!this.pictureSource) this.clearPause()
    this.reportPlayerStatus("Live video stopped")
    this.onPlayingChange(false, true)
  }

  // The relay ended for a reason a new one gets past, and the page asks for that.
  // The last picture stays meanwhile, under a status that says it is not live.
  interrupt(message) {
    if (this.interrupted) return
    this.interrupted = true
    this.report("player-status", "Live video interrupted. Reconnecting...")
    this.holdPlayerStatus = true
    if (!this.pictureSource) this.onPlayingChange(false, true)
    this.setState(CAMERA_VIEWER_STATES.FAILED, {reason: "relay_interrupted", retryable: true, message})
  }

  start() {
    this.startedAt = performance.now()
    this.report("compatibility-status", compatibilityStatus(this.transportSelection, this.playbackMetadata))

    if (!this.streamPath && !this.webrtcSignalingPath) {
      this.report("transport-status", "Browser stream unavailable")
      this.setState(CAMERA_VIEWER_STATES.FAILED, {reason: "stream_unavailable"})
      return
    }

    if (!this.transportSelection.supported) {
      this.setSurfaceVisibility(null)
      this.report("transport-status", "Browser playback unsupported")
      this.reportPlayerStatus("This browser cannot decode the current relay transport.")
      this.report(
        "relay-detail",
        "This viewer requires a supported relay playback transport. The current relay path needs either WebCodecs or an MSE-capable H264 browser."
      )
      this.setState(CAMERA_VIEWER_STATES.FAILED, {reason: "unsupported_browser"})
      return
    }

    this.setState(CAMERA_VIEWER_STATES.CONNECTING, {transport: this.transportSelection.selectedTransport})
    window.addEventListener?.("pagehide", this.pageHideHandler)

    if (this.transportSelection.selectedTransport === CAMERA_RELAY_WEBRTC_TRANSPORT) {
      this.setSurfaceVisibility(CAMERA_RELAY_WEBRTC_TRANSPORT)
      this.connectStatusWebsocket()
      this.connectWebRtc()
      return
    }

    this.player = this.buildPlayer()
    this.connectWebsocket()
  }

  close() {
    this.destroyedFlag = true
    window.removeEventListener?.("pagehide", this.pageHideHandler)
    this.clearStreamReconnectTimer()
    clearTimeout(this.statusReconnectTimer)
    this.stopSocketKeepalive("socket")
    this.stopSocketKeepalive("statusSocket")

    if (this.socket) {
      this.socket.close()
      this.socket = null
    }

    if (this.statusSocket) {
      this.statusSocket.close()
      this.statusSocket = null
    }

    if (this.player) {
      this.player.close()
      this.player = null
    }

    this.closeEarlyPlayer()
    this.destroyWebRtc()
    this.setState(CAMERA_VIEWER_STATES.CLOSED)
  }

  connectWebsocket() {
    this.clearStreamReconnectTimer()
    this.report(
      "transport-status",
      `Connecting browser stream via ${playbackTransportLabel(this.transportSelection.selectedTransport)}...`
    )

    const socket = new WebSocket(websocketUrl(this.streamPath))
    this.socket = socket
    this.socket.binaryType = "arraybuffer"

    this.socket.addEventListener("open", () => {
      this.startSocketKeepalive("socket")
      this.report(
        "transport-status",
        `Browser stream connected via ${playbackTransportLabel(this.transportSelection.selectedTransport)}`
      )
    })

    this.socket.addEventListener("close", () => {
      this.stopSocketKeepalive("socket")
      this.socket = null

      if (!this.receivedRelaySnapshot && !this.receivedMediaChunk) {
        if (this.scheduleStreamReconnect("Waiting for relay stream activation...")) {
          return
        }

        this.report("transport-status", "Browser stream unavailable or unauthorized")
        this.report(
          "relay-detail",
          "The browser viewer could not attach to this relay session. Check viewer permissions and relay session state."
        )
        this.setState(CAMERA_VIEWER_STATES.FAILED, {reason: "stream_unavailable"})
      } else {
        this.report("transport-status", "Browser stream closed")
        this.endStream(socket)
      }
    })

    this.socket.addEventListener("error", () => {
      this.stopSocketKeepalive("socket")
      this.report("transport-status", "Browser stream error")

      if (!this.receivedRelaySnapshot && !this.receivedMediaChunk) {
        if (this.scheduleStreamReconnect("Waiting for relay stream activation...")) {
          return
        }

        this.report(
          "relay-detail",
          "The browser viewer failed before media attach. The relay may be unavailable or this viewer may not be authorized."
        )
      }
    })

    this.socket.addEventListener("message", (event) => {
      if (typeof event.data !== "string") {
        this.consumeMedia(event.data)
        return
      }

      this.handleSnapshotMessage(event.data)
    })
  }

  consumeMedia(data) {
    this.receivedMediaChunk = true
    this.streamReconnectAttempts = 0
    this.chunkCount += 1
    this.byteCount += data?.byteLength || data?.size || 0

    const playerResult = this.player?.consume(data)

    this.report(
      "transport-status",
      playerResult?.decoded ? "Browser stream decoding live media" : "Browser stream receiving media chunks"
    )
    this.report("binary-stats", `Chunks: ${this.chunkCount}  Bytes: ${this.byteCount}`)
  }

  // Media on the status websocket, played until WebRTC plays. Only WebCodecs can:
  // MSE would need the <video> element WebRTC is about to use.
  consumeEarlyMedia(data) {
    if (this.player) {
      this.consumeMedia(data)
      return
    }
    if (this.earlyMediaDone) return

    const source = this.statusSocket
    this.earlyPlayer ||= new CameraRelayCanvasPlayer({
      canvas: this.getCanvas(),
      setStatus: (value) => this.reportPlayerStatus(value),
      onFirstFrame: () => {
        if (this.earlyMediaDone || !this.isLiveSource(source)) return
        this.setSurfaceVisibility(CAMERA_RELAY_WEBCODECS_TRANSPORT)
        this.handlePicture(CAMERA_RELAY_WEBCODECS_TRANSPORT, source)
      },
      onFailure: (message) => this.failSource(source, message),
    })
    this.earlyPlayer.setPaused?.(this.paused)

    this.earlyPlayer.consume(data)
  }

  stopEarlyMedia() {
    this.earlyMediaDone = true
    this.closeEarlyPlayer()
    if (this.isStatusSocketOpen()) this.statusSocket.send("media:stop")
  }

  closeEarlyPlayer() {
    this.earlyPlayer?.close()
    this.earlyPlayer = null
  }

  // A picture counts only while the socket or peer connection it came from is
  // still the viewer's, and never after the viewer failed.
  isLiveSource(source) {
    return Boolean(source) && [this.socket, this.statusSocket, this.peerConnection].includes(source)
  }

  handlePicture(transport, source) {
    if (this.destroyedFlag || this.state === CAMERA_VIEWER_STATES.FAILED || !this.isLiveSource(source)) return
    const wasShowing = this.pictureSource !== null
    this.pictureSource = source
    if (this.holdPlayerStatus) {
      this.holdPlayerStatus = false
      this.reportPlayerStatus("Live video playing")
    }
    if (!wasShowing) this.onPlayingChange(true)
    this.setState(CAMERA_VIEWER_STATES.PLAYING, {transport})

    // Tells the server how long this start took: the first picture, and WebRTC
    // taking over from it. A picture after a later reconnect is not a start.
    const starting = this.picturedTransports.size === 0 || transport === CAMERA_RELAY_WEBRTC_TRANSPORT
    if (!starting || this.picturedTransports.has(transport)) return
    this.picturedTransports.add(transport)

    const socket = this.socket || this.statusSocket
    if (!isSocketOpen(socket)) return
    socket.send(
      JSON.stringify({
        type: "viewer_picture",
        transport,
        elapsed_ms: Math.round(performance.now() - this.startedAt),
      })
    )
  }

  connectStatusWebsocket() {
    if (!this.streamPath) {
      return
    }

    const statusSocket = new WebSocket(websocketUrl(this.streamPath))
    this.statusSocket = statusSocket
    statusSocket.binaryType = "arraybuffer"

    this.statusSocket.addEventListener("open", () => {
      this.startSocketKeepalive("statusSocket")
      if (this.earlyMediaDone || typeof window.VideoDecoder !== "function") this.stopEarlyMedia()
    })

    this.statusSocket.addEventListener("message", (event) => {
      if (typeof event.data !== "string") {
        this.consumeEarlyMedia(event.data)
        return
      }

      this.handleSnapshotMessage(event.data)
    })

    this.statusSocket.addEventListener("error", () => {
      this.stopSocketKeepalive("statusSocket")
      if (!this.receivedRelaySnapshot) {
        this.report("relay-detail", "Waiting for relay state updates from core.")
      }
    })

    this.statusSocket.addEventListener("close", (event) => {
      if (this.statusSocket !== statusSocket) return
      this.stopSocketKeepalive("statusSocket")
      this.statusSocket = null

      if (this.player) {
        this.report("transport-status", "Browser stream closed")
        this.endStream(statusSocket)
      } else if (this.pictureSource === statusSocket) {
        this.losePicture()
      }
      this.scheduleStatusReconnect(event?.code)
    })
  }

  // WebRTC media does not pass through this socket, so it can keep playing after
  // the socket drops. The socket carries the relay's state and counts the viewer
  // on it, so it is reopened while media lives. Codes 1000 and 1008 are the
  // server ending the session.
  scheduleStatusReconnect(code) {
    const reconnects = () => !this.destroyedFlag && !this.relayEnded && this.peerConnection
    if (!this.receivedRelaySnapshot || !reconnects() || code === 1000 || code === 1008) return

    clearTimeout(this.statusReconnectTimer)
    this.statusReconnectTimer = setTimeout(() => {
      if (reconnects()) this.connectStatusWebsocket()
    }, STATUS_RECONNECT_DELAY_MS)
  }

  async connectWebRtc() {
    if (!this.webrtcSignalingPath) {
      this.useWebsocketFallback("WebRTC signaling unavailable for this relay session")
      return
    }

    if (typeof window.RTCPeerConnection !== "function") {
      this.useWebsocketFallback("This browser cannot create a WebRTC peer connection")
      return
    }

    this.report("transport-status", "Creating WebRTC viewer session...")
    this.reportPlayerStatus("Waiting for WebRTC offer...")

    try {
      const createBody = await this.createWebRtcViewerSession()

      const session = createBody?.data || {}
      const viewerSessionId = session.viewer_session_id
      const offerSdp = session.offer_sdp

      if (!viewerSessionId || !offerSdp) {
        throw new Error("WebRTC offer was not returned for this relay session")
      }

      if (this.destroyedFlag || this.relayEnded || this.transportSelection.selectedTransport !== CAMERA_RELAY_WEBRTC_TRANSPORT) {
        this.releaseWebRtcViewer(viewerSessionId)
        this.stopSetupIfEnded()
        return
      }

      if (session.relay_session_id) {
        this.relaySessionId = session.relay_session_id
      }
      this.webrtcViewerSessionId = viewerSessionId
      this.webrtcRemoteCandidates = new Set()
      this.webrtcPendingRemoteCandidates = []
      this.webrtcRemoteDescriptionApplied = false
      this.webrtcIceGatheringComplete = session.ice_gathering_state === "complete"
      this.peerConnection = new window.RTCPeerConnection({
        iceServers: session.ice_servers || this.webrtcIceServers || [],
      })

      const peerConnection = this.peerConnection
      this.watchWebRtcMedia(peerConnection)
      const stillSettingUp = () => {
        this.stopSetupIfEnded()
        return this.peerConnection === peerConnection
      }

      await peerConnection.setRemoteDescription({type: "offer", sdp: offerSdp})
      if (!stillSettingUp()) return
      this.webrtcRemoteDescriptionApplied = true
      this.addRemoteCandidates(peerConnection, session.remote_ice_candidates)
      if (this.webrtcPendingRemoteCandidates.length > 0) {
        const pending = this.webrtcPendingRemoteCandidates.splice(0)
        this.addRemoteCandidates(peerConnection, pending)
      }
      const answer = await peerConnection.createAnswer()
      if (!stillSettingUp()) return
      await peerConnection.setLocalDescription(answer)
      if (!stillSettingUp()) return

      const answerBody = await this.submitWebRtcAnswer(answer.sdp)
      if (!stillSettingUp()) return

      this.addRemoteCandidates(peerConnection, answerBody?.data?.remote_ice_candidates)
      if (answerBody?.data?.ice_gathering_state === "complete") {
        this.webrtcIceGatheringComplete = true
      }
      this.pollRemoteCandidates(peerConnection, () => this.isLiveViewer(peerConnection))
      this.report("transport-status", "WebRTC answer applied")
      this.reportPlayerStatus("Waiting for WebRTC media...")
    } catch (error) {
      if (this.relayEnded && !this.destroyedFlag) this.report("transport-status", "Relay session ended")
      this.useWebsocketFallback(error.message || "WebRTC viewer setup failed")
    }
  }

  watchWebRtcMedia(peerConnection) {
    const isCurrentViewer = () => !this.destroyedFlag && this.peerConnection === peerConnection
    this.webrtcMediaTimer = setTimeout(() => {
      if (isCurrentViewer()) {
        this.useWebsocketFallback("WebRTC media did not start; falling back to websocket viewer")
      }
    }, WEBRTC_MEDIA_DEADLINE_MS)

    peerConnection.addEventListener("track", (event) => this.attachWebRtcTrack(peerConnection, event))

    peerConnection.addEventListener("connectionstatechange", () => {
      if (!isCurrentViewer()) return
      const connectionState = peerConnection.connectionState || "unknown"
      this.report("transport-status", `WebRTC connection state: ${connectionState}`)

      if (connectionState === "connected") {
        this.reportPlayerStatus("WebRTC relay connected")
      }

      if (connectionState === "failed" || connectionState === "disconnected") {
        this.useWebsocketFallback(`WebRTC ${connectionState}; falling back to websocket viewer`)
      }
    })

    peerConnection.addEventListener("iceconnectionstatechange", () => {
      if (isCurrentViewer() && peerConnection.iceConnectionState === "failed") {
        this.useWebsocketFallback("WebRTC ICE failed; falling back to websocket viewer")
      }
    })

    peerConnection.addEventListener("icecandidate", (event) => {
      if (!this.isLiveViewer(peerConnection) || !this.webrtcViewerSessionId) {
        return
      }

      if (event.candidate) {
        this.webrtcOutboundCandidates.push(event.candidate.toJSON())
        if (!this.webrtcOutboundCandidateTimer) {
          this.webrtcOutboundCandidateTimer = setTimeout(() => {
            this.flushOutboundCandidates()
          }, WEBRTC_LOCAL_CANDIDATE_BATCH_MS)
        }
      } else {
        this.flushOutboundCandidates()
      }
    })
  }

  isLiveViewer(peerConnection) {
    return !this.destroyedFlag && !this.relayEnded && this.peerConnection === peerConnection
  }

  setPreloadedWebRtcSession(session) {
    if (this.destroyedFlag || !session?.viewer_session_id || !session?.offer_sdp) {
      return
    }

    // An ended relay or an active viewer session leaves the preloaded offer unused.
    if (this.relayEnded || this.webrtcViewerSessionId) {
      if (session.viewer_session_id !== this.webrtcViewerSessionId) {
        this.releaseWebRtcViewer(session.viewer_session_id)
      }
      return
    }

    this.preloadedWebRtcSession = session
  }

  async submitWebRtcAnswer(sdp) {
    if (this.sendWebRtcAnswer && this.relaySessionId) {
      return await this.sendWebRtcAnswer({
        relaySessionId: this.relaySessionId,
        viewerSessionId: this.webrtcViewerSessionId,
        sdp,
      })
    }

    const answerResponse = await fetch(`${this.webrtcSignalingPath}/${this.webrtcViewerSessionId}/answer`, {
      method: "POST",
      headers: jsonHeaders(),
      credentials: "same-origin",
      body: JSON.stringify({sdp}),
    })

    const answerBody = await answerResponse.json()

    if (!answerResponse.ok) {
      throw new Error(answerBody?.message || "WebRTC answer was rejected")
    }

    return answerBody
  }

  flushOutboundCandidates() {
    if (this.webrtcOutboundCandidateTimer) {
      clearTimeout(this.webrtcOutboundCandidateTimer)
      this.webrtcOutboundCandidateTimer = null
    }

    if (this.destroyedFlag || this.relayEnded || !this.webrtcViewerSessionId || this.webrtcOutboundCandidates.length === 0) {
      this.webrtcOutboundCandidates = []
      return
    }

    const batch = this.webrtcOutboundCandidates.splice(0)

    if (this.sendWebRtcCandidates && this.relaySessionId) {
      this.sendWebRtcCandidates({
        relaySessionId: this.relaySessionId,
        viewerSessionId: this.webrtcViewerSessionId,
        candidates: batch,
      })
      return
    }

    const payload = batch.length === 1 ? {candidate: batch[0]} : {candidates: batch}

    void Promise.resolve(
      fetch(`${this.webrtcSignalingPath}/${this.webrtcViewerSessionId}/candidates`, {
        method: "POST",
        headers: jsonHeaders(),
        credentials: "same-origin",
        body: JSON.stringify(payload),
      })
    ).catch(() => {})
  }

  // Without core-elx's candidates the browser cannot reach a relay-only peer:
  // TURN drops the peer's packets until the browser installs a permission for
  // the peer's relay address, which it only does for a candidate it was given.
  addRemoteCandidates(peerConnection, candidates) {
    if (!Array.isArray(candidates)) return

    for (const candidate of candidates) {
      const key = candidate?.candidate
      if (typeof key !== "string" || key === "" || this.webrtcRemoteCandidates.has(key)) continue
      this.webrtcRemoteCandidates.add(key)
      void Promise.resolve(peerConnection.addIceCandidate(candidate)).catch(() => {})
    }
  }

  isStatusSocketOpen() {
    return isSocketOpen(this.statusSocket)
  }

  stopRemoteCandidatePolling() {
    if (this.webrtcCandidatePollTimer) {
      clearTimeout(this.webrtcCandidatePollTimer)
      this.webrtcCandidatePollTimer = null
    }
  }

  handleWebRtcIceCandidate(payload) {
    if (!this.webrtcViewerSessionId || payload.viewer_session_id !== this.webrtcViewerSessionId) {
      return
    }

    if (payload.candidate) {
      if (this.peerConnection && this.webrtcRemoteDescriptionApplied) {
        this.addRemoteCandidates(this.peerConnection, [payload.candidate])
      } else {
        this.webrtcPendingRemoteCandidates.push(payload.candidate)
      }
    }

    if (payload.ice_gathering_state === "complete") {
      this.webrtcIceGatheringComplete = true
      this.stopRemoteCandidatePolling()
    }
  }

  pollRemoteCandidates(peerConnection, isCurrentViewer) {
    const viewerSessionId = this.webrtcViewerSessionId
    let pollCount = 0
    const settled = () =>
      ["connected", "failed", "closed"].includes(peerConnection.connectionState)
    const nextPollDelayMs = (count) => {
      if (this.isStatusSocketOpen()) {
        return WEBRTC_REMOTE_CANDIDATE_WS_FALLBACK_POLL_MS
      }
      if (count < WEBRTC_REMOTE_CANDIDATE_FAST_POLLS) {
        return WEBRTC_REMOTE_CANDIDATE_POLL_FAST_MS
      }
      if (count < WEBRTC_REMOTE_CANDIDATE_MEDIUM_POLLS) {
        return WEBRTC_REMOTE_CANDIDATE_POLL_MEDIUM_MS
      }
      return WEBRTC_REMOTE_CANDIDATE_POLL_SLOW_MS
    }

    const poll = async () => {
      this.webrtcCandidatePollTimer = null
      if (!isCurrentViewer() || settled() || this.webrtcIceGatheringComplete) return

      let gatheringComplete = false

      try {
        const response = await fetch(`${this.webrtcSignalingPath}/${viewerSessionId}`, {
          method: "GET",
          headers: jsonHeaders(),
          credentials: "same-origin",
        })
        if (!isCurrentViewer()) return
        // The viewer session is gone (closed or expired); nothing more will come.
        if (!response.ok) return

        const body = await response.json()
        if (!isCurrentViewer()) return
        this.addRemoteCandidates(peerConnection, body?.data?.remote_ice_candidates)
        gatheringComplete = body?.data?.ice_gathering_state === "complete"
        if (gatheringComplete) {
          this.webrtcIceGatheringComplete = true
        }
      } catch (_error) {
        if (!isCurrentViewer()) return
      }

      if (!settled() && !gatheringComplete && !this.webrtcIceGatheringComplete) {
        const wsOpen = this.isStatusSocketOpen()
        const delayMs = nextPollDelayMs(pollCount)
        if (!wsOpen) {
          pollCount += 1
        }
        this.webrtcCandidatePollTimer = setTimeout(poll, delayMs)
      }
    }

    if (settled() || this.webrtcIceGatheringComplete) {
      return
    }

    if (this.isStatusSocketOpen()) {
      this.webrtcCandidatePollTimer = setTimeout(poll, WEBRTC_REMOTE_CANDIDATE_WS_FALLBACK_POLL_MS)
    } else {
      void poll()
    }
  }

  attachWebRtcTrack(peerConnection, event) {
    const isCurrentViewer = () => this.isLiveViewer(peerConnection)
    if (!isCurrentViewer()) return
    const video = this.getVideo()
    const stream = webRtcTrackStream(event)

    if (video && stream) {
      if (this.webrtcVideo && this.webrtcPlayingHandler) {
        this.webrtcVideo.removeEventListener("playing", this.webrtcPlayingHandler)
      }
      this.webrtcVideo = video
      this.webrtcPlayingHandler = () => {
        if (!isCurrentViewer()) return
        clearTimeout(this.webrtcMediaTimer)
        this.webrtcMediaTimer = null
        this.setSurfaceVisibility(CAMERA_RELAY_WEBRTC_TRANSPORT)
        this.stopEarlyMedia()
        this.handlePicture(CAMERA_RELAY_WEBRTC_TRANSPORT, peerConnection)
        if (this.paused) {
          video.pause?.()
          this.reportPlayerStatus("Live video paused")
          return
        }
        this.reportPlayerStatus("WebRTC live media playing")
      }
      video.addEventListener("playing", this.webrtcPlayingHandler, {once: true})
      video.srcObject = stream
      video.play?.().catch(() => {})
    }

    this.reportPlayerStatus("WebRTC media track attached")
  }

  waitForRelayActivation(delayMs) {
    return new Promise((resolve) => {
      let settled = false
      let timer = null

      const finish = () => {
        if (settled) return
        settled = true
        if (timer) {
          clearTimeout(timer)
          timer = null
        }
        if (this.webrtcActivationWake === finish) {
          this.webrtcActivationWake = null
        }
        resolve()
      }

      this.webrtcActivationWake = finish
      timer = setTimeout(finish, delayMs)
    })
  }

  wakeRelayActivation() {
    const wake = this.webrtcActivationWake
    if (wake) {
      this.webrtcActivationWake = null
      wake()
    }
  }

  async createWebRtcViewerSession() {
    // LiveView dispatches push_event("camera-relay:webrtc-offer") right after
    // hook.mounted() in the same DOM patch turn; yield a single microtask so a
    // preloaded offer delivered with the live tile avoids a duplicate POST.
    if (this.awaitPreloadedWebRtcOffer && !this.preloadedWebRtcSession) {
      await Promise.resolve()
    }

    this.stopSetupIfEnded()

    if (this.preloadedWebRtcSession) {
      const preloaded = this.preloadedWebRtcSession
      this.preloadedWebRtcSession = null
      return {data: preloaded}
    }

    let lastError = null

    for (let attempt = 1; attempt <= WEBRTC_CREATE_MAX_ATTEMPTS; attempt += 1) {
      const createResponse = await fetch(this.webrtcSignalingPath, {
        method: "POST",
        headers: jsonHeaders(),
        credentials: "same-origin",
      })

      const createBody = await createResponse.json()

      if (createResponse.ok) {
        return createBody
      }
      this.stopSetupIfEnded()

      const retryableNotReady =
        attempt < WEBRTC_CREATE_MAX_ATTEMPTS &&
        ((createResponse.status === 404 && createBody?.error === "relay_session_not_found") ||
          (createResponse.status === 409 && createBody?.error === "relay_session_activating"))

      if (!retryableNotReady) {
        throw new Error(createBody?.message || "WebRTC viewer session could not be created")
      }

      lastError = createBody?.message || "relay session is still activating"
      this.setState(CAMERA_VIEWER_STATES.ACTIVATING)
      this.report("transport-status", "Waiting for relay activation...")
      this.reportPlayerStatus(lastError)
      const retryDelayMs = Math.min(
        WEBRTC_CREATE_RETRY_DELAY_MS + (attempt - 1) * WEBRTC_CREATE_RETRY_STEP_MS,
        WEBRTC_CREATE_MAX_RETRY_DELAY_MS
      )
      await this.waitForRelayActivation(retryDelayMs)
      this.stopSetupIfEnded()
      this.report("transport-status", "Creating WebRTC viewer session...")
      this.reportPlayerStatus("Waiting for WebRTC offer...")
    }

    throw new Error(lastError || "WebRTC viewer session could not be created")
  }

  stopSetupIfEnded() {
    if (this.destroyedFlag || this.relayEnded) throw new Error("WebRTC viewer setup was stopped")
  }

  destroyWebRtc() {
    const viewerSessionId = this.webrtcViewerSessionId
    const preloadedViewerSessionId = this.preloadedWebRtcSession?.viewer_session_id
    const peerConnection = this.peerConnection
    this.wakeRelayActivation()
    clearTimeout(this.webrtcMediaTimer)
    this.webrtcMediaTimer = null
    if (this.webrtcOutboundCandidateTimer) {
      clearTimeout(this.webrtcOutboundCandidateTimer)
      this.webrtcOutboundCandidateTimer = null
    }
    this.webrtcOutboundCandidates = []
    this.preloadedWebRtcSession = null
    this.stopRemoteCandidatePolling()
    this.peerConnection = null
    this.webrtcViewerSessionId = null
    this.webrtcPendingRemoteCandidates = []
    this.webrtcRemoteDescriptionApplied = false
    this.webrtcIceGatheringComplete = false

    const video = this.webrtcVideo || (peerConnection ? this.getVideo() : null)
    if (this.webrtcPlayingHandler) {
      this.webrtcVideo.removeEventListener("playing", this.webrtcPlayingHandler)
    }
    if (video) video.srcObject = null
    this.webrtcVideo = null
    this.webrtcPlayingHandler = null

    peerConnection?.close()
    this.releaseWebRtcViewer(viewerSessionId)
    if (preloadedViewerSessionId && preloadedViewerSessionId !== viewerSessionId) {
      this.releaseWebRtcViewer(preloadedViewerSessionId)
    }
  }

  releaseWebRtcViewer(viewerSessionId) {
    if (viewerSessionId && this.webrtcSignalingPath) {
      void Promise.resolve(fetch(`${this.webrtcSignalingPath}/${viewerSessionId}`, {
        method: "DELETE",
        headers: jsonHeaders(),
        credentials: "same-origin",
        keepalive: true,
      })).catch(() => {})
    }
  }

  useWebsocketFallback(reason) {
    if (this.destroyedFlag || this.transportSelection.selectedTransport !== CAMERA_RELAY_WEBRTC_TRANSPORT) return
    if (this.relayEnded) {
      if (!(this.interrupted && this.peerConnection && this.pictureSource === this.peerConnection)) this.destroyWebRtc()
      return this.endStream(this.pictureSource)
    }
    if (this.interrupted) return

    if (this.earlyPlayer && this.isStatusSocketOpen()) {
      this.destroyWebRtc()
      this.transportSelection = {...this.transportSelection, selectedTransport: CAMERA_RELAY_WEBCODECS_TRANSPORT}
      this.player = this.earlyPlayer
      this.earlyPlayer = null
      this.reportPlayerStatus(reason)
      this.report("compatibility-status", compatibilityStatus(this.transportSelection, this.playbackMetadata))
      return
    }

    this.losePicture()
    this.closeEarlyPlayer()

    if (this.statusSocket) {
      this.stopSocketKeepalive("statusSocket")
      this.statusSocket.close()
      this.statusSocket = null
    }

    const fallbackSelection = selectRelayPlaybackTransport(
      {
        ...this.playbackMetadata,
        preferred_playback_transport: CAMERA_RELAY_WEBCODECS_TRANSPORT,
        available_playback_transports: (this.playbackMetadata.available_playback_transports || []).filter(
          (transport) => transport !== CAMERA_RELAY_WEBRTC_TRANSPORT
        ),
      },
      detectBrowserPlaybackCapabilities(window)
    )

    this.destroyWebRtc()

    if (!fallbackSelection.supported || !this.streamPath) {
      this.report("transport-status", "WebRTC viewer unavailable")
      this.reportPlayerStatus(reason)
      this.setState(CAMERA_VIEWER_STATES.FAILED, {reason: "webrtc_unavailable", message: reason})
      return
    }

    this.transportSelection = fallbackSelection
    this.player = this.buildPlayer()
    this.reportPlayerStatus(reason)
    this.report("compatibility-status", compatibilityStatus(this.transportSelection, this.playbackMetadata))
    this.connectWebsocket()
  }

  handleSnapshotMessage(data) {
    let payload = null

    try {
      payload = JSON.parse(data)
    } catch (_error) {
      if (this.socket) {
        this.report("transport-status", "Browser stream sent invalid payload")
      }

      return
    }

    if (payload.type === "webrtc_ice_candidate") {
      this.handleWebRtcIceCandidate(payload)
      return
    }

    if (payload.type === "camera_relay_webrtc_closed") {
      if (this.webrtcViewerSessionId && payload.viewer_session_id === this.webrtcViewerSessionId) {
        this.useWebsocketFallback(payload.reason || "WebRTC viewer closed; falling back to websocket viewer")
      }
      return
    }

    if (payload.type !== "camera_relay_snapshot") {
      return
    }

    this.playbackMetadata = playbackMetadataFromSnapshot(payload, this.playbackMetadata)
    this.report("compatibility-status", compatibilityStatus(this.transportSelection, this.playbackMetadata))
    this.receivedRelaySnapshot = true
    this.streamReconnectAttempts = 0
    const termination = terminationLabel(payload.termination_kind)

    this.report("relay-status", `Relay status: ${payload.status}`)
    this.report("playback-state", `Playback state: ${payload.playback_state}`)
    this.report("viewer-count", `Viewer count: ${payload.viewer_count ?? 0}`)
    this.report("termination-kind", termination ? `Termination: ${termination}` : "")
    // failure_summary is the operator sentence for an agent-reported source failure.
    const failureText =
      payload.failure_summary || (payload.failure_reason ? `Failure reason: ${payload.failure_reason}` : "")
    this.report("failure-reason", failureText)
    this.report("close-reason", payload.close_reason ? `Close reason: ${payload.close_reason}` : "")
    this.report(
      "relay-detail",
      payload.media_ingest_id
        ? `Ingress ${payload.media_ingest_id} is attached and browser playback is bound to this relay session.`
        : "Waiting for core ingest to activate the relay session."
    )
    this.reportState("playback-state", payload.playback_state)

    this.relayEnded = ["closed", "failed"].includes(payload.status)
    if (this.relayEnded || payload.status === "active" || payload.playback_state === "ready") {
      this.wakeRelayActivation()
    }

    if (payload.retryable && this.recoversRelay) {
      this.interrupt(payload.failure_summary || payload.failure_reason || payload.close_reason)
    } else if (payload.termination_kind === "failure") {
      this.setState(CAMERA_VIEWER_STATES.FAILED, {
        reason: "relay_failure",
        message: payload.failure_summary || payload.failure_reason,
      })
    }
  }

  buildPlayer() {
    this.setSurfaceVisibility(this.transportSelection.selectedTransport)
    const onFirstFrame = () => this.handlePicture(this.transportSelection.selectedTransport, this.socket)

    switch (this.transportSelection.selectedTransport) {
      case CAMERA_RELAY_WEBRTC_TRANSPORT:
        return null
      case CAMERA_RELAY_WEBCODECS_TRANSPORT: {
        const player = new CameraRelayCanvasPlayer({
          canvas: this.getCanvas(),
          setStatus: (value) => this.reportPlayerStatus(value),
          onFirstFrame,
          onFailure: (message) => this.failSource(this.socket, message),
        })
        player.setPaused(this.paused)
        return player
      }

      case CAMERA_RELAY_MSE_TRANSPORT: {
        const player = new CameraRelayMsePlayer({
          video: this.getVideo(),
          setStatus: (value) => this.reportPlayerStatus(value),
          onFirstFrame,
          onFailure: (message) => this.failSource(this.socket, message),
        })
        player.setPaused(this.paused)
        return player
      }

      default:
        return null
    }
  }

  startSocketKeepalive(socketKey) {
    const timerKey = socketKey === "statusSocket" ? "statusSocketKeepaliveTimer" : "socketKeepaliveTimer"
    const socket = this[socketKey]

    this.stopSocketKeepalive(socketKey)

    if (!socket || typeof socket.send !== "function") {
      return
    }

    this[timerKey] = globalThis.setInterval(() => {
      const readyState = socket.readyState
      const openState = socket.constructor?.OPEN ?? globalThis.WebSocket?.OPEN ?? 1

      if (readyState !== openState) {
        return
      }

      socket.send("ping")
    }, WEBSOCKET_KEEPALIVE_INTERVAL_MS)
  }

  stopSocketKeepalive(socketKey) {
    const timerKey = socketKey === "statusSocket" ? "statusSocketKeepaliveTimer" : "socketKeepaliveTimer"
    const timer = this[timerKey]

    if (timer) {
      globalThis.clearInterval(timer)
      this[timerKey] = null
    }
  }

  clearStreamReconnectTimer() {
    if (this.streamReconnectTimer) {
      globalThis.clearTimeout(this.streamReconnectTimer)
      this.streamReconnectTimer = null
    }
  }

  scheduleStreamReconnect(statusText) {
    if (this.destroyedFlag || !this.streamPath || this.streamReconnectAttempts >= STREAM_RECONNECT_MAX_ATTEMPTS) {
      return false
    }

    this.streamReconnectAttempts += 1
    this.setState(CAMERA_VIEWER_STATES.ACTIVATING)
    this.report("transport-status", statusText)
    this.reportPlayerStatus(
      `Retrying browser stream (${this.streamReconnectAttempts}/${STREAM_RECONNECT_MAX_ATTEMPTS})`
    )
    this.clearStreamReconnectTimer()
    this.streamReconnectTimer = globalThis.setTimeout(() => {
      if (this.destroyedFlag) return

      if (this.player) {
        this.player.close()
        this.player = this.buildPlayer()
      }

      this.connectWebsocket()
    }, STREAM_RECONNECT_DELAY_MS)

    return true
  }
}
