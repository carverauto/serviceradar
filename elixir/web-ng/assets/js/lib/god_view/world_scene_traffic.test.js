import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"
import {WorldSceneTraffic} from "./world_scene_traffic"

const servedAt = Date.UTC(2001, 3, 5, 6, 7, 8)
const revision = "c".repeat(64)
const params = {layout_version: "synthetic-layout", generation: 5, kind: "neighborhood", id: "birch", cursor: "second"}
const headers = new globalThis.Headers({"x-sr-topology-traffic-revision": revision, "x-sr-topology-level-id": "forest"})
const sample = {layout_version: params.layout_version, generation: 5, level_id: "forest", revision,
  rates: [[1, 2, 3, 4], [null, 0, null, null]],
  fresh_until: [[60_000, 60_000, 90_000, 90_000], [null, 60_000, null, null]].map(row => row.map(ms => ms && servedAt + ms))}
const response = (data, at = servedAt) => new globalThis.Response(JSON.stringify(data), {
  headers: at === null ? {} : {"x-sr-topology-server-time": String(at)},
})

function open() {
  const renderer = {setSceneTraffic: vi.fn()}
  const owner = new WorldSceneTraffic(params, headers, renderer, "")
  return {owner, renderer}
}

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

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
    ...[[1, 2, 3], [0, -1, 2, 3], ["1", 2, 3, 4], [Number.MAX_VALUE, Number.MAX_VALUE, 0, 0], [0, 0, 0, Number.MAX_VALUE]]
      .map(row => ({rates: [row, sample.rates[1]]})),
    {rates: Array(257).fill([1, 2, 3, 4]), fresh_until: Array(257).fill(Array(4).fill(servedAt + 60_000))},
    {fresh_until: undefined}, {fresh_until: sample.fresh_until.slice(1)},
    {fresh_until: [sample.fresh_until[0], [null, null, null, null]]},
    {fresh_until: [["soon", 1, 1, 1], sample.fresh_until[1]]},
    {fresh_until: [Array(4).fill(servedAt + 3_600_001), sample.fresh_until[1]]},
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
    finish(response({...sample, rates: [[5, 0, 0, 0], [null, 0, null, null]]}))
    await late
    expect(renderer.setSceneTraffic.mock.calls).toEqual([[null], [sample.rates]])
  })

  it("drops a response without a server time", async () => {
    const {owner, renderer} = open()
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(sample, null)))
    await owner.poll(true)
    expect(renderer.setSceneTraffic).toHaveBeenCalledExactlyOnceWith(null)
  })

  describe("measurement expiry", () => {
    const octetsOnly = [[null, null, 3, 4], [null, null, null, null]]
    const expired = [[null, null, null, null], [null, null, null, null]]
    beforeEach(() => vi.useFakeTimers({toFake: ["setTimeout", "clearTimeout", "performance"]}))

    it("clears each rate when its own observation expires, without another request", async () => {
      const {owner, renderer} = open()
      vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(sample)))
      await owner.poll(true)
      vi.advanceTimersByTime(59_999)
      expect(renderer.setSceneTraffic.mock.calls).toEqual([[sample.rates]])
      vi.advanceTimersByTime(1)
      expect(renderer.setSceneTraffic).toHaveBeenLastCalledWith(octetsOnly)
      vi.advanceTimersByTime(30_000)
      expect(renderer.setSceneTraffic).toHaveBeenLastCalledWith(expired)
      expect(vi.getTimerCount()).toBe(0)
    })

    it("charges time in the shared server cache and in transit to the sample", async () => {
      const {owner, renderer} = open()
      vi.stubGlobal("fetch", vi.fn().mockImplementation(async () => {
        vi.advanceTimersByTime(8_000)
        return response(sample, servedAt + 4_000)
      }))
      await owner.poll(true)
      expect(renderer.setSceneTraffic).toHaveBeenLastCalledWith(sample.rates)
      vi.advanceTimersByTime(47_999)
      expect(renderer.setSceneTraffic).toHaveBeenLastCalledWith(sample.rates)
      vi.advanceTimersByTime(1)
      expect(renderer.setSceneTraffic).toHaveBeenLastCalledWith(octetsOnly)
    })

    it("does not let a late response revive expired measurements", async () => {
      const {owner, renderer} = open()
      vi.stubGlobal("fetch", vi.fn().mockImplementation(async () => {
        vi.advanceTimersByTime(90_000)
        return response(sample)
      }))
      await owner.poll(true)
      expect(renderer.setSceneTraffic.mock.calls).toEqual([[expired]])
    })

    it("replaces the pending expiry on refresh and drops it when disabled or closed", async () => {
      const {owner, renderer} = open()
      const newer = {...sample, fresh_until: sample.fresh_until.map(row => row.map(until => until && until + 40_000))}
      vi.stubGlobal("fetch", vi.fn().mockResolvedValueOnce(response(sample)).mockImplementation(async () => (
        response(newer, servedAt + 40_000)
      )))
      await owner.poll(true)
      vi.advanceTimersByTime(40_000)
      await owner.poll(true)
      vi.advanceTimersByTime(59_999)
      expect(renderer.setSceneTraffic.mock.calls).toEqual([[sample.rates], [sample.rates]])
      await owner.poll(false)
      expect(renderer.setSceneTraffic).toHaveBeenLastCalledWith(null)
      expect(vi.getTimerCount()).toBe(0)
      await owner.poll(true)
      owner.cancel()
      renderer.setSceneTraffic.mockClear()
      vi.advanceTimersByTime(200_000)
      expect(renderer.setSceneTraffic).not.toHaveBeenCalled()
    })
  })

  it("keeps older snapshots readable without sending more requests", async () => {
    const fetcher = vi.fn()
    vi.stubGlobal("fetch", fetcher)
    const owner = new WorldSceneTraffic(params, new globalThis.Headers(), {}, "")
    await owner.poll(true)
    expect(fetcher).not.toHaveBeenCalled()
  })
})
