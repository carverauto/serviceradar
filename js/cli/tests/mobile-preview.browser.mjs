// Runs the real `dashboard dev` and opens /mobile in Chromium. Bazel runs it in
// the image that has the browser; it is not part of `npm test`.

import assert from "node:assert/strict"
import {spawn} from "node:child_process"
import {mkdir, mkdtemp, realpath, symlink, writeFile} from "node:fs/promises"
import {createRequire} from "node:module"
import {createServer} from "node:net"
import {tmpdir} from "node:os"
import {dirname, join} from "node:path"
import {setTimeout as sleep} from "node:timers/promises"

import {installedCli} from "./support/installed-cli.mjs"

const requireWeb = createRequire(new URL("../../../elixir/web-ng/assets/package.json", import.meta.url))
const {chromium} = requireWeb("@playwright/test")

const CRITICAL_LIGHT = [0xc2, 0x3b, 0x42]
const CRITICAL_DARK = [0xf2, 0x66, 0x6b]
const WARNING_DARK = [0xf1, 0xca, 0x78]

// Two sites on one latitude: the start view puts them 40 pixels from the sides.
const FRAMES = [{id: "sites", results: [
  {name: "SITE01", longitude: -10, latitude: 0, status: "down", down_count: 3, device_uid: "sr:device:example-1"},
  {name: "SITE02", longitude: 10, latitude: 0, status: "up", down_count: 4, device_uid: null},
]}]
const colours = (down) => `export const colours = {up: "ok", down: "${down}"}\n`
const view = (frame) => `import {colours} from "./colours.mjs"
export default {version: 1, panels: [
  {title: "Devices down", visual_type: "stat", frame: "sites", data_binding: {value_field: "down_count"}},
  {title: "Map", visual_type: "map", layers: [{
    id: "sites", type: "scatterplot", frame: "${frame}", position: ["longitude", "latitude"], radius: 12,
    fill_color_field: "status", fill_color_map: colours,
    sheet: {title_field: "name", fields: ["down_count"], link: {type: "device", field: "device_uid"}},
  }]},
]}
`

async function createProject() {
  const directory = await realpath(await mkdtemp(join(tmpdir(), "sr-mobile-preview-")))
  const files = {
    "package.json": JSON.stringify({name: "sites", private: true, type: "module"}),
    "dashboard.config.json": JSON.stringify({
      manifest: {
        id: "com.example.sites", name: "Sites", version: "1.0.0", capabilities: ["srql.execute"],
        data_frames: [{id: "sites", query: "in:wifi_sites", limit: 100}],
      },
      samples: {frames: "frames.json"},
      mobile: "src/view.mjs",
    }),
    "frames.json": JSON.stringify(FRAMES),
    "src/main.jsx": "export function mountDashboard() {}\n",
    "src/view.mjs": view("sites"),
    "src/colours.mjs": colours("critical"),
  }
  await mkdir(join(directory, "src"))
  await mkdir(join(directory, "node_modules"))
  for (const [name, content] of Object.entries(files)) await writeFile(join(directory, name), content)
  for (const name of ["react", "react-dom"]) {
    await symlink(dirname(requireWeb.resolve(`${name}/package.json`)), join(directory, "node_modules", name))
  }
  return directory
}

async function freePort() {
  const server = createServer()
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  const {port} = server.address()
  await new Promise((resolve) => server.close(resolve))
  return port
}

async function until(what, check) {
  const deadline = Date.now() + 60_000
  let last
  while (Date.now() < deadline) {
    last = await check()
    if (last) return last
    await sleep(250)
  }
  assert.fail(`timed out waiting for ${what}`)
}

/** How many pixels of the phone have a colour, read from a screenshot. */
async function pixels(page, colour) {
  const image = (await page.locator(".phone").screenshot()).toString("base64")
  return page.evaluate(async ([data, wanted]) => {
    const picture = new Image()
    picture.src = `data:image/png;base64,${data}`
    await picture.decode()
    const canvas = new OffscreenCanvas(picture.width, picture.height)
    const drawing = canvas.getContext("2d")
    drawing.drawImage(picture, 0, 0)
    const {data: bytes} = drawing.getImageData(0, 0, picture.width, picture.height)
    let count = 0
    for (let at = 0; at < bytes.length; at += 4) {
      if (wanted.every((value, channel) => Math.abs(bytes[at + channel] - value) <= 3)) count += 1
    }
    return count
  }, [image, colour])
}

const project = await createProject()
const {bin} = await installedCli()
const port = await freePort()
const server = spawn(process.execPath, [bin, "dashboard", "dev", "--port", String(port)], {cwd: project})
let serverLog = ""
for (const stream of [server.stdout, server.stderr]) stream.on("data", (chunk) => { serverLog += chunk })
// Chrome draws WebGL without a GPU only when asked to.
const browser = await chromium.launch({args: ["--enable-unsafe-swiftshader"]})
const pageLog = []
try {
  await until("the dev server", () => {
    assert.equal(server.exitCode, null, "the dev server stopped")
    return serverLog.includes("Press Ctrl+C")
  })
  const page = await browser.newPage({viewport: {width: 900, height: 1000}})
  page.on("console", (message) => pageLog.push(message.text()))
  page.on("pageerror", (error) => pageLog.push(String(error)))
  await page.goto(`http://127.0.0.1:${port}/mobile`)

  await page.locator(".value", {hasText: "7"}).waitFor({timeout: 60_000})
  await until("the critical site", () => pixels(page, CRITICAL_LIGHT))

  await page.locator(".map").click({position: {x: 40, y: 170}})
  await page.locator("[data-sheet]", {hasText: "Opens device sr:device:example-1"}).waitFor()

  await page.locator("[data-theme-toggle]").click()
  await until("the dark colours", () => pixels(page, CRITICAL_DARK))
  assert.equal(await pixels(page, CRITICAL_LIGHT), 0)

  // The page must follow a module that the view imports, without a reload.
  await page.evaluate(() => { window.sameDocument = true })
  await writeFile(join(project, "src/colours.mjs"), colours("warning"))
  await until("the edited colour", () => pixels(page, WARNING_DARK))
  assert.equal(await page.evaluate(() => window.sameDocument), true)

  await writeFile(join(project, "src/view.mjs"), view("sites2"))
  await page.locator("[data-problems]", {
    hasText: 'mobile_view.panels[1].layers[0].frame names "sites2", which is not in data_frames',
  }).waitFor({timeout: 60_000})
  console.log("mobile preview: ok")
} catch (error) {
  console.error(`dev server:\n${serverLog}\npage:\n${pageLog.join("\n")}`)
  throw error
} finally {
  await browser.close()
  server.kill()
}
