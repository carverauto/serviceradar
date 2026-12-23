import {describe, expect, test, vi} from "vitest"

import {createLiveAdmission} from "./live_admission"

async function flush() {
  for (let i = 0; i < 10; i += 1) await Promise.resolve()
}

function setup({limit = 2, stop = () => Promise.resolve(), checkAvailable} = {}) {
  const live = new Set()
  const timers = new Map()
  let nextTimer = 1
  const admission = createLiveAdmission({
    limit,
    graceMs: 30_000,
    start: (tile) => live.add(tile),
    stop: (tile) => {
      live.delete(tile)
      return stop(tile)
    },
    checkAvailable,
    setTimer: (callback, delayMs) => {
      timers.set(nextTimer, {callback, delayMs})
      return nextTimer++
    },
    clearTimer: (id) => timers.delete(id),
  })
  const fire = async () => {
    const due = [...timers.values()]
    timers.clear()
    due.forEach(({callback}) => callback())
    await flush()
  }
  return {admission, live, timers, fire}
}

describe("live admission", () => {
  test("a tile that leaves the viewport keeps its session for the grace period", async () => {
    const {admission, live, timers, fire} = setup()
    admission.add("a")

    admission.setVisible("a", false)
    expect(live).toEqual(new Set(["a"]))
    expect([...timers.values()].map(({delayMs}) => delayMs)).toEqual([30_000])

    admission.setVisible("a", true)
    await fire()
    expect(live).toEqual(new Set(["a"]))

    admission.setVisible("a", false)
    await fire()
    expect(live).toEqual(new Set())
  })

  test("a tile out of view gives way to a visible one that is waiting", async () => {
    const {admission, live} = setup({limit: 1})
    admission.add("a")
    admission.add("b", {visible: false})

    admission.setVisible("a", false)
    admission.setVisible("b", true)
    await flush()

    expect(live).toEqual(new Set(["b"]))
  })

  test("a promoted tile replaces the least recently focused live one", async () => {
    const {admission, live} = setup({limit: 2})
    ;["a", "b", "c"].forEach((tile) => admission.add(tile))
    admission.promote("a")

    admission.promote("c")
    await flush()

    expect(live).toEqual(new Set(["a", "c"]))
  })

  test("a slot is reused only after the old session is gone", async () => {
    let finish
    const {admission, live} = setup({limit: 1, stop: () => new Promise((resolve) => (finish = resolve))})
    admission.add("a")
    admission.add("b")

    admission.promote("b")
    await flush()
    expect(live).toEqual(new Set())

    finish()
    await flush()
    expect(live).toEqual(new Set(["b"]))
  })

  test("after a server refusal it starts only as many tiles as there is room for", async () => {
    const checkAvailable = vi.fn(async () => 1)
    const {admission, live, fire} = setup({limit: 3, checkAvailable})
    ;["a", "b", "c"].forEach((tile) => admission.add(tile))
    ;["a", "b", "c"].forEach((tile) => admission.refuse(tile))
    await flush()
    expect(live).toEqual(new Set())

    await fire()
    expect(live).toEqual(new Set(["a"]))
  })

  test("raising the limit admits waiting tiles and lowering it stops none", () => {
    const {admission, live} = setup({limit: 1})
    ;["a", "b"].forEach((tile) => admission.add(tile))

    admission.setLimit(2)
    expect(live).toEqual(new Set(["a", "b"]))

    admission.setLimit(1)
    expect(live).toEqual(new Set(["a", "b"]))
  })

  test("a paused tile stays off until it is resumed", async () => {
    const {admission, live} = setup()
    admission.add("a")

    admission.setPaused("a", true)
    await flush()
    admission.pageVisible()
    expect(live).toEqual(new Set())

    admission.setPaused("a", false)
    expect(live).toEqual(new Set(["a"]))
  })
})
