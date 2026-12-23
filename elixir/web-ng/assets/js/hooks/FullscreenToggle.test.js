import {afterEach, describe, expect, it, vi} from "vitest"

import FullscreenToggle from "./FullscreenToggle"

function mountButton(target) {
  const listeners = {}
  const el = {
    dataset: {target: "wall"},
    hidden: false,
    addEventListener: (name, listener) => (listeners[name] = listener),
  }
  vi.stubGlobal("document", {
    fullscreenElement: null,
    getElementById: (id) => (id === "wall" ? target : null),
  })
  const hook = {...FullscreenToggle, el}
  hook.mounted()
  return {el, hook, click: () => listeners.click?.()}
}

describe("FullscreenToggle", () => {
  afterEach(() => vi.unstubAllGlobals())

  it("shows its target full screen when clicked", () => {
    const wall = {requestFullscreen: vi.fn(() => Promise.resolve())}
    const button = mountButton(wall)

    expect(button.el.hidden).toBe(false)
    expect(wall.requestFullscreen).not.toHaveBeenCalled()
    button.click()
    expect(wall.requestFullscreen).toHaveBeenCalledTimes(1)
  })

  it("is hidden where the browser cannot show the target full screen", () => {
    const button = mountButton({})
    expect(button.el.hidden).toBe(true)

    button.el.hidden = false
    button.hook.updated()
    expect(button.el.hidden).toBe(true)
  })
})
