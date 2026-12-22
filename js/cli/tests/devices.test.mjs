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

function batchResult(body, overrides = {}) {
  return {
    dry_run: Boolean(body.dry_run),
    valid: body.devices.length,
    invalid: 0,
    created: body.dry_run ? 0 : body.devices.length,
    updated: 0,
    failed: 0,
    errors: [],
    reconcile_enqueued: Boolean(body.reconcile),
    ...overrides,
  }
}

async function writeManifest(prefix, devices) {
  const dir = await mkdtemp(join(tmpdir(), prefix))
  const manifestPath = join(dir, "cameras.json")
  await writeFile(manifestPath, JSON.stringify({devices}))
  return manifestPath
}

function importArgs(instance, manifestPath, ...extra) {
  return ["devices", "import", "--instance", instance, "--token", "test-token", "--file", manifestPath, ...extra]
}

test("devices import auto-chunks at the 500-device API bound and reconciles only on the final batch", async () => {
  const devices = Array.from({length: 501}, (_, i) => ({
    ip: `192.0.2.${(i % 254) + 1}`,
    vendor_name: "Axis",
    tags: ["vendor=axis"],
  }))
  const manifestPath = await writeManifest("sr-devices-cli-", devices)

  const received = []
  await withServer(
    async (req, res) => {
      assert.equal(req.method, "POST")
      assert.equal(req.url, "/api/admin/devices/import")
      assert.equal(req.headers.authorization, "Bearer test-token")
      const body = await readJsonBody(req)
      received.push(body)
      res.writeHead(200, {"content-type": "application/json"})
      res.end(JSON.stringify(batchResult(body)))
    },
    async (instance) => {
      const result = await runCli(importArgs(instance, manifestPath, "--partition", "site-alpha", "--json"))
      assert.equal(result.code, 0, result.stderr)
      const summary = JSON.parse(result.stdout)
      assert.equal(summary.total_devices, 501)
      assert.equal(summary.batches, 2)
      assert.equal(summary.created, 501)
      assert.equal(summary.reconcile_enqueued, true)
    },
  )

  assert.deepEqual(
    received.map((body) => [body.devices.length, body.reconcile, body.default_partition]),
    [
      [500, false, "site-alpha"],
      [1, true, "site-alpha"],
    ],
  )
})

test("devices import sends at most 100 hostname-only devices per batch", async () => {
  const devices = [
    ...Array.from({length: 150}, (_, i) => ({hostname: `cam-${i}.example.com`})),
    {ip: "198.51.100.7", hostname: "cam-ip.example.com"},
  ]
  const manifestPath = await writeManifest("sr-devices-hostname-", devices)

  const received = []
  await withServer(
    async (req, res) => {
      const body = await readJsonBody(req)
      received.push(body)
      res.writeHead(200, {"content-type": "application/json"})
      res.end(JSON.stringify(batchResult(body)))
    },
    async (instance) => {
      const result = await runCli(importArgs(instance, manifestPath, "--json"))
      assert.equal(result.code, 0, result.stderr)
    },
  )

  assert.deepEqual(
    received.map((body) => body.devices.filter((d) => !d.ip).length),
    [100, 50],
  )
  assert.equal(received[1].devices.length, 51)
})

test("devices import treats a structured 422 batch as a result and keeps importing", async () => {
  const devices = Array.from({length: 101}, (_, i) => ({hostname: `cam-${i}.example.com`}))
  const manifestPath = await writeManifest("sr-devices-422-", devices)

  const received = []
  await withServer(
    async (req, res) => {
      const body = await readJsonBody(req)
      received.push(body)
      if (received.length === 1) {
        res.writeHead(422, {"content-type": "application/json"})
        res.end(
          JSON.stringify(
            batchResult(body, {
              valid: 0,
              invalid: 1,
              created: 0,
              failed: 1,
              errors: ["Item 1: needs an ip or hostname"],
            }),
          ),
        )
        return
      }
      res.writeHead(200, {"content-type": "application/json"})
      res.end(JSON.stringify(batchResult(body)))
    },
    async (instance) => {
      const result = await runCli(importArgs(instance, manifestPath, "--json"))
      assert.equal(result.code, 0, result.stderr)
      const summary = JSON.parse(result.stdout)
      assert.equal(summary.created, 1)
      assert.equal(summary.failed, 1)
      assert.equal(summary.reconcile_enqueued, true)
      assert.deepEqual(summary.errors, ["[batch 1/2] Item 1: needs an ip or hostname"])
    },
  )

  assert.equal(received.length, 2)
})

test("devices import rejects a malformed import response instead of counting zero", async () => {
  const manifestPath = await writeManifest("sr-devices-bad-", [{ip: "192.0.2.40"}])

  await withServer(
    async (req, res) => {
      await readJsonBody(req)
      res.writeHead(200, {"content-type": "application/json"})
      res.end("null")
    },
    async (instance) => {
      const result = await runCli(importArgs(instance, manifestPath, "--json"))
      assert.notEqual(result.code, 0)
      assert.match(result.stderr, /returned HTTP 200 with an invalid "[a-z_]+" field/)
    },
  )
})

test("devices import explains the credential it needs when the API refuses access", async () => {
  const manifestPath = await writeManifest("sr-devices-403-", [{ip: "192.0.2.41"}])

  await withServer(
    async (req, res) => {
      await readJsonBody(req)
      res.writeHead(403, {"content-type": "application/json"})
      res.end(JSON.stringify({error: "insufficient_scope", message: "Token scope does not permit this API action"}))
    },
    async (instance) => {
      const result = await runCli(importArgs(instance, manifestPath))
      assert.notEqual(result.code, 0)
      assert.match(result.stderr, /devices\.import/)
      assert.match(result.stderr, /write or admin scope/)
      assert.doesNotMatch(result.stderr, /plugins\.manage/)
    },
  )
})

test("devices import requires the template's devices envelope", async () => {
  const dir = await mkdtemp(join(tmpdir(), "sr-devices-envelope-"))
  const manifestPath = join(dir, "cameras.json")
  await writeFile(manifestPath, JSON.stringify({cameras: [{ip: "192.0.2.42"}]}))

  let requests = 0
  await withServer(
    async (_req, res) => {
      requests++
      res.writeHead(500)
      res.end()
    },
    async (instance) => {
      const result = await runCli(importArgs(instance, manifestPath))
      assert.notEqual(result.code, 0)
      assert.match(result.stderr, /`devices` array/)
    },
  )
  assert.equal(requests, 0)
})

test("devices import parses CSV with quoted fields, tags, and extra metadata columns", async () => {
  const dir = await mkdtemp(join(tmpdir(), "sr-devices-csv-"))
  const csvPath = join(dir, "cameras.csv")
  await writeFile(
    csvPath,
    [
      "ip,hostname,name,mac,vendor_name,zone,tags,building,device_groups",
      '192.0.2.30,cam-30,"North, Gate Camera",02:00:00:00:00:30,Axis,site-alpha,vendor=axis|role=camera,HQ,North/Gate|West',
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
          group_errors: ["Row 1: no such group: West"],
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
      assert.match(result.stderr, /no such group: West/)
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
  assert.equal(dev.device_groups, "North/Gate|West")
  assert.deepEqual(dev.tags, ["vendor=axis", "role=camera"])
  assert.deepEqual(dev.metadata, {
    name: "North, Gate Camera",
    mac: "02:00:00:00:00:30",
    vendor_name: "Axis",
    zone: "site-alpha",
    building: "HQ",
  })
})

test("devices import prints at most 20 group errors and says how many were not shown", async () => {
  const dir = await mkdtemp(join(tmpdir(), "sr-devices-csv-"))
  const csvPath = join(dir, "cameras.csv")
  await writeFile(csvPath, "ip,hostname,device_groups\n192.0.2.40,cam-40,West\n")
  const rows = Array.from({length: 21}, (_, i) => `Row ${i + 1}: no such group: West`)
  const cases = [
    {groupErrors: rows, notShown: 1},
    {groupErrors: [...rows.slice(0, 20), "... and 7 more error(s)"], notShown: 7},
  ]

  for (const {groupErrors, notShown} of cases) {
    await withServer(
      async (req, res) => {
        await readJsonBody(req)
        res.writeHead(200, {"content-type": "application/json"})
        res.end(
          JSON.stringify({
            dry_run: true,
            valid: 1,
            invalid: 0,
            created: 0,
            updated: 0,
            failed: 0,
            errors: [],
            group_errors: groupErrors,
            reconcile_enqueued: false,
          }),
        )
      },
      async (instance) => {
        const args = ["devices", "import", "--instance", instance, "--token", "test-token", "--file", csvPath]
        const human = await runCli([...args, "--dry-run"])
        assert.equal(human.code, 0, human.stderr)
        assert.match(human.stderr, /Row 20: no such group/)
        assert.doesNotMatch(human.stderr, /Row 21:/)
        assert.match(human.stderr, new RegExp(`\\.\\.\\. and ${notShown} more error\\(s\\)`))

        const json = await runCli([...args, "--dry-run", "--json"])
        assert.equal(json.code, 0, json.stderr)
        assert.deepEqual(JSON.parse(json.stdout).group_errors, groupErrors)
      },
    )
  }
})

test("devices import aggregates matching_credential_rules across batches and prints human summary", async () => {
  const devices = Array.from({length: 501}, (_, i) => ({
    ip: `192.0.2.${(i % 250) + 1}`,
    vendor_name: "Axis",
    tags: ["vendor=axis", "site=site-alpha"],
  }))
  const manifestPath = await writeManifest("sr-devices-rules-", devices)

  await withServer(
    async (req, res) => {
      const body = await readJsonBody(req)
      res.writeHead(200, {"content-type": "application/json"})
      res.end(
        JSON.stringify(
          batchResult(body, {
            matching_credential_rules: [
              {
                id: "rule-axis-alpha",
                name: "Site Alpha Axis",
                provider: "axis",
                purpose: "camera_inventory",
                target_query: "in:devices tags.vendor:axis tags.site:site-alpha",
                scope_type: "agent",
                scope_value: "edge-agent-alpha",
                priority: 10,
                matched_count: body.devices.length,
              },
            ],
            suggested_target_query: "in:devices tags.vendor:axis tags.site:site-alpha",
          }),
        ),
      )
    },
    async (instance) => {
      const jsonRes = await runCli(importArgs(instance, manifestPath, "--json"))
      assert.equal(jsonRes.code, 0, jsonRes.stderr)
      const summary = JSON.parse(jsonRes.stdout)
      assert.equal(summary.matching_credential_rules.length, 1)
      assert.equal(summary.matching_credential_rules[0].id, "rule-axis-alpha")
      assert.equal(summary.matching_credential_rules[0].matched_count, 501)

      const humanRes = await runCli(importArgs(instance, manifestPath))
      assert.equal(humanRes.code, 0, humanRes.stderr)
      assert.match(humanRes.stdout, /Matching credential rules \(1\):/)
      assert.match(humanRes.stdout, /Site Alpha Axis \(axis, 501 matched\)/)
    },
  )
})

test("devices import prints suggested target query when zero credential rules match", async () => {
  const manifestPath = await writeManifest("sr-devices-unmatched-", [
    {ip: "198.51.100.10", vendor_name: "Axis", tags: ["vendor=axis", "site=site-beta"]},
  ])

  await withServer(
    async (req, res) => {
      const body = await readJsonBody(req)
      res.writeHead(200, {"content-type": "application/json"})
      res.end(
        JSON.stringify(
          batchResult(body, {
            matching_credential_rules: [],
            suggested_target_query: "in:devices tags.vendor:axis tags.site:site-beta",
          }),
        ),
      )
    },
    async (instance) => {
      const res = await runCli(importArgs(instance, manifestPath, "--dry-run"))
      assert.equal(res.code, 0, res.stderr)
      assert.match(res.stdout, /Matching credential rules: none/)
      assert.match(res.stdout, /in:devices tags\.vendor:axis tags\.site:site-beta/)
    },
  )
})

test("devices import omits the aggregate suggestion when batch suggestions disagree", async () => {
  const devices = Array.from({length: 501}, (_, i) => ({
    ip: `192.0.2.${(i % 250) + 1}`,
    tags: i < 500 ? ["site=site-alpha"] : ["site=site-beta"],
  }))
  const manifestPath = await writeManifest("sr-devices-split-suggest-", devices)

  await withServer(
    async (req, res) => {
      const body = await readJsonBody(req)
      const site = body.devices[0].tags[0].split("=")[1]
      res.writeHead(200, {"content-type": "application/json"})
      res.end(
        JSON.stringify(
          batchResult(body, {
            matching_credential_rules: [],
            suggested_target_query: `in:devices tags.site:${site}`,
          }),
        ),
      )
    },
    async (instance) => {
      const res = await runCli(importArgs(instance, manifestPath, "--json"))
      assert.equal(res.code, 0, res.stderr)
      const summary = JSON.parse(res.stdout)
      assert.equal(summary.suggested_target_query, undefined)
      assert.deepEqual(summary.matching_credential_rules, [])
    },
  )
})

test("devices import rejects a matching credential rule without an id", async () => {
  const manifestPath = await writeManifest("sr-devices-bad-rule-", [{ip: "192.0.2.40"}])

  await withServer(
    async (req, res) => {
      const body = await readJsonBody(req)
      res.writeHead(200, {"content-type": "application/json"})
      res.end(
        JSON.stringify(
          batchResult(body, {
            matching_credential_rules: [
              {
                name: "Unnamed Source",
                provider: "axis",
                purpose: "camera_inventory",
                target_query: "in:devices",
                scope_type: "agent",
                scope_value: "edge-agent-alpha",
                priority: 10,
                matched_count: 1,
              },
            ],
          }),
        ),
      )
    },
    async (instance) => {
      const res = await runCli(importArgs(instance, manifestPath, "--json"))
      assert.notEqual(res.code, 0)
      assert.match(res.stderr, /matching_credential_rules\[\]\.id/)
    },
  )
})
