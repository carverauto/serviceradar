import assert from "node:assert/strict"
import test from "node:test"
import {dispatchAnsible} from "../dist/ansible.js"

const id = "00000000-0000-4000-8000-000000000001"
const instance = ["--instance","https://example.test"]
const base = "/api/admin/ansible-operations"
function fixture(t, reply) {
  process.env.SERVICERADAR_TOKEN = "synthetic"
  const calls = []
  const output = []
  t.mock.method(console,"log", value => output.push(JSON.parse(value)))
  t.mock.method(globalThis,"fetch",async (url, options) => {
    assert.equal(options.headers.authorization,"Bearer synthetic")
    assert.equal(options.redirect,"error")
    const path = new URL(url).pathname
    const body = options.body && JSON.parse(options.body)
    calls.push([options.method,path,body])
    const response = reply(path,body)
    return response instanceof Response ? response : Response.json(response)
  })
  return {calls,output}
}

test("upgrade resolves all pages and confirms only the reviewed device IDs", async t => {
  let target_review = "a".repeat(64)
  let last = "agent:b"
  const {calls,output} = fixture(t,(path,body) => {
    if (path === "/api/query") return {results:[{uid:body.cursor ? last : "agent:a"}],pagination:{next_cursor:body.cursor ? null : "more"}}
    if (path.endsWith("/ansible-agent-targets")) return {device_uids:body.agent_uids.map(uid => uid.replace("agent:", "sr:"))}
    if (path === base+"/prepare") return {...body,target_review,run_mode_supported:true,variables:[]}
    return {operation:{id}}
  })
  const args = ["upgrade",id,...instance,"-srql","in:agents"]
  await dispatchAnsible(args)
  assert.equal(calls.length,4)
  const confirmed = [...args,"--confirm",output[0].confirmation]
  await dispatchAnsible(confirmed)
  assert.deepEqual(calls.at(-1),["POST",base,{playbook_id:id,target_review,device_uids:["sr:a","sr:b"],mode:"run",inputs:{}}])
  target_review = "b".repeat(64)
  await assert.rejects(dispatchAnsible(confirmed),/stale/)
  target_review = "a".repeat(64)
  last = "agent:c"
  await assert.rejects(dispatchAnsible(confirmed),/stale/)
  assert.equal(calls.filter(c => c[1]===base).length,1)
})

for (const [preview, submit] of [["prepare", "launch"], ["upgrade", "upgrade"]]) {
  test(submit + " preserves history and rejects only definitive failure", async t => {
    const bundle = {operation: {id, state: "failed", diagnostics: [{label: "Reason", value: "launch_not_sent"}]}, executions: []}
    const {output} = fixture(t, (path, body) => path === base + "/prepare"
      ? {...body, target_review: "a".repeat(64), run_mode_supported: true, variables: []}
      : bundle)
    const args = [id, ...instance, "--devices", "sr:a"]
    await dispatchAnsible([preview, ...args])
    const confirmed = [submit, ...args, "--confirm", output[0].confirmation]
    await assert.rejects(dispatchAnsible(confirmed), /Ansible operation failed/)
    assert.deepEqual(output.at(-1), bundle)
    for (const state of ["dispatching", "dispatch_ambiguous"]) {
      bundle.operation = {id, state, diagnostics: []}
      await dispatchAnsible(confirmed)
      assert.deepEqual(output.at(-1), bundle)
    }
  })
}

test("group selection cannot override denied preparation", async t => {
  const {calls} = fixture(t,path => path.includes("groups/") ? {device_uids:["sr:a"]} : Response.json({error:"forbidden"},{status:403}))
  await assert.rejects(dispatchAnsible(["launch",id,...instance,"--group",id,"--confirm","bad"]),/403/)
  assert.deepEqual(calls.map(c => c[1]),["/api/admin/ansible-groups/"+id,base+"/prepare"])
})

test("refuse unknown flags, multiple selectors, unsafe transport and partial results", async t => {
  const {calls} = fixture(t,() => ({results:[{uid:"sr:a"}]}))
  for (const flags of [["--limit","all"],["--group",id,"--devices","sr:a"],["--srql","in:flows"],["--devices","sr:a,sr:a"]]) {
    await assert.rejects(dispatchAnsible(["upgrade",id,...instance,...flags]))
  }
  await assert.rejects(dispatchAnsible(["list","--instance","http://example.test"]))
  assert.equal(calls.length,0)
  await assert.rejects(dispatchAnsible(["upgrade",id,...instance,"--srql","in:devices"]),/Invalid SRQL/)
  assert.equal(calls.length,1)
})

test("weekly schedule is previewed before confirmation and revocation is explicit",async t=>{
  const {calls} = fixture(t,()=>({confirmation:"review"}))
  const args=["schedule",id,...instance,"--group",id,"--weekly","Sat@03:00"]
  await dispatchAnsible(args)
  await dispatchAnsible([...args,"--confirm","review"])
  await assert.rejects(dispatchAnsible(["revoke",id,...instance]),/--yes/)
  await dispatchAnsible(["revoke",id,...instance,"--yes"])
  assert.deepEqual(calls.map(c=>c[1]),["/api/admin/ansible-weekly/prepare","/api/admin/ansible-weekly","/api/admin/ansible-weekly/"+id])
})

test("SRQL selectors reject limits and repeated entities before querying", async t => {
  const {calls} = fixture(t, () => ({}))
  for (const entity of ["agents", "devices"]) {
    for (const flag of ["-srql", "--srql"]) {
      for (const command of ["prepare", "upgrade", "launch"]) {
        const args = [command,id,...instance,flag]
        await assert.rejects(dispatchAnsible([...args,`in:${entity} LiMiT:1`]), /SRQL limit/)
        for (const second of ["agents", "devices"]) {
          await assert.rejects(dispatchAnsible([...args,`in:${entity} name:"label" IN:${second}`]), /one SRQL entity/)
        }
      }
    }
  }
  assert.equal(calls.length, 0)
})

test("SRQL quoted and nested limit text remains filter data", async t => {
  const {calls} = fixture(t, (path,body) => {
    if (path === "/api/query") return {results:[{uid:"sr:a"}],pagination:{next_cursor:null}}
    if (path.endsWith("/ansible-agent-targets")) return {device_uids:["sr:a"]}
    return {...body,target_review:"a".repeat(64),run_mode_supported:true,variables:[]}
  })
  for (const entity of ["agents", "devices"]) {
    for (const flag of ["-srql", "--srql"]) {
      for (const value of ['"label in:devices in:agents"', '"label limit:1"', "'label limit:1'", '`label limit:1`',
                           '"label \\" limit:1"', '(label, limit:1)', '[label, limit:1]']) {
        const query = `in:${entity} name:${value}`
        const args = ["prepare",id,...instance,flag]
        const index = calls.length
        await dispatchAnsible([...args,query])
        assert.equal(calls[index][2].query, query)
        assert.equal(calls[index+1][1], entity === "agents" ? "/api/admin/ansible-agent-targets" : base+"/prepare")
        assert.equal(calls.at(-1)[1], base+"/prepare")
        await assert.rejects(dispatchAnsible([...args,query+" limit:1"]), /SRQL limit/)
      }
    }
  }
})

test("the AWX 128-host limit rejects overflow instead of preparing a partial selection", async t => {
  const devices = Array.from({length:129}, (_,i) => `sr:device-${i}`)
  const {calls} = fixture(t, (path,body) => {
    if (path.includes("groups/")) return {device_uids:devices}
    if (path === "/api/query") {
      const page = body.cursor ? devices.slice(128) : devices.slice(0,128)
      return {results:page.map(uid => ({uid})),pagination:{next_cursor:body.cursor ? null : "more"}}
    }
    return {...body,target_review:"a".repeat(64),run_mode_supported:true,variables:[]}
  })
  const args = ["upgrade",id,...instance]
  await dispatchAnsible([...args,"--devices",devices.slice(0,128).join(",")])
  assert.equal(calls[0][2].device_uids.length,128)
  await assert.rejects(dispatchAnsible([...args,"--devices",devices.join(",")]), /1–128/)
  await assert.rejects(dispatchAnsible([...args,"--group",id]), /1–128/)
  for (const [flag,query] of [["--srql","in:devices"],["-srql","in:agents"]]) {
    await assert.rejects(dispatchAnsible([...args,flag,query]), /oversized/)
    assert.equal(calls.at(-1)[2].cursor,"more")
  }
  assert.deepEqual(calls.map(c => c[1]), [base+"/prepare","/api/admin/ansible-groups/"+id,
    "/api/query","/api/query","/api/query","/api/query"])
})

test("SRQL page notices are reviewed and changes invalidate confirmation for unchanged devices", async t => {
  const notices = ["Old vulnerability data", "Expired vulnerability data"]
  const {calls,output} = fixture(t, (path,body) => {
    if (path === "/api/query") {
      const index = body.cursor ? 1 : 0
      return {results:[{uid:"sr:"+index}],notice:notices[index],pagination:{next_cursor:index ? null : "more"}}
    }
    if (path.endsWith("/ansible-agent-targets")) return {device_uids:["sr:0","sr:1"]}
    if (path === base+"/prepare") return {...body,target_review:"a".repeat(64),run_mode_supported:true,variables:[]}
    return {operation:{id}}
  })
  for (const [preview,command,flag,query] of [
    ["prepare","launch","--srql","in:devices cve:CVE-2026-0001"],
    ["upgrade","upgrade","-srql","in:agents"]
  ]) {
    const args = [id,...instance,flag,query]
    await dispatchAnsible([preview,...args])
    const review = output.at(-1)
    assert.deepEqual(review.notices,[{page:1,notice:"Old vulnerability data"},{page:2,notice:"Expired vulnerability data"}])
    const confirmed = [command,...args,"--confirm",review.confirmation]
    for (const index of [0,1]) {
      const original = notices[index]
      notices[index] = "Data source unreachable"
      await assert.rejects(dispatchAnsible(confirmed), /stale/)
      notices[index] = original
    }
    await dispatchAnsible(confirmed)
  }
  assert.equal(calls.filter(c => c[1] === base).length,2)
})
