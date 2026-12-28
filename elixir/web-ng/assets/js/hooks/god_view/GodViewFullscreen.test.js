import {afterEach, describe, expect, it, vi} from "vitest"

import GodViewFullscreen from "./GodViewFullscreen"

function createClassList(initial = []) {
  const values = new Set(initial)
  return {
    add: (...names) => names.forEach(name => values.add(name)),
    remove: (...names) => names.forEach(name => values.delete(name)),
    contains: name => values.has(name),
    toggle: (name, force) => {
      const next = force === undefined ? !values.has(name) : Boolean(force)
      if (next) values.add(name)
      else values.delete(name)
      return next
    },
    toArray: () => [...values],
  }
}

function createElement({id = "", classes = [], dataset = {}, attrs = {}, tagName = "DIV"} = {}) {
  const attributes = new Map(Object.entries(attrs))
  const listeners = new Map()
  const el = {
    id,
    tagName,
    dataset: {...dataset},
    classList: createClassList(classes),
    setAttribute: (name, value) => attributes.set(name, String(value)),
    getAttribute: name => (attributes.has(name) ? attributes.get(name) : null),
    addEventListener: (name, handler) => {
      if (!listeners.has(name)) listeners.set(name, [])
      listeners.get(name).push(handler)
    },
    dispatchEvent: event => {
      for (const handler of listeners.get(event.type) || []) handler(event)
      return true
    },
    querySelector: () => null,
    querySelectorAll: () => [],
    closest: selector => {
      if (selector === "[data-god-view-fullscreen-trigger]" && attributes.has("data-god-view-fullscreen-trigger")) {
        return el
      }
      return null
    },
  }
  return el
}

function createHarness({requestFullscreen, exitFullscreen, fullscreenEnabled = true, initialBodyOverflow = "auto"} = {}) {
  const docListeners = new Map()
  const winListeners = new Map()

  const enterSpan = createElement({classes: []})
  const exitSpan = createElement({classes: ["hidden"]})
  const headerButton = createElement({
    id: "god-view-fullscreen-toggle",
    tagName: "BUTTON",
    attrs: {
      "data-god-view-fullscreen-trigger": "true",
      "aria-controls": "god-view-surface-root",
      "aria-pressed": "false",
    },
  })
  headerButton.querySelectorAll = selector => {
    if (selector === "[data-fullscreen-enter]") return [enterSpan]
    if (selector === "[data-fullscreen-exit]") return [exitSpan]
    return []
  }

  const controlsToggle = createElement({
    id: "god-view-fullscreen-controls-toggle",
    tagName: "BUTTON",
    dataset: {fullscreenVisibility: "normal-only"},
    classes: ["inline-flex"],
    attrs: {
      "data-god-view-fullscreen-trigger": "true",
      "aria-controls": "god-view-surface-root",
      "aria-pressed": "false",
    },
  })

  const exitButton = createElement({
    id: "god-view-fullscreen-exit",
    tagName: "BUTTON",
    dataset: {fullscreenVisibility: "fullscreen-only"},
    classes: ["hidden"],
    attrs: {
      "data-god-view-fullscreen-trigger": "true",
      "aria-controls": "god-view-surface-root",
      "aria-pressed": "false",
    },
  })

  const streamEl = createElement({
    id: "god-view-binary-stream",
    classes: ["h-[70vh]", "min-h-[480px]", "w-full", "rounded-lg", "border", "border-sr-line"],
  })

  let openInnerOverlay = false
  const rootEl = createElement({
    id: "god-view-surface-root",
    classes: ["relative"],
    dataset: {fullscreen: "false"},
    attrs: {"data-god-view-safe-root": "true"},
  })
  rootEl.querySelector = selector => {
    if (selector === "#god-view-binary-stream") return streamEl
    if (selector === '[role="dialog"]:not([hidden]), [data-god-view-popup]:not([hidden])') {
      return openInnerOverlay ? {} : null
    }
    return null
  }
  if (requestFullscreen !== undefined) rootEl.requestFullscreen = requestFullscreen

  const triggers = [headerButton, controlsToggle, exitButton]
  const doc = {
    fullscreenElement: null,
    fullscreenEnabled,
    exitFullscreen,
    body: {style: {overflow: initialBodyOverflow}},
    querySelectorAll: selector => {
      if (selector === '[data-god-view-fullscreen-trigger][aria-controls="god-view-surface-root"]') return triggers
      return []
    },
    addEventListener: (name, handler, options) => {
      if (options?.signal?.aborted) return
      if (!docListeners.has(name)) docListeners.set(name, [])
      docListeners.get(name).push({handler, signal: options?.signal})
    },
    emit: (name, event = {}) => {
      for (const entry of docListeners.get(name) || []) {
        if (!entry.signal?.aborted) entry.handler(event)
      }
    },
  }
  const win = {
    addEventListener: (name, handler, options) => {
      if (options?.signal?.aborted) return
      if (!winListeners.has(name)) winListeners.set(name, [])
      winListeners.get(name).push({handler, signal: options?.signal})
    },
    emit: (name, event = {}) => {
      for (const entry of winListeners.get(name) || []) {
        if (!entry.signal?.aborted) entry.handler(event)
      }
    },
  }

  vi.stubGlobal("document", doc)
  vi.stubGlobal("window", win)
  vi.stubGlobal("requestAnimationFrame", cb => {
    cb()
    return 1
  })
  vi.stubGlobal("cancelAnimationFrame", vi.fn())

  const hook = {...GodViewFullscreen, el: rootEl}
  hook.mounted()

  return {
    hook,
    doc,
    win,
    rootEl,
    streamEl,
    headerButton,
    controlsToggle,
    exitButton,
    enterSpan,
    exitSpan,
    setOpenInnerOverlay: value => {
      openInnerOverlay = value
    },
    clickTrigger: (button = headerButton) => doc.emit("click", {target: button, preventDefault: vi.fn()}),
  }
}

describe("GodViewFullscreen", () => {
  afterEach(() => vi.unstubAllGlobals())

  it("uses native requestFullscreen, resizes stream canvas, syncs triggers, and exits on fullscreenchange", async () => {
    const resizeHandler = vi.fn()
    let harness
    const requestFullscreen = vi.fn(() => {
      harness.doc.fullscreenElement = harness.rootEl
      return Promise.resolve()
    })
    const exitFullscreen = vi.fn(() => {
      harness.doc.fullscreenElement = null
      return Promise.resolve()
    })

    harness = createHarness({requestFullscreen, exitFullscreen})
    harness.streamEl.addEventListener("god_view:resize", resizeHandler)

    harness.clickTrigger(harness.headerButton)
    await Promise.resolve()

    expect(requestFullscreen).toHaveBeenCalledTimes(1)
    expect(harness.rootEl.dataset.fullscreen).toBe("true")
    expect(harness.rootEl.dataset.fullscreenMode).toBe("native")
    expect(harness.rootEl.classList.contains("h-screen")).toBe(true)
    expect(harness.rootEl.classList.contains("w-screen")).toBe(true)
    expect(harness.streamEl.classList.contains("h-full")).toBe(true)
    expect(harness.streamEl.classList.contains("h-[70vh]")).toBe(false)
    expect(harness.streamEl.classList.contains("rounded-lg")).toBe(false)
    expect(harness.headerButton.getAttribute("aria-pressed")).toBe("true")
    expect(harness.enterSpan.classList.contains("hidden")).toBe(true)
    expect(harness.exitSpan.classList.contains("hidden")).toBe(false)
    expect(harness.controlsToggle.classList.contains("hidden")).toBe(true)
    expect(harness.exitButton.classList.contains("hidden")).toBe(false)
    expect(harness.exitButton.classList.contains("inline-flex")).toBe(true)
    expect(resizeHandler).toHaveBeenCalled()

    const beforeExitCount = resizeHandler.mock.calls.length
    harness.doc.fullscreenElement = null
    harness.doc.emit("fullscreenchange")

    expect(harness.rootEl.dataset.fullscreen).toBe("false")
    expect(harness.rootEl.dataset.fullscreenMode).toBeUndefined()
    expect(harness.streamEl.classList.contains("h-[70vh]")).toBe(true)
    expect(harness.streamEl.classList.contains("h-full")).toBe(false)
    expect(harness.controlsToggle.classList.contains("hidden")).toBe(false)
    expect(harness.exitButton.classList.contains("hidden")).toBe(true)
    expect(resizeHandler.mock.calls.length).toBeGreaterThan(beforeExitCount)
  })

  it("falls back to fixed viewport overlay when requestFullscreen is unavailable or rejects", async () => {
    const unavailable = createHarness({requestFullscreen: undefined, fullscreenEnabled: false})
    unavailable.clickTrigger()

    expect(unavailable.rootEl.dataset.fullscreen).toBe("true")
    expect(unavailable.rootEl.dataset.fullscreenMode).toBe("fallback")
    expect(unavailable.rootEl.classList.contains("fixed")).toBe(true)
    expect(unavailable.rootEl.classList.contains("inset-0")).toBe(true)
    expect(unavailable.rootEl.classList.contains("z-50")).toBe(true)
    expect(unavailable.rootEl.classList.contains("bg-sr-canvas")).toBe(true)
    expect(unavailable.doc.body.style.overflow).toBe("hidden")

    unavailable.hook.destroyed()
    expect(unavailable.doc.body.style.overflow).toBe("auto")

    const rejected = createHarness({
      requestFullscreen: vi.fn(() => Promise.reject(new Error("blocked"))),
      exitFullscreen: vi.fn(() => Promise.resolve()),
    })
    rejected.clickTrigger()
    await Promise.resolve()
    await Promise.resolve()

    expect(rejected.rootEl.dataset.fullscreen).toBe("true")
    expect(rejected.rootEl.dataset.fullscreenMode).toBe("fallback")
    expect(rejected.doc.body.style.overflow).toBe("hidden")
  })

  it("handles Escape safely in fallback mode and preserves state across LiveView updated()", () => {
    const harness = createHarness({requestFullscreen: undefined, fullscreenEnabled: false})
    harness.clickTrigger()
    expect(harness.rootEl.dataset.fullscreen).toBe("true")

    // LiveView patch resets root attributes/classes; updated() restores active fullscreen state.
    harness.rootEl.dataset.fullscreen = "false"
    harness.rootEl.classList.remove("fixed", "inset-0", "z-50", "h-screen", "w-screen", "bg-sr-canvas")
    harness.headerButton.setAttribute("aria-pressed", "false")
    harness.hook.updated()
    expect(harness.rootEl.dataset.fullscreen).toBe("true")
    expect(harness.rootEl.classList.contains("fixed")).toBe(true)
    expect(harness.headerButton.getAttribute("aria-pressed")).toBe("true")

    // Escape inside an editable input does not exit fullscreen.
    harness.win.emit("keydown", {key: "Escape", target: {tagName: "INPUT"}, preventDefault: vi.fn()})
    expect(harness.rootEl.dataset.fullscreen).toBe("true")

    // Escape with an open inner map popup/dialog does not exit fullscreen.
    harness.setOpenInnerOverlay(true)
    harness.win.emit("keydown", {key: "Escape", target: {tagName: "DIV"}, preventDefault: vi.fn()})
    expect(harness.rootEl.dataset.fullscreen).toBe("true")

    // Escape outside inputs/overlays exits fallback fullscreen and restores scroll.
    harness.setOpenInnerOverlay(false)
    harness.win.emit("keydown", {key: "Escape", target: {tagName: "DIV"}, preventDefault: vi.fn()})
    expect(harness.rootEl.dataset.fullscreen).toBe("false")
    expect(harness.doc.body.style.overflow).toBe("auto")
  })
})
