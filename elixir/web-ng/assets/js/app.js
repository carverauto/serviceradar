// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import topbar from "../vendor/topbar"
import HookModules from "./hooks"
import {hooks as srHooks} from "../../../serviceradar_ui/priv/static/serviceradar_ui.js"
import {dashboardWindowPreferences} from "./hooks/DashboardWindowSelect"
import {registerGlobalWindowEvents, registerLiveReloadHelpers} from "./utils/window_events"

// Custom hooks. App hooks win when a name collides with the package.
const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  params: () => ({_csrf_token: csrfToken, dashboard_windows: dashboardWindowPreferences()}),
  hooks: {...srHooks, ...HookModules},
})

// Show a thin progress bar on live navigation and form submits.
topbar.config({
  barThickness: 2,
  barColors: {0: "#38BDF8", 1: "#22C55E"},
  className: "sr-page-loading-bar",
  shadowBlur: 0,
  shadowColor: "transparent",
})

let topbarFallbackTimer = null
const hideTopbar = () => {
  if (topbarFallbackTimer) {
    clearTimeout(topbarFallbackTimer)
    topbarFallbackTimer = null
  }

  topbar.hide()
}

window.addEventListener("phx:page-loading-start", _info => {
  hideTopbar()
  topbar.show(120)
  topbarFallbackTimer = setTimeout(() => topbar.hide(), 2500)
})
window.addEventListener("phx:page-loading-stop", _info => {
  hideTopbar()
  syncOpsTopbarOffset()
})
registerGlobalWindowEvents()

let opsTopbarObserver = null
let observedOpsTopbar = null
function syncOpsTopbarOffset() {
  const topbarEl = document.getElementById("ops-topbar")
  const shellEl = topbarEl?.closest(".sr-ops-shell")
  if (!topbarEl || !shellEl) return

  const updateOffset = () => {
    const height = Math.ceil(topbarEl.getBoundingClientRect().height)
    if (height > 0) {
      shellEl.style.setProperty("--sr-ops-topbar-offset", `${height}px`)
    }
  }

  updateOffset()

  if (typeof globalThis.ResizeObserver === "function" && observedOpsTopbar !== topbarEl) {
    opsTopbarObserver?.disconnect()
    observedOpsTopbar = topbarEl
    opsTopbarObserver = new globalThis.ResizeObserver(updateOffset)
    opsTopbarObserver.observe(topbarEl)
  }
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", syncOpsTopbarOffset, {once: true})
} else {
  syncOpsTopbarOffset()
}

document.addEventListener("submit", event => {
  const form = event.target
  if (!(form instanceof globalThis.HTMLFormElement) || !form.hasAttribute("data-disable-on-submit")) return
  if (form.dataset.submitting === "true") {
    event.preventDefault()
    return
  }

  form.dataset.submitting = "true"
  const submitter = event.submitter || form.querySelector("button[type='submit'], input[type='submit']")
  if (submitter instanceof globalThis.HTMLButtonElement || submitter instanceof globalThis.HTMLInputElement) {
    const label = submitter.dataset.submitLabel
    if (label) {
      if (submitter instanceof globalThis.HTMLInputElement) submitter.value = label
      else submitter.textContent = label
    }
    submitter.disabled = true
  }
})

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket
registerLiveReloadHelpers()
