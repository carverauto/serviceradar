// Host-rendered camera views for the dev harness camera mock: `camera.wall`,
// `camera.playback` and `camera.snapshot`. Each mounts into the package's
// element and returns `{onState, close}`; state events carry `state` and, for
// refusals, `reason` and `message`. Posters report `captured_at`.

import {animateCanvas, drawCard, drawTestPattern, mountCanvas} from "./camera-draw.js"
import {cameraSetError} from "./camera-estate.js"

export const CAMERA_VIEW_CAPABILITIES = Object.freeze({
  wall: "camera.stream.view",
  playback: "camera.recordings.view",
  snapshot: "camera.snapshot.view",
})

const WALL_PAGE_SIZE = 9

const later = (fn) => Promise.resolve().then(fn)

function requireElement(element, method) {
  if (!element || typeof element.appendChild !== "function") {
    throw cameraSetError("invalid_request", `camera.${method} requires an element`)
  }
}

function requireId(id, method, name) {
  const value = String(id ?? "").trim()
  if (!value) throw cameraSetError("invalid_request", `camera.${method} requires ${name}`)
  return value
}

function retiredRefusal(id) {
  return {state: "failed", reason: "camera_retired", message: `camera ${id} is retired`}
}

// A date, a time and an explicit zone, as Date.prototype.toISOString and RFC
// 3339 write them. Date.parse alone also accepts other formats.
const ISO_TIMESTAMP = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:\d{2})$/

function timestamp(value) {
  if (typeof value !== "string" || !ISO_TIMESTAMP.test(value)) return NaN
  const [year, month, day] = value.slice(0, 10).split("-").map(Number)
  const date = new Date(Date.UTC(year, month - 1, day))
  return date.getUTCMonth() === month - 1 && date.getUTCDate() === day ? Date.parse(value) : NaN
}

function playbackRange(range) {
  const start = timestamp(range?.start)
  const end = timestamp(range?.end)
  if (!Number.isFinite(start) || !Number.isFinite(end) || start >= end) {
    throw cameraSetError("invalid_request", "camera.playback requires ISO-8601 timestamps with a zone, start before end")
  }
  return {start, end}
}

// Delivers `event` to each listener while it is still the latest one, so a
// listener that closes or advances the handle ends the superseded dispatch.
export function dispatchState(listeners, event, latest) {
  for (const listener of [...listeners]) {
    if (latest() !== event) return
    listener(event)
  }
}

export function createHarnessCameraViews({documentRef, onCall, capabilityAllowed, findCamera, resolveSet, openLive, liveRoom, now}) {
  const views = new Set()

  // A view handle replays its latest event to each new listener, so a package
  // that subscribes after the call still sees the state it is in.
  const createView = (method, id, teardown) => {
    const listeners = new Set()
    let last = null
    let closed = false

    const view = {
      get closed() {
        return closed
      },
      emit(event) {
        if (closed) return
        last = event
        dispatchState(listeners, event, () => last)
      },
      handle: {
        onState(listener) {
          if (typeof listener !== "function") return () => {}
          listeners.add(listener)
          if (last) listener(last)
          return () => listeners.delete(listener)
        },
        close() {
          if (closed) return
          closed = true
          teardown.run()
          views.delete(view)
          onCall(`camera ${method} close ${id}`)
          last = {state: "closed"}
          const notify = [...listeners]
          listeners.clear()
          dispatchState(notify, last, () => last)
        },
      },
    }

    views.add(view)
    onCall(`camera ${method} ${id}`)
    view.emit({state: "loading"})
    return view
  }

  const begin = (method, element, id, name) => {
    if (!capabilityAllowed(CAMERA_VIEW_CAPABILITIES[method])) {
      throw cameraSetError("capability_denied", `dashboard capability is not approved: ${CAMERA_VIEW_CAPABILITIES[method]}`)
    }
    requireElement(element, method)
    return requireId(id, method, name)
  }

  // Draws a camera's still into `element` and returns its capture time; a
  // missing camera's last picture dates from when it went missing.
  const drawPoster = (element, cameraId) => {
    const camera = findCamera(cameraId)
    const capturedAt = camera?.missing_since || now().toISOString()
    const canvas = mountCanvas(documentRef, element)
    const context = canvas?.getContext?.("2d")
    if (context) {
      drawTestPattern(context, canvas.width, canvas.height, camera?.label || cameraId, 0, `poster ${capturedAt.slice(11, 19)}`)
    }
    return {canvas, capturedAt}
  }

  const snapshot = (element, cameraSourceId) => {
    const id = begin("snapshot", element, cameraSourceId, "a camera source id")
    const teardown = {run: () => {}}
    const view = createView("snapshot", id, teardown)

    if (findCamera(id)?.lifecycle_state === "retired") {
      later(() => view.emit(retiredRefusal(id)))
      return view.handle
    }

    const {canvas, capturedAt} = drawPoster(element, id)
    teardown.run = () => canvas?.remove?.()
    later(() => view.emit({state: "ready", captured_at: capturedAt}))
    return view.handle
  }

  const playback = (element, cameraSourceId, range) => {
    const id = begin("playback", element, cameraSourceId, "a camera source id")
    const span = playbackRange(range)
    const teardown = {run: () => {}}
    const view = createView("playback", id, teardown)

    // Recordings outlive their camera, so a retired camera still plays back.
    const label = findCamera(id)?.label || id
    const canvas = mountCanvas(documentRef, element)
    const startedAt = Date.now()
    const stop = animateCanvas(canvas, (context, frame) => {
      const position = Math.min(span.start + (Date.now() - startedAt), span.end)
      drawTestPattern(context, canvas.width, canvas.height, label, frame, `recording ${new Date(position).toISOString()}`)
      if (position < span.end) return true
      view.emit({state: "paused"})
      return false
    })
    teardown.run = () => {
      stop()
      canvas?.remove?.()
    }
    later(() => view.emit({state: "playing"}))
    return view.handle
  }

  // One page of the wall's first panel. Active cameras go live while the
  // viewer's live budget has room; the rest show posters or a missing card.
  const renderWallTiles = (container, cameras, sessions) => {
    for (const camera of cameras) {
      const tile = documentRef.createElement("div")
      tile.style.position = "relative"
      tile.style.aspectRatio = "16 / 9"
      container.appendChild(tile)

      if (camera.lifecycle_state === "missing") {
        const canvas = mountCanvas(documentRef, tile)
        const context = canvas?.getContext?.("2d")
        if (context) drawCard(context, canvas.width, canvas.height, [camera.label, `missing since ${camera.missing_since}`])
      } else if (liveRoom() > 0) {
        sessions.push(openLive(camera).attach(tile))
      } else {
        drawPoster(tile, camera.camera_source_id)
      }
    }
  }

  const pagerButton = (label, enabled, onClick) => {
    const button = documentRef.createElement("button")
    button.type = "button"
    button.textContent = label
    button.disabled = !enabled
    button.addEventListener("click", onClick)
    return button
  }

  // The wall pages like the host wall: a pager under the grid; changing page
  // closes the previous page's live sessions.
  const wall = (element, wallId) => {
    const id = begin("wall", element, wallId, "a wall id")
    const sessions = []
    const cursors = [null]
    let container = null
    const teardown = {
      run: () => {
        sessions.splice(0).forEach((session) => session.close())
        container?.remove?.()
        container = null
      },
    }
    const view = createView("wall", id, teardown)

    const show = (index) => {
      if (view.closed) return
      let page
      try {
        page = resolveSet({wall_id: id, page: {limit: WALL_PAGE_SIZE, cursor: cursors[index]}})
      } catch (error) {
        view.emit({state: "failed", message: error.message})
        return
      }

      teardown.run()
      cursors[index + 1] = page.pagination.next_cursor
      container = documentRef.createElement("div")
      const grid = documentRef.createElement("div")
      grid.style.display = "grid"
      grid.style.gridTemplateColumns = "repeat(3, minmax(0, 1fr))"
      grid.style.gap = "4px"
      container.appendChild(grid)
      renderWallTiles(grid, page.cameras, sessions)
      container.appendChild(pagerButton("Prev", index > 0, () => show(index - 1)))
      container.appendChild(pagerButton("Next", Boolean(page.pagination.next_cursor), () => show(index + 1)))
      element.appendChild(container)
      view.emit({state: "playing", page_index: index, total_count: page.total_count})
    }

    later(() => show(0))
    return view.handle
  }

  return {
    wall,
    playback,
    snapshot,
    closeAll: () => [...views].forEach((view) => view.handle.close()),
  }
}
