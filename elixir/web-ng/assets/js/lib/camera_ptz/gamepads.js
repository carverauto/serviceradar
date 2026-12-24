import {DEAD_ZONE} from "./stick"

// Buttons that go to the home position and to the first presets, and what the
// controls ask for as positions from -1 to 1, right, up and in.
//
// "standard" is the layout of game controllers. The rest are joysticks, whose
// axes browsers list as X, Y, Z, Rx, Ry, Rz. A twist is Rz, or Z on a joystick
// with three axes.
function layout({mapping, axes, buttons}) {
  if (mapping === "standard") {
    const [x, y, , zoom = 0] = axes
    const triggers = (buttons[7]?.value ?? 0) - (buttons[6]?.value ?? 0)
    return {positions: [x, -y, Math.max(-1, Math.min(1, triggers - zoom))], home: 9, presets: 4}
  }
  const [x, y = 0] = axes
  return {positions: [x, -y, axes[axes.length > 5 ? 5 : 2] ?? 0], home: null, presets: buttons.length}
}

/** Reads the joysticks and game controllers the browser offers the page. */
export class Gamepads {
  constructor() {
    this.rest()
  }

  /**
   * Ignores what is held now until it is let go. A throttle that rests at its end
   * therefore never moves the camera, and neither does a stick still pushed when
   * the operator comes back to the page.
   */
  rest() {
    this.released = new Map()
  }

  /**
   * The state now: `connected` is the name of a device or null, `x`, `y` and
   * `zoom` are positions from -1 to 1, and `pressed` has "home" or a preset's
   * index for each button pressed since the last read.
   */
  read() {
    const state = {connected: null, x: 0, y: 0, zoom: 0, pressed: []}
    for (const gamepad of navigator.getGamepads?.() ?? []) {
      if (!gamepad?.connected || gamepad.axes.length === 0) continue
      state.connected ??= gamepad.id.replace(/\s*\(.*$/, "") || "Joystick"

      const {positions, home, presets} = layout(gamepad)
      const [x, y, zoom] = positions.map((position, axis) => {
        const resting = Math.abs(position) < DEAD_ZONE
        return this.wasReleased(`${gamepad.index} axis ${axis}`, resting) ? position : 0
      })
      if (x || y) Object.assign(state, {x, y})
      if (zoom) state.zoom = zoom

      gamepad.buttons.forEach(({pressed}, index) => {
        const key = `${gamepad.index} button ${index}`
        if (!this.wasReleased(key, !pressed) || !pressed) return
        this.released.delete(key)
        if (index === home) state.pressed.push("home")
        else if (index < presets) state.pressed.push(index)
      })
    }
    return state
  }

  wasReleased(key, released) {
    if (released) this.released.set(key, true)
    return this.released.has(key)
  }
}
