// A plain wheel over a map scrolls the page; it zooms the map only while Cmd or
// Ctrl is held. macOS reports a trackpad pinch as a wheel event with ctrlKey
// set, so either modifier counts on every platform and pinch keeps zooming.

// The elements the map libraries listen on. Mapbox GL leaves the class off maps
// created with `interactive: false`, which never zoom.
export const MAPBOX_WHEEL_SURFACE = ".mapboxgl-interactive"
export const REACT_FLOW_WHEEL_SURFACE = ".react-flow"

const HINT_MS = 1500
const HINT_CLASS =
  "pointer-events-none absolute left-1/2 top-1/2 z-40 -translate-x-1/2 -translate-y-1/2 whitespace-nowrap rounded-sr-control border border-sr-line bg-sr-surface/95 px-3 py-1.5 text-sm font-semibold text-sr-ink shadow-lg transition-opacity duration-300"

export function wheelZoomAllowed(event) {
  return Boolean(event.ctrlKey || event.metaKey)
}

function hintText() {
  const modifier = /Mac|iPhone|iPad/.test(navigator.userAgent) ? "⌘" : "Ctrl"
  return `Hold ${modifier} and scroll to zoom`
}

/** A short-lived note shown over a map. The host element must be positioned. */
export function createWheelZoomHint() {
  let node = null
  let timer = null

  return {
    show(host) {
      if (!node) {
        node = document.createElement("div")
        node.className = HINT_CLASS
        node.setAttribute("role", "status")
        node.textContent = hintText()
      }
      if (node.parentElement !== host) host.appendChild(node)
      node.style.opacity = "1"
      clearTimeout(timer)
      timer = setTimeout(() => {node.style.opacity = "0"}, HINT_MS)
    },
    remove() {
      clearTimeout(timer)
      node?.remove()
      node = null
    },
  }
}

/**
 * Hides unmodified wheel events from the map libraries inside `container`.
 *
 * deck.gl, Mapbox GL and React Flow listen for `wheel` in the bubble phase on
 * the canvas or a wrapper around it. A capture listener on an ancestor runs
 * first, so stopping the event there keeps them from zooming, and because the
 * event is not cancelled the browser still scrolls the page.
 *
 * `surfaces` selects the zoomable elements; wheel events elsewhere in the
 * container (panels, lists) are left alone. Returns a cleanup function.
 */
export function installWheelZoomGate(container, surfaces) {
  const hint = createWheelZoomHint()
  const onWheel = event => {
    if (wheelZoomAllowed(event)) return
    const surface = event.target.closest(surfaces)
    if (!surface) return
    event.stopImmediatePropagation()
    hint.show(surface.parentElement)
  }
  container.addEventListener("wheel", onWheel, {capture: true, passive: true})

  return () => {
    container.removeEventListener("wheel", onWheel, {capture: true})
    hint.remove()
  }
}
