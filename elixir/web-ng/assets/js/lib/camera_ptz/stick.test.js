import {describe, expect, it} from "vitest"

import {axisSpeed, stickSpeeds} from "./stick"

describe("camera stick", () => {
  it("does not move the camera from around its middle", () => {
    expect(stickSpeeds(0, 0)).toEqual({pan: 0, tilt: 0})
    expect(stickSpeeds(0.08, -0.08)).toEqual({pan: 0, tilt: 0})
    expect(axisSpeed(-0.1)).toBe(0)
  })

  it("reaches full speed at the edge and no more beyond it", () => {
    expect(stickSpeeds(1, 0)).toEqual({pan: 100, tilt: 0})
    expect(stickSpeeds(0, -3)).toEqual({pan: 0, tilt: -100})
    expect(axisSpeed(-1)).toBe(-100)
  })

  it("keeps the direction and is no faster on a diagonal", () => {
    const {pan, tilt} = stickSpeeds(-5, 5)
    expect(pan).toBe(-tilt)
    expect(Math.hypot(pan, tilt)).toBeGreaterThan(99)
    expect(Math.hypot(pan, tilt)).toBeLessThan(101)
  })

  it("speeds up slowly at first", () => {
    expect(axisSpeed(0.13)).toBe(1)
    expect(axisSpeed(0.5)).toBeLessThan(25)
    expect(axisSpeed(0.9)).toBeGreaterThan(75)
  })
})
