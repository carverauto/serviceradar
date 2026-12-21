// Black-box tests for the `serviceradar-cli devices` group.

import {execFile} from "node:child_process"
import {createServer} from "node:http"
import {mkdtemp, writeFile} from "node:fs/promises"
import {tmpdir} from "node:os"
import {join} from "node:path"
import {promisify} from "node:util"
import test from "node:test"
import assert from "node:assert/strict"

const execFileAsync = promisify(execFile)
const cliPath = new URL("../bin/serviceradar-cli.js", import.meta.url).pathname

async function withServer(handler, run) {
  const server = createServer(handler)
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  const {port} = server.address()
  try {
    return await run(`http://127.0.0.1:${port}`)
  } finally {
    await new Promise((resolve) => server.close(resolve))
  }
}

async function runCli(args, options = {}) {
  try {
    const {stdout, stderr} = await execFileAsync(process.execPath, [cliPath, ...args], options)
    return {code: 0, stdout, stderr}
  } catch (error) {
    return {code: error.code ?? 1, stdout: error.stdout || "", stderr: error.stderr || ""}
  }
}

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = []
    req.on("data", (chunk) => chunks.push(chunk))
    req.on("end", () => {
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")))
      } catch (err) {
        reject(err)
      }
    })
  })
}

test("devices template emits valid synthetic JSON and CSV templates", async () => {
  const jsonRes = await runCli(["devices", "template", "--format", "json"])
  assert.equal(jsonRes.code, 0)
  const parsed = JSON.parse(jsonRes.stdout)
  assert.ok(Array.isArray(parsed.devices))
  assert.equal(parsed.devices.length, 2)
  assert.equal(parsed.devices[0].ip, "192.0.2.10")

  const csvRes = await runCli(["devices", "template", "--format", "csv"])
  assert.equal(csvRes.code, 0)
  assert.match(csvRes.stdout, /^ip,hostname,name,mac,vendor_name,model,type,zone,partition,tags/m)
})

test("devices import chunks JSON manifest and reconciles only on the final batch", async () => {
  const dir = await mkdtemp(join(tmpdir(), "sr-devices-cli-"))
  const manifestPath = join(dir, "cameras.json")
  await writeFile(
    manifestPath,
    JSON.stringify({
      cameras: [
        {ip: "192.0.2.10", hostname: "cam-01", vendor_name: "Axis", tags: ["vendor=axis"]},
        {ip: "192.0.2.11", hostname: "cam-02", vendor_name: "Axis", tags: ["vendor=axis"]},
        {ip: "192.0.2.12", hostname: "cam-03", vendor_name: "Axis", tags: ["vendor=axis"]},
      ],
    }),
  )

  const received = []
  await withServer(
    async (req, res) => {
      assert.equal(req.method, "POST")
      assert.equal(req.url, "/api/admin/devices/import")
      assert.equal(req.headers.authorization, "Bearer test-token")
      const body = await readJsonBody(req)
      received.push(body)
      res.writeHead(200, {"content-type": "application/json"})
      res.end(
        JSON.stringify({
          dry_run: false,
          valid: body.devices.length,
          invalid: 0,
          created: body.devices.length,
          updated: 0,
          failed: 0,
          errors: [],
          reconcile_enqueued: Boolean(body.reconcile),
        }),
      )
    },
    async (instance) => {
      const result = await runCli([
        "devices",
        "import",
        "--instance",
        instance,
        "--token",
        "test-token",
        "--file",
        manifestPath,
        "--batch-size",
        "2",
        "--partition",
        "site-alpha",
        "--json",
      ])
      assert.equal(result.code, 0, result.stderr)
      const summary = JSON.parse(result.stdout)
      assert.equal(summary.total_devices, 3)
      assert.equal(summary.batches, 2)
      assert.equal(summary.created, 3)
      assert.equal(summary.reconcile_enqueued, true)
    },
  )

  assert.equal(received.length, 2)
  assert.equal(received[0].devices.length, 2)
  assert.equal(received[0].reconcile, false)
  assert.equal(received[0].default_partition, "site-alpha")
  assert.equal(received[1].devices.length, 1)
  assert.equal(received[1].reconcile, true)
})

test("devices import parses CSV with quoted fields, tags, and extra metadata columns", async () => {
  const dir = await mkdtemp(join(tmpdir(), "sr-devices-csv-"))
  const csvPath = join(dir, "cameras.csv")
  await writeFile(
    csvPath,
    [
      "ip,hostname,name,mac,vendor_name,zone,tags,building",
      '192.0.2.30,cam-30,"North, Gate Camera",02:00:00:00:00:30,Axis,site-alpha,vendor=axis|role=camera,HQ',
    ].join("\n"),
  )

  const received = []
  await withServer(
    async (req, res) => {
      const body = await readJsonBody(req)
      received.push(body)
      res.writeHead(200, {"content-type": "application/json"})
      res.end(
        JSON.stringify({
          dry_run: true,
          valid: body.devices.length,
          invalid: 0,
          created: 0,
          updated: 0,
          failed: 0,
          errors: [],
          reconcile_enqueued: false,
        }),
      )
    },
    async (instance) => {
      const result = await runCli([
        "devices",
        "import",
        "--instance",
        instance,
        "--token",
        "test-token",
        "--file",
        csvPath,
        "--dry-run",
      ])
      assert.equal(result.code, 0, result.stderr)
      assert.match(result.stdout, /Dry run.*total=1 valid=1 invalid=0/)
    },
  )

  assert.equal(received.length, 1)
  assert.equal(received[0].dry_run, true)
  const dev = received[0].devices[0]
  assert.equal(dev.ip, "192.0.2.30")
  assert.equal(dev.name, "North, Gate Camera")
  assert.equal(dev.mac, "02:00:00:00:00:30")
  assert.equal(dev.vendor_name, "Axis")
  assert.equal(dev.zone, "site-alpha")
  assert.deepEqual(dev.tags, ["vendor=axis", "role=camera"])
  assert.deepEqual(dev.metadata, {building: "HQ"})
})
