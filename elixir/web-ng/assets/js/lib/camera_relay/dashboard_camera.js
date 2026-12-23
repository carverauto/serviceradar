// Camera API exposed to dashboard packages (`api.camera`). A dashboard opens a
// handle per tile; the handle requests a relay session through the camera relay
// REST API, plays it through CameraRelayViewer into host-owned surfaces inside
// the element the dashboard attaches, and releases the session on close. The
// REST API authorizes every request; the capability and permission checks here
// only keep a package from asking for what it cannot have.
//
// A handle is not a session. Only handles whose element is in the viewport, and
// within the viewer's live budget, hold one (see live_admission.js); the others
// are `suspended` with a reason and show a placeholder until their turn comes or
// `promote()` puts them first.

import {
  CAMERA_RELAY_MSE_TRANSPORT,
  CAMERA_RELAY_WEBRTC_TRANSPORT,
} from "./player"
import {createLiveAdmission} from "./live_admission"
import {createTilePlaceholder} from "./tile_placeholder"
import {CameraRelayViewer, LIVE_BUDGET_EXHAUSTED, jsonHeaders, playbackMetadataFromSnapshot} from "./viewer"

// Used only when the host payload carries no live budget.
export const FALLBACK_LIVE_LIMIT = 9
// A hidden tab, or a tile scrolled out of view, keeps its relay session this
// long, so a quick tab switch does not tear down and reopen every stream, while a
// screen left in the background stops holding relay capacity.
export const DEFAULT_HIDDEN_RELEASE_GRACE_MS = 30_000
export const CAMERA_STREAM_VIEW_CAPABILITY = "camera.stream.view"
const RELAY_SESSIONS_PATH = "/api/camera-relay-sessions"
const LIVE_BUDGET_PATH = "/api/camera-live-budget"
const RELEASE_REASON = "dashboard viewer closed"

export const CAMERA_API_ERRORS = Object.freeze({
  CAPABILITY_DENIED: "capability_denied",
  PERMISSION_DENIED: "permission_denied",
  // No longer thrown: a handle over the budget waits instead. Published packages
  // still compare against it.
  SESSION_LIMIT: "session_limit",
  INVALID_REQUEST: "invalid_request",
})

export const CAMERA_HANDLE_STATES = Object.freeze({
  REQUESTING: "requesting",
  CONNECTING: "connecting",
  ACTIVATING: "activating",
  PLAYING: "playing",
  SUSPENDED: "suspended",
  UNAUTHORIZED: "unauthorized",
  FAILED: "failed",
  CLOSED: "closed",
})

export class DashboardCameraError extends Error {
  constructor(code, message) {
    super(message)
    this.name = "DashboardCameraError"
    this.code = code
  }
}

function requiredId(value, field) {
  const id = String(value || "").trim()
  if (!id) {
    throw new DashboardCameraError(CAMERA_API_ERRORS.INVALID_REQUEST, `camera.open requires ${field}`)
  }
  return id
}

function surfaceElement(documentRef, tagName) {
  const element = documentRef.createElement(tagName)
  element.style.width = "100%"
  element.style.height = "100%"
  element.style.display = "none"

  if (tagName === "video") {
    element.autoplay = true
    element.muted = true
    element.playsInline = true
    element.style.objectFit = "contain"
  }

  return element
}

function tileSize(element) {
  const box = element?.getBoundingClientRect?.() || {}
  const scale = globalThis.devicePixelRatio || 1
  const pixels = (length) => Math.max(1, Math.round((Number(length) || 0) * scale))
  return {width: pixels(box.width), height: pixels(box.height)}
}

export function createDashboardCameraApi({
  capabilityAllowed = () => false,
  permitted = false,
  liveLimit = FALLBACK_LIVE_LIMIT,
  fetchImpl = (...args) => globalThis.fetch(...args),
  createViewer = (options) => new CameraRelayViewer(options),
  documentRef = globalThis.document,
  IntersectionObserverImpl = globalThis.IntersectionObserver,
  hiddenReleaseGraceMs = DEFAULT_HIDDEN_RELEASE_GRACE_MS,
  setTimer = (callback, delayMs) => globalThis.setTimeout(callback, delayMs),
  clearTimer = (timer) => globalThis.clearTimeout(timer),
} = {}) {
  // handle -> {start, stop, wait}: how admission drives each handle.
  const handles = new Map()

  const requireAccess = () => {
    if (!capabilityAllowed(CAMERA_STREAM_VIEW_CAPABILITY)) {
      throw new DashboardCameraError(
        CAMERA_API_ERRORS.CAPABILITY_DENIED,
        `dashboard capability is not approved: ${CAMERA_STREAM_VIEW_CAPABILITY}`
      )
    }

    if (!permitted) {
      throw new DashboardCameraError(CAMERA_API_ERRORS.PERMISSION_DENIED, "camera viewing is not permitted for this user")
    }
  }

  const fetchBudget = async () => {
    const response = await fetchImpl(LIVE_BUDGET_PATH, {headers: jsonHeaders(), credentials: "same-origin"})
    const body = await response.json()
    if (!response.ok || !Number.isInteger(body?.data?.limit)) throw new Error("live camera budget is unavailable")
    admission.setLimit(body.data.limit)
    return body.data
  }

  const admission = createLiveAdmission({
    limit: Number.isInteger(liveLimit) && liveLimit > 0 ? liveLimit : FALLBACK_LIVE_LIMIT,
    graceMs: hiddenReleaseGraceMs,
    start: (handle) => handles.get(handle).start(),
    stop: (handle, reason) => handles.get(handle)?.stop(reason),
    wait: (handle, reason) => handles.get(handle)?.wait(reason),
    checkAvailable: async () => (await fetchBudget()).available,
    setTimer,
    clearTimer,
  })

  const releaseSession = (relaySessionId) => {
    if (!relaySessionId) return Promise.resolve()

    return Promise.resolve()
      .then(() =>
        fetchImpl(`${RELAY_SESSIONS_PATH}/${relaySessionId}/close`, {
          method: "POST",
          headers: jsonHeaders(),
          credentials: "same-origin",
          keepalive: true,
          body: JSON.stringify({reason: RELEASE_REASON}),
        })
      )
      .catch(() => {})
  }

  const open = (request = {}) => {
    requireAccess()

    const cameraSourceId = requiredId(request.camera_source_id, "camera_source_id")
    // Without a profile the server picks one for the size of the tile.
    const streamProfileId = String(request.stream_profile_id || "").trim() || null

    const listeners = new Set()
    let state = null
    let detail = {}
    let container = null
    let surfaces = null
    let placeholder = null
    let observer = null
    let relaySession = null
    let viewer = null
    let requestToken = 0
    let pendingRequest = null

    const showPlaceholder = () => {
      placeholder?.remove?.()
      placeholder = null
      if (!container || state !== CAMERA_HANDLE_STATES.SUSPENDED) return

      placeholder = createTilePlaceholder({
        documentRef,
        reason: detail.reason,
        onPromote: () => handle.promote(),
      })
      container.appendChild(placeholder)
    }

    const emit = (nextState, nextDetail = {}) => {
      state = nextState
      detail = nextDetail
      showPlaceholder()
      for (const listener of listeners) {
        try {
          listener({state, ...detail})
        } catch (_error) {}
      }
    }

    const suspended = (reason) => {
      if (state === CAMERA_HANDLE_STATES.CLOSED) return
      if (state === CAMERA_HANDLE_STATES.SUSPENDED && detail.reason === reason) return
      setSurfaceVisibility(null)
      emit(CAMERA_HANDLE_STATES.SUSPENDED, {reason})
    }

    const setSurfaceVisibility = (transport) => {
      if (!surfaces) return
      const videoTransport = transport === CAMERA_RELAY_MSE_TRANSPORT || transport === CAMERA_RELAY_WEBRTC_TRANSPORT
      surfaces.video.style.display = videoTransport ? "block" : "none"
      surfaces.canvas.style.display = transport && !videoTransport ? "block" : "none"
    }

    const startViewer = () => {
      if (!relaySession || !container || viewer || state === CAMERA_HANDLE_STATES.CLOSED) return

      viewer = createViewer({
        streamPath: relaySession.viewer_stream_path,
        webrtcSignalingPath: relaySession.webrtc_signaling_path,
        iceServers: relaySession.webrtc_ice_servers || [],
        playbackMetadata: playbackMetadataFromSnapshot(relaySession),
        getCanvas: () => surfaces?.canvas || null,
        getVideo: () => surfaces?.video || null,
        setSurfaceVisibility,
        onStateChange: (viewerState, viewerDetail = {}) => {
          if (viewerState === CAMERA_HANDLE_STATES.CLOSED) return

          if (viewerState === CAMERA_HANDLE_STATES.FAILED && viewerDetail.reason === LIVE_BUDGET_EXHAUSTED) {
            admission.refuse(handle)
            return
          }

          emit(viewerState, {...viewerDetail, relay_session_id: relaySession?.id || null})
          if (viewerState === CAMERA_HANDLE_STATES.FAILED) admission.end(handle)
        },
      })
      viewer.start()
    }

    const fail = (failedState, failedDetail) => {
      emit(failedState, failedDetail)
      admission.end(handle)
    }

    const requestSession = async () => {
      const token = ++requestToken
      const stale = () => token !== requestToken
      emit(CAMERA_HANDLE_STATES.REQUESTING)

      try {
        const profile = streamProfileId ? {stream_profile_id: streamProfileId} : {tile: tileSize(container)}
        const response = await fetchImpl(RELAY_SESSIONS_PATH, {
          method: "POST",
          headers: jsonHeaders(),
          credentials: "same-origin",
          body: JSON.stringify({camera_source_id: cameraSourceId, ...profile}),
        })
        const body = await response.json().catch(() => ({}))

        if (stale()) {
          if (response.ok) await releaseSession(body?.data?.id)
          return
        }

        if (response.status === 401 || response.status === 403) {
          fail(CAMERA_HANDLE_STATES.UNAUTHORIZED, {message: body?.message || "camera viewing is not permitted"})
          return
        }

        if (body?.error === LIVE_BUDGET_EXHAUSTED) {
          admission.refuse(handle)
          return
        }

        if (!response.ok || !body?.data?.id) {
          fail(CAMERA_HANDLE_STATES.FAILED, {
            reason: body?.error || "relay_session_unavailable",
            message: body?.message || "camera relay session could not be opened",
          })
          return
        }

        relaySession = body.data
        startViewer()
      } catch (error) {
        if (stale()) return
        fail(CAMERA_HANDLE_STATES.FAILED, {reason: "request_failed", message: error?.message || "request failed"})
      }
    }

    // Resolves once the server no longer has a session for this handle.
    const release = () => {
      requestToken += 1

      if (viewer) {
        viewer.close()
        viewer = null
      }

      const released = relaySession ? releaseSession(relaySession.id) : pendingRequest
      relaySession = null
      pendingRequest = null
      return released
    }

    const observe = (element) => {
      observer?.disconnect()
      observer = null

      if (typeof IntersectionObserverImpl !== "function") {
        admission.setVisible(handle, true)
        return
      }

      observer = new IntersectionObserverImpl((entries) => {
        const latest = entries[entries.length - 1]
        if (latest) admission.setVisible(handle, latest.isIntersecting)
      })
      observer.observe(element)
    }

    const handle = {
      camera_source_id: cameraSourceId,
      get stream_profile_id() {
        return streamProfileId || relaySession?.stream_profile_id || null
      },
      get state() {
        return state
      },
      get relaySessionId() {
        return relaySession?.id || null
      },
      attach(element) {
        if (state === CAMERA_HANDLE_STATES.CLOSED) return handle
        if (!element || typeof element.appendChild !== "function") {
          throw new DashboardCameraError(CAMERA_API_ERRORS.INVALID_REQUEST, "camera handle attach requires an element")
        }

        if (container !== element) {
          if (surfaces) {
            surfaces.video.remove?.()
            surfaces.canvas.remove?.()
          }

          container = element
          surfaces = {video: surfaceElement(documentRef, "video"), canvas: surfaceElement(documentRef, "canvas")}
          container.appendChild(surfaces.video)
          container.appendChild(surfaces.canvas)
          showPlaceholder()
          observe(element)
        }

        startViewer()
        return handle
      },
      onState(listener) {
        if (typeof listener !== "function") return () => {}
        listeners.add(listener)
        if (state) {
          try {
            listener({state, ...detail})
          } catch (_error) {}
        }
        return () => listeners.delete(listener)
      },
      suspend() {
        admission.setPaused(handle, true)
      },
      resume() {
        if (state === CAMERA_HANDLE_STATES.SUSPENDED) admission.setPaused(handle, false)
      },
      // Puts this camera first in line for a live session.
      promote() {
        admission.promote(handle)
      },
      close() {
        if (state === CAMERA_HANDLE_STATES.CLOSED) return
        observer?.disconnect()
        observer = null
        admission.remove(handle)

        if (surfaces) {
          surfaces.video.remove?.()
          surfaces.canvas.remove?.()
          surfaces = null
        }

        handles.delete(handle)
        emit(CAMERA_HANDLE_STATES.CLOSED)
        container = null
        listeners.clear()
      },
    }

    handles.set(handle, {
      start() {
        pendingRequest = requestSession()
      },
      stop(reason) {
        const released = release()
        if (reason) suspended(reason)
        return released
      },
      wait: suspended,
    })
    // With no profile named, the request needs the tile's size, so it waits for
    // the element.
    admission.add(handle, {visible: streamProfileId !== null})
    return handle
  }

  return {
    get maxSessions() {
      return admission.limit
    },
    open,
    activeCount: () => handles.size,
    suspendAll: () => admission.leavePage(),
    resumeAll: () => admission.pageVisible(),
    // Page visibility: release every session once the page has stayed hidden
    // for the grace period; becoming visible cancels a pending release or
    // reopens the sessions that were released.
    pageHidden: () => admission.pageHidden(),
    pageVisible: () => admission.pageVisible(),
    closeAll: () => {
      ;[...handles.keys()].forEach((handle) => handle.close())
      admission.dispose()
    },
    // The part handed to dashboard packages.
    publicApi() {
      return {
        get maxSessions() {
          return admission.limit
        },
        errors: CAMERA_API_ERRORS,
        states: CAMERA_HANDLE_STATES,
        allowed: () => capabilityAllowed(CAMERA_STREAM_VIEW_CAPABILITY) && permitted,
        open,
        // The viewer's budget now: {limit, in_use, available}, across all their tabs.
        budget: async () => {
          requireAccess()
          return fetchBudget()
        },
        activeCount: () => handles.size,
      }
    },
  }
}
