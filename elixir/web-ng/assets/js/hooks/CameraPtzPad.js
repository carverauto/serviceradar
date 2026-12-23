// Holds: while a direction or zoom control is pressed the camera moves, and this
// timer's confirmations keep it moving. The agent stops the camera about a second
// after they end, so they must come from the browser and never from the server.
const HOLD_MS = 250
const CHANGE_MS = 100
const SPEEDS = {1: 25, 2: 50, 3: 100}
const POINTER = "pointer"
const MOVE_SELECTOR = "[data-ptz-move]:not(:disabled)"

const KEYS = {
  ArrowLeft: {pan: -1, tilt: 0, zoom: 0},
  ArrowRight: {pan: 1, tilt: 0, zoom: 0},
  ArrowUp: {pan: 0, tilt: 1, zoom: 0},
  ArrowDown: {pan: 0, tilt: -1, zoom: 0},
  "+": {pan: 0, tilt: 0, zoom: 1},
  "=": {pan: 0, tilt: 0, zoom: 1},
  "-": {pan: 0, tilt: 0, zoom: -1},
  _: {pan: 0, tilt: 0, zoom: -1},
}

let holds = 0

function buttonDirection({dataset}) {
  return {pan: Number(dataset.pan), tilt: Number(dataset.tilt), zoom: Number(dataset.zoom)}
}

function same(a, b) {
  return a?.pan === b?.pan && a?.tilt === b?.tilt && a?.zoom === b?.zoom
}

// The pad of the live camera page. What is pressed is kept here and not on the
// buttons, because the server may render them again during a press.
export default {
  mounted() {
    this.pressed = new Map()
    this.holdId = null
    this.nextMoveAt = 0

    this.el.addEventListener("pointerdown", (event) => this.pointerDown(event))
    this.el.addEventListener("pointermove", (event) => this.pointerMove(event))
    for (const name of ["pointerup", "pointercancel", "lostpointercapture"]) {
      this.el.addEventListener(name, (event) => {
        if (event.pointerId === this.pointerId) this.lift(POINTER)
      })
    }
    this.el.addEventListener("contextmenu", (event) => event.preventDefault())
    this.el.addEventListener("keydown", (event) => this.keyDown(event))
    this.el.addEventListener("keyup", (event) => this.lift(event.code || event.key))
    this.el.addEventListener("focusout", (event) => {
      if (!this.el.contains(event.relatedTarget)) this.liftKeys()
    })
    this.el.addEventListener("input", () => this.apply())

    this.onBlur = () => this.releaseAll()
    this.onVisibility = () => {
      if (document.visibilityState === "hidden") this.releaseAll()
    }
    window.addEventListener("blur", this.onBlur)
    document.addEventListener("visibilitychange", this.onVisibility)
  },

  updated() {
    if (this.el.dataset.disabled === "true") this.releaseAll()
  },

  // The server ends the session itself; a press must not resume on reconnect.
  disconnected() {
    this.releaseAll()
  },

  destroyed() {
    this.releaseAll()
    window.removeEventListener("blur", this.onBlur)
    document.removeEventListener("visibilitychange", this.onVisibility)
  },

  pointerDown(event) {
    const button = event.target.closest(MOVE_SELECTOR)
    if (!button || event.button !== 0 || this.pressed.has(POINTER)) return
    this.pointerId = event.pointerId
    this.el.setPointerCapture(event.pointerId)
    this.el.focus({preventScroll: true})
    this.press(POINTER, buttonDirection(button))
  },

  // Sliding onto another button changes direction without a stop in between.
  pointerMove(event) {
    if (event.pointerId !== this.pointerId || !this.pressed.has(POINTER)) return
    const button = document.elementFromPoint(event.clientX, event.clientY)?.closest(MOVE_SELECTOR)
    if (button && this.el.contains(button)) this.press(POINTER, buttonDirection(button))
  },

  keyDown(event) {
    // A browser shortcut; its key release may never arrive.
    if (event.ctrlKey || event.metaKey || event.altKey) return this.liftKeys()
    if (event.key === "Escape") return this.releaseAll()
    // Arrow keys on the speed slider change the speed.
    if (event.target.matches("input")) return

    const direction = this.keyDirection(event)
    const home = event.key.toLowerCase() === "h" && this.el.querySelector("[data-ptz-home]")
    if (!direction && !home) return
    event.preventDefault()
    event.stopPropagation()
    if (event.repeat) return
    if (home) home.click()
    else this.press(event.code || event.key, direction)
  },

  keyDirection(event) {
    if (event.key === " " || event.key === "Enter") {
      const button = event.target.closest(MOVE_SELECTOR)
      return button && buttonDirection(button)
    }
    const direction = KEYS[event.key]
    // Only what the pad offers for this camera, and only while it is enabled.
    const buttons = Array.from(this.el.querySelectorAll(MOVE_SELECTOR), buttonDirection)
    return buttons.some((offered) => same(offered, direction)) ? direction : null
  },

  press(source, direction) {
    this.pressed.set(source, direction)
    this.apply()
  },

  lift(source) {
    if (this.pressed.delete(source)) this.apply()
  },

  liftKeys() {
    for (const source of [...this.pressed.keys()]) if (source !== POINTER) this.pressed.delete(source)
    this.apply()
  },

  releaseAll() {
    this.pressed.clear()
    this.apply()
  },

  // Everything pressed together, at the chosen speed; null when that is no movement.
  move() {
    const speed = SPEEDS[this.el.querySelector("[data-ptz-speed]")?.value] ?? SPEEDS[2]
    const total = {pan: 0, tilt: 0, zoom: 0}
    for (const direction of this.pressed.values()) {
      for (const axis of Object.keys(total)) total[axis] += direction[axis]
    }
    // Adding 0 turns -0 into 0.
    for (const axis of Object.keys(total)) total[axis] = Math.sign(total[axis]) * speed + 0
    return total.pan || total.tilt || total.zoom ? total : null
  },

  apply() {
    const move = this.move()
    if (!move) return this.stop()

    if (!this.holdId) {
      holds += 1
      this.holdId = `${Date.now().toString(36)}-${holds}`
      this.sent = null
      this.holdTimer = setInterval(() => this.push("ptz_hold", {hold_id: this.holdId}), HOLD_MS)
    }

    this.next = move
    if (this.moveTimer) return
    const wait = this.nextMoveAt - performance.now()
    if (wait > 0) this.moveTimer = setTimeout(() => this.sendMove(), wait)
    else this.sendMove()
  },

  sendMove() {
    this.moveTimer = null
    if (same(this.next, this.sent)) return
    this.sent = this.next
    this.nextMoveAt = performance.now() + CHANGE_MS
    this.push("ptz_move", {hold_id: this.holdId, ...this.sent})
  },

  stop() {
    if (!this.holdId) return
    clearInterval(this.holdTimer)
    clearTimeout(this.moveTimer)
    this.moveTimer = null
    this.holdId = null
    this.push("ptz_stop", {})
  },

  // With a callback, LiveView drops an event it cannot send instead of raising.
  push(event, payload) {
    this.pushEvent(event, payload, () => {})
  },
}
