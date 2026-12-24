// @vitest-environment happy-dom
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import CameraPtzPad from "./CameraPtzPad"

const BOX = {left: 0, top: 0, width: 100, height: 100}

let hook
let pushed

function mountPad({stick = true, zoom = true} = {}) {
  document.body.innerHTML = `
    <div id="pad" tabindex="0">
      ${stick ? '<div id="stick" data-ptz-stick><span id="knob" data-ptz-knob></span></div>' : ""}
      ${zoom ? '<div id="lever" data-ptz-zoom><span data-ptz-knob></span></div>' : ""}
      <button id="home" data-ptz-home></button>
      <button id="preset" data-ptz-preset="0"></button>
    </div>
    <input id="search">
    <button id="outside"></button>
    <dialog id="dialog"></dialog>`
  for (const control of document.querySelectorAll("#stick, #lever")) {
    control.setPointerCapture = vi.fn()
    control.getBoundingClientRect = () => BOX
  }
  pushed = []
  hook = {...CameraPtzPad, el: document.querySelector("#pad"), pushEvent: (event, payload) => pushed.push([event, payload])}
  hook.mounted()
}

const el = (id) => document.getElementById(id)
const fire = (target, type, fields = {}) =>
  target.dispatchEvent(Object.assign(new Event(type, {bubbles: true, cancelable: true}), fields))
// Positions run from -1 to 1, right and up, over a control 100 pixels wide.
const pointer = (id, type, x = 0, y = 0, fields = {}) =>
  fire(el(id), type, {pointerId: 7, button: 0, clientX: 50 + 50 * x, clientY: 50 - 50 * y, ...fields})
const key = (id, type, code, fields = {}) =>
  fire(id === "body" ? document.body : el(id), type, {key: code, code, repeat: false, shiftKey: false, ...fields})
const events = () => pushed.map(([event]) => event)
const moves = () =>
  pushed.filter(([event]) => event === "ptz_move").map(([, {pan, tilt, zoom}]) => [pan, tilt, zoom])
const knob = () => ["--ptz-x", "--ptz-y"].map((name) => Number(el("stick").style.getPropertyValue(name)))

describe("CameraPtzPad", () => {
  beforeEach(() => {
    vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval", "Date", "performance"]})
    mountPad()
  })

  afterEach(() => {
    hook.destroyed()
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("sends one move for a held stick and confirms it every 250 ms until release", () => {
    pointer("stick", "pointerdown", -1, 0)
    expect(moves()).toEqual([[-100, 0, 0]])
    const holdId = pushed[0][1].hold_id

    vi.advanceTimersByTime(1000)
    expect(pushed.slice(1)).toEqual(Array(4).fill(["ptz_hold", {hold_id: holdId}]))

    pointer("stick", "pointerup")
    vi.advanceTimersByTime(1000)
    expect(events()).toEqual(["ptz_move", "ptz_hold", "ptz_hold", "ptz_hold", "ptz_hold", "ptz_stop"])

    pointer("stick", "pointerdown", -1, 0)
    expect(pushed.at(-1)[1].hold_id).not.toBe(holdId)
  })

  it("goes faster the further the stick is pushed, in the same hold", () => {
    pointer("stick", "pointerdown", 0, 0.5)
    vi.advanceTimersByTime(100)
    pointer("stick", "pointermove", 0, 1)

    const [[, slow], [, fast]] = moves()
    expect(slow).toBeGreaterThan(0)
    expect(slow).toBeLessThan(fast)
    expect(fast).toBe(100)
    expect(new Set(pushed.map(([, {hold_id: holdId}]) => holdId)).size).toBe(1)
  })

  it("stops the camera when the stick is dragged back to its middle", () => {
    pointer("stick", "pointerdown", 1, 0)
    pointer("stick", "pointermove", 0, 0)
    expect(events()).toEqual(["ptz_move", "ptz_stop"])
  })

  it("zooms with the lever while another finger holds the stick", () => {
    pointer("stick", "pointerdown", 1, 0)
    vi.advanceTimersByTime(100)
    pointer("lever", "pointerdown", 0, 1, {pointerId: 8})
    vi.advanceTimersByTime(100)
    pointer("stick", "pointerup")
    expect(moves()).toEqual([
      [100, 0, 0],
      [100, 0, 100],
      [0, 0, 100],
    ])

    pointer("lever", "pointerup", 0, 0, {pointerId: 8})
    expect(events().at(-1)).toBe("ptz_stop")
  })

  it.each([
    ["pointerup", () => pointer("stick", "pointerup")],
    ["pointercancel", () => pointer("stick", "pointercancel")],
    ["lostpointercapture", () => pointer("stick", "lostpointercapture")],
    ["window blur", () => fire(window, "blur")],
    ["Escape", () => key("pad", "keydown", "Escape")],
    [
      "a hidden page",
      () => {
        const visibility = vi.spyOn(document, "visibilityState", "get").mockReturnValue("hidden")
        fire(document, "visibilitychange")
        visibility.mockRestore()
      },
    ],
    ["removal", () => hook.destroyed()],
    ["a lost connection", () => hook.disconnected()],
    [
      "a pad the server disabled",
      () => {
        el("pad").dataset.disabled = "true"
        hook.updated()
      },
    ],
  ])("stops once on %s and sends nothing afterwards", (_cause, release) => {
    pointer("stick", "pointerdown", -1, 0)
    release()
    release()
    vi.advanceTimersByTime(1000)
    expect(events()).toEqual(["ptz_move", "ptz_stop"])
  })

  it("changes the move at most ten times a second, keeping the latest", () => {
    pointer("stick", "pointerdown", -1, 0)
    pointer("stick", "pointermove", 1, 0)
    pointer("stick", "pointermove", 0, 1)

    vi.advanceTimersByTime(99)
    expect(moves()).toHaveLength(1)
    vi.advanceTimersByTime(1)
    expect(moves()).toEqual([
      [-100, 0, 0],
      [0, 100, 0],
    ])
  })

  it("stops at once and drops a change that was still waiting", () => {
    pointer("stick", "pointerdown", -1, 0)
    pointer("stick", "pointermove", 0, 1)
    pointer("stick", "pointerup")
    vi.advanceTimersByTime(1000)
    expect(events()).toEqual(["ptz_move", "ptz_stop"])
  })

  it("moves with WASD from anywhere on the page, together and at full speed with Shift", () => {
    key("body", "keydown", "KeyW")
    key("body", "keydown", "KeyW", {repeat: true})
    vi.advanceTimersByTime(100)
    key("body", "keydown", "KeyA")
    vi.advanceTimersByTime(100)
    key("body", "keydown", "ShiftLeft", {shiftKey: true})
    vi.advanceTimersByTime(100)
    key("body", "keyup", "KeyW", {shiftKey: true})
    vi.advanceTimersByTime(100)
    key("body", "keyup", "ShiftLeft")
    expect(moves()).toEqual([
      [0, 50, 0],
      [-50, 50, 0],
      [-100, 100, 0],
      [-100, 0, 0],
      [-50, 0, 0],
    ])

    key("body", "keyup", "KeyA")
    expect(events().at(-1)).toBe("ptz_stop")
  })

  it("zooms with E and Q", () => {
    key("body", "keydown", "KeyE")
    key("body", "keyup", "KeyE")
    vi.advanceTimersByTime(100)
    key("body", "keydown", "KeyQ")
    expect(moves()).toEqual([
      [0, 0, 50],
      [0, 0, -50],
    ])
  })

  it("follows arrows, plus and H only while the pad has focus", () => {
    const home = vi.fn()
    el("home").addEventListener("click", home)
    for (const [code, name] of [["ArrowLeft", "ArrowLeft"], ["Equal", "+"], ["KeyH", "h"]]) {
      key("outside", "keydown", code, {key: name})
      key("outside", "keyup", code, {key: name})
    }
    expect(pushed).toEqual([])
    expect(home).not.toHaveBeenCalled()

    key("pad", "keydown", "ArrowLeft")
    key("pad", "keyup", "ArrowLeft")
    vi.advanceTimersByTime(100)
    key("pad", "keydown", "Equal", {key: "+"})
    // Shift was let go first, so the same key comes up as another character.
    key("pad", "keyup", "Equal", {key: "="})
    key("pad", "keydown", "KeyH", {key: "h"})
    expect(moves()).toEqual([
      [-50, 0, 0],
      [0, 0, 50],
    ])
    expect(events().at(-1)).toBe("ptz_stop")
    expect(home).toHaveBeenCalledTimes(1)
  })

  it("releases held keys when focus leaves the pad", () => {
    key("pad", "keydown", "ArrowLeft")
    fire(el("pad"), "focusout", {relatedTarget: el("home")})
    expect(events()).toEqual(["ptz_move"])
    fire(el("pad"), "focusout", {relatedTarget: el("outside")})
    expect(events()).toEqual(["ptz_move", "ptz_stop"])
  })

  it.each([
    ["typing in a field", () => key("search", "keydown", "KeyW")],
    ["a browser shortcut", () => key("body", "keydown", "KeyA", {metaKey: true})],
    [
      "a key while a dialog is open",
      () => {
        el("dialog").setAttribute("open", "")
        key("body", "keydown", "KeyW")
      },
    ],
    ["the right mouse button", () => pointer("stick", "pointerdown", 1, 0, {button: 2})],
    [
      "a disabled pad",
      () => {
        el("pad").dataset.disabled = "true"
        pointer("stick", "pointerdown", 1, 0)
        key("body", "keydown", "KeyW")
      },
    ],
  ])("does not move the camera for %s", (_input, press) => {
    press()
    vi.advanceTimersByTime(1000)
    expect(pushed).toEqual([])
  })

  it("ignores keys for what the camera cannot do", () => {
    hook.destroyed()
    mountPad({stick: false})
    key("body", "keydown", "KeyW")
    expect(pushed).toEqual([])
    key("body", "keydown", "KeyE")
    expect(moves()).toEqual([[0, 0, 50]])
  })

  it("shows the knob under the pointer, where the keys push it, and in the middle at rest", () => {
    pointer("stick", "pointerdown", 0.5, 0.5)
    expect(knob()).toEqual([0.5, -0.5])
    pointer("stick", "pointermove", 0, 9)
    expect(knob()).toEqual([0, -1])
    pointer("stick", "pointerup")
    expect(knob().map(Math.abs)).toEqual([0, 0])

    key("body", "keydown", "KeyD")
    expect(knob().map(Math.abs)).toEqual([0.5, 0])
  })

  describe("with a joystick", () => {
    let gamepad
    let focused

    // One read of the joystick.
    const push = (axes, pressed = false) => {
      Object.assign(gamepad, {axes, buttons: [{pressed, value: Number(pressed)}]})
      vi.advanceTimersByTime(30)
    }

    beforeEach(() => {
      focused = true
      gamepad = {id: "Example Joystick", index: 0, connected: true, mapping: "", axes: [0, 0, 0], buttons: []}
      navigator.getGamepads = () => [gamepad]
      vi.spyOn(document, "hasFocus").mockImplementation(() => focused)
      fire(window, "gamepadconnected")
      push([0, 0, 0])
    })

    afterEach(() => delete navigator.getGamepads)

    it("pans, tilts and zooms together in one hold until it springs back", () => {
      push([1, 0, 0])
      vi.advanceTimersByTime(70)
      push([0, -1, 1])
      push([0, 0, 0])
      expect(moves()).toEqual([
        [100, 0, 0],
        [0, 100, 100],
      ])
      expect(events().at(-1)).toBe("ptz_stop")
    })

    it.each([
      ["the window loses focus", () => (focused = false), () => (focused = true)],
      ["the server disables the pad", () => (el("pad").dataset.disabled = "true"), () => (el("pad").dataset.disabled = "false")],
    ])("stops when %s and moves again only after it was let go", (_cause, leave, comeBack) => {
      push([1, 0, 0])
      leave()
      push([1, 0, 0])
      expect(events()).toEqual(["ptz_move", "ptz_stop"])
      comeBack()
      push([1, 0, 0])
      expect(events()).toEqual(["ptz_move", "ptz_stop"])
      push([0, 0, 0])
      push([1, 0, 0])
      vi.advanceTimersByTime(100)
      expect(events().filter((event) => event === "ptz_move")).toHaveLength(2)
    })

    it("stops when it is unplugged", () => {
      push([1, 0, 0])
      gamepad = null
      vi.advanceTimersByTime(1000)
      expect(events()).toEqual(["ptz_move", "ptz_stop"])
    })

    it("goes to a preset with a button", () => {
      const preset = vi.fn()
      el("preset").addEventListener("click", preset)
      push([0, 0, 0], true)
      push([0, 0, 0], true)
      expect(preset).toHaveBeenCalledTimes(1)
    })
  })
})
