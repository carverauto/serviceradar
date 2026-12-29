import assert from "node:assert/strict"
import {mkdtemp, rm, writeFile} from "node:fs/promises"
import {createServer} from "node:http"
import {tmpdir} from "node:os"
import {join} from "node:path"
import {json} from "node:stream/consumers"
import test from "node:test"
import {cliPath, execFileAsync} from "./cli-exec.mjs"

const base = "/api/admin/sysmon-profiles"
const id = "12345678-1111-4444-8888-000000000001"
const query = 'in:devices uid:"sr:01234567-1111-4444-8888-000000000003"'
const token = "synthetic-profile-access"

async function fixture(t) {
  const dir = await mkdtemp(join(tmpdir(), "sysmon-cli-"))
  t.after(() => rm(dir, {recursive: true, force: true}))
  const requests = []
  const replies = []
  const server = createServer(async (req, res) => {
    const body = req.headers["content-type"] === "application/json" ? await json(req) : undefined
    requests.push([req.method, req.url, body, req.headers.authorization])
    const [status, payload] = replies.shift() ?? [500, {error: "unexpected request"}]
    res.writeHead(status, {"content-type": "application/json"})
    res.end(JSON.stringify(payload))
  })
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve))
  t.after(() => server.close())
  const instance = "http://127.0.0.1:" + server.address().port
  const file = join(dir, "profile.json")
  const run = (...args) => execFileAsync(process.execPath, [cliPath.pathname, "sysmon", "profile", ...args], {
    env: {...process.env, HOME: dir, XDG_CONFIG_HOME: dir, SERVICERADAR_TOKEN: token},
  })
  return {file, requests, replies, instance, run}
}

test("sysmon profile sends six authenticated operations and preserves partial updates", async t => {
  const {file, requests, replies, instance, run} = await fixture(t)
  const attrs = {name: "Test host", target_query: query, collect_network: true}
  const profile = {id, ...attrs, enabled: true}
  const execute = async (operation, flags, data) => {
    replies.push([operation === "create" ? 201 : 200, {data}])
    const result = await run(operation, "--instance", instance, ...flags, "--json")
    assert.deepEqual(JSON.parse(result.stdout), {data})
  }
  await execute("list", [], [profile])
  await execute("preview", ["--target-query", query], {match_count: 0})
  await writeFile(file, JSON.stringify(attrs))
  await execute("create", ["--file", file], profile)
  await execute("show", ["--id", id], profile)
  await writeFile(file, '{"enabled":false}')
  await execute("update", ["--id", id, "--file", file], {...profile, enabled: false})
  await execute("delete", ["--id", id, "--yes"], {id, deleted: true})
  const auth = "Bearer " + token
  const resource = base + "/" + id
  assert.deepEqual(requests, [
    ["GET", base, undefined, auth],
    ["POST", base + "/preview", {target_query: query}, auth],
    ["POST", base, attrs, auth],
    ["GET", resource, undefined, auth],
    ["PATCH", resource, {enabled: false}, auth],
    ["DELETE", resource, undefined, auth],
  ])
})

test("invalid sysmon profile inputs never reach the server", async t => {
  const {file, requests, instance, run} = await fixture(t)
  await assert.rejects(run("list"), {stderr: /--instance/})
  for (const [args, message] of [
    [["delete", "--id", id], /--yes/],
    [["delete", "--id", id, "--yes", "--id", id], /duplicate/i],
    [["show", "--id", "../preview"], /UUID/],
    [["preview", "--target-query", " "], /--target-query/],
    [["update", "--id", id, "--file"], /--file/],
    [["list", "--id", id], /--id/],
  ]) {
    await assert.rejects(run(...args, "--instance", instance), {stderr: message})
  }
  for (const input of ["null", "[]", "{"]) {
    await writeFile(file, input)
    await assert.rejects(run("create", "--instance", instance, "--file", file), {stderr: /JSON object/})
  }
  assert.deepEqual(requests, [])
})

test("sysmon profile reports denied and malformed responses without printing tokens", async t => {
  const {replies, instance, run} = await fixture(t)
  replies.push([403, {error: "forbidden"}], [422, {message: "invalid input " + token}], [200, {}])
  for (const pattern of [/403.*sysmon\.manage/, /422/, /invalid response/i]) {
    await assert.rejects(run("list", "--instance", instance), error => {
      assert.notEqual(error.code, 0)
      assert.match(error.stderr, pattern)
      assert.ok(!(error.stdout + error.stderr).includes(token))
      return true
    })
  }
})
