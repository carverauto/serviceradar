// @vitest-environment happy-dom
import {beforeEach, describe, expect, it} from "vitest"

import {Gamepads} from "./gamepads"

let connected
let gamepads

const buttons = (count, held = {}) =>
  Array.from({length: count}, (_, index) => ({pressed: index in held, value: held[index] ?? 0}))
const xbox = (axes = [0, 0, 0, 0], held = {}) => ({
  id: "Example Controller (STANDARD GAMEPAD Vendor: 0000 Product: 0000)",
  index: 0,
  connected: true,
  mapping: "standard",
  axes,
  buttons: buttons(17, held),
})
const joystick = (axes = [0, 0, 0], held = {}) => ({
  id: "Example Joystick",
  index: 0,
  connected: true,
  mapping: "",
  axes,
  buttons: buttons(8, held),
})
const read = (...devices) => {
  connected = devices
  return gamepads.read()
}

describe("Gamepads", () => {
  beforeEach(() => {
    gamepads = new Gamepads()
    navigator.getGamepads = () => connected
  })

  it("reads nothing without a device", () => {
    expect(read(null, null)).toEqual({connected: null, x: 0, y: 0, zoom: 0, pressed: []})
  })

  it("reads the left stick of a controller, and zoom from its right stick and triggers", () => {
    expect(read(xbox()).connected).toBe("Example Controller")
    expect(read(xbox([0.5, -1, 0, 0]))).toMatchObject({x: 0.5, y: 1, zoom: 0})
    expect(read(xbox([0, 0, 0, -0.5])).zoom).toBe(0.5)
    expect(read(xbox(undefined, {7: 0.75})).zoom).toBe(0.75)
    expect(read(xbox(undefined, {6: 0.75})).zoom).toBe(-0.75)
  })

  it("reads zoom from the twist of a joystick", () => {
    read(joystick())
    expect(read(joystick([-0.5, 1, 0.75]))).toMatchObject({x: -0.5, y: -1, zoom: 0.75})

    gamepads.rest()
    // With a throttle at its end before the twist.
    read(joystick([0, 0, -1, 0, 0, 0]))
    expect(read(joystick([0, 0, -1, 0, 0, 0.75])).zoom).toBe(0.75)
  })

  it("ignores an axis until it has been in its middle", () => {
    expect(read(joystick([0, 0, -1])).zoom).toBe(0)
    read(joystick())
    expect(read(joystick([0, 0, -1])).zoom).toBe(-1)
    gamepads.rest()
    expect(read(joystick([0, 0, -1])).zoom).toBe(0)
  })

  it("lets an idle second device leave the first one's movement alone", () => {
    const idle = (axes) => ({...joystick(axes), id: "Second Joystick", index: 1})
    read(xbox(), idle([0.004, -0.004, -0.004]))
    expect(read(xbox([0.5, -1, 0, -0.5]), idle([0.004, -0.004, -0.004]))).toMatchObject({x: 0.5, y: 1, zoom: 0.5})
  })

  it("ignores a stick held slightly diagonally until it has been in its middle", () => {
    expect(read(joystick([0.1, -0.1, 0]))).toMatchObject({x: 0, y: 0})
    read(joystick())
    expect(read(joystick([0.1, -0.1, 0]))).toMatchObject({x: 0.1, y: 0.1})
  })

  it("starts over with a device that takes the place of another", () => {
    const other = (axes, held) => ({...joystick(axes, held), id: "Other Joystick"})
    read(joystick())
    expect(read(other([0, 0, -1], {2: 1}))).toMatchObject({zoom: 0, pressed: []})

    read(joystick())
    read()
    expect(read(joystick([0.5, 0, -1], {2: 1}))).toMatchObject({x: 0, zoom: 0, pressed: []})
  })

  it("reports a button once for each press", () => {
    // The press that makes the browser show the device.
    expect(read(joystick(undefined, {2: 1})).pressed).toEqual([])
    read(joystick())
    expect(read(joystick(undefined, {2: 1})).pressed).toEqual([2])
    expect(read(joystick(undefined, {2: 1})).pressed).toEqual([])
    read(joystick())
    expect(read(joystick(undefined, {2: 1})).pressed).toEqual([2])
  })

  it("maps four controller buttons to presets and Menu to home", () => {
    read(xbox())
    expect(read(xbox(undefined, {3: 1, 4: 1, 9: 1})).pressed).toEqual([3, "home"])
  })
})
