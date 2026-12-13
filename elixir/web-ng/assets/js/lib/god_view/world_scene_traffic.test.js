import {afterEach, describe, expect, it, vi} from "vitest"
import {WorldSceneTraffic} from "./world_scene_traffic"

const revision = "c".repeat(64)
const params = {layout_version: "synthetic-layout", generation: 5, kind: "neighborhood", id: "birch", cursor: "second"}
const headers = new globalThis.Headers({"x-sr-topology-traffic-revision": revision, "x-sr-topology-level-id": "forest"})
const sample = {layout_version: params.layout_version, generation: 5, level_id: "forest", revision,
  rates: [[1, 2, 3, 4], [null, 0, null, null]]}
const response = data => new globalThis.Response(JSON.stringify(data))

function open() {
  const renderer = {setSceneTraffic: vi.fn()}
  const owner = new WorldSceneTraffic(params, headers, renderer, "")
  return {owner, renderer}
}

afterEach(() => vi.unstubAllGlobals())

describe("traffic for the open topology detail page", () => {
  it("refreshes only the selected page and clears rates on a failed sample", async () => {
    const {owner, renderer} = open()
    const fetcher = vi.fn().mockResolvedValueOnce(response(sample)).mockRejectedValueOnce(new Error("unavailable"))
    vi.stubGlobal("fetch", fetcher)
    await owner.poll(true)
    const [url, options] = fetcher.mock.calls[0]
    expect(url).toBe("/topology/snapshot/latest?" + new URLSearchParams({...params, traffic_revision: revision}))
    expect(options.headers.Accept).toBe("application/json")
    expect(renderer.setSceneTraffic).toHaveBeenCalledWith(sample.rates)
    await owner.poll(true)
    expect(renderer.setSceneTraffic).toHaveBeenLastCalledWith(null)
  })

  it.each([
    {revision: "f".repeat(64)}, {layout_version: "another-layout"}, {level_id: "other-page"}, {generation: 4},
    {rates: [[1, 2, 3]]}, {rates: [[0, -1, 2, 3]]}, {rates: [["1", 2, 3, null]]},
    {rates: [[Number.MAX_VALUE, Number.MAX_VALUE, 0, 0]]}, {rates: [[0, null, 0, Number.MAX_VALUE]]},
    {rates: Array(257).fill([1, 2, 3, 4])},
  ])("drops stale or malformed responses (case %#)", async change => {
    const {owner, renderer} = open()
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response({...sample, ...change})))
    await owner.poll(true)
    expect(renderer.setSceneTraffic).toHaveBeenCalledExactlyOnceWith(null)
  })

  it("never repaints from a late page, including after switching traffic off then on", async () => {
    const {owner, renderer} = open()
    let finish
    const fetcher = vi.fn().mockImplementationOnce(() => new Promise(resolve => {finish = resolve}))
      .mockResolvedValueOnce(response(sample))
    vi.stubGlobal("fetch", fetcher)
    const late = owner.poll(true)
    await owner.poll(true)
    expect(fetcher).toHaveBeenCalledTimes(1)
    await owner.poll(false)
    expect(fetcher.mock.calls[0][1].signal.aborted).toBe(true)
    await owner.poll(true)
    finish(response({...sample, rates: [[5, 0, 0, 0]]}))
    await late
    expect(renderer.setSceneTraffic.mock.calls).toEqual([[null], [sample.rates]])
  })

  it("keeps older snapshots readable without sending more requests", async () => {
    const fetcher = vi.fn()
    vi.stubGlobal("fetch", fetcher)
    const owner = new WorldSceneTraffic(params, new globalThis.Headers(), {}, "")
    await owner.poll(true)
    expect(fetcher).not.toHaveBeenCalled()
  })
})
