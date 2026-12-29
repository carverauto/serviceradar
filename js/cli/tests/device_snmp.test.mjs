import assert from "node:assert/strict"
import {execFile} from "node:child_process"
import {createServer} from "node:http"
import test from "node:test"
import {promisify} from "node:util"

const cli = new URL("../bin/serviceradar-cli.js", import.meta.url).pathname

test("devices snmp requests one authorized page and preserves index, raw value and pagination", async (t) => {
  const requests = []
  const page = {
    device_uid: "sr:example",
    data: [{name: "temperature", oid_index: "2.10", value: "0", unit: "°C", label: "Bay\nA"}],
    pagination: {page: 3, has_more: true},
  }
  const server = createServer((req, res) => {
    requests.push([req.method, req.url, req.headers.authorization])
    res.writeHead(200, {"content-type": "application/json"})
    res.end(JSON.stringify(page))
  })
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve))
  t.after(() => server.close())
  const instance = `http://127.0.0.1:${server.address().port}`
  const args = [cli, "devices", "snmp", "--instance", instance, "--uid", page.device_uid, "--page", "3"]
  const run = flags => promisify(execFile)(process.execPath, [...args, ...flags], {
    env: {...process.env, SERVICERADAR_TOKEN: "synthetic-access"},
  })

  assert.deepEqual(JSON.parse((await run(["--json"])).stdout), page)
  assert.deepEqual(requests, [["GET", "/api/devices/sr%3Aexample/snmp?page=3", "Bearer synthetic-access"]])
  const {stdout} = await run([])
  assert.match(stdout, /2\.10\s+Bay A\s+0 °C/)
  assert.match(stdout, /--page 4/)
})

test("devices snmp defaults omitted page to 1 and rejects an explicit --page without a value", async (t) => {
  const requests = []
  const page = {
    device_uid: "sr:example",
    data: [],
    pagination: {page: 1, has_more: false},
  }
  const server = createServer((req, res) => {
    requests.push([req.method, req.url])
    res.writeHead(200, {"content-type": "application/json"})
    res.end(JSON.stringify(page))
  })
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve))
  t.after(() => server.close())
  const instance = `http://127.0.0.1:${server.address().port}`
  const base = [cli, "devices", "snmp", "--instance", instance, "--uid", page.device_uid]
  const run = extra => promisify(execFile)(process.execPath, [...base, ...extra], {
    env: {...process.env, SERVICERADAR_TOKEN: "synthetic-access"},
  })

  for (const badFlags of [["--page"], ["--page", "--json"]]) {
    await assert.rejects(() => run(badFlags), (err) => {
      assert.notEqual(err.code, 0)
      assert.match(err.stderr, /--page must be an integer between 1 and 100000/)
      return true
    })
  }
  assert.deepEqual(requests, [])

  assert.deepEqual(JSON.parse((await run(["--json"])).stdout), page)
  assert.deepEqual(requests, [["GET", "/api/devices/sr%3Aexample/snmp?page=1"]])
})
