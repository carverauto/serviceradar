// `harness.camera` in dashboard.config is checked by the config schema through
// the real `validate` command, before the dev harness ever runs.

import assert from "node:assert/strict"
import {mkdir, mkdtemp, writeFile} from "node:fs/promises"
import {tmpdir} from "node:os"
import {join} from "node:path"
import test from "node:test"

import {cliPath, execFileAsync} from "./cli-exec.mjs"

async function validateWithCamera(camera) {
  const projectDir = await mkdtemp(join(tmpdir(), "sr-dashboard-validate-camera-"))
  await mkdir(join(projectDir, "src"))
  await writeFile(join(projectDir, "src/main.jsx"), "export function mountDashboard() {}\n")
  await writeFile(join(projectDir, "dashboard.config.json"), JSON.stringify({
    manifest: {id: "com.example.dashboard", name: "Demo", version: "1.0.0"},
    renderer: {entry: "src/main.jsx"},
    harness: {camera},
  }))
  return execFileAsync(process.execPath, [cliPath.pathname, "validate"], {cwd: projectDir})
}

test("validate accepts an 8,000-camera estate with a live budget held partly elsewhere", async () => {
  const {stdout} = await validateWithCamera({cameras: 8000, budget: 4, heldElsewhere: 2})

  assert.match(stdout, /Dashboard config validates\./)
})

test("validate accepts budget: null, a host that issues no live budget", async () => {
  const {stdout} = await validateWithCamera({budget: null})

  assert.match(stdout, /Dashboard config validates\./)
})

test("validate rejects a camera mock session cap; the cap follows the budget", async () => {
  await assert.rejects(validateWithCamera({budget: null, maxSessions: 20}), (error) => {
    assert.match(error.stderr, /unknown property "maxSessions"/)
    return true
  })
})
