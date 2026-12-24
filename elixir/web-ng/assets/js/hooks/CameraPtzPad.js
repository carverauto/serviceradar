import {Gamepads} from "../lib/camera_ptz/gamepads"
import {axisSpeed, stickSpeeds} from "../lib/camera_ptz/stick"

// While a stick, the zoom lever or a key is held the camera moves, and this
// timer's confirmations keep it moving. The agent stops the camera about a second
// after they end, so they must come from the browser and never from the server.
const HOLD_MS = 250
const CHANGE_MS = 100
// Browsers do not announce a moved joystick, so it has to be read.
const GAMEPAD_MS = 30
const KEY_SPEED = 50
const FAST_KEY_SPEED = 100
const AXES = ["pan", "tilt", "zoom"]
const STILL = {pan: 0, tilt: 0, zoom: 0}

// By position on the keyboard, so that they form the same cross on every layout.
// These work anywhere on the page.
const PAGE_KEYS = {
  KeyW: {tilt: 1},
  KeyA: {pan: -1},
  KeyS: {tilt: -1},
  KeyD: {pan: 1},
  KeyE: {zoom: 1},
  KeyQ: {zoom: -1},
}

// These scroll the page or move the timeline, so they need focus on the pad.
const PAD_KEYS = {
  ArrowLeft: {pan: -1},
  ArrowRight: {pan: 1},
  ArrowUp: {tilt: 1},
  ArrowDown: {tilt: -1},
  "+": {zoom: 1},
  "=": {zoom: 1},
  "-": {zoom: -1},
  _: {zoom: -1},
}

const TYPING = "input, textarea, select, [contenteditable], [role=textbox], [role=combobox], [role=listbox], [role=menu]"
const OPEN_DIALOG = "dialog[open], [aria-modal=true]"

let holds = 0

function same(a, b) {
  return AXES.every((axis) => a?.[axis] === b?.[axis])
}

// The controls of the live camera page. What is held is kept here and not on the
// elements, because the server may render them again meanwhile.
export default {
  mounted() {
    this.stick = this.el.querySelector("[data-ptz-stick]")
    this.lever = this.el.querySelector("[data-ptz-zoom]")
    // What each held key asks for as a direction, and each pointer as speeds.
    this.gamepads = new Gamepads()
    this.keys = new Map()
    this.pointers = new Map()
    this.fast = false
    this.holdId = null
    this.nextMoveAt = 0

    this.el.addEventListener("pointerdown", (event) => this.pointerDown(event))
    this.el.addEventListener("pointermove", (event) => this.pointerMove(event))
    for (const name of ["pointerup", "pointercancel", "lostpointercapture"]) {
      this.el.addEventListener(name, (event) => {
        if (this.pointers.delete(event.pointerId)) this.apply()
      })
    }
    this.el.addEventListener("contextmenu", (event) => event.preventDefault())
    this.el.addEventListener("focusout", (event) => {
      if (!this.el.contains(event.relatedTarget)) this.liftKeys()
    })

    this.listeners = [
      [window, "keydown", (event) => this.keyDown(event)],
      [window, "keyup", (event) => this.keyUp(event)],
      [window, "blur", () => this.releaseAll()],
      [window, "gamepadconnected", () => this.watchGamepads()],
      [
        document,
        "visibilitychange",
        () => {
          if (document.visibilityState === "hidden") this.releaseAll()
        },
      ],
    ]
    for (const [target, name, listener] of this.listeners) target.addEventListener(name, listener)
    // One that was used on an earlier page is not announced again.
    this.watchGamepads()
  },

  updated() {
    if (this.disabled()) this.releaseAll()
  },

  // The server ends the session itself; a press must not resume on reconnect.
  disconnected() {
    this.releaseAll()
  },

  destroyed() {
    clearInterval(this.gamepadTimer)
    this.releaseAll()
    for (const [target, name, listener] of this.listeners) target.removeEventListener(name, listener)
  },

  disabled() {
    return this.el.dataset.disabled === "true"
  },

  pointerDown(event) {
    const control = [this.stick, this.lever].find((element) => element?.contains(event.target))
    if (!control || event.button !== 0 || this.disabled()) return
    // One hand on each: a second finger on the same control is ignored.
    if ([...this.pointers.values()].some((held) => held.control === control)) return
    control.setPointerCapture(event.pointerId)
    this.el.focus({preventScroll: true, focusVisible: false})
    this.pointers.set(event.pointerId, {control})
    this.pointerMove(event)
  },

  pointerMove(event) {
    const held = this.pointers.get(event.pointerId)
    if (!held) return
    const {left, top, width, height} = held.control.getBoundingClientRect()
    // Full speed is where the knob meets the edge, so that it stays under the pointer.
    const travel = (height - (held.control.querySelector("[data-ptz-knob]")?.offsetHeight ?? 0)) / 2
    const x = held.control === this.stick ? (event.clientX - left - width / 2) / travel : 0
    const y = (top + height / 2 - event.clientY) / travel
    const beyond = Math.max(1, Math.hypot(x, y))
    held.position = {x: x / beyond, y: y / beyond}
    held.speeds = held.control === this.stick ? stickSpeeds(x, y) : {zoom: axisSpeed(y)}
    this.apply()
  },

  keyDown(event) {
    // A browser shortcut; its key release may never arrive.
    if (event.ctrlKey || event.metaKey || event.altKey) return this.liftKeys()
    if (event.key === "Escape") return this.releaseAll()
    if (this.disabled() || event.target.closest?.(TYPING) || document.querySelector(OPEN_DIALOG)) return

    this.fast = event.shiftKey === true
    const direction = this.keyDirection(event)
    const home = this.onPad(event) && event.code === "KeyH" && this.el.querySelector("[data-ptz-home]")
    if (direction || home) event.preventDefault()
    if (home && !event.repeat) home.click()
    if (direction && !event.repeat) this.keys.set(event.code, direction)
    this.apply()
  },

  keyUp(event) {
    this.fast = event.shiftKey === true
    this.keys.delete(event.code)
    this.apply()
  },

  watchGamepads() {
    clearInterval(this.gamepadTimer)
    this.gamepadTimer = setInterval(() => this.readGamepads(), GAMEPAD_MS)
  },

  readGamepads() {
    // Another window or a disabled pad must not move the camera.
    if (this.disabled() || !document.hasFocus()) this.gamepads.rest()
    const {connected, x, y, zoom, pressed} = this.gamepads.read()
    if (!connected) clearInterval(this.gamepadTimer)
    const name = this.el.querySelector("[data-ptz-gamepad]")
    if (name) name.textContent = connected ? `${connected} connected` : ""

    this.pointers.delete("gamepad stick")
    this.pointers.delete("gamepad lever")
    const {pan, tilt} = stickSpeeds(x, y)
    if (this.stick && (pan || tilt)) {
      this.pointers.set("gamepad stick", {control: this.stick, position: {x, y}, speeds: {pan, tilt}})
    }
    if (this.lever && axisSpeed(zoom)) {
      this.pointers.set("gamepad lever", {control: this.lever, position: {x: 0, y: zoom}, speeds: {zoom: axisSpeed(zoom)}})
    }
    pressed.forEach((button) => this.pressButton(button))
    this.apply()
  },

  // A page that does not know the camera's presets offers to take control instead,
  // which makes the camera name them.
  pressButton(button) {
    const target = button === "home" ? "[data-ptz-home]" : `[data-ptz-preset="${button}"], [data-ptz-take]`
    this.el.querySelector(target)?.click()
  },

  onPad(event) {
    return this.el.contains(event.target)
  },

  // Null for a key that means nothing here or that this camera cannot follow.
  keyDirection(event) {
    const direction = PAGE_KEYS[event.code] ?? (this.onPad(event) ? PAD_KEYS[event.key] : null)
    return direction && (direction.zoom ? this.lever : this.stick) ? direction : null
  },

  liftKeys() {
    this.keys.clear()
    this.apply()
  },

  releaseAll() {
    this.gamepads.rest()
    this.pointers.clear()
    this.liftKeys()
  },

  // What the held keys ask for together.
  keySpeeds() {
    const total = {...STILL}
    for (const direction of this.keys.values()) {
      for (const axis of AXES) total[axis] += direction[axis] ?? 0
    }
    const keySpeed = this.fast ? FAST_KEY_SPEED : KEY_SPEED
    for (const axis of AXES) total[axis] = Math.sign(total[axis]) * keySpeed + 0
    return total
  },

  // Everything held together.
  speeds() {
    const total = this.keySpeeds()
    for (const {speeds} of this.pointers.values()) {
      for (const axis of AXES) total[axis] = Math.max(-100, Math.min(100, total[axis] + (speeds[axis] ?? 0)))
    }
    return total
  },

  apply() {
    const speeds = this.speeds()
    this.showKnobs()
    if (same(speeds, STILL)) return this.stop()

    if (!this.holdId) {
      holds += 1
      this.holdId = `${Date.now().toString(36)}-${holds}`
      this.sent = null
      this.holdTimer = setInterval(() => this.push("ptz_hold", {hold_id: this.holdId}), HOLD_MS)
    }

    this.next = speeds
    if (this.moveTimer) return
    const wait = this.nextMoveAt - performance.now()
    if (wait > 0) this.moveTimer = setTimeout(() => this.sendMove(), wait)
    else this.sendMove()
  },

  // A knob without a pointer on it follows the keys, so that the operator sees
  // what the camera was told.
  showKnobs() {
    const {pan, tilt, zoom} = this.keySpeeds()
    this.showKnob(this.stick, {x: pan / 100, y: tilt / 100})
    this.showKnob(this.lever, {x: 0, y: zoom / 100})
  },

  showKnob(control, keys) {
    const held = [...this.pointers.values()].find((pointer) => pointer.control === control)
    const {x, y} = held?.position ?? keys
    const beyond = Math.max(1, Math.hypot(x, y))
    control?.style.setProperty("--ptz-x", String(x / beyond))
    control?.style.setProperty("--ptz-y", String(-y / beyond))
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
