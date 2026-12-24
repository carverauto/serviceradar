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
    const gamepads = [...(navigator.getGamepads?.() ?? [])].filter((gamepad) => gamepad?.connected && gamepad.axes.length > 0)

    const released = new Map()
    for (const {index, id} of gamepads) {
      const before = this.released.get(index)
      released.set(index, before?.id === id ? before : {id, controls: new Set()})
    }
    this.released = released

    for (const gamepad of gamepads) {
      state.connected ??= gamepad.id.replace(/\s*\(.*$/, "") || "Joystick"
      const {controls} = released.get(gamepad.index)
      const moved = (control, resting) => {
        if (resting) controls.add(control)
        return !resting && controls.has(control)
      }

      const {positions: [x, y, zoom], home, presets} = layout(gamepad)
      if (moved("stick", Math.hypot(x, y) <= DEAD_ZONE)) Object.assign(state, {x, y})
      if (moved("zoom", Math.abs(zoom) <= DEAD_ZONE)) state.zoom = zoom

      gamepad.buttons.forEach(({pressed}, index) => {
        const button = `button ${index}`
        if (!moved(button, !pressed)) return
        controls.delete(button)
        if (index === home) state.pressed.push("home")
        else if (index < presets) state.pressed.push(index)
      })
    }
    return state
  }
}
