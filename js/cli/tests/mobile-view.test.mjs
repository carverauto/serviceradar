import assert from "node:assert/strict"
import {execFile} from "node:child_process"
import {mkdir, mkdtemp, readFile, readdir, writeFile} from "node:fs/promises"
import {tmpdir} from "node:os"
import {dirname, join} from "node:path"
import {pathToFileURL} from "node:url"
import {promisify} from "node:util"
import test from "node:test"

import {installedCli} from "./support/installed-cli.mjs"

const run = promisify(execFile)
// The server and the SDK are tested with the same examples.
const EXAMPLES = new URL("../../../contracts/dashboard/mobile-view/", import.meta.url)

const MANIFEST = {
  id: "com.example.sites",
  name: "Sites",
  version: "1.0.0",
  capabilities: ["srql.execute"],
  data_frames: [{id: "sites", query: "in:wifi_sites", limit: 100, fields: ["name", "longitude", "latitude"]}],
}
const VIEW = {version: 1, panels: [{title: "Sites", visual_type: "table", frame: "sites"}]}

async function project(files) {
  const directory = await mkdtemp(join(tmpdir(), "sr-mobile-view-"))
  const all = {"src/main.jsx": "export function mountDashboard() {}\n", ...files}
  for (const [name, content] of Object.entries(all)) {
    await mkdir(dirname(join(directory, name)), {recursive: true})
    await writeFile(join(directory, name), typeof content === "string" ? content : JSON.stringify(content))
  }
  return directory
}

async function dashboard(directory, ...args) {
  const {bin} = await installedCli()
  try {
    const {stdout} = await run(process.execPath, [bin, "dashboard", ...args], {cwd: directory})
    return {ok: true, output: stdout}
  } catch (error) {
    return {ok: false, output: error.stderr}
  }
}

async function validateExample(kind, file) {
  const {manifest, error_path: errorPath} = JSON.parse(await readFile(new URL(`${kind}/${file}`, EXAMPLES), "utf8"))
  const {mobile_view: mobile, ...rest} = manifest
  const result = await dashboard(await project({"dashboard.config.json": {manifest: rest, mobile}}), "validate")
  return {...result, errorPath}
}

test("the shared examples", {concurrency: 4}, async (t) => {
  const cases = []
  for (const kind of ["valid", "invalid"]) {
    const files = await readdir(new URL(`${kind}/`, EXAMPLES))
    assert.ok(files.length > 0)
    cases.push(...files.map((file) => t.test(`${kind}: ${file}`, async () => {
      const {ok, output, errorPath} = await validateExample(kind, file)
      assert.equal(ok, kind === "valid", output)
      if (errorPath) {
        const escaped = errorPath.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
        assert.match(output, new RegExp(`\\[mobile\\] ${escaped}(?!\\w|\\.(?!\\w))`), `expected ${errorPath} in:\n${output}`)
      }
    })))
  }
  await Promise.all(cases)
})

test("a message says what is wrong, once", async () => {
  const {output} = await validateExample("invalid", "layer-unknown-frame.json")
  assert.deepEqual(output.trim().split("\n").slice(1), [
    '  ✗ [mobile] mobile_view.panels[2].layers[0].frame names "sites2", which is not in data_frames',
  ])
})

test("build puts the view of a module or JSON file into the manifest, and --no-mobile-view leaves it out", async () => {
  const config = (mobile) => ({
    manifest: MANIFEST,
    mobile,
    build: {command: "mkdir -p dist && cp src/main.jsx dist/renderer.js"},
  })
  const files = {
    "view.json": VIEW,
    "view.mjs": 'import {title} from "./title.mjs"\nexport default {version: 1, panels: [{title, visual_type: "table", frame: "sites"}]}\n',
    "title.mjs": 'export const title = "Sites"\n',
  }
  for (const mobile of [VIEW, "view.json", "view.mjs"]) {
    const directory = await project({...files, "dashboard.config.json": config(mobile)})
    const built = async (...args) => {
      const {ok, output} = await dashboard(directory, "build", ...args)
      assert.ok(ok, output)
      return JSON.parse(await readFile(join(directory, "dist/manifest.json"), "utf8"))
    }
    assert.deepEqual((await built()).mobile_view, VIEW)
    assert.ok(!("mobile_view" in (await built("--no-mobile-view"))))
  }
})

test("a view that cannot be read, or that bypasses the check, is refused", async () => {
  const cases = [
    [{mobile: "gone.json"}, /mobile names "gone\.json", which does not exist/],
    [{mobile: "view.ts"}, /neither a \.json file nor a \.mjs module/],
    [{mobile: "broken.mjs"}, /broken\.mjs: scatter needs "position"/],
    [{mobile: "empty.mjs"}, /no default export/],
    [{manifest: {...MANIFEST, mobile_view: VIEW}}, /put the view in `mobile`/],
  ]
  for (const [config, message] of cases) {
    const directory = await project({
      "broken.mjs": "throw new TypeError('scatter needs \"position\"')\n",
      "empty.mjs": "export const view = {}\n",
      "dashboard.config.json": {manifest: MANIFEST, ...config},
    })
    const {ok, output} = await dashboard(directory, "validate")
    assert.ok(!ok)
    assert.match(output, message)
  }
})

test("the react-map template has a valid mobile view", async () => {
  const directory = await project({
    // The scaffold imports the SDK, which `npm install` would bring.
    "node_modules/@carverauto/serviceradar-dashboard-sdk/package.json": {type: "module", exports: {"./config": "./config.js"}},
    "node_modules/@carverauto/serviceradar-dashboard-sdk/config.js": "export const defineDashboardConfig = (config) => config\n",
  })
  assert.ok((await dashboard(directory, "init", "sites", "--template", "react-map", "--no-install")).ok)
  const {ok, output} = await dashboard(join(directory, "sites"), "validate")
  assert.ok(ok, output)
  assert.match(output, /mobile view/)

  // Servers refuse a package whose frames list their fields as {name, type}.
  const {default: config} = await import(pathToFileURL(join(directory, "sites/dashboard.config.mjs")))
  for (const field of config.manifest.data_frames.flatMap((frame) => frame.fields)) assert.equal(typeof field, "string")
})
