import {describe, expect, test} from "vitest"

import {createLiveAdmission} from "./live_admission"

function setup() {
  const live = new Set()
  const timers = new Map()
  let nextTimer = 1
  const admission = createLiveAdmission({
    graceMs: 30_000,
    start: (tile) => live.add(tile),
    stop: (tile) => live.delete(tile),
    setTimer: (callback, delayMs) => {
      timers.set(nextTimer, {callback, delayMs})
      return nextTimer++
    },
    clearTimer: (id) => timers.delete(id),
  })
  const fire = () => {
    const due = [...timers.values()]
    timers.clear()
    due.forEach(({callback}) => callback())
  }
  return {admission, live, timers, fire}
}

describe("live admission", () => {
  test("a tile that leaves the viewport keeps its session for the grace period", () => {
    const {admission, live, timers, fire} = setup()
    admission.add("a")

    admission.setVisible("a", false)
    expect(live).toEqual(new Set(["a"]))
    expect([...timers.values()].map(({delayMs}) => delayMs)).toEqual([30_000])

    admission.setVisible("a", true)
    fire()
    expect(live).toEqual(new Set(["a"]))

    admission.setVisible("a", false)
    fire()
    expect(live).toEqual(new Set())
  })

  test("a paused tile stays off until it is resumed", () => {
    const {admission, live} = setup()
    admission.add("a")

    admission.setPaused("a", true)
    admission.pageVisible()
    expect(live).toEqual(new Set())

    admission.setPaused("a", false)
    expect(live).toEqual(new Set(["a"]))
  })

  test("a failed tile does not retry by itself while the page stays open", () => {
    const {admission, live} = setup()
    admission.add("a")

    admission.end("a")
    admission.setVisible("a", false)
    admission.setVisible("a", true)
    expect(live).toEqual(new Set())

    admission.leavePage()
    admission.pageVisible()
    expect(live).toEqual(new Set(["a"]))
  })
})
