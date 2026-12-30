import {Window} from "happy-dom"
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import FlowSparkline, {resolveColor} from "./FlowSparkline"

describe("FlowSparkline color resolution", () => {
  let window
  let document
  let host

  beforeEach(() => {
    window = new Window()
    document = window.document
    host = document.createElement("div")
    document.body.appendChild(host)
  })

  afterEach(() => {
    vi.unstubAllGlobals()
    vi.restoreAllMocks()
  })

  function stubLightDarkSupport(ownerDoc) {
    const origCreate = ownerDoc.createElement.bind(ownerDoc)
    vi.spyOn(ownerDoc, "createElement").mockImplementation((tag) => {
      const el = origCreate(tag)
      if (tag === "span") {
        // happy-dom's CSS parser predates CSS Color 5 `light-dark(...)`; model
        // a modern browser where `style.color` accepts it so getComputedStyle
        // resolves it against the host's inherited color-scheme.
        const style = {
          position: "",
          width: "",
          height: "",
          overflow: "",
          visibility: "",
          pointerEvents: "",
          color: "",
        }
        Object.defineProperty(el, "style", {
          configurable: true,
          get: () => style,
        })
      }
      return el
    })
  }

  it("resolves var(--sr-color-brand) backed by light-dark(...) via a probe attached to the host", () => {
    stubLightDarkSupport(document)
    const getComputedStyle = vi.fn((node) => {
      if (node === host) {
        return {
          getPropertyValue: (prop) =>
            prop === "--sr-color-brand" ? "light-dark(#0b824d, #3ecf87)" : "",
        }
      }
      // Probe must be mounted inside `host` when computed so it inherits theme & color-scheme.
      expect(node.parentElement).toBe(host)
      expect(node.style.color).toContain("light-dark")
      return {color: "rgb(62, 207, 135)"}
    })
    vi.stubGlobal("getComputedStyle", getComputedStyle)

    expect(resolveColor("var(--sr-color-brand)", host)).toBe("rgb(62, 207, 135)")
    expect(host.children.length).toBe(0)
  })

  it("resolves a direct light-dark(...) expression via the probe", () => {
    stubLightDarkSupport(document)
    const getComputedStyle = vi.fn((node) => {
      expect(node.parentElement).toBe(host)
      expect(node.style.color).toBe("light-dark(#0b824d, #3ecf87)")
      return {color: "rgb(11, 130, 77)"}
    })
    vi.stubGlobal("getComputedStyle", getComputedStyle)

    expect(resolveColor("light-dark(#0b824d, #3ecf87)", host)).toBe("rgb(11, 130, 77)")
    expect(host.children.length).toBe(0)
  })

  it("falls back when the computed probe value stays unresolved as var( or light-dark(", () => {
    stubLightDarkSupport(document)
    vi.stubGlobal("getComputedStyle", (node) => {
      if (node === host) {
        return {getPropertyValue: () => "light-dark(#0b824d, #3ecf87)"}
      }
      return {color: "light-dark(#0b824d, #3ecf87)"}
    })

    expect(resolveColor("var(--sr-color-brand)", host, "#10b981")).toBe("#10b981")
    expect(host.children.length).toBe(0)
  })

  it("falls back when a custom property is missing and resolves inline fallback when provided", () => {
    vi.stubGlobal("getComputedStyle", (node) => {
      if (node === host) {
        return {getPropertyValue: () => ""}
      }
      return {color: "rgb(18, 52, 86)"}
    })

    expect(resolveColor("var(--missing-token)", host)).toBe("#3ecf87")
    expect(resolveColor("var(--missing-token, #123456)", host)).toBe("rgb(18, 52, 86)")
  })

  it("returns fallback for empty or invalid color strings", () => {
    vi.stubGlobal("getComputedStyle", () => ({color: "rgb(255, 255, 255)"}))

    expect(resolveColor("", host)).toBe("#3ecf87")
    expect(resolveColor("   ", host)).toBe("#3ecf87")
    expect(resolveColor("not-a-real-color!!!", host)).toBe("#3ecf87")
  })

  it("redraws on data-theme and class changes and disconnects the observer on destroyed", async () => {
    const callbacks = []
    class FakeResizeObserver {
      observe() {}
      disconnect() {}
    }
    class FakeMutationObserver {
      constructor(cb) {
        this.cb = cb
        this.disconnected = false
        callbacks.push(this)
      }
      observe(target, options) {
        this.target = target
        this.options = options
      }
      disconnect() {
        this.disconnected = true
      }
    }

    vi.stubGlobal("document", document)
    vi.stubGlobal("ResizeObserver", FakeResizeObserver)
    vi.stubGlobal("MutationObserver", FakeMutationObserver)

    const canvas = document.createElement("canvas")
    host.appendChild(canvas)

    const hook = {
      ...FlowSparkline,
      el: host,
      draw: vi.fn(),
    }

    hook.mounted()
    expect(hook.draw).toHaveBeenCalledTimes(1)
    expect(callbacks).toHaveLength(1)
    expect(callbacks[0].target).toBe(document.documentElement)
    expect(callbacks[0].options).toEqual({
      attributes: true,
      attributeFilter: ["data-theme", "class"],
    })

    callbacks[0].cb()
    expect(hook.draw).toHaveBeenCalledTimes(2)

    hook.destroyed()
    expect(callbacks[0].disconnected).toBe(true)
  })
})
