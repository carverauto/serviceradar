// Mock of the host camera API (`api.camera`) for the dashboard dev harness.
// Tiles attach to a generated canvas test pattern instead of a relay session,
// so camera dashboards run offline. The wall and catalog mocks preview the
// planned host API. See the CLI README for the harness-specific behavior.
//
// Camera ids outside the synthetic estate still open and play, so packages
// that list their own cameras keep working.

import {animateCanvas, drawTestPattern, mountCanvas} from "./camera-draw.js"
import {
  DEFAULT_HARNESS_CAMERA_COUNT,
  cameraSetError,
  harnessCameraEstate,
  resolveHarnessCameraSet,
} from "./camera-estate.js"
import {createHarnessCameraViews, dispatchState} from "./camera-views.js"

export const CAMERA_API_ERRORS = Object.freeze({
  CAPABILITY_DENIED: "capability_denied",
  PERMISSION_DENIED: "permission_denied",
  // Never thrown: there is no session limit. Published packages still compare
  // against it.
  SESSION_LIMIT: "session_limit",
  CAMERA_RETIRED: "camera_retired",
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

// dashboard-config.schema.json validates harness.camera before Vite starts.
export function createHarnessCameraApi({
  onCall = () => {},
  documentRef = globalThis.document,
  capabilityAllowed = () => true,
  cameras = DEFAULT_HARNESS_CAMERA_COUNT,
  now = () => new Date(),
} = {}) {
  const estate = harnessCameraEstate(cameras, now())
  const byId = new Map(estate.map((camera) => [camera.camera_source_id, camera]))
  const handles = new Set()
  const refused = new Set()

  // The server refuses a relay open after the request is made, so a refused
  // handle reports `requesting` and then `failed` with the reason. A missing
  // camera is unreachable; its failure carries no refusal code.
  const refusalFor = (cameraSourceId) => {
    const camera = byId.get(cameraSourceId)
    if (camera?.lifecycle_state === "retired") {
      return {reason: CAMERA_API_ERRORS.CAMERA_RETIRED, message: `camera ${cameraSourceId} is retired`}
    }
    if (camera?.lifecycle_state === "missing") return {message: `camera ${cameraSourceId} is missing`}
    return null
  }

  const open = (request = {}) => {
    const cameraSourceId = String(request.camera_source_id || "").trim()
    const streamProfileId = String(request.stream_profile_id || "").trim()

    if (!cameraSourceId || !streamProfileId) {
      throw cameraSetError(CAMERA_API_ERRORS.INVALID_REQUEST, "camera.open requires camera_source_id and stream_profile_id")
    }

    const refusal = refusalFor(cameraSourceId)
    const label = request.label || byId.get(cameraSourceId)?.label || cameraSourceId
    const listeners = new Set()
    let event = null
    let canvas = null
    let stopAnimation = () => {}

    const stateOf = () => event?.state ?? null
    const emit = (next) => {
      const current = {relay_session_id: refusal ? null : `harness-${cameraSourceId}`, ...next}
      event = current
      dispatchState(listeners, current, () => event)
    }

    const play = () => {
      emit({state: CAMERA_HANDLE_STATES.PLAYING})
      stopAnimation = animateCanvas(canvas, (context, frame) => {
        if (stateOf() !== CAMERA_HANDLE_STATES.PLAYING) return false
        drawTestPattern(context, canvas.width, canvas.height, label, frame)
        return true
      })
    }

    const handle = {
      camera_source_id: cameraSourceId,
      stream_profile_id: streamProfileId,
      get state() {
        return stateOf()
      },
      get relaySessionId() {
        return stateOf() === CAMERA_HANDLE_STATES.CLOSED ? null : event?.relay_session_id ?? null
      },
      attach(element) {
        if (refusal || stateOf() === CAMERA_HANDLE_STATES.CLOSED) return handle
        if (!element || typeof element.appendChild !== "function") {
          throw cameraSetError(CAMERA_API_ERRORS.INVALID_REQUEST, "camera handle attach requires an element")
        }

        canvas ??= mountCanvas(documentRef, element)
        play()
        return handle
      },
      onState(listener) {
        if (typeof listener !== "function") return () => {}
        listeners.add(listener)
        if (event) listener(event)
        return () => listeners.delete(listener)
      },
      suspend() {
        if (refusal || stateOf() === CAMERA_HANDLE_STATES.CLOSED) return
        stopAnimation()
        emit({state: CAMERA_HANDLE_STATES.SUSPENDED})
      },
      resume() {
        if (stateOf() !== CAMERA_HANDLE_STATES.SUSPENDED) return
        if (canvas) play()
        else emit({state: CAMERA_HANDLE_STATES.REQUESTING})
      },
      close() {
        if (stateOf() === CAMERA_HANDLE_STATES.CLOSED) return
        stopAnimation()
        canvas?.remove?.()
        canvas = null
        handles.delete(handle)
        refused.delete(handle)
        onCall(`camera close ${cameraSourceId}`)
        emit({state: CAMERA_HANDLE_STATES.CLOSED})
        listeners.clear()
      },
    }

    onCall(`camera open ${cameraSourceId}`)
    emit({state: CAMERA_HANDLE_STATES.REQUESTING})
    if (refusal) {
      refused.add(handle)
      Promise.resolve().then(() => {
        if (!refused.delete(handle)) return
        emit({state: CAMERA_HANDLE_STATES.FAILED, ...refusal})
      })
    } else {
      handles.add(handle)
    }
    return handle
  }

  const resolveSet = (request) => resolveHarnessCameraSet(estate, request)

  const views = createHarnessCameraViews({
    documentRef,
    onCall,
    capabilityAllowed,
    findCamera: (id) => byId.get(id) || null,
    resolveSet,
    openLive: (camera) => open(camera),
    now,
  })

  return {
    maxSessions: Infinity,
    errors: CAMERA_API_ERRORS,
    states: CAMERA_HANDLE_STATES,
    allowed: () => true,
    open,
    activeCount: () => handles.size,
    resolveSet(request) {
      onCall(`camera resolveSet ${request?.query ?? `wall ${request?.wall_id}`}`)
      return new Promise((resolve) => resolve(resolveSet(request)))
    },
    wall: views.wall,
    playback: views.playback,
    snapshot: views.snapshot,
    closeAll() {
      views.closeAll()
      for (const handle of [...handles, ...refused]) handle.close()
    },
  }
}
