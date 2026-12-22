// The HMR shell imports /@harness/dev.js; every harness module it reaches must
// resolve and load through the dev server's harness plugin, or the browser
// never bootstraps the harness.

import assert from "node:assert/strict"
import {mkdtemp} from "node:fs/promises"
import {tmpdir} from "node:os"
import {join} from "node:path"
import test from "node:test"

import {dashboardHarnessPlugin} from "../dist/dashboard/dev.js"

// Map, deck.gl and CSS packages are the project's dependencies, not harness
// modules; stub them so the walk covers only what the plugin owns.
const packageStub = {
  name: "package-stub",
  resolveId(id) {
    return /^[@a-z]/.test(id) ? `\0package:${id}` : null
  },
  load(id) {
    return id.startsWith("\0package:") ? "export default {}\n" : null
  },
}

test("every harness module reachable from dev.js resolves and loads through the harness plugin", async () => {
  const {createServer} = await import("vite")
  const projectDir = await mkdtemp(join(tmpdir(), "sr-harness-plugin-"))
  const vite = await createServer({
    root: projectDir,
    configFile: false,
    appType: "custom",
    logLevel: "silent",
    server: {middlewareMode: true},
    optimizeDeps: {noDiscovery: true},
    plugins: [dashboardHarnessPlugin(), packageStub],
  })

  try {
    const loaded = new Set()
    const pending = ["/@harness/dev.js"]
    while (pending.length > 0) {
      const url = pending.pop()
      if (loaded.has(url)) continue
      const result = await vite.transformRequest(url)
      assert.ok(result?.code, `${url} did not load`)
      loaded.add(url)
      const node = await vite.moduleGraph.getModuleByUrl(url)
      for (const imported of node.importedModules) {
        if (imported.url.startsWith("/@harness/")) pending.push(imported.url)
      }
    }

    for (const url of ["/@harness/camera.js", "/@harness/camera-draw.js", "/@harness/camera-estate.js", "/@harness/camera-views.js"]) {
      assert.ok(loaded.has(url), `${url} was not reached from dev.js`)
    }
  } finally {
    await vite.close()
  }
})
