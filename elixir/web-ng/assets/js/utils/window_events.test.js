// @vitest-environment happy-dom
import {afterEach, beforeAll, beforeEach, describe, expect, it, vi} from "vitest"

import {registerGlobalWindowEvents} from "./window_events"

const flushMicrotasks = () => new Promise((resolve) => setTimeout(resolve, 0))

describe("phx:clipboard window event", () => {
  let originalClipboard
  let originalExecCommand

  beforeAll(() => {
    registerGlobalWindowEvents()
  })

  beforeEach(() => {
    originalClipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard")
    originalExecCommand = Object.getOwnPropertyDescriptor(document, "execCommand")
    document.body.innerHTML = ""
  })

  afterEach(() => {
    vi.restoreAllMocks()
    if (originalClipboard) {
      Object.defineProperty(navigator, "clipboard", originalClipboard)
    } else {
      delete navigator.clipboard
    }
    if (originalExecCommand) {
      Object.defineProperty(document, "execCommand", originalExecCommand)
    } else {
      delete document.execCommand
    }
  })

  const setClipboard = (value) => {
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value,
    })
  }

  const spyExecCommand = (impl) => {
    const fn = vi.fn(impl)
    Object.defineProperty(document, "execCommand", {
      configurable: true,
      value: fn,
    })
    return fn
  }

  const spyTextareaLifecycle = () => {
    const calls = []
    let capturedTextarea = null
    const originalCreate = document.createElement.bind(document)

    vi.spyOn(document, "createElement").mockImplementation((tag, options) => {
      const el = originalCreate(tag, options)
      if (tag.toLowerCase() === "textarea") {
        capturedTextarea = el
        const origFocus = el.focus.bind(el)
        const origSelect = el.select.bind(el)
        vi.spyOn(el, "focus").mockImplementation((...args) => {
          calls.push({op: "focus", parent: el.parentElement, args})
          return origFocus(...args)
        })
        vi.spyOn(el, "select").mockImplementation(() => {
          calls.push({op: "select", parent: el.parentElement, value: el.value})
          return origSelect()
        })
      }
      return el
    })

    return {calls, getTextarea: () => capturedTextarea}
  }

  it("uses navigator.clipboard.writeText without falling back when available", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined)
    setClipboard({writeText})
    const execCommand = spyExecCommand(() => true)

    window.dispatchEvent(new window.CustomEvent("phx:clipboard", {detail: {text: "synthetic-client-id"}}))
    await flushMicrotasks()

    expect(writeText).toHaveBeenCalledOnce()
    expect(writeText).toHaveBeenCalledWith("synthetic-client-id")
    expect(execCommand).not.toHaveBeenCalled()
  })

  it("synchronously falls back inside the dispatcher's open dialog, focusing before selecting, and restores focus", () => {
    setClipboard(undefined)
    const dialog = document.createElement("dialog")
    dialog.setAttribute("open", "")
    const button = document.createElement("button")
    dialog.appendChild(button)
    document.body.appendChild(dialog)
    button.focus()

    const lifecycle = spyTextareaLifecycle()
    const execCommand = spyExecCommand(() => {
      const ta = lifecycle.getTextarea()
      lifecycle.calls.push({op: "execCommand", parent: ta?.parentElement, value: ta?.value})
      return true
    })

    // Dispatch from the button (as Phoenix LiveView JS.dispatch does).
    button.dispatchEvent(
      new window.CustomEvent("phx:clipboard", {
        bubbles: true,
        detail: {text: "synthetic-secret-value", dispatcher: button},
      }),
    )

    // Synchronous execution: execCommand must have run before any microtask.
    expect(execCommand).toHaveBeenCalledOnce()
    expect(execCommand).toHaveBeenCalledWith("copy")
    expect(lifecycle.calls.map((c) => c.op)).toEqual(["focus", "select", "execCommand"])
    expect(lifecycle.calls[0].parent).toBe(dialog)
    expect(lifecycle.calls[0].args).toEqual([{preventScroll: true}])
    expect(lifecycle.calls[1].value).toBe("synthetic-secret-value")
    expect(dialog.querySelector("textarea")).toBeNull()
    expect(document.activeElement).toBe(button)
  })

  it("falls back into the top-most open dialog when clipboard.writeText rejects without a dispatcher", async () => {
    setClipboard({writeText: vi.fn().mockRejectedValue(new Error("permission denied"))})

    const lowerDialog = document.createElement("dialog")
    lowerDialog.setAttribute("open", "")
    const topDialog = document.createElement("dialog")
    topDialog.setAttribute("open", "")
    document.body.append(lowerDialog, topDialog)

    const lifecycle = spyTextareaLifecycle()
    const execCommand = spyExecCommand(() => true)

    window.dispatchEvent(new window.CustomEvent("phx:clipboard", {detail: {text: "synthetic-top-id"}}))
    await flushMicrotasks()

    expect(execCommand).toHaveBeenCalledOnce()
    expect(lifecycle.calls[0].parent).toBe(topDialog)
    expect(topDialog.querySelector("textarea")).toBeNull()
    expect(lowerDialog.querySelector("textarea")).toBeNull()
  })

  it("falls back to document.body when no dialog is open", () => {
    setClipboard(undefined)
    const lifecycle = spyTextareaLifecycle()
    const execCommand = spyExecCommand(() => true)

    window.dispatchEvent(new window.CustomEvent("phx:clipboard", {detail: {text: "synthetic-body-id"}}))

    expect(execCommand).toHaveBeenCalledOnce()
    expect(lifecycle.calls[0].parent).toBe(document.body)
    expect(document.body.querySelector("textarea")).toBeNull()
  })

  it("removes the temporary textarea and restores focus even when execCommand throws", () => {
    setClipboard(undefined)
    const dialog = document.createElement("dialog")
    dialog.setAttribute("open", "")
    const button = document.createElement("button")
    dialog.appendChild(button)
    document.body.appendChild(dialog)
    button.focus()

    spyExecCommand(() => {
      throw new Error("copy blocked")
    })

    expect(() => {
      button.dispatchEvent(
        new window.CustomEvent("phx:clipboard", {
          bubbles: true,
          detail: {text: "synthetic-throw-id", dispatcher: button},
        }),
      )
    }).not.toThrow()

    expect(dialog.querySelector("textarea")).toBeNull()
    expect(document.activeElement).toBe(button)
  })
})
