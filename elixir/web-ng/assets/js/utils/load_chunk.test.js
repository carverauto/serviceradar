// @vitest-environment happy-dom
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import {createChunkLoader} from "./load_chunk"

const missing = () => Promise.reject(new TypeError("chunk is gone"))
const settled = promise => Promise.race([
  promise.then(() => "loaded", () => "failed"),
  new Promise(resolve => setTimeout(() => resolve("pending"), 0)),
])

describe("createChunkLoader", () => {
  let reload
  const openPage = () => createChunkLoader({storage: window.sessionStorage, reload})

  beforeEach(() => {
    window.sessionStorage.clear()
    reload = vi.fn()
    vi.spyOn(console, "warn").mockImplementation(() => {})
  })
  afterEach(() => vi.restoreAllMocks())

  it("returns the loaded module without reloading", async () => {
    await expect(openPage()(async () => "module")).resolves.toBe("module")
    expect(reload).not.toHaveBeenCalled()
  })

  it("reloads once for any number of missing chunks, leaving callers waiting", async () => {
    const loadChunk = openPage()
    const first = loadChunk(missing)
    expect(await settled(first)).toBe("pending")
    expect(await settled(loadChunk(missing))).toBe("failed")
    expect(reload).toHaveBeenCalledOnce()
  })

  it("does not reload again when the chunk is still missing after the reload", async () => {
    await settled(openPage()(missing))
    const afterReload = openPage()

    await expect(afterReload(async () => "other chunk")).resolves.toBe("other chunk")
    await expect(afterReload(missing)).rejects.toThrow("chunk is gone")
    expect(reload).toHaveBeenCalledOnce()
  })

  it("may reload again on a page the user opened later", async () => {
    await settled(openPage()(missing))
    openPage()
    await settled(openPage()(missing))
    expect(reload).toHaveBeenCalledTimes(2)
  })
})
