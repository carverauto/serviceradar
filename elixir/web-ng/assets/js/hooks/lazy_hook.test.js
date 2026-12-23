// @vitest-environment happy-dom
import {afterEach, describe, expect, it, vi} from "vitest"

import {ViewHook} from "../../vendor/phoenix_live_view.esm.js"
import {lazyHook} from "./lazy_hook"

const flush = () => new Promise(resolve => setTimeout(resolve, 0))
const push = (event, detail) => window.dispatchEvent(new window.CustomEvent(`phx:${event}`, {detail}))

// Runs the hook through LiveView's own ViewHook, whose callbacks and event
// listeners lazyHook builds on.
function mountLazily(realHook, options) {
  let finishLoading
  const load = () => new Promise(resolve => (finishLoading = () => resolve({default: realHook})))
  const hook = new ViewHook(null, document.createElement("div"), lazyHook(load, options))
  hook.__mounted()

  return {
    hook,
    finishLoading: async () => {
      finishLoading()
      await flush()
    },
  }
}

describe("lazyHook", () => {
  afterEach(() => vi.restoreAllMocks())

  it("delivers events pushed while loading once, in order, after mounted has finished", async () => {
    const calls = []
    const {hook, finishLoading} = mountLazily(
      {
        mounted() {
          this.handleEvent("sample", payload => calls.push([this.ready, payload]))
          this.ready = true
        },
      },
      {events: ["sample"]},
    )

    push("sample", 1)
    push("sample", 2)
    await finishLoading()
    push("sample", 3)
    expect(calls).toEqual([[true, 1], [true, 2], [true, 3]])

    hook.__destroyed()
    hook.__cleanup__()
    push("sample", 4)
    expect(calls).toHaveLength(3)
  })

  it("reports an event the hook handles but does not declare", async () => {
    const error = vi.spyOn(console, "error").mockImplementation(() => {})
    const {finishLoading} = mountLazily({
      mounted() {
        this.handleEvent("undeclared", () => {})
      },
    })

    await finishLoading()
    expect(error).toHaveBeenCalledWith(expect.stringContaining('"undeclared"'))
  })

  it("starts its libraries with the hook and mounts without waiting for them", async () => {
    const mounted = vi.fn()
    const library = vi.fn(() => new Promise(() => {}))
    const {finishLoading} = mountLazily({mounted}, {libraries: () => [library()]})

    expect(library).toHaveBeenCalledOnce()
    expect(mounted).not.toHaveBeenCalled()
    await finishLoading()
    expect(mounted).toHaveBeenCalledOnce()
  })

  it("never mounts when the element is removed before the load ends", async () => {
    const real = {mounted: vi.fn(), destroyed: vi.fn()}
    const {hook, finishLoading} = mountLazily(real)

    hook.__destroyed()
    hook.__cleanup__()
    await finishLoading()
    expect(real.mounted).not.toHaveBeenCalled()
    expect(real.destroyed).not.toHaveBeenCalled()
  })

  it("forwards every later lifecycle callback to the loaded hook", async () => {
    const calls = []
    const callbacks = ["mounted", "beforeUpdate", "updated", "disconnected", "reconnected", "destroyed"]
    const real = Object.fromEntries(callbacks.map(name => [name, () => calls.push(name)]))
    const {hook, finishLoading} = mountLazily(real)

    hook.__beforeUpdate()
    hook.__updated()
    await finishLoading()
    expect(calls).toEqual(["mounted"])

    hook.__beforeUpdate()
    hook.__updated()
    hook.__disconnected()
    hook.__reconnected()
    hook.__destroyed()
    expect(calls).toEqual(callbacks)
  })

  it("tells the loaded hook about a connection lost while loading", async () => {
    const calls = []
    const {hook, finishLoading} = mountLazily({
      mounted: () => calls.push("mounted"),
      disconnected: () => calls.push("disconnected"),
      reconnected: () => calls.push("reconnected"),
    })

    hook.__disconnected()
    await finishLoading()
    hook.__reconnected()
    expect(calls).toEqual(["mounted", "disconnected", "reconnected"])
  })
})
