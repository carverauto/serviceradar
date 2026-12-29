import {readFile} from "node:fs/promises"
import {parseArgs} from "node:util"
import {adminRequest, requireAdminSession} from "./api.js"

const base = "/api/admin/sysmon-profiles"
const help = `serviceradar-cli sysmon profile <command> --instance <url> [--json]
  list
  show    --id <uuid>
  preview --target-query '<device SRQL>'
  create  --file <profile.json>
  update  --id <uuid> --file <changes.json>
  delete  --id <uuid> --yes

Use auth login --instance <url> --scope sysmon.manage or set SERVICERADAR_TOKEN.
Preview counts matching devices. Update changes only the fields in the JSON object.`

const operations: Record<string, {method: string, required: string[]}> = {
  list: {method: "GET", required: []},
  show: {method: "GET", required: ["id"]},
  preview: {method: "POST", required: ["target-query"]},
  create: {method: "POST", required: ["file"]},
  update: {method: "PATCH", required: ["id", "file"]},
  delete: {method: "DELETE", required: ["id", "yes"]},
}

function options(args: string[], required: string[]) {
  const {values, tokens} = parseArgs({
    args, tokens: true,
    options: {
      instance: {type: "string"}, token: {type: "string"}, "ca-file": {type: "string"},
      json: {type: "boolean"}, id: {type: "string"}, file: {type: "string"},
      "target-query": {type: "string"}, yes: {type: "boolean"},
    },
  })
  const common = ["instance", "token", "ca-file", "json"]
  const seen = new Set<string>()
  for (const token of tokens) {
    if (token.kind !== "option") continue
    const key = token.name
    if (seen.has(key)) throw new Error(`Duplicate --${key}`)
    if (!common.includes(key) && !required.includes(key)) throw new Error(`Unexpected --${key}`)
    if (token.value !== undefined && !token.value.trim()) throw new Error(`Empty --${key}`)
    seen.add(key)
  }
  for (const key of ["instance", ...required]) {
    if (!seen.has(key)) throw new Error(`--${key} is required`)
  }
  if (values.id && !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(values.id)) {
    throw new Error("--id must be a UUID")
  }
  const url = new URL(values.instance)
  if (!["https:", "http:"].includes(url.protocol) || url.username || url.password || url.search || url.hash) {
    throw new Error("--instance must be an HTTP(S) URL without credentials, query or fragment")
  }
  return values
}

async function profileFile(file: string) {
  const text = await readFile(file, "utf8")
  let body: unknown
  try {
    body = JSON.parse(text)
  } catch {
    // Parser diagnostics may include parts of the input file.
    throw new Error("--file must contain a valid JSON object")
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    throw new Error("--file must contain a JSON object")
  }
  return body
}

export async function dispatchSysmon([group, command, ...args]: string[]) {
  if (!group || ["help", "--help", "-h"].includes(group)) return console.log(help)
  if (group !== "profile") throw new Error(help)
  if (!command || ["help", "--help", "-h"].includes(command)) return console.log(help)
  if (!Object.hasOwn(operations, command)) throw new Error(help)

  const {method, required} = operations[command]
  const flags = options(args, required)
  const id = flags.id?.toLowerCase()
  const path = command === "preview" ? base + "/preview" : id ? base + "/" + id : base
  const body = command === "preview" ? {target_query: flags["target-query"]} :
    flags.file ? await profileFile(flags.file) : undefined
  const session = await requireAdminSession(flags, "sysmon.manage")
  const {payload} = await adminRequest(session, method, path, body, {
    rejectRedirects: true,
    accessHint: "Check the sysmon.manage scope and Host Health profile permissions.",
  }).catch(error => {
    throw new Error(error.message.replaceAll(session.token, "[redacted]"))
  })

  const data = payload?.data
  if (command === "preview") {
    if (!Number.isSafeInteger(data?.match_count) || data.match_count < 0) throw new Error("Invalid response to profile preview")
    if (!flags.json) return console.log(`Matching devices: ${data.match_count}`)
  } else if (command === "list") {
    if (!Array.isArray(data)) throw new Error("Invalid response to profile list")
  } else if (!data?.id || (id && data.id !== id) || (command === "delete" && data.deleted !== true)) {
    throw new Error(`Invalid response to profile ${command}`)
  }
  console.log(flags.json ? JSON.stringify({data}) : JSON.stringify(data, null, 2))
}
