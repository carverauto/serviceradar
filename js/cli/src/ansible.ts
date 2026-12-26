import {createHash} from "node:crypto"
import {parseArgs} from "node:util"
import {adminRequest, requireAdminSession} from "./api.js"

const help = `serviceradar-cli ansible <command> --instance https://HOST
  list | show OPERATION_ID
  prepare PLAYBOOK_ID | upgrade PLAYBOOK_ID | launch PLAYBOOK_ID
    --devices UID,UID | --group UUID | --srql "in:agents"
    [--mode check|run] [--confirm PREVIEW_DIGEST]
  schedule PLAYBOOK_ID --group UUID --weekly Mon@03:00 [--confirm PREVIEW_DIGEST]
  schedules | revoke SCHEDULE_ID --yes
All times UTC. Upgrade previews by default. Supply a user-bound token via SERVICERADAR_TOKEN.`
const maxHosts = 128
const base = "/api/admin/ansible-operations"
const weekly = "/api/admin/ansible-weekly"
function uuid(id: string) {
  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id)) throw new Error("Expected a UUID")
  return id.toLowerCase()
}

function srqlEntity(query: string): string {
  const entity = /^in:(agents|devices)(?:\p{White_Space}|$)/iu.exec(query)?.[1].toLowerCase()
  if (!entity) throw new Error("Use in:agents or in:devices")
  let quote = ""
  let depth = 0
  let start = 0
  for (let i = 0; i < query.length; i++) {
    const ch = query[i]
    if (quote) {
      if (ch === "\\") i++
      else if (ch === quote) quote = ""
    } else if (ch === '"' || ch === "'" || ch === "`") {
      quote = ch
    } else if (ch === "(" || ch === "[") {
      depth++
    } else if (ch === ")" || ch === "]") {
      depth = Math.max(0, depth - 1)
    } else if (!depth && /\p{White_Space}/u.test(ch)) {
      start = i + 1
    } else if (!depth && ch === ":" && i - start <= 5) {
      const key = query.slice(start, i).toLowerCase()
      if (key === "limit") throw new Error("Remove the SRQL limit and narrow the query")
      if (key === "in" && start !== 0) throw new Error("Use exactly one SRQL entity")
    }
  }
  return entity
}

function targets(rows: unknown): string[] {
  if (!Array.isArray(rows) || !rows.length || rows.length > maxHosts ||
      rows.some(uid => typeof uid !== "string" || !uid || /[\s,]/.test(uid)) ||
      new Set(rows).size !== rows.length) throw new Error(`Expected 1–${maxHosts} distinct canonical device UIDs`)
  return rows.sort()
}

export async function dispatchAnsible([command, ...args]: string[]) {
  if (!command || ["help", "--help", "-h"].includes(command)) return console.log(help)
  const {values: v, positionals, tokens} = parseArgs({
    args: args.map(arg => arg === "-srql" ? "--srql" : arg),
    allowPositionals: true, tokens: true,
    options: {
      instance: {type: "string"}, devices: {type: "string"}, group: {type: "string"},
      srql: {type: "string"}, confirm: {type: "string"}, mode: {type: "string"},
      weekly: {type: "string"}, yes: {type: "boolean"},
    },
  })
  const names = tokens.flatMap(t => t.kind === "option" ? [t.name] : [])
  const options: Record<string, string[]> = {
    list: [], show: [], schedules: [], revoke: ["yes"], schedule: ["group","weekly","confirm"],
    prepare: ["devices","group","srql","mode"], launch: ["devices","group","srql","mode","confirm"],
    upgrade: ["devices","group","srql","mode","confirm"],
  }
  if (!Object.hasOwn(options, command) || new Set(names).size !== names.length ||
      names.some(n => n !== "instance" && !options[command].includes(n)) ||
      positionals.length !== (["list","schedules"].includes(command) ? 0 : 1)) throw new Error(help)
  if (!v.instance || !/^https:\/\/[^/?#@\\\s]+\/?$/i.test(v.instance)) throw new Error("Use an HTTPS instance origin")
  const session = await requireAdminSession({instance: new URL(v.instance).origin}, "", "Set SERVICERADAR_TOKEN to a user-bound API token")
  const request = async (method: string, path: string, body?: unknown) => {
    const {payload} = await adminRequest(session, method, path, body, {
      rejectRedirects: true, accessHint: "Check user token scope and Ansible RBAC",
    })
    if (!payload || typeof payload !== "object") throw new Error("Invalid API response")
    return payload
  }
  const print = (value: unknown) => console.log(JSON.stringify(value, null, 2))
  if (command === "list" || command === "schedules") return print(await request("GET", command === "list" ? base : weekly))
  const id = uuid(positionals[0])
  if (command === "show") return print(await request("GET", base + "/" + id))
  if (command === "revoke") {
    if (!v.yes) throw new Error("Revocation requires --yes")
    return print(await request("DELETE", weekly + "/" + id))
  }
  if (command === "schedule") {
    if (!v.weekly || !v.group) throw new Error(help)
    const body = {playbook_id: id, group_id: uuid(v.group), weekly: v.weekly}
    return print(await request("POST", v.confirm ? weekly : weekly + "/prepare",
      v.confirm ? {...body, confirmation: v.confirm} : body))
  }
  const mode = v.mode ?? "run"
  if (!["run","check"].includes(mode) || [v.devices,v.group,v.srql].filter(x => x !== undefined).length !== 1) throw new Error(help)
  const notices: {page: number, notice: string}[] = []
  let uids: string[]
  if (v.group !== undefined) {
    uids = targets((await request("GET", "/api/admin/ansible-groups/" + uuid(v.group))).device_uids)
  } else if (v.srql !== undefined) {
    const entity = srqlEntity(v.srql)
    const rows = []
    const seen = new Set<string>()
    let cursor: string | undefined
    do {
      const page = await request("POST", "/api/query", {query: v.srql, limit: maxHosts, cursor})
      if (!Array.isArray(page.results) || !Object.hasOwn(page.pagination ?? {}, "next_cursor")) throw new Error("Invalid SRQL page")
      if (page.notice !== undefined) {
        if (typeof page.notice !== "string") throw new Error("Invalid SRQL notice")
        notices.push({page: seen.size + 1, notice: page.notice})
      }
      rows.push(...page.results.map(row => row?.uid))
      cursor = page.pagination.next_cursor
      if (rows.length > maxHosts || (cursor !== null && (typeof cursor !== "string" || !cursor || seen.has(cursor) || !page.results.length))) {
        throw new Error("Incomplete or oversized selection. Narrow the query.")
      }
      if (cursor) seen.add(cursor)
    } while (cursor)
    uids = targets(rows)
    if (entity === "agents") {
      const mapped = await request("POST", "/api/admin/ansible-agent-targets", {agent_uids: uids})
      uids = targets(mapped.device_uids)
      if (uids.length !== rows.length) throw new Error("Incomplete agent mapping")
    }
  } else uids = targets(v.devices?.split(","))
  const selection = {playbook_id: id, device_uids: uids}
  const plan = await request("POST", base + "/prepare", selection)
  if (!/^[a-f0-9]{64}$/.test(plan.target_review) || plan.playbook_id !== id || JSON.stringify(targets([...plan.device_uids])) !== JSON.stringify(uids) ||
      plan[mode + "_mode_supported"] !== true || !Array.isArray(plan.variables) || plan.variables.some(x => x.required)) {
    throw new Error("Prepared targets, mode or required inputs are incompatible")
  }
  const review = {instance: session.instance, mode, group: v.group, srql: v.srql, ...(notices.length ? {notices} : {}), plan}
  const confirmation = createHash("sha256").update(JSON.stringify(review)).digest("hex")
  if (!v.confirm && command !== "launch") return print({...review, confirmation})
  if (v.confirm !== confirmation) throw new Error("Missing or stale --confirm digest. Preview again.")
  const result = await request("POST", base, {...selection, target_review: plan.target_review, mode, inputs: {}})
  print(result)
  if (result.operation?.state === "failed") throw new Error("Ansible operation failed")
}
