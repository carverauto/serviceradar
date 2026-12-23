// @vitest-environment happy-dom
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import CameraGridViewport from "./CameraGridViewport"

let observer

class FakeIntersectionObserver {
  constructor(callback) {
    this.callback = callback
    this.observed = new Set()
    observer = this
  }

  observe(element) {
    this.observed.add(element)
  }

  unobserve(element) {
    this.observed.delete(element)
  }

  disconnect() {
    this.observed.clear()
  }
}

function tilesHtml(ids) {
  return ids.map((id) => `<article data-camera-id="${id}"></article>`).join("")
}

function mountGrid(ids) {
  document.body.innerHTML = `<section>${tilesHtml(ids)}</section>`
  const el = document.querySelector("section")
  const reports = []
  const pushEvent = vi.fn(async (_event, payload) => void reports.push(payload.ids))
  const hook = Object.assign(Object.create(CameraGridViewport), {el, pushEvent})
  hook.mounted()

  const scroll = (states) =>
    observer.callback(
      Object.entries(states).map(([id, isIntersecting]) => ({
        target: el.querySelector(`[data-camera-id="${id}"]`),
        isIntersecting,
      }))
    )

  const showPage = (nextIds) => {
    el.innerHTML = tilesHtml(nextIds)
    hook.updated()
  }

  return {hook, pushEvent, reports, scroll, showPage}
}

function setTabHidden(hidden) {
  vi.spyOn(document, "hidden", "get").mockReturnValue(hidden)
  document.dispatchEvent(new Event("visibilitychange"))
}

describe("CameraGridViewport hook", () => {
  beforeEach(() => {
    vi.useFakeTimers()
    vi.stubGlobal("IntersectionObserver", FakeIntersectionObserver)
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.unstubAllGlobals()
    vi.restoreAllMocks()
  })

  it("reports a tile as soon as it is in view and as gone only after the grace period", () => {
    const grid = mountGrid(["a", "b", "c"])
    grid.scroll({a: true, b: true, c: false})
    expect(grid.reports.at(-1)).toEqual(["a", "b"])

    grid.scroll({a: false, c: true})
    expect(grid.reports.at(-1)).toEqual(["a", "b", "c"])
    vi.advanceTimersByTime(29_000)
    expect(grid.reports.at(-1)).toEqual(["a", "b", "c"])
    vi.advanceTimersByTime(1_000)
    expect(grid.reports.at(-1)).toEqual(["b", "c"])
  })

  it("keeps a tile that comes back within the grace period, without a report", () => {
    const grid = mountGrid(["a"])
    grid.scroll({a: true})
    const sent = grid.reports.length

    grid.scroll({a: false})
    vi.advanceTimersByTime(20_000)
    grid.scroll({a: true})
    vi.advanceTimersByTime(60_000)
    expect(grid.reports).toHaveLength(sent)
  })

  it("releases every tile of a tab that stays hidden, and asks for them again when it is shown", () => {
    const grid = mountGrid(["a", "b"])
    grid.scroll({a: true, b: true})

    setTabHidden(true)
    vi.advanceTimersByTime(30_000)
    expect(grid.reports.at(-1)).toEqual([])

    setTabHidden(false)
    expect(grid.reports.at(-1)).toEqual(["a", "b"])
  })

  it("forgets the tiles of the page before at once and follows those of the new page", () => {
    const grid = mountGrid(["a", "b"])
    grid.scroll({a: true, b: true})

    grid.showPage(["c", "d"])
    expect(grid.reports.at(-1)).toEqual([])
    expect([...observer.observed].map((tile) => tile.dataset.cameraId)).toEqual(["c", "d"])

    grid.scroll({c: true, d: false})
    expect(grid.reports.at(-1)).toEqual(["c"])
  })

  it("reports again after a reconnect, when the server knows of no tile in view", () => {
    const grid = mountGrid(["a"])
    grid.pushEvent.mockRejectedValueOnce(new Error("disconnected"))
    grid.scroll({a: true})
    expect(grid.reports).toEqual([])

    grid.hook.reconnected()
    expect(grid.reports).toEqual([["a"]])
  })

  it("stops when the grid leaves the page", () => {
    const grid = mountGrid(["a"])
    grid.scroll({a: true})
    grid.scroll({a: false})
    const sent = grid.reports.length

    grid.hook.destroyed()
    vi.advanceTimersByTime(60_000)
    setTabHidden(true)
    expect(grid.reports).toHaveLength(sent)
    expect(observer.observed.size).toBe(0)
  })
})
