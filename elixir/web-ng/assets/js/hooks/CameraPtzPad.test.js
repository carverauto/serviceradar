// @vitest-environment happy-dom
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import CameraPtzPad from "./CameraPtzPad"

const LEFT = {pan: -50, tilt: 0, zoom: 0}
const UP = {pan: 0, tilt: 50, zoom: 0}

let hook
let pushed

function mountPad() {
  document.body.innerHTML = `
    <div id="pad" tabindex="0">
      <button id="left" data-ptz-move data-pan="-1" data-tilt="0" data-zoom="0"></button>
      <button id="up" data-ptz-move data-pan="0" data-tilt="1" data-zoom="0"></button>
      <button id="zoom-in" data-ptz-move data-pan="0" data-tilt="0" data-zoom="1"></button>
      <button id="home" data-ptz-home></button>
      <input id="speed" type="range" min="1" max="3" value="2" data-ptz-speed>
    </div>
    <button id="outside"></button>`
  pushed = []
  const el = document.querySelector("#pad")
  el.setPointerCapture = vi.fn()
  hook = {...CameraPtzPad, el, pushEvent: (event, payload) => pushed.push([event, payload])}
  hook.mounted()
}

const el = (id) => document.getElementById(id)
const fire = (target, type, fields = {}) =>
  target.dispatchEvent(Object.assign(new Event(type, {bubbles: true, cancelable: true}), fields))
const pointer = (target, type, fields = {}) => fire(target, type, {pointerId: 7, button: 0, ...fields})
const key = (target, type, name, fields = {}) => fire(target, type, {key: name, code: name, repeat: false, ...fields})
const events = () => pushed.map(([event]) => event)
const moves = () => pushed.filter(([event]) => event === "ptz_move").map(([, payload]) => payload)

function slideTo(id) {
  document.elementFromPoint = () => el(id)
  pointer(el("pad"), "pointermove")
}

describe("CameraPtzPad", () => {
  beforeEach(() => {
    vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval", "Date", "performance"]})
    mountPad()
  })

  afterEach(() => {
    hook.destroyed()
    vi.useRealTimers()
  })

  it("sends one move for a press and confirms it every 250 ms until release", () => {
    pointer(el("left"), "pointerdown")
    const [{hold_id: holdId, ...speeds}] = moves()
    expect(speeds).toEqual(LEFT)

    vi.advanceTimersByTime(1000)
    expect(pushed.slice(1)).toEqual(Array(4).fill(["ptz_hold", {hold_id: holdId}]))

    pointer(el("pad"), "pointerup")
    vi.advanceTimersByTime(1000)
    expect(events()).toEqual(["ptz_move", "ptz_hold", "ptz_hold", "ptz_hold", "ptz_hold", "ptz_stop"])

    pointer(el("left"), "pointerdown")
    expect(moves()[1].hold_id).not.toBe(holdId)
  })

  it.each([
    ["pointerup", () => pointer(el("pad"), "pointerup")],
    ["pointercancel", () => pointer(el("pad"), "pointercancel")],
    ["lostpointercapture", () => pointer(el("pad"), "lostpointercapture")],
    ["window blur", () => fire(window, "blur")],
    ["Escape", () => key(el("pad"), "keydown", "Escape")],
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
    pointer(el("left"), "pointerdown")
    release()
    release()
    vi.advanceTimersByTime(1000)
    expect(events()).toEqual(["ptz_move", "ptz_stop"])
  })

  it("keeps a press through a server render that replaces the pressed button", () => {
    pointer(el("left"), "pointerdown")
    el("left").replaceWith(el("left").cloneNode(true))
    hook.updated()

    vi.advanceTimersByTime(250)
    expect(events()).toEqual(["ptz_move", "ptz_hold"])
    expect(el("pad").setPointerCapture).toHaveBeenCalledWith(7)
  })

  it("changes direction at most ten times a second, keeping the latest, in the same hold", () => {
    pointer(el("left"), "pointerdown")
    slideTo("zoom-in")
    slideTo("up")
    expect(moves()).toHaveLength(1)

    vi.advanceTimersByTime(99)
    expect(moves()).toHaveLength(1)
    vi.advanceTimersByTime(1)
    const holdId = moves()[0].hold_id
    expect(moves()).toEqual([
      {hold_id: holdId, ...LEFT},
      {hold_id: holdId, ...UP},
    ])
  })

  it("stops at once and drops a direction change that was still waiting", () => {
    pointer(el("left"), "pointerdown")
    slideTo("up")
    pointer(el("pad"), "pointerup")
    expect(events()).toEqual(["ptz_move", "ptz_stop"])

    vi.advanceTimersByTime(1000)
    expect(events()).toEqual(["ptz_move", "ptz_stop"])
  })

  it("applies a new speed to a running hold", () => {
    pointer(el("left"), "pointerdown")
    vi.advanceTimersByTime(100)
    el("speed").value = "3"
    fire(el("speed"), "input")
    expect(moves().map(({pan}) => pan)).toEqual([-50, -100])
  })

  it("combines held keys, ignores key repeat, and stops when the last is released", () => {
    key(el("pad"), "keydown", "ArrowLeft")
    key(el("pad"), "keydown", "ArrowLeft", {repeat: true})
    vi.advanceTimersByTime(100)
    key(el("pad"), "keydown", "ArrowUp")
    vi.advanceTimersByTime(100)
    key(el("pad"), "keyup", "ArrowLeft")
    expect(moves().map(({pan, tilt}) => [pan, tilt])).toEqual([
      [-50, 0],
      [-50, 50],
      [0, 50],
    ])

    key(el("pad"), "keyup", "ArrowUp")
    expect(events().at(-1)).toBe("ptz_stop")
  })

  it("holds a focused button with Space and zooms with +", () => {
    key(el("left"), "keydown", " ", {code: "Space"})
    key(el("left"), "keyup", " ", {code: "Space"})
    vi.advanceTimersByTime(100)
    key(el("pad"), "keydown", "+", {code: "Equal"})
    // Shift was let go first, so the same key comes up as another character.
    key(el("pad"), "keyup", "=", {code: "Equal"})

    expect(moves().map(({pan, zoom}) => [pan, zoom])).toEqual([
      [-50, 0],
      [0, 50],
    ])
    expect(events()).toEqual(["ptz_move", "ptz_stop", "ptz_move", "ptz_stop"])
  })

  it("releases held keys when focus leaves the pad", () => {
    key(el("left"), "keydown", "ArrowLeft")
    fire(el("left"), "focusout", {relatedTarget: el("up")})
    expect(events()).toEqual(["ptz_move"])
    fire(el("left"), "focusout", {relatedTarget: el("outside")})
    expect(events()).toEqual(["ptz_move", "ptz_stop"])
  })

  it.each([
    ["a key pressed elsewhere", () => key(el("outside"), "keydown", "ArrowLeft")],
    ["an arrow on the speed slider", () => key(el("speed"), "keydown", "ArrowLeft")],
    ["a browser shortcut", () => key(el("pad"), "keydown", "-", {metaKey: true})],
    ["a direction this camera lacks", () => key(el("pad"), "keydown", "ArrowRight")],
    ["the right mouse button", () => pointer(el("left"), "pointerdown", {button: 2})],
    [
      "a disabled button",
      () => {
        el("left").disabled = true
        pointer(el("left"), "pointerdown")
        key(el("pad"), "keydown", "ArrowLeft")
      },
    ],
  ])("does not move the camera for %s", (_input, press) => {
    press()
    vi.advanceTimersByTime(1000)
    expect(pushed).toEqual([])
  })

  it("goes home with H", () => {
    const clicked = vi.fn()
    el("home").addEventListener("click", clicked)
    key(el("pad"), "keydown", "h")
    expect(clicked).toHaveBeenCalledTimes(1)
  })
})
