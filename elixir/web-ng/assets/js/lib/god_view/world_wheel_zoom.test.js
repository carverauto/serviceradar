// @vitest-environment happy-dom
import {afterEach, expect, it, vi} from "vitest"

import WorldMapRenderer from "./WorldMapRenderer"

afterEach(() => vi.unstubAllGlobals())

it("passes only modified wheel events to the map and detail canvases", async () => {
  vi.stubGlobal("ResizeObserver", class {
    observe() {}
    disconnect() {}
  })
  const el = document.createElement("div")
  const renderer = new WorldMapRenderer(el, vi.fn(), vi.fn())
  renderer.poll = vi.fn()
  await renderer.mount()
  try {
    const detailScene = document.createElement("div")
    const detailCanvas = document.createElement("canvas")
    detailScene.append(detailCanvas)
    el.append(detailScene)

    for (const canvas of [renderer.canvas, detailCanvas]) {
      const received = []
      canvas.addEventListener("wheel", event => received.push(event.ctrlKey))
      for (const ctrlKey of [false, true]) {
        const event = new Event("wheel", {bubbles: true, cancelable: true})
        Object.assign(event, {ctrlKey, metaKey: false, deltaY: -120})
        canvas.dispatchEvent(event)
      }
      expect(received).toEqual([true])
    }
  } finally {
    renderer.destroy()
  }
})
