// @vitest-environment happy-dom
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import {installWheelZoomGate} from "./wheel_zoom_gate"

const MODIFIERS = [["Ctrl or a trackpad pinch", {ctrlKey: true}], ["Cmd", {metaKey: true}]]

describe("installWheelZoomGate", () => {
  let container, surface, sidePanel, zoom, scrollPanel, removeGate

  function wheel(target, modifiers = {}) {
    const event = new Event("wheel", {bubbles: true, cancelable: true})
    Object.assign(event, {ctrlKey: false, metaKey: false, deltaY: -120, ...modifiers})
    target.dispatchEvent(event)
    return event
  }
  const hint = () => container.querySelector("[role='status']")

  beforeEach(() => {
    vi.useFakeTimers()
    document.body.innerHTML =
      "<div id='container'><div id='map'><div id='surface'><canvas></canvas></div></div><aside></aside></div>"
    container = document.querySelector("#container")
    surface = document.querySelector("#surface")
    sidePanel = document.querySelector("aside")
    // Stands in for a map library: it cancels every wheel event it sees.
    zoom = vi.fn(event => event.preventDefault())
    scrollPanel = vi.fn()
    surface.addEventListener("wheel", zoom)
    sidePanel.addEventListener("wheel", scrollPanel)
    removeGate = installWheelZoomGate(container, "#surface")
  })
  afterEach(() => {
    removeGate()
    vi.useRealTimers()
    vi.unstubAllGlobals()
  })

  it("keeps a plain wheel from the map and leaves it to scroll the page", () => {
    const event = wheel(surface.querySelector("canvas"))

    expect(zoom).not.toHaveBeenCalled()
    expect(event.defaultPrevented).toBe(false)
  })

  it.each(MODIFIERS)("lets the map zoom with %s", (_name, modifiers) => {
    const event = wheel(surface.querySelector("canvas"), modifiers)

    expect(zoom).toHaveBeenCalledTimes(1)
    expect(event.defaultPrevented).toBe(true)
    expect(hint()).toBeNull()
  })

  it.each([
    ["Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", "Hold ⌘ and scroll to zoom"],
    ["Mozilla/5.0 (Windows NT 10.0; Win64; x64)", "Hold Ctrl and scroll to zoom"],
  ])("names the platform modifier over the map, then fades (%s)", (userAgent, text) => {
    vi.stubGlobal("navigator", {userAgent})
    wheel(surface)

    expect(hint().parentElement.id).toBe("map")
    expect(hint().textContent).toBe(text)
    expect(hint().style.opacity).toBe("1")

    vi.advanceTimersByTime(1000)
    wheel(surface)
    vi.advanceTimersByTime(1000)
    expect(hint().style.opacity).toBe("1")

    vi.advanceTimersByTime(1000)
    expect(hint().style.opacity).toBe("0")
  })

  it("ignores wheel events outside the zoomable surface", () => {
    wheel(sidePanel)

    expect(scrollPanel).toHaveBeenCalledTimes(1)
    expect(hint()).toBeNull()
  })

  it("removes the gate and the hint on cleanup", () => {
    wheel(surface)
    removeGate()
    expect(hint()).toBeNull()

    wheel(surface)
    expect(zoom).toHaveBeenCalledTimes(1)
  })
})
