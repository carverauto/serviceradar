import {expect, test} from "@playwright/test"
import {resolve} from "node:path"
import {syntheticUpstream, transportTile, transportDetail, transportOverlay} from "./js/lib/god_view/fixtures/world_transport.js"

const html = resolve(process.env.TEST_SRCDIR, process.env.TEST_WORKSPACE, process.env.GOD_VIEW_WORLD_GPU_PAGE)

async function completedBitmapFrame(page) {
  const before = await page.evaluate(() => {
    const {measurements} = window.__SR_BITMAP_GPU__
    measurements.recordFrames = true
    return measurements.frames.length
  })
  await page.waitForFunction(before => window.__SR_BITMAP_GPU__.measurements.frames.length > before, before)
  await page.evaluate(() => {window.__SR_BITMAP_GPU__.measurements.recordFrames = false})
}

const filterQuery = {facet: "availability", value: "unavailable"}

async function openFilteredCapture(page, {query = filterQuery, legacy = false, legacySocket = false} = {}) {
  await page.route("http://localhost:4774/**", route => route.fulfill({path: html, contentType: "text/html"}))
  await page.goto(`http://localhost:4774/?bitmap=1&capture=1${legacy ? "&legacy_membership=1" : ""}${legacySocket ? "&legacy_socket=1" : ""}`)
  await page.waitForFunction(() => {
    const renderer = window.__SR_BITMAP_GPU__?.renderer
    return renderer?.cache.watch && renderer.deck.props.layers[0]?.isLoaded
  })
  await page.evaluate(query => {
    const {renderer} = window.__SR_BITMAP_GPU__
    renderer.setView({target: [192, 192, 0], zoom: 2})
    window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_bitmap_query")({query})
  }, query)
  await membershipSettled(page)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: 2})
}

const membershipSettled = page => page.waitForFunction(() => {
  const {renderer} = window.__SR_BITMAP_GPU__
  return !renderer.membership.pending && renderer.membership.sequence !== null && renderer.deck.props.layers[0].isLoaded
})

const pickWorld = (page, world, counts = false) => page.evaluate(async ({world, counts}) => {
  const {deck} = window.__SR_BITMAP_GPU__.renderer
  const [x, y] = deck.getViewports()[0].project(world)
  const result = await deck.pickObjectAsync({x, y, radius: 4})
  const source = result?.sourceLayer || result?.layer
  const object = result?.object || (result?.picked && source?.props.data.resolve?.(result.index))
  return object ? {id: object.id, zoom: source.props.tile.index.z, ...(counts && {count: object.count})} : null
}, {world, counts})

// Withholds binary membership frames so a replacement view stays pending.
// `rebind` rewrites binding fields in the server's membership:watch reply.
const holdMembershipFrames = (page, rebind = null) => page.evaluate(rebind => {
  const harness = window.__SR_BITMAP_GPU__, socket = harness.renderer.channel.socket.conn
  const deliver = socket.onmessage
  harness.heldFrames = []
  socket.onmessage = event => {
    if (event.data instanceof ArrayBuffer) {harness.heldFrames.push(event); return}
    const message = JSON.parse(event.data)
    if (rebind && message[3] === "phx_reply" && message[4].response?.view_digest) {
      Object.assign(message[4].response, rebind)
      deliver({data: JSON.stringify(message)})
    } else deliver(event)
  }
  harness.releaseFrames = () => {
    socket.onmessage = deliver
    for (const event of harness.heldFrames.splice(0)) deliver(event)
  }
}, rebind)

const setView = (page, view) => page.evaluate(view => window.__SR_BITMAP_GPU__.renderer.setView(view), view)

const vendorQuery = {facet: "vendor", value: "Example A"}

async function expectFilteredConnections(page, zoom, legacy) {
  await setView(page, {target: [192, 192, 0], zoom})
  await membershipSettled(page)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0], true)).toEqual({id: "synthetic-aggregate-5", zoom, count: 15})
  expect(await pickWorld(page, [166, 166, 0], true)).toEqual({id: "synthetic-5-0", zoom, count: 1})
  expect(await pickWorld(page, [179, 179, 0])).toBeNull()
  expect(await pickWorld(page, [205, 205, 0], true)).toEqual(legacy ? null : {id: "synthetic-relation-synthetic-5-3", zoom, count: 1})
  // The synthetic transport does not generate clipped portals. Both ends
  // of this fully selected bundle share a tile through level two.
  if (zoom <= 2) {
    expect(await pickWorld(page, [205, 179, 0], true)).toEqual(legacy ? null : {id: "synthetic-relation-synthetic-5-1", zoom, count: 2})
    const animatedTargets = await page.evaluate(() => {
      const {deck} = window.__SR_BITMAP_GPU__.renderer
      return deck.layerManager.getLayers().filter(layer => layer.id.endsWith("-packets"))
        .flatMap(layer => {
          const endpoints = layer.props.data.attributes.instanceEndpoints
          return Array.from({length: layer.props.data.length}, (_, row) => Array.from(endpoints.subarray(row * 4, row * 4 + 4)))
        }).filter(([x, y]) => Math.abs(x - 192) < 0.01 && Math.abs(y - 192) < 0.01)
        .map(([, , x, y]) => [Math.round(x), Math.round(y)])
    })
    expect(animatedTargets).toEqual(legacy ? [] : [[218, 166]])
  }
}

const watchProtocols = page => page.evaluate(() => window.__SR_BITMAP_GPU__.samples.watchProtocols.slice())
// Requests sent before the first rejection ask for version 2; every later one stays on version 1.
const fellBackOnce = protocols => {
  const pinned = protocols.indexOf(1)
  return pinned > 0 && protocols.slice(0, pinned).every(protocol => protocol === 2) && protocols.slice(pinned).every(protocol => protocol === 1)
}

for (const legacy of [false, true]) {
  test(`partial aggregates preserve exact filtered connections across zooms (legacy=${legacy})`, async ({page}) => {
    await openFilteredCapture(page, {query: vendorQuery, legacy})
    for (const zoom of [2, 1, 3]) await expectFilteredConnections(page, zoom, legacy)
    expect(await watchProtocols(page)).not.toContain(legacy ? 2 : 1)
    expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
    await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
  })
}

test("a version 1 socket behind a version 2 manifest falls back to version 1 until it rejoins a version 2 replica", async ({page}) => {
  await openFilteredCapture(page, {query: vendorQuery, legacySocket: true})
  for (const zoom of [2, 1]) await expectFilteredConnections(page, zoom, true)
  const fallback = await watchProtocols(page)
  expect(fellBackOnce(fallback)).toBe(true)
  await expect(page.getByRole("status")).not.toContainText("Topology query unavailable")
  await page.evaluate(() => {
    const harness = window.__SR_BITMAP_GPU__
    harness.setReplicas({socketV2: true})
    harness.renderer.channel.socket.conn.close()
  })
  await page.waitForFunction(count => window.__SR_BITMAP_GPU__.samples.watchProtocols.length > count, fallback.length)
  await expectFilteredConnections(page, 2, false)
  expect((await watchProtocols(page)).slice(fallback.length).every(protocol => protocol === 2)).toBe(true)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
})

test("a version 1 replica stays on version 1 when it rejects version 2 again after a reconnect", async ({page}) => {
  await openFilteredCapture(page, {query: vendorQuery, legacySocket: true})
  await expectFilteredConnections(page, 2, true)
  const before = (await watchProtocols(page)).length
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.channel.socket.conn.close())
  await page.waitForFunction(count => window.__SR_BITMAP_GPU__.samples.watchProtocols.slice(count).includes(1), before)
  await expectFilteredConnections(page, 2, true)
  expect(fellBackOnce((await watchProtocols(page)).slice(before))).toBe(true)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
})

test("an equal-generation manifest from a version 1 replica does not withdraw version 2", async ({page}) => {
  await openFilteredCapture(page, {query: vendorQuery})
  await expectFilteredConnections(page, 2, false)
  const before = (await watchProtocols(page)).length
  for (const manifestV2 of [false, true, false]) {
    await page.evaluate(async manifestV2 => {
      const harness = window.__SR_BITMAP_GPU__
      harness.setReplicas({manifestV2})
      await harness.renderer.refreshManifest()
    }, manifestV2)
    await expectFilteredConnections(page, 2, false)
  }
  expect((await watchProtocols(page)).slice(before)).not.toContain(1)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
})

test("filtered geometry remains pickable while pan and zoom membership is delayed", async ({page}) => {
  await openFilteredCapture(page)
  let previousZoom = 2
  for (const view of [
    {target: [288, 192, 0], zoom: 2},
    {target: [192, 192, 0], zoom: 3},
    {target: [192, 192, 0], zoom: 1},
  ]) {
    expect(await pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: previousZoom})
    expect(await pickWorld(page, [205, 205, 0])).toMatchObject({id: "synthetic-relation-synthetic-5-3"})
    await holdMembershipFrames(page)
    await setView(page, view)
    await page.waitForFunction(() => window.__SR_BITMAP_GPU__.heldFrames.length > 0 && window.__SR_BITMAP_GPU__.renderer.membership.pending)
    await completedBitmapFrame(page)
    expect(await pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: previousZoom})
    expect(await pickWorld(page, [205, 205, 0])).toMatchObject({id: "synthetic-relation-synthetic-5-3"})
    await page.evaluate(() => window.__SR_BITMAP_GPU__.releaseFrames())
    await membershipSettled(page)
    await completedBitmapFrame(page)
    await expect.poll(() => pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: view.zoom})
    previousZoom = view.zoom
  }
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
})

test("retained filtered geometry fails closed on query change", async ({page}) => {
  await openFilteredCapture(page)
  await holdMembershipFrames(page)
  // Same admitted devices under a different expression: only fail-closed
  // clearing, not the new result, can hide the node while frames are held.
  await page.evaluate(query => window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_bitmap_query")({query}), {all: [filterQuery]})
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.heldFrames.length > 0)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membership.entries.size)).toBe(0)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0])).toBeNull()
  await page.evaluate(() => window.__SR_BITMAP_GPU__.releaseFrames())
  await membershipSettled(page)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: 2})
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
})

for (const field of ["dictionary_epoch", "authority_fingerprint"]) {
  test(`retained filtered geometry fails closed when a pan rebinds ${field}`, async ({page}) => {
    await openFilteredCapture(page)
    await holdMembershipFrames(page, {[field]: "synthetic-changed-identity"})
    await setView(page, {target: [288, 192, 0], zoom: 2})
    await page.waitForFunction(field => window.__SR_BITMAP_GPU__.renderer.membership.binding?.[field] === "synthetic-changed-identity", field)
    expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membership.entries.size)).toBe(0)
    await completedBitmapFrame(page)
    await expect.poll(() => pickWorld(page, [192, 192, 0])).toBeNull()
    await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
  })
}

test("retained filtered geometry expires 10s after a stalled pan despite further camera moves", async ({page}) => {
  test.setTimeout(90000)
  await openFilteredCapture(page)
  await holdMembershipFrames(page)
  const started = Date.now()
  await setView(page, {target: [288, 192, 0], zoom: 2})
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.heldFrames.length > 0 && window.__SR_BITMAP_GPU__.renderer.membership.pending)
  const pendingAt = Date.now()
  // A second camera move must not restart the replacement deadline.
  await page.waitForTimeout(5000)
  const watches = await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membershipPush)
  await setView(page, {target: [192, 192, 0], zoom: 2})
  await page.waitForFunction(watches => window.__SR_BITMAP_GPU__.renderer.membershipPush > watches, watches)
  await page.waitForTimeout(Math.max(0, pendingAt + 8500 - Date.now()))
  await completedBitmapFrame(page)
  expect(await pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: 2})
  await expect.poll(() => page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membership.entries.size),
    {timeout: Math.max(0, started + 12500 - Date.now()), intervals: [100]}).toBe(0)
  expect(Date.now() - started).toBeLessThan(12500)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membership.retainedBufferBytes)).toBe(0)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0])).toBeNull()
  await page.evaluate(() => window.__SR_BITMAP_GPU__.releaseFrames())
  await membershipSettled(page)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: 2})
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
})

test("retained filtered geometry expires 10s after an uncached zoom whose geometry is still loading", async ({page}) => {
  test.setTimeout(90000)
  await openFilteredCapture(page)
  // Holds every finer tile response; the cache's own 15s abort is later.
  await page.evaluate(() => {
    const harness = window.__SR_BITMAP_GPU__, fetch = window.fetch
    harness.heldTiles = []
    window.fetch = (input, options) => /^\/topology\/tiles\/[^/]+\/3\//.test(new URL(input, location.href).pathname) ?
      new Promise(resolve => harness.heldTiles.push(() => resolve(fetch(input, options)))) : fetch(input, options)
    harness.releaseTiles = () => {
      window.fetch = fetch
      for (const release of harness.heldTiles.splice(0)) release()
    }
  })
  const started = Date.now()
  await setView(page, {target: [192, 192, 0], zoom: 3})
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.heldTiles.length > 0)
  await completedBitmapFrame(page)
  expect(await pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: 2})
  // A valid higher-sequence refresh of the previous view is not a replacement.
  await page.waitForTimeout(Math.max(0, started + 5000 - Date.now()))
  expect(await page.evaluate(() => {
    const {samples, refreshMembership} = window.__SR_BITMAP_GPU__, before = samples.membershipFrames
    refreshMembership()
    return samples.membershipFrames - before
  })).toBe(1)
  await setView(page, {target: [200, 200, 0], zoom: 3})
  await expect.poll(() => page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membership.entries.size),
    {timeout: Math.max(0, started + 12500 - Date.now()), intervals: [100]}).toBe(0)
  expect(Date.now() - started).toBeLessThan(12500)
  const watches = await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membershipPush)
  // The reset retry must not rebind the previous view while geometry is missing.
  await page.waitForTimeout(3000)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.heldTiles.length)).toBeGreaterThan(0)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membershipPush)).toBe(watches)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.membership.entries.size)).toBe(0)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0])).toBeNull()
  await page.evaluate(() => window.__SR_BITMAP_GPU__.releaseTiles())
  await membershipSettled(page)
  await completedBitmapFrame(page)
  await expect.poll(() => pickWorld(page, [192, 192, 0])).toEqual({id: "synthetic-aggregate-5", zoom: 3})
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
})

test("binary overlays survive refinement, reconnect and device teardown", async ({page}) => {
  await page.route("http://localhost:4774/**", route => route.fulfill({path: html, contentType: "text/html"}))
  await page.goto("http://localhost:4774/?bitmap=1")
  await page.getByRole("button", {name: "Zoom tiles", exact: true}).click()
  await page.getByRole("button", {name: "Toggle query", exact: true}).click()
  const active = () => page.waitForFunction(() => {
    const {renderer, samples} = window.__SR_BITMAP_GPU__
    return renderer.channel?.state === "joined" && renderer.cache.watch && samples.acknowledgements > 0 &&
      !renderer.membership.pending && renderer.membership.entries.size > 0 && renderer.overlays.entries.size > 0 &&
      renderer.deck.props.layers[0].isLoaded && renderer.membership.entries.size === renderer.cache.visible.size &&
      [...renderer.cache.visible.keys()].every(key => renderer.membership.entries.get(key)?.revision === renderer.cache.entries.get(key)?.geometry.revision)
  })
  const transition = async (button, target, zoom) => {
    const before = await page.evaluate(() => {
      const {renderer, samples} = window.__SR_BITMAP_GPU__
      return {keys: [...renderer.cache.visible.keys()].sort().join(","), sequence: renderer.membership.sequence.toString(), acks: samples.acknowledgements}
    })
    await page.getByRole("button", {name: button, exact: true}).click()
    await page.waitForFunction(({before, target, zoom}) => {
      const {renderer, samples} = window.__SR_BITMAP_GPU__, view = renderer.deck.getViewports()[0]
      return view.zoom === zoom && view.target[0] === target[0] && view.target[1] === target[1] &&
        [...renderer.cache.visible.keys()].sort().join(",") !== before.keys &&
        renderer.membership.sequence > BigInt(before.sequence) && samples.acknowledgements > before.acks
    }, {before, target, zoom})
    await active()
    await completedBitmapFrame(page)
  }
  await active()
  for (let cycle = 0; cycle < 4; cycle += 1) {
    await transition("Overview tiles", [256, 256], 0.5)
    await transition("Pan tiles", [64 + ((cycle + 1) * 97) % 384, 64 + ((cycle + 1) * 73) % 384], 3)
  }
  for (const name of ["Disconnect socket", "Change authority"]) {
    const before = await page.evaluate(() => window.__SR_BITMAP_GPU__.samples.acknowledgements)
    await page.getByRole("button", {name, exact: true}).click()
    await page.waitForFunction(before => window.__SR_BITMAP_GPU__.samples.acknowledgements > before, before)
    await active()
    await completedBitmapFrame(page)
  }
  const retained = await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics())
  expect(retained.rendererMode).toBe("webgpu")
  expect(retained.geometryEntries).toBeLessThanOrEqual(64)
  expect(retained.membershipRetainedBytes + retained.overlayChargedBytes).toBeLessThanOrEqual(8 * 1024 * 1024)
  expect(retained.errors).toEqual([])
  await page.getByRole("button", {name: "Toggle binary", exact: true}).click()
  await expect(page.getByRole("status")).toContainText("membership protocol is not available")
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().membershipRetainedBytes)).toBe(0)
  await page.getByRole("button", {name: "Teardown renderer", exact: true}).click()
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.metrics().gpuDevices === 0)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().gpuBufferBytes)).toBe(0)
  await page.getByRole("button", {name: "Remount renderer", exact: true}).click()
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.metrics().gpuDevices === 1)
  await page.getByRole("button", {name: "Teardown renderer", exact: true}).click()
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.metrics().gpuDevices === 0)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
})

test("hidden membership and availability glyphs cannot pick or obscure a visible glyph", async ({page}) => {
  await page.route("http://localhost:4774/**", route => route.fulfill({path: html, contentType: "text/html"}))
  await page.goto("http://localhost:4774/?bitmap=1&capture=1")
  await page.waitForFunction(() => {
    const renderer = window.__SR_BITMAP_GPU__?.renderer
    return renderer?.cache.watch && renderer.deck.props.layers[0]?.isLoaded && renderer.cache.entries.size > 0
  })
  const pick = () => page.evaluate(async () => {
    const {deck} = window.__SR_BITMAP_GPU__.renderer
    const [x, y] = deck.getViewports()[0].project([192, 192, 0])
    const result = await deck.pickObjectAsync({x, y, radius: 6})
    const source = result?.sourceLayer || result?.layer
    const object = result?.object || (result?.picked && source?.props.data.resolve?.(result.index))
    return object ? {id: object.id, count: object.count, source: source.id} : null
  })
  await completedBitmapFrame(page)
  expect(await pick()).toMatchObject({id: "synthetic-aggregate-5", count: 60})
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_bitmap_query")({query: {facet: "vlan", value: "99"}}))
  await page.waitForFunction(() => !window.__SR_BITMAP_GPU__.renderer.membership.pending && window.__SR_BITMAP_GPU__.renderer.membership.total === 0)
  await completedBitmapFrame(page)
  expect(await pick()).toBeNull()
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_bitmap_query")({query: {all: []}}))
  await page.waitForFunction(() => !window.__SR_BITMAP_GPU__.renderer.membership.pending && window.__SR_BITMAP_GPU__.renderer.membership.total === 1024)
  await completedBitmapFrame(page)
  expect(await pick()).toMatchObject({id: "synthetic-aggregate-5", count: 60})
  // At the public tile-layer boundary, put identical geometry underneath a
  // hidden tile. A canceled picking callback cannot reveal the lower glyph.
  await page.evaluate(() => {clearInterval(window.__SR_BITMAP_GPU__.renderer.timer)})
  for (const state of ["zero", "pending", "stale", "availability"]) {
    await page.evaluate(state => {
      const {renderer} = window.__SR_BITMAP_GPU__
      const layer = window.__SR_BITMAP_GPU__.pickingLayer ||= renderer.deck.props.layers[0]
      const geometry = [...renderer.cache.entries.values()].map(entry => entry.geometry).find(tile => tile.nodes.some(node => node.id === "synthetic-aggregate-5"))
      const membership = renderer.membership.entries
      const changed = new Map([...membership].map(([key, entry]) => [key, {...entry,
        revision: state === "stale" ? "expired-receipt" : entry.revision,
        mask: state === "zero" ? new Uint8Array(entry.mask.length) : entry.mask,
        counts: state === "zero" ? new Uint32Array(entry.counts.length) : entry.counts,
      }]))
      // Public layer inputs: the hidden foreground must not intercept the
      // independently visible base geometry underneath it.
      renderer.deck.setProps({layers: [
        layer.clone({membershipEnabled: false, membershipPending: false, membership: null, filters: {}, links: false})
          .renderSubLayers({id: "visible-underlay", data: geometry}),
        layer.clone({membershipEnabled: true, membershipPending: state === "pending", membership: changed, links: false,
          filters: state === "availability" ? {healthy: false, unavailable: false, unknown: false} : {}})
          .renderSubLayers({id: "hidden-foreground", data: geometry}),
      ]})
    }, state)
    await completedBitmapFrame(page)
    expect(await pick(), state).toMatchObject({id: "synthetic-aggregate-5", count: 60, source: expect.stringContaining("visible-underlay")})
  }
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.metrics().gpuDevices === 0)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
})

test("clearing missing membership restores glyphs and links on retained GPU layers", async ({page}) => {
  await page.route("http://localhost:4774/**", route => route.fulfill({path: html, contentType: "text/html"}))
  await page.goto("http://localhost:4774/?bitmap=1&capture=1")
  await page.waitForFunction(() => {
    const renderer = window.__SR_BITMAP_GPU__?.renderer
    return renderer?.cache.watch && renderer.deck.props.layers[0]?.isLoaded && renderer.cache.entries.size > 0 &&
      renderer.overlays.entries.size > 0
  })
  const scene = () => page.evaluate(() => {
    const {renderer} = window.__SR_BITMAP_GPU__
    const layer = renderer.deck.props.layers[0]
    const geometry = [...renderer.cache.entries.values()].map(entry => entry.geometry)
      .find(tile => tile.nodes.some(node => node.id === "synthetic-aggregate-5"))
    const node = geometry.nodes.findIndex(item => item.id === "synthetic-aggregate-5")
    const edge = geometry.edges.find(item => item.source === node || item.target === node)
    const point = index => [geometry.positions[index * 2], geometry.positions[index * 2 + 1], 0]
    const [sx, sy] = point(edge.source), [tx, ty] = point(edge.target)
    return {layerId: layer.id, revision: geometry.revision, overlays: renderer.overlays.entries.size,
      glyph: point(node), link: [(sx + tx) / 2, (sy + ty) / 2, 0], linkId: edge.id}
  })
  const pick = world => page.evaluate(async world => {
    const {deck} = window.__SR_BITMAP_GPU__.renderer
    const [x, y] = deck.getViewports()[0].project(world)
    const result = await deck.pickObjectAsync({x, y, radius: 4})
    const source = result?.sourceLayer || result?.layer
    const object = result?.object || (result?.picked && source?.props.data.resolve?.(result.index))
    return object ? {id: object.id, source: source?.id ?? null} : null
  }, world)
  await completedBitmapFrame(page)
  const before = await scene()
  expect(await pick(before.glyph)).toMatchObject({id: "synthetic-aggregate-5"})
  expect(await pick(before.link)).toMatchObject({id: before.linkId})
  await page.evaluate(async () => {
    const {renderer} = window.__SR_BITMAP_GPU__
    clearInterval(renderer.timer)
    await renderer.overlays.polling
    // Public layer inputs cover a missing tile receipt after pending state.
    // This component case does not claim a complete server/channel lifecycle.
    renderer.deck.setProps({layers: [renderer.deck.props.layers[0].clone({membershipEnabled: true, membershipPending: true, membership: new Map()})]})
  })
  await completedBitmapFrame(page)
  await page.evaluate(() => {
    const {renderer} = window.__SR_BITMAP_GPU__
    renderer.deck.setProps({layers: [renderer.deck.props.layers[0].clone({membershipPending: false})]})
    window.__SR_BITMAP_GPU__.clearInputs = {
      geometry: new Map([...renderer.cache.entries].map(([key, entry]) => [key, entry.geometry])),
      overlays: new Map(renderer.overlays.entries),
      filters: renderer.filters,
    }
  })
  await completedBitmapFrame(page)
  expect(await pick(before.glyph)).toBeNull()
  expect(await pick(before.link)).toBeNull()
  const hidden = await scene()
  expect(hidden.layerId).toBe(before.layerId)
  expect(hidden.revision).toBe(before.revision)
  expect(await page.evaluate(() => {
    const layer = window.__SR_BITMAP_GPU__.renderer.deck.props.layers[0]
    return {enabled: layer.props.membershipEnabled, pending: layer.props.membershipPending, entries: layer.props.membership.size}
  })).toEqual({enabled: true, pending: false, entries: 0})
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_bitmap_query")({query: null}))
  await page.waitForFunction(() => {
    const renderer = window.__SR_BITMAP_GPU__.renderer
    return renderer.bitmapQuery === null && renderer.membership.pending === false && renderer.membership.entries.size === 0
  })
  await completedBitmapFrame(page)
  const cleared = await scene()
  expect(cleared.layerId).toBe(before.layerId)
  expect(cleared.revision).toBe(before.revision)
  expect(cleared.overlays).toBe(hidden.overlays)
  expect(await page.evaluate(() => {
    const {renderer, clearInputs} = window.__SR_BITMAP_GPU__
    return [...clearInputs.geometry].every(([key, geometry]) => renderer.cache.entries.get(key)?.geometry === geometry) &&
      [...clearInputs.overlays].every(([key, overlay]) => renderer.overlays.entries.get(key) === overlay) &&
      renderer.filters === clearInputs.filters
  })).toBe(true)
  expect(await pick(before.glyph)).toMatchObject({id: "synthetic-aggregate-5", source: expect.stringContaining(before.layerId)})
  expect(await pick(before.link)).toMatchObject({id: before.linkId, source: expect.stringContaining(before.layerId)})
  await page.evaluate(() => window.__SR_BITMAP_GPU__.renderer.destroy())
  await page.waitForFunction(() => window.__SR_BITMAP_GPU__.metrics().gpuDevices === 0)
  expect(await page.evaluate(() => window.__SR_BITMAP_GPU__.metrics().errors)).toEqual([])
})

test("compute pipelines retain their own bindings after another pipeline retires its input", async ({page}) => {
  await page.route("http://localhost:4774/", route => route.fulfill({path: html, contentType: "text/html"}))
  await page.goto("http://localhost:4774/")
  await expect(page.locator("#status")).toContainText("decoded tiles=4")
  const result = await page.evaluate(async () => {
    const {device} = window.__SR_WORLD_GPU_SMOKE__.deck
    const input = device.createBuffer({data: new Uint32Array([7]), usage: GPUBufferUsage.STORAGE})
    const nextInput = device.createBuffer({data: new Uint32Array([19]), usage: GPUBufferUsage.STORAGE})
    const output = device.createBuffer({byteLength: 4, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC})
    const makePipeline = increment => {
      const shader = device.createShader({stage: "compute", source: `
        @group(0) @binding(0) var<storage, read> source: array<u32>;
        @group(0) @binding(1) var<storage, read_write> result: array<u32>;
        @compute @workgroup_size(1) fn main() { result[0] = source[0] + ${increment}u; }
      `})
      return {shader, pipeline: device.createComputePipeline({shader, shaderLayout: {bindings: [
        {name: "source", type: "storage", group: 0, location: 0},
        {name: "result", type: "storage", group: 0, location: 1},
      ]}})}
    }
    const first = makePipeline(0)
    const second = makePipeline(1)
    const dispatch = pipeline => {
      const pass = device.beginComputePass({})
      pass.setPipeline(pipeline)
      pass.dispatch(1)
      pass.end()
      device.submit()
    }
    device.handle.pushErrorScope("validation")
    first.pipeline.setBindings({source: input, result: output})
    dispatch(first.pipeline)
    second.pipeline.setBindings({source: nextInput, result: output})
    dispatch(second.pipeline)
    await device.handle.queue.onSubmittedWorkDone()
    input.destroy()
    first.pipeline.setBindings({source: nextInput, result: output})
    dispatch(first.pipeline)
    const error = (await device.handle.popErrorScope())?.message ?? null
    const bytes = error ? null : await output.readAsync()
    const value = bytes ? new DataView(bytes.buffer, bytes.byteOffset, 4).getUint32(0, true) : null
    for (const resource of [first.pipeline, first.shader, second.pipeline, second.shader, nextInput, output]) resource.destroy()
    return {error, value}
  })
  expect(result).toEqual({error: null, value: 19})
})

test("HTTP bootstrap recovers and search, picking, detail return and invalidation share retained tiles", async ({page}) => {
  const version = "00000000-0000-4000-8000-000000000478"
  const revision = "a".repeat(64)
  const errors = []
  const tileRequests = []
  let manifestRequests = 0
  let detailRequests = 0
  let watchId = 0
  let socket
  let joinRef
  page.on("pageerror", error => errors.push(error.message))
  await page.routeWebSocket("**/socket/websocket**", connection => {
    socket = connection
    connection.onMessage(raw => {
      const [join, ref, topic, event] = JSON.parse(raw)
      if (event === "phx_join") {
        joinRef = join
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {layout_version: version, generation: 1}}]))
      } else if (event === "tiles:watch") {
        watchId += 1
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {watch_id: watchId}}]))
      } else if (event === "heartbeat") {
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {}}]))
      }
    })
  })
  await page.route("http://localhost:4774/**", async route => {
    const url = new URL(route.request().url())
    const headers = {"x-sr-topology-layout-version": version, "x-sr-topology-generation": "1"}
    if (url.pathname === "/") return route.fulfill({path: html, contentType: "text/html"})
    if (url.pathname === "/topology/tiles/manifest") {
      manifestRequests += 1
      if (manifestRequests === 1) return route.fulfill({status: 503, json: {error: "not_ready"}})
      return route.fulfill({json: {layout_version: version, generation: 1, zmax: 16, extent: 2 ** 24, node_count: 2, relation_count: 1, world_overlay_protocol: 1, bounds: [[192 * 32768, 192 * 32768], [208 * 32768, 216 * 32768]]}})
    }
    if (url.pathname === "/topology/tiles/search") {
      expect(url.searchParams.get("device_id")).toBe("invented-device-a")
      return route.fulfill({json: {layout_version: version, generation: 1, device_id: "invented-device-a", x: 192 * 32768, y: 192 * 32768, zoom: 2}})
    }
    const tile = url.pathname.match(/\/topology\/tiles\/[^/]+\/(\d+)\/(\d+)\/(\d+)$/)
    if (tile) {
      const [, z, x, y] = tile.map(Number)
      const etag = `"${version}:${revision}"`
      const conditional = route.request().headers()["if-none-match"]
      tileRequests.push({id: `${z}/${x}/${y}`, conditional})
      if (conditional === etag) return route.fulfill({status: 304, headers: {...headers, etag}})
      const bytes = transportTile({z, x, y})
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.apache.arrow.file", headers: {...headers, etag}})
    }
    if (url.pathname.startsWith("/topology/overlays/")) {
      const [z, x, y] = url.pathname.split("/").slice(-3).map(Number)
      const bytes = transportOverlay({z, x, y}, version, revision)
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.serviceradar.world-overlay"})
    }
    if (url.pathname === "/topology/details") {
      expect(url.searchParams.get("id")).toBe("invented-device-a")
      expect(url.searchParams.get("kind")).toBe("device")
      return route.fulfill({json: {details: {device: {id: "invented-device-a", label: "Synthetic access"}, scene: {kind: "neighborhood", id: "invented-device-a"}}}})
    }
    if (url.pathname === "/topology/snapshot/latest") {
      detailRequests += 1
      const bytes = transportDetail()
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.apache.arrow.file", headers: {...headers,
        "x-sr-god-view-schema": "3", "x-sr-god-view-revision": "1", "x-sr-god-view-generated-at": "2026-01-01T00:00:00Z"}})
    }
    return route.fulfill({status: 404})
  })
  await page.goto("http://localhost:4774/?transport=1")
  await expect(page.getByRole("status")).toContainText("HTTP 503")
  await expect(page.getByRole("status")).toContainText("2 devices", {timeout: 15000})
  await page.getByRole("button", {name: "Share map", exact: true}).click()
  await expect(page.getByRole("textbox", {name: "Map link", exact: true})).toBeVisible()
  await page.mouse.click(80, 450)
  await expect(page.getByRole("textbox", {name: "Map link", exact: true})).toBeHidden()
  await page.getByRole("button", {name: "Share map", exact: true}).click()
  await page.keyboard.press("Escape")
  await expect(page.getByRole("textbox", {name: "Map link", exact: true})).toBeHidden()
  await page.getByRole("button", {name: "Share map", exact: true}).click()
  await page.getByRole("button", {name: "Close map popup", exact: true}).click()
  await expect(page.getByRole("textbox", {name: "Map link", exact: true})).toBeHidden()
  await page.getByRole("textbox", {name: "Find device by ID"}).fill("invented-device-a")
  await page.getByRole("button", {name: "Find", exact: true}).click()
  await expect(page.getByRole("button", {name: "Open neighborhood"})).toBeVisible()
  await page.waitForFunction(() => {
    const viewport = window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()[0]
    return viewport.zoom === 2 && viewport.target[0] === 192 && viewport.target[1] === 192
  })
  await page.waitForFunction(() => window.__SR_WORLD_TRANSPORT__.renderer.overlays.entries.size > 0)
  const location = await page.evaluate(() => {
    const renderer = window.__SR_WORLD_TRANSPORT__.renderer
    const [x, y] = renderer.deck.getViewports()[0].project([192, 192, 0])
    return {x, y, camera: renderer.viewState.target}
  })
  await page.mouse.click(location.x, location.y)
  await page.getByRole("button", {name: "Open neighborhood"}).click()
  await expect(page.getByRole("button", {name: "Back to map"})).toBeVisible()
  // Controls target the visible ELK scene; the retained map camera must stay put.
  const detailCamera = await page.evaluate(() => {
    const {renderer, events} = window.__SR_WORLD_TRANSPORT__
    const viewport = renderer.detailRenderer.context.state.deck.getViewports()[0]
    const camera = {zoom: viewport.zoom, target: viewport.target}
    events.get("god_view:set_zoom_mode")({mode: "global"})
    return camera
  })
  await expect.poll(() => page.evaluate(() =>
    window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer.context.state.deck.getViewports()[0].zoom
  )).not.toBe(detailCamera.zoom)
  expect(await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()[0].zoom)).toBe(2)
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:reset_view")({}))
  await expect.poll(() => page.evaluate(() =>
    window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer.context.state.deck.getViewports()[0].zoom
  )).toBeCloseTo(detailCamera.zoom, 5)
  await expect.poll(() => page.evaluate(() =>
    window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer.context.state.deck.props.layers
      .some(layer => layer.id === "god-view-atmosphere-particles" && layer.props.data.length > 0)
  )).toBe(true)
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_layers")({layers: {atmosphere: false}}))
  await expect.poll(() => page.evaluate(() =>
    window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer.context.state.deck.props.layers
      .some(layer => layer.id === "god-view-atmosphere-particles")
  )).toBe(false)
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:reset_view")({}))
  await expect(page.getByRole("button", {name: "Back to map"})).toBeVisible()
  const loaded = tileRequests.length
  await page.getByRole("button", {name: "Back to map"}).click()
  await expect.poll(() => page.evaluate(async ({x, y}) => {
    const renderer = window.__SR_WORLD_TRANSPORT__.renderer
    return (await renderer.deck.pickObjectAsync({x, y, radius: 6}))?.object?.id
  }, location)).toBe("invented-device-a")
  await page.mouse.click(location.x, location.y)
  await page.getByRole("button", {name: "Open neighborhood"}).click()
  await expect(page.getByRole("button", {name: "Back to map"})).toBeVisible()
  // Reopening a cached scene retains the operator's Traffic setting.
  expect(await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer.context.state.layers.atmosphere)).toBe(false)
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_layers")({layers: {atmosphere: true}}))
  await expect.poll(() => page.evaluate(() =>
    window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer.context.state.deck.props.layers
      .some(layer => layer.id === "god-view-atmosphere-particles" && layer.props.data.length > 0)
  )).toBe(true)
  expect(detailRequests).toBe(1)
  await page.getByRole("button", {name: "Back to map"}).click()
  await page.waitForFunction(() => window.__SR_WORLD_TRANSPORT__.renderer.cache.watch?.id > 0)
  expect(await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.viewState.target)).toEqual(location.camera)
  expect(tileRequests.length).toBe(loaded)
  socket.send(JSON.stringify([joinRef, null, "topology:tiles", "topology_invalidated", {
    layout_version: version, generation: 1, watch_id: watchId, dirty_tiles: ["2/1/1"], reset: false,
  }]))
  await expect.poll(() => tileRequests.length).toBe(loaded + 1)
  expect(tileRequests.at(-1)).toEqual({id: "2/1/1", conditional: `"${version}:${revision}"`})
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:reset_view")({}))
  await page.waitForFunction(() => {
    const viewport = window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()[0]
    return viewport.zoom > 4 && viewport.target[0] === 200 && viewport.target[1] === 204
  })
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.events.get("god_view:set_zoom_mode")({mode: "global"}))
  await page.waitForFunction(() => window.__SR_WORLD_TRANSPORT__.renderer.deck.props.layers[0]?.isLoaded)
  const clusterLocation = await page.evaluate(() => {
    const viewport = window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()[0]
    const [x, y] = viewport.project([200, 204, 0])
    return {x, y}
  })
  await expect.poll(() => page.evaluate(async ({x, y}) =>
    (await window.__SR_WORLD_TRANSPORT__.renderer.deck.pickObjectAsync({x, y, radius: 6}))?.object?.kind,
  clusterLocation)).toBe("aggregate")
  await page.mouse.click(clusterLocation.x, clusterLocation.y)
  await expect.poll(() => page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()[0].zoom)).toBe(2)
  await expect(page.getByRole("button", {name: "Show members", exact: true})).toBeHidden()
  await expect.poll(() => page.evaluate(() => {
    const renderer = window.__SR_WORLD_TRANSPORT__.renderer
    return [...renderer.cache.entries.values()].some(entry => entry.geometry.key.z === 2 && entry.geometry.nodes.filter(node => node.kind === "device").length === 2)
  })).toBe(true)
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.destroy())
  await page.unrouteAll({behavior: "wait"})
  expect(errors).toEqual([])
})

test("horizon egress overlay renders router -> interface -> upstream ASN with health, sources, and Horizon-only absence of BGP data on WebGPU", async ({page}, testInfo) => {
  await page.setViewportSize({width: 1280, height: 720})
  const version = "00000000-0000-4000-8000-000000000478"
  const revision = "a".repeat(64)
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.routeWebSocket("**/socket/websocket**", connection => {
    connection.onMessage(raw => {
      const [join, ref, topic, event] = JSON.parse(raw)
      if (event === "phx_join") {
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {layout_version: version, generation: 1}}]))
      } else if (event === "tiles:watch") {
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {watch_id: 1}}]))
      } else if (event === "heartbeat") {
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {}}]))
      }
    })
  })
  await page.route("http://localhost:4774/**", async route => {
    const url = new URL(route.request().url())
    const headers = {"x-sr-topology-layout-version": version, "x-sr-topology-generation": "1"}
    if (url.pathname === "/") return route.fulfill({path: html, contentType: "text/html"})
    if (url.pathname === "/topology/tiles/manifest") {
      return route.fulfill({json: {layout_version: version, generation: 1, zmax: 16, extent: 2 ** 24, node_count: 2, relation_count: 1, world_overlay_protocol: 1, bounds: [[192 * 32768, 192 * 32768], [208 * 32768, 216 * 32768]]}})
    }
    if (url.pathname === "/topology/tiles/search") {
      return route.fulfill({json: {layout_version: version, generation: 1, device_id: "invented-device-a", x: 192 * 32768, y: 192 * 32768, zoom: 2}})
    }
    const tile = url.pathname.match(/\/topology\/tiles\/[^/]+\/(\d+)\/(\d+)\/(\d+)$/)
    if (tile) {
      const [, z, x, y] = tile.map(Number)
      const bytes = transportTile({z, x, y, external: url.searchParams.get("layers") === "external"})
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.apache.arrow.file", headers: {...headers, etag: `"${version}:${revision}"`}})
    }
    if (url.pathname.startsWith("/topology/overlays/")) {
      const [z, x, y] = url.pathname.split("/").slice(-3).map(Number)
      const bytes = transportOverlay({z, x, y}, version, revision)
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.serviceradar.world-overlay"})
    }
    if (url.pathname === "/topology/details") {
      return route.fulfill({json: {details: {device: {id: "invented-device-a", label: "Synthetic access"}, scene: {kind: "neighborhood", id: "invented-device-a"}}}})
    }
    if (url.pathname === "/topology/snapshot/latest") {
      const bytes = transportDetail()
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.apache.arrow.file", headers: {...headers,
        "x-sr-god-view-schema": "3", "x-sr-god-view-revision": "1", "x-sr-god-view-generated-at": "2026-01-01T00:00:00Z"}})
    }
    return route.fulfill({status: 404})
  })

  const egressPayload = {
    max_hops: 1,
    truncated: false,
    egress_devices: [
      {
        id: "invented-device-a",
        kind: "Device",
        label: "Synthetic access",
        ip: "192.0.2.1",
        if_name: "et-0/0/0",
        if_index: 12,
        egress_source: "bmp",
        port_speed_mbps: 10000,
      },
    ],
    external_nodes: [
      {
        id: "asn:64512",
        kind: "ASN",
        label: "Example Transit",
        asn: 64512,
        outage_state: "confirmed_outage",
        port_speed_mbps: 100000,
        health: "down",
        has_bmp_session_data: true,
        last_transition_at: "2026-11-27T12:15:00Z",
        health_sources: [
          {kind: "bmp", state: "down", live_count: 1, up_count: 0, down_count: 1, total_count: 1, last_transition_at: "2026-11-27T12:15:00Z"},
          {kind: "horizon_outage", state: "confirmed_outage"},
        ],
      },
      {
        id: "asn:64513",
        kind: "ASN",
        label: "Backup Transit",
        asn: 64513,
        outage_state: "confirmed_outage",
        health: "degraded",
        has_bmp_session_data: false,
        health_sources: [{kind: "horizon_outage", state: "confirmed_outage"}],
      },
      {id: "198.51.100.0/24", kind: "Prefix", label: "198.51.100.0/24", asn: 64512},
      {id: "ixp:iad-01", kind: "IXP", label: "Example IXP"},
      {id: "saas:example-api", kind: "SaasTarget", label: "Example SaaS"},
      {id: "vantage:probe-01", kind: "Vantage", label: "Horizon Probe 1"},
      {id: "asn:64599", kind: "ASN", label: "Second Hop Provider", asn: 64599},
    ],
    edges: [
      {
        src_id: "invented-device-a",
        dst_id: "asn:64512",
        kind: "EGRESSES_TO",
        border_asn: 64512,
        egress_source: "bmp",
        egress_primary: true,
        if_name: "et-0/0/0",
        port_speed_mbps: 10000,
        health: "down",
        bmp_state: "down",
        has_bmp_session_data: true,
        last_transition_at: "2026-11-27T12:15:00Z",
        health_sources: [
          {kind: "bmp", state: "down", live_count: 1, up_count: 0, down_count: 1, total_count: 1, last_transition_at: "2026-11-27T12:15:00Z"},
          {kind: "horizon_outage", state: "confirmed_outage"},
        ],
      },
      {
        src_id: "invented-device-a",
        dst_id: "asn:64512",
        kind: "EGRESSES_TO",
        border_asn: 64512,
        egress_source: "bmp",
        egress_primary: true,
        if_name: "et-0/0/1",
        port_speed_mbps: 10000,
        health: "degraded",
        bmp_state: "partial",
        has_bmp_session_data: true,
        last_transition_at: "2026-11-27T12:10:00Z",
        health_sources: [
          {kind: "bmp", state: "partial", live_count: 2, up_count: 1, down_count: 1, total_count: 2, last_transition_at: "2026-11-27T12:10:00Z"},
        ],
      },
      {
        src_id: "invented-device-a",
        dst_id: "asn:64513",
        kind: "EGRESSES_TO",
        border_asn: 64513,
        egress_source: "manual",
        egress_primary: false,
        if_name: "et-0/0/2",
        port_speed_mbps: 10000,
        health: "degraded",
        bmp_state: "none",
        has_bmp_session_data: false,
        health_sources: [{kind: "horizon_outage", state: "confirmed_outage"}],
      },
      {src_id: "asn:64599", dst_id: "asn:64512", kind: "AS_REL_PROVIDER"},
      {src_id: "asn:64512", dst_id: "ixp:iad-01", kind: "IXP_MEMBER"},
      {src_id: "asn:64512", dst_id: "saas:example-api", kind: "ANYCAST_SERVES"},
      {src_id: "invented-device-a", dst_id: "198.51.100.0/24", kind: "INTERFACE_PREFIX"},
    ],
  }

  await page.goto("http://localhost:4774/?transport=1")
  await expect(page.getByRole("status")).toContainText("2 devices", {timeout: 15000})
  const upstream = [syntheticUpstream.x, syntheticUpstream.y, 0]
  const upstreamInFrame = () => page.evaluate(world => {
    const [viewport] = window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()
    const [x, y] = viewport.project(world)
    return x >= 0 && x < viewport.width && y >= 0 && y < viewport.height
  }, upstream)
  const mapCamera = () => page.evaluate(() => {
    const [{target, zoom}] = window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()
    return {target, zoom}
  })
  const focusedCamera = {target: [192, 192, 0], zoom: 2}
  const send = (name, payload = {}) => page.evaluate(({name, payload}) => {
    window.__SR_WORLD_TRANSPORT__.events.get(name)(payload)
  }, {name, payload})
  const horizon = enabled => send("god_view:set_topology_layers", {layers: {horizon_egress: enabled}})
  const reset = () => send("god_view:reset_view")

  const pickAt = world => page.evaluate(async world => {
    const {deck} = window.__SR_WORLD_TRANSPORT__.renderer
    const [x, y] = deck.getViewports()[0].project(world)
    const hit = await deck.pickObjectAsync({x, y, radius: 5})
    const source = hit?.sourceLayer || hit?.layer
    return (hit?.object || (hit?.picked && source?.props.data.resolve?.(hit.index)))?.id ?? null
  }, world)

  await test.step("Horizon reveals a remote peer from Home after resizing", async () => {
    await expect.poll(upstreamInFrame).toBe(false)
    await page.setViewportSize({width: 1100, height: 600})
    await page.waitForFunction(() => window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()[0].width < 1200)
    await horizon(true)
    await expect.poll(upstreamInFrame).toBe(true)
    await send("god_view:horizon_egress_data", egressPayload)
    await expect.poll(() => pickAt(upstream)).toBe(syntheticUpstream.id)
    // Halfway between the fixture's internal aggregate (200, 204) and peer (432, 420).
    await expect.poll(() => pickAt([316, 312, 0])).toBe("invented-egress")
    await page.screenshot({path: testInfo.outputPath("horizon-upstream-after-resize.png")})
  })

  await test.step("Horizon preserves a manually positioned map and Reset reveals the peer", async () => {
    await horizon(false)
    await page.getByRole("textbox", {name: "Find device by ID"}).fill("invented-device-a")
    await page.getByRole("button", {name: "Find", exact: true}).click()
    await expect(page.getByRole("button", {name: "Open neighborhood"})).toBeVisible()
    await expect.poll(mapCamera).toEqual(focusedCamera)
    await expect.poll(upstreamInFrame).toBe(false)
    await horizon(true)
    await expect.poll(mapCamera).toEqual(focusedCamera)
    await reset()
    await expect.poll(upstreamInFrame).toBe(true)
    await expect.poll(() => pickAt([316, 312, 0])).toBe("invented-egress")
  })

  const panel = page.getByTestId("world-horizon-egress-panel")
  await expect(panel).toBeVisible()
  await expect(panel).toContainText("1 egress · 2 external · 3 links · 2 alerts")
  await expect(panel).toContainText("et-0/0/0 → AS64512 · Example Transit")
  await expect(panel).toContainText("[DOWN]")
  await expect(panel).toContainText("BMP session: down")
  await expect(panel).toContainText("2026-11-27T12:15:00Z")
  await expect(panel).toContainText("et-0/0/1 → AS64512 · Example Transit")
  await expect(panel).toContainText("BMP session: partial (1/2 live up)")
  await expect(panel).toContainText("et-0/0/2 → AS64513 · Backup Transit")
  await expect(panel).toContainText("Horizon upstream outage: confirmed_outage")
  await expect(panel).toContainText("No BGP session data available")
  for (const forbidden of ["Example IXP", "Example SaaS", "Horizon Probe 1", "198.51.100.0/24", "AS64599"]) {
    await expect(panel).not.toContainText(forbidden)
  }
  await page.screenshot({path: testInfo.outputPath("horizon-egress-world-panel.png"), fullPage: false})

  // Open neighborhood detail view (real WebGPU GodViewRenderer) and verify egress layer replay & rendering.
  await page.getByRole("textbox", {name: "Find device by ID"}).fill("invented-device-a")
  await page.getByRole("button", {name: "Find", exact: true}).click()
  await expect(page.getByRole("button", {name: "Open neighborhood"})).toBeVisible()
  await expect.poll(mapCamera).toEqual(focusedCamera)
  await page.getByRole("button", {name: "Open neighborhood"}).click()
  await expect(page.getByRole("button", {name: "Back to map"})).toBeVisible()

  await expect.poll(() => page.evaluate(() => {
    const layers = window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer?.context.state.deck?.props.layers || []
    const nodesLayer = layers.find(layer => layer.id === "god-view-horizon-egress-nodes")
    const edgesLayer = layers.find(layer => layer.id === "god-view-horizon-egress-edges")
    return {
      rendererMode: window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer?.context.state.rendererMode,
      nodes: (nodesLayer?.props.data || []).map(node => node.id).sort(),
      edges: (edgesLayer?.props.data || []).map(edge => `${edge.if_name}:${edge.dst_id}:${edge.health}`).sort(),
    }
  })).toEqual({
    rendererMode: "webgpu",
    nodes: ["asn:64512", "asn:64513"],
    edges: [
      "et-0/0/0:asn:64512:down",
      "et-0/0/1:asn:64512:degraded",
      "et-0/0/2:asn:64513:degraded",
    ],
  })

  // Inspect both the Horizon-only edge (no BGP session data) and BMP-down edge tooltip on the live detail renderer.
  const detailProbe = await page.evaluate(() => {
    const ctx = window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer.context
    const layers = ctx.state.deck.props.layers || []
    const edgesLayer = layers.find(layer => layer.id === "god-view-horizon-egress-edges")
    const downEdge = edgesLayer.props.data.find(edge => edge.if_name === "et-0/0/0")
    const horizonOnlyEdge = edgesLayer.props.data.find(edge => edge.if_name === "et-0/0/2")
    const downTooltip = ctx.rendering.getNodeTooltip({layer: {id: "god-view-horizon-egress-edges"}, object: downEdge})
    ctx.rendering.handlePick({layer: {id: "god-view-horizon-egress-edges"}, object: horizonOnlyEdge})
    return {
      downTooltipHtml: downTooltip?.html || "",
      detailsText: ctx.state.details?.textContent || "",
      detailsVisible: Boolean(ctx.state.details && !ctx.state.details.classList.contains("hidden")),
    }
  })
  expect(detailProbe.downTooltipHtml).toContain("Synthetic access → et-0/0/0 → AS64512 · Example Transit")
  expect(detailProbe.downTooltipHtml).toContain("Health: down")
  expect(detailProbe.downTooltipHtml).toContain("BMP session: down")
  expect(detailProbe.downTooltipHtml).toContain("2026-11-27T12:15:00Z")
  expect(detailProbe.detailsVisible).toBe(true)
  expect(detailProbe.detailsText).toContain("Synthetic access → et-0/0/2 → AS64513 · Backup Transit")
  expect(detailProbe.detailsText).toContain("Health: degraded")
  expect(detailProbe.detailsText).toContain("Horizon upstream outage: confirmed_outage")
  expect(detailProbe.detailsText).toContain("No BGP session data available")

  await page.screenshot({path: testInfo.outputPath("horizon-egress-detail-webgpu.png"), fullPage: false})

  await test.step("Toggling Horizon in a neighborhood preserves the scene and its return camera", async () => {
    const retainedMap = await mapCamera()
    await horizon(false)
    await expect.poll(() => page.evaluate(() => {
      const layers = window.__SR_WORLD_TRANSPORT__.renderer.detailRenderer?.context.state.deck?.props.layers || []
      return layers.some(layer => layer.id.startsWith("god-view-horizon-egress-"))
    })).toBe(false)

    const back = page.getByRole("button", {name: "Back to map"})
    await expect(back).toBeVisible()
    await back.click()
    await expect(back).toBeHidden()
    await expect.poll(mapCamera).toEqual(retainedMap)
  })

  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.destroy())
  await page.unrouteAll({behavior: "wait"})
  expect(errors).toEqual([])
})

test("tiled edge hover tooltip and click panel show rich link metadata and update in place", async ({page}, testInfo) => {
  await page.setViewportSize({width: 1280, height: 720})
  const version = "00000000-0000-4000-8000-000000000478"
  const revision = "a".repeat(64)
  const errors = []
  let detailRequests = 0
  let holdDetail = false
  let releaseDetail = null
  page.on("pageerror", error => errors.push(error.message))
  await page.routeWebSocket("**/socket/websocket**", connection => {
    connection.onMessage(raw => {
      const [join, ref, topic, event] = JSON.parse(raw)
      if (event === "phx_join") {
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {layout_version: version, generation: 1}}]))
      } else if (event === "tiles:watch") {
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {watch_id: 1}}]))
      } else if (event === "heartbeat") {
        connection.send(JSON.stringify([join, ref, topic, "phx_reply", {status: "ok", response: {}}]))
      }
    })
  })
  await page.route("http://localhost:4774/**", async route => {
    const url = new URL(route.request().url())
    const headers = {"x-sr-topology-layout-version": version, "x-sr-topology-generation": "1"}
    if (url.pathname === "/") return route.fulfill({path: html, contentType: "text/html"})
    if (url.pathname === "/topology/tiles/manifest") {
      return route.fulfill({json: {layout_version: version, generation: 1, zmax: 16, extent: 2 ** 24, node_count: 2, relation_count: 1, world_overlay_protocol: 1, bounds: [[192 * 32768, 192 * 32768], [208 * 32768, 216 * 32768]]}})
    }
    const tile = url.pathname.match(/\/topology\/tiles\/[^/]+\/(\d+)\/(\d+)\/(\d+)$/)
    if (tile) {
      const [, z, x, y] = tile.map(Number)
      const bytes = transportTile({z, x, y, external: url.searchParams.get("layers") === "external"})
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.apache.arrow.file", headers: {...headers, etag: `"${version}:${revision}"`}})
    }
    if (url.pathname.startsWith("/topology/overlays/")) {
      const [z, x, y] = url.pathname.split("/").slice(-3).map(Number)
      const bytes = transportOverlay({z, x, y}, version, revision)
      return route.fulfill({body: Buffer.from(bytes), contentType: "application/vnd.serviceradar.world-overlay"})
    }
    if (url.pathname === "/topology/details") {
      detailRequests += 1
      if (holdDetail) await new Promise(resolve => {releaseDetail = resolve})
      const id = url.searchParams.get("id")
      if (id === "invented-link") {
        return route.fulfill({
          json: {
            details: {
              bundle: {
                id: "invented-link",
                relation_count: 1,
                last_seen: null,
                relations: [
                  {
                    id: "rel:invented-uplink-1",
                    topology_class: "backbone",
                    evidence_class: "direct-physical",
                    source_id: "invented-device-a",
                    source_label: "Synthetic access",
                    target_id: "invented-device-b",
                    target_label: "Synthetic endpoint",
                    source_if_name: "eth10",
                    source_if_index: 10,
                    target_if_name: "0/8",
                    target_if_index: 8,
                    speed_bps: 10_000_000_000,
                    stale: false,
                    last_seen: null,
                  },
                ],
              },
              scene: {kind: "bundle_members", id: "invented-link"},
            },
          },
        })
      }
      if (id === "invented-egress") {
        return route.fulfill({
          json: {
            details: {
              bundle: {
                id: "invented-egress",
                relation_count: 1,
                last_seen: null,
                relations: [
                  {
                    id: "rel:invented-egress-1",
                    topology_class: "external",
                    evidence_class: "external-egress",
                    source_id: "invented-device-a",
                    source_label: "Synthetic access",
                    target_id: "asn:64512",
                    target_label: "Example Transit",
                    source_if_name: "et-0/0/0",
                    source_if_index: 12,
                    speed_bps: 10_000_000_000,
                    stale: false,
                    last_seen: null,
                  },
                ],
              },
              scene: {kind: "bundle_members", id: "invented-egress"},
            },
          },
        })
      }
      return route.fulfill({status: 404})
    }
    return route.fulfill({status: 404})
  })

  await page.goto("http://localhost:4774/?transport=1")
  await expect(page.getByRole("status")).toContainText("2 devices", {timeout: 15000})

  // Zoom into tile 2/1/1 so both devices and the backbone link are rendered individually.
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.setView({target: [200, 204, 0], zoom: 4}))
  await page.waitForFunction(() => {
    const renderer = window.__SR_WORLD_TRANSPORT__.renderer
    return renderer.overlays.entries.size > 0 && renderer.deck.props.layers[0]?.isLoaded &&
      [...renderer.cache.entries.values()].some(entry => entry.geometry.key.z >= 2 && entry.geometry.edges.some(edge => edge.id === "invented-link"))
  })

  const projectWorld = world => page.evaluate(world => {
    const [viewport] = window.__SR_WORLD_TRANSPORT__.renderer.deck.getViewports()
    const [x, y] = viewport.project(world)
    return {x, y}
  }, world)

  const midpoint = await projectWorld([200, 204, 0])
  await expect.poll(() => page.evaluate(async ({x, y}) =>
    (await window.__SR_WORLD_TRANSPORT__.renderer.deck.pickObjectAsync({x, y, radius: 6}))?.object?.id ?? null,
  midpoint)).toBe("invented-link")

  // Hold the detail fetch first to observe immediate hover metadata before enrichment resolves.
  holdDetail = true
  await page.mouse.move(midpoint.x, midpoint.y)
  const tooltip = page.locator(".deck-tooltip")
  await expect(tooltip).toBeVisible()
  await expect(tooltip).toContainText("Synthetic access ↔ Synthetic endpoint")
  await expect(tooltip).toContainText("Physical Link")
  await expect(tooltip).toContainText("96.0 Kbps · 120 pps")
  await expect(tooltip).not.toContainText("1 relation")
  await expect(tooltip).not.toContainText("eth10")

  // Release the debounced /topology/details fetch and verify the active tooltip updates in place.
  await expect.poll(() => detailRequests).toBe(1)
  holdDetail = false
  releaseDetail?.()
  releaseDetail = null
  await expect(tooltip).toContainText("10 Gbps")
  await expect(tooltip).toContainText("eth10 ↔ 0/8")
  await page.screenshot({path: testInfo.outputPath("atlas-edge-hover-tooltip.png"), fullPage: false})

  // Clicking the edge opens the selection panel with the enriched link summary.
  await page.mouse.click(midpoint.x, midpoint.y)
  const panelHeading = page.getByRole("heading", {name: "Synthetic access ↔ Synthetic endpoint"})
  await expect(panelHeading).toBeVisible()
  const panel = page.locator("dl").first()
  await expect(panel).toContainText("Physical Link · Direct physical")
  await expect(panel).toContainText("10 Gbps")
  await expect(panel).toContainText("eth10 ↔ 0/8")
  await expect(panel).toContainText("96.0 Kbps · 120 pps")
  await expect(page.locator("body")).not.toContainText("Selected topology connection")
  await page.screenshot({path: testInfo.outputPath("atlas-edge-selection-panel.png"), fullPage: false})

  // Adversarial check: moving the camera while an uncached detail fetch is in flight must not restore a stale tooltip.
  await page.getByRole("button", {name: "Close map popup", exact: true}).click()
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.edgeDetailCache.clear())
  await page.mouse.move(20, 20)
  await expect(tooltip).toBeHidden()
  holdDetail = true
  const beforeAdversarial = detailRequests
  await page.mouse.move(midpoint.x, midpoint.y)
  await expect(tooltip).toBeVisible()
  await expect.poll(() => detailRequests).toBe(beforeAdversarial + 1)
  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.setView({target: [260, 260, 0], zoom: 4}))
  await page.mouse.move(20, 20)
  await expect(tooltip).toBeHidden()
  holdDetail = false
  releaseDetail?.()
  releaseDetail = null
  await page.waitForTimeout(100)
  await expect(tooltip).toBeHidden()

  // Enable Horizon egress layer and verify external link hover shows Horizon metadata without fabricating 0us/0.0%.
  await page.evaluate(() => {
    const {events} = window.__SR_WORLD_TRANSPORT__
    events.get("god_view:set_topology_layers")({layers: {horizon_egress: true}})
    events.get("god_view:horizon_egress_data")({
      max_hops: 1,
      truncated: false,
      egress_devices: [
        {id: "invented-device-a", kind: "Device", label: "Synthetic access", if_name: "et-0/0/0", egress_source: "bmp", port_speed_mbps: 10000},
      ],
      external_nodes: [
        {id: "asn:64512", kind: "ASN", asn: 64512, label: "Example Transit", health: "down", port_speed_mbps: 10000},
      ],
      edges: [
        {
          src_id: "invented-device-a",
          dst_id: "asn:64512",
          kind: "EGRESSES_TO",
          if_name: "et-0/0/0",
          egress_source: "bmp",
          egress_primary: true,
          port_speed_mbps: 10000,
          health: "down",
          avg_rtt_us: null,
          loss_pct: null,
        },
      ],
    })
    window.__SR_WORLD_TRANSPORT__.renderer.setView({target: [256, 256, 0], zoom: 0})
  })

  await expect.poll(() => page.evaluate(async () => {
    const {deck} = window.__SR_WORLD_TRANSPORT__.renderer
    const [x, y] = deck.getViewports()[0].project([316, 312, 0])
    const hit = await deck.pickObjectAsync({x, y, radius: 6})
    const source = hit?.sourceLayer || hit?.layer
    return (hit?.object || (hit?.picked && source?.props.data.resolve?.(hit.index)))?.id ?? null
  })).toBe("invented-egress")

  const egressMidpoint = await projectWorld([316, 312, 0])
  await page.mouse.move(egressMidpoint.x, egressMidpoint.y)
  await expect(tooltip).toBeVisible()
  await expect(tooltip).toContainText("AS64512 · Example Transit")
  await expect(tooltip).toContainText("Internet Egress")
  await expect(tooltip).toContainText("10 Gbps")
  await expect(tooltip).toContainText("et-0/0/0")
  await expect(tooltip).toContainText("bmp (primary)")
  await expect(tooltip).toContainText("down")
  await expect(tooltip).not.toContainText("0us")
  await expect(tooltip).not.toContainText("0.0%")
  await page.screenshot({path: testInfo.outputPath("atlas-external-egress-hover-tooltip.png"), fullPage: false})

  await page.evaluate(() => window.__SR_WORLD_TRANSPORT__.renderer.destroy())
  await page.unrouteAll({behavior: "wait"})
  expect(errors).toEqual([])
})

// Half the length, in CSS pixels, of the route sampled around the camera target.
const FLOW_REACH = 200
// At zoom 6 a tile is 8 world units and its grid step is that over 65535.
const gridStep = 8 / 65535
// The camera target sits on the vertical tile face x = 256 at every zoom here,
// 0.3 grid steps past a zoom 6 grid line.
const SEAM = [256, 256 + 18202.3 * gridStep]
const throughSeam = (dx, dy) => ({from: [SEAM[0] - dx, SEAM[1] - dy], to: [SEAM[0] + dx, SEAM[1] + dy]})
const flowRoutes = [
  {name: "horizontal", zoom: 2, route: throughSeam(256, 0)},
  {name: "horizontal deep-zoom", zoom: 13, route: throughSeam(256, 0)},
  // Rises 0.4 grid steps per tile: flat left of the seam once rounded, not right of it.
  {name: "shallow diagonal", zoom: 6, route: throughSeam(256, 32 * 0.4 * gridStep)},
  {name: "45 degree", zoom: 6, route: throughSeam(200, 200)},
  {name: "38 degree", zoom: 6, route: throughSeam(200, 156)},
  {name: "steep diagonal", zoom: 6, route: throughSeam(120, 240)},
  {name: "16-pixel", zoom: 2, route: throughSeam(2, 0), short: true},
]

async function openFlowRoute(page, route, target, zoom) {
  if (!page.url().startsWith("http://localhost:4774/")) {
    await page.route("http://localhost:4774/**", request => request.fulfill({path: html, contentType: "text/html"}))
    await page.goto(`http://localhost:4774/?flow-route=${encodeURIComponent(JSON.stringify(route))}`)
    await expect(page.locator("#status")).toContainText("GPU smoke: webgpu")
    await page.evaluate(({target, zoom}) => {
      const {deck} = window.__SR_WORLD_GPU_SMOKE__
      deck.layerManager.context.timeline.pause()
      deck.setProps({initialViewState: {target: [...target, 0], zoom}})
    }, {target, zoom})
  } else {
    await page.evaluate(({route, target, zoom}) => {
      const smoke = window.__SR_WORLD_GPU_SMOKE__
      smoke.setFlowRoute(route)
      smoke.deck.layerManager.context.timeline.pause()
      smoke.deck.setProps({initialViewState: {target: [...target, 0], zoom}})
    }, {route, target, zoom})
  }
  await page.waitForFunction(({target, zoom}) => {
    const {deck} = window.__SR_WORLD_GPU_SMOKE__
    const viewport = deck.getViewports()[0]
    const root = deck.props.layers[0]
    if (!viewport || viewport.zoom !== zoom || !root?.isLoaded) return false
    const [cx, cy] = viewport.project([...target, 0])
    if (Math.hypot(cx - viewport.width / 2, cy - viewport.height / 2) > 0.5) return false
    return deck.layerManager.getLayers().filter(layer => layer.id.startsWith(`${root.id}-`) &&
      layer.id.endsWith("-packets") && layer.props.tile.isVisible && layer.props.tile.index.z === zoom).length >= 2
  }, {target, zoom})
}

// Brightness along the route, in travel order, with the camera target in the middle.
async function flowProfile(page, {from, to}, reverse, seconds) {
  await page.evaluate(async seconds => {
    const {deck} = window.__SR_WORLD_GPU_SMOKE__
    deck.layerManager.context.timeline.setTime(seconds * 1000)
    deck.redraw("flow-sample")
    for (let frame = 0; frame < 2; frame += 1) await new Promise(resolve => requestAnimationFrame(resolve))
  }, seconds)
  const clip = {x: 640 - FLOW_REACH - 10, y: 410 - FLOW_REACH - 10, width: 2 * FLOW_REACH + 20, height: 2 * FLOW_REACH + 20}
  const png = (await page.screenshot({clip, scale: "css"})).toString("base64")
  const length = Math.hypot(to[0] - from[0], to[1] - from[1]) * (reverse ? -1 : 1)
  const direction = [(to[0] - from[0]) / length, (to[1] - from[1]) / length]
  return page.evaluate(async ({png, direction, reach}) => {
    const bytes = Uint8Array.from(atob(png), character => character.charCodeAt(0))
    const bitmap = await createImageBitmap(new Blob([bytes], {type: "image/png"}))
    const context = new OffscreenCanvas(bitmap.width, bitmap.height).getContext("2d")
    context.drawImage(bitmap, 0, 0)
    const {data} = context.getImageData(0, 0, bitmap.width, bitmap.height)
    return Array.from({length: 2 * reach + 1}, (_, index) => {
      let light = 0
      for (let side = -8; side <= 8; side += 1) {
        const x = Math.floor(reach + 10 + direction[0] * (index - reach) - direction[1] * side)
        const y = Math.floor(reach + 10 + direction[1] * (index - reach) + direction[0] * side)
        const pixel = 4 * (y * bitmap.width + x)
        light += data[pixel] + data[pixel + 1] + data[pixel + 2]
      }
      return light
    })
  }, {png, direction, reach: FLOW_REACH})
}

// Withdraws the measurement and returns the still background profile.
async function stopFlow(page, route, reverse) {
  await page.locator("#telemetry").click()
  await page.waitForFunction(() => !window.__SR_WORLD_GPU_SMOKE__.deck.layerManager.getLayers()
    .some(layer => layer.props.tile?.isVisible && layer.id.endsWith("-packets")))
  const quiet = await flowProfile(page, route, reverse, 5)
  expect(await flowProfile(page, route, reverse, 6)).toEqual(quiet)
  await expect(page.locator("#status")).not.toContainText("FAIL")
  return quiet
}

// The separate packets in a background-free profile, by light-weighted center.
function packetsIn(profile) {
  const packets = []
  let light = 0, moment = 0, gap = 0
  for (let index = 0; index <= profile.length; index += 1) {
    const value = index < profile.length && profile[index] > 30 ? profile[index] : 0
    light += value
    moment += value * (index - FLOW_REACH)
    gap = value > 0 ? 0 : gap + 1
    if (light > 0 && (gap > 2 || index === profile.length)) {
      packets.push({center: moment / light, light})
      light = moment = 0
    }
  }
  return packets
}

const withoutBackground = (samples, quiet) =>
  samples.map(profile => profile.map((value, index) => Math.max(0, value - quiet[index])))

// Every packet must continue downstream in the next sample, at one shared
// speed, and packets must cross the camera target.
function expectPacketsCrossTarget(samples) {
  const frames = samples.map(profile => packetsIn(profile).map(({center}) => center))
  const steps = []
  let crossings = 0
  for (let index = 1; index < frames.length; index += 1) {
    for (const center of frames[index - 1].filter(center => Math.abs(center) < FLOW_REACH - 40)) {
      // Packets are tens of pixels apart and travel only a few between
      // samples, so the same packet is the next one just downstream.
      const next = frames[index].find(candidate => candidate > center + 2 && candidate < center + 25)
      expect(next, `packet at ${center} continues after sample ${index}`).toBeDefined()
      steps.push(next - center)
      if (center < 0 && next >= 0) crossings += 1
    }
  }
  expect(crossings).toBeGreaterThanOrEqual(2)
  expect(Math.max(...steps) - Math.min(...steps)).toBeLessThan(4)
}

// Packets overlap on a link this short, so they cannot be followed one by one.
// Both tiles stay lit, and brightness changes just upstream of the seam repeat
// downstream once packets arrive: the harness lane covers 0.078 of its route per
// second, so 5 of these 16 pixels take 4 one-second samples.
function expectShortLinkFlows(samples) {
  const light = values => values.reduce((sum, value) => sum + value, 0)
  for (const profile of samples) {
    expect(light(profile.slice(FLOW_REACH - 8, FLOW_REACH))).toBeGreaterThan(100)
    expect(light(profile.slice(FLOW_REACH + 1, FLOW_REACH + 9))).toBeGreaterThan(100)
  }
  const distance = 5, delay = 4
  const changesAt = position => {
    const series = samples.map(profile => profile[FLOW_REACH + position])
    const mean = light(series) / series.length
    return series.map(value => value - mean)
  }
  let downstream = 0, upstream = 0, power = 0
  for (let position = -distance; position < 0; position += 1) {
    const before = changesAt(position), after = changesAt(position + distance)
    for (let index = delay; index < samples.length; index += 1) {
      downstream += before[index - delay] * after[index]
      upstream += after[index - delay] * before[index]
      power += (before[index] ** 2 + after[index] ** 2) / 2
    }
  }
  expect(downstream / power).toBeGreaterThan(0.6)
  expect(upstream / power).toBeLessThan(0.3)
}

// Real rendering/picking contract. RBE uses WebGPU on SwiftShader; the same
// RBE-built page is also checked on a physical GPU for the performance contract.
for (const deviceScaleFactor of [1, 2]) {
  test.describe(`world tiles at DPR ${deviceScaleFactor}`, () => {
    test.use({viewport: {width: 1280, height: 720}, deviceScaleFactor})

    for (const reverse of [false, true]) {
      test(`measured packets cross a tile seam across long routes, ${reverse ? "reverse" : "forward"}`, async ({page}) => {
        for (const {name, zoom, route} of flowRoutes.filter(item => !item.short)) {
          await test.step(`${name}, ${reverse ? "reverse" : "forward"}`, async () => {
            await openFlowRoute(page, {...route, reverse}, SEAM, zoom)
            const samples = []
            for (let step = 0; step < 12; step += 1) {
              samples.push(await flowProfile(page, route, reverse, 5 + step * 0.2))
            }
            expectPacketsCrossTarget(withoutBackground(samples, await stopFlow(page, route, reverse)))
          })
        }
      })
    }

    test("measured packets cross a tile seam on a 16-pixel route", async ({page}) => {
      const {zoom, route} = flowRoutes.find(item => item.short)
      for (const reverse of [false, true]) {
        await test.step(`16-pixel, ${reverse ? "reverse" : "forward"}`, async () => {
          await openFlowRoute(page, {...route, reverse}, SEAM, zoom)
          const samples = []
          for (let step = 0; step < 40; step += 1) {
            samples.push(await flowProfile(page, route, reverse, 5 + step))
          }
          expectShortLinkFlows(withoutBackground(samples, await stopFlow(page, route, reverse)))
        })
      }
    })

    test("measured packets leave a true route endpoint at deep zoom", async ({page}) => {
      const route = {from: [0, 256.03125], to: [512, 256.03125]}
      const sample = async (count, interval) => {
        const samples = []
        for (let step = 0; step < count; step += 1) samples.push(await flowProfile(page, route, false, 5 + step * interval))
        return withoutBackground(samples, await stopFlow(page, route, false))
      }
      await openFlowRoute(page, route, [2 ** -3, 256.03125], 12)
      expectPacketsCrossTarget(await sample(12, 0.2))

      await openFlowRoute(page, route, [0, 256.03125], 12)
      const frames = (await sample(40, 0.03)).map(packetsIn)
      let departures = 0
      for (let index = 10; index < frames.length; index += 1) {
        for (const packet of frames[index - 10].filter(({center}) => center < 6)) {
          expect(packet.center).toBeGreaterThan(-3)
          const later = frames[index].find(({center}) => center > packet.center + 15 && center < packet.center + 35)
          expect(later, `packet at ${packet.center} leaves the endpoint after sample ${index}`).toBeDefined()
          expect(packet.light).toBeLessThan(later.light / 2)
          departures += 1
        }
      }
      expect(departures).toBeGreaterThan(0)
    })

    test("retains label buffers until queued GPU work is submitted", async ({page}) => {
      const errors = []
      page.on("pageerror", error => errors.push(error.message))
      await page.route("http://localhost:4774/", route => route.fulfill({path: html, contentType: "text/html"}))
      await page.goto("http://localhost:4774/")
      await expect(page.locator("#status")).toContainText("decoded tiles=4")
      await page.waitForFunction(() => window.__SR_WORLD_GPU_SMOKE__.deck.layerManager.getLayers()
        .some(layer => layer.id.endsWith("-labels")))
      await page.evaluate(() => {
        const {deck} = window.__SR_WORLD_GPU_SMOKE__
        const labels = deck.layerManager.getLayers().find(layer => layer.id.endsWith("-labels"))
        deck.setProps({layers: [labels.clone({id: "rapid-labels",
          characterSet: Array.from({length: 95}, (_, i) => String.fromCharCode(32 + i)),
          data: [{position: [128, 128, 0], text: "host-0.example.test", textAnchor: "start", alignmentBaseline: "center"}],
        })]})
      })
      await page.waitForFunction(() => window.__SR_WORLD_GPU_SMOKE__.deck.layerManager.getLayers()
        .some(layer => layer.id === "rapid-labels-characters" && layer.isLoaded))
      const validationError = await page.evaluate(async () => {
        const {deck} = window.__SR_WORLD_GPU_SMOKE__
        deck.device.handle.pushErrorScope("validation")
        const copy = deck.device.createBuffer({byteLength: 4, usage: GPUBufferUsage.COPY_DST})
        const labels = deck.layerManager.getLayers().find(layer => layer.id === "rapid-labels")
        const queueLabelRead = () => {
          const characters = deck.layerManager.getLayers().find(layer => layer.id === "rapid-labels-characters")
          const sourceBuffer = characters.getAttributeManager().getAttributes().rowIndexes.getBuffer()
          // A real GPU command keeps this text attribute live until submission,
          // independently of whether this adapter interleaves its draw attributes.
          deck.device.commandEncoder.copyBufferToBuffer({sourceBuffer, destinationBuffer: copy, size: 4})
        }
        for (const count of [1, 128, 2, 256, 1]) {
          queueLabelRead()
          deck.setProps({layers: [labels.clone({id: "rapid-labels", data: Array.from({length: count}, (_, i) => ({
            position: [128 + i, 128, 0], text: `host-${i}.example.test`,
            textAnchor: "start", alignmentBaseline: "center",
          }))})]})
          deck.layerManager.updateLayers()
          deck.redraw("rapid label refinement")
        }
        queueLabelRead()
        deck.setProps({layers: []})
        deck.layerManager.updateLayers()
        deck.device.submit()
        copy.destroy()
        return (await deck.device.handle.popErrorScope())?.message ?? null
      })
      expect(validationError).toBeNull()
      // WebGPU validation errors arrive asynchronously after queue submission.
      await page.waitForTimeout(250)
      await expect(page.locator("#status")).not.toContainText("FAIL")
      expect(errors).toEqual([])
    })

    test("picks visible geometry and retains it across revisit and telemetry", async ({page}) => {
      const errors = []
      page.on("pageerror", error => errors.push(error.message))
      await page.route("http://localhost:4774/", route => route.fulfill({path: html, contentType: "text/html"}))
      await page.goto("http://localhost:4774/")
      await expect(page.locator("#status")).toContainText("GPU smoke: webgpu")
      await expect(page.locator("#status")).toContainText("decoded tiles=4")

      // Wait for the real picking pass before sending the one DOM click.
      const node = {x: 368, y: 129}
      await expect.poll(() => page.evaluate(async ({x, y}) => {
        const info = await window.__SR_WORLD_GPU_SMOKE__.deck.pickObjectAsync({x, y, radius: 0})
        return info?.object?.id ?? null
      }, node), {timeout: 15_000}).toBe("invented-router")
      const point = await page.evaluate(({x, y}) => {
        const rect = document.querySelector("#map").getBoundingClientRect()
        return {x: rect.left + x, y: rect.top + y}
      }, node)
      await page.mouse.click(point.x, point.y)
      await expect(page.locator("#status")).toContainText("picked=invented-router")
      const picked = await page.evaluate(async () => {
        const {deck} = window.__SR_WORLD_GPU_SMOKE__
        const [x, y] = deck.getViewports()[0].project([160, 160, 0])
        const edge = await deck.pickObjectAsync({x, y, radius: 4})
        const rectangle = await deck.pickObjectsAsync({x: 350, y: 115, width: 35, height: 30})
        const empty = await deck.pickObjectAsync({x: 20, y: 20, radius: 2})
        return {edge: edge?.object?.id, rectangle: rectangle.map(info => info.object.id), empty: empty?.object?.id ?? null}
      })
      expect(picked.edge).toBe("invented-link")
      expect(picked.rectangle).toContain("invented-router")
      expect(picked.empty).toBeNull()

      await page.locator("#zoom").click()
      await page.waitForFunction(() => window.__SR_WORLD_GPU_SMOKE__.samples.size > 4)
      const loaded = await page.evaluate(() => window.__SR_WORLD_GPU_SMOKE__.samples.size)
      await page.locator("#overview").click()
      await page.locator("#telemetry").click()
      await expect(page.locator("#status")).toContainText("health=unavailable")
      await expect.poll(() => page.evaluate(() => window.__SR_WORLD_GPU_SMOKE__.samples.size)).toBe(loaded)
      await page.waitForFunction(() => window.__SR_WORLD_GPU_SMOKE__.deck.getViewports()[0].zoom === 0.5)
      expect(await page.evaluate(() => window.__SR_WORLD_GPU_SMOKE__.samples.size)).toBe(loaded)
      await page.locator("#detail").click()
      await page.waitForFunction(() => document.querySelector("#status").textContent.startsWith("FAIL") || window.__SR_WORLD_GPU_SMOKE__.detail?.context.state.lastGraph?._layoutMode === "elk-scene-detail")
      await expect(page.locator("#status")).not.toContainText("FAIL")
      await page.waitForFunction(() => window.__SR_WORLD_GPU_SMOKE__.detail?.context.state.rendererMode === "webgpu")
      await page.locator("#close-detail").click()
      expect(await page.evaluate(() => window.__SR_WORLD_GPU_SMOKE__.samples.size)).toBe(loaded)
      await expect(page.locator("#status")).not.toContainText("FAIL")
      expect(errors).toEqual([])
    })
  })
}
