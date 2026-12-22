// `serviceradar-cli devices import` and `devices template`.
//
// Reads a JSON or CSV device/camera manifest and sends bounded batches to
// `POST /api/admin/devices/import`, triggering a single coalesced SRQL
// credential-rule reconciliation on the final batch.

import {readFile} from "node:fs/promises"
import {extname} from "node:path"

import {adminRequest, requireAdminSession} from "../api.js"

// Server bounds per request: total devices, and devices without an IP that the
// server must resolve by DNS (IndexCsvImport's hostname-only limit).
const MAX_BATCH_SIZE = 500
const MAX_HOSTNAME_ONLY_PER_BATCH = 100
const IMPORT_PATH = "/api/admin/devices/import"
// Same reserved set as the Web-NG CSV importer: every other column, including
// the first-class name/mac/vendor_name/model/zone fields, is also kept as metadata.
const RESERVED_CSV_COLUMNS = new Set(["hostname", "ip", "type", "tags", "partition", "device_groups"])
const ACCESS_HINT =
  "devices import needs a user-bound API token with write or admin scope (CLI login scopes cannot reach this route) on an account holding the devices.import permission; pass it with --token or SERVICERADAR_TOKEN"

export interface DeviceImportRecord {
  name?: string
  hostname?: string
  ip?: string
  mac?: string
  vendor_name?: string
  model?: string
  zone?: string
  type?: string
  partition?: string
  device_groups?: string
  tags?: string[]
  metadata?: Record<string, unknown>
}

export interface MatchingCredentialRule {
  id: string
  name: string
  provider: string
  purpose: string
  target_query: string
  scope_type: string
  scope_value: string
  priority: number
  matched_count: number
}

interface BatchImportResponse {
  dry_run: boolean
  valid: number
  invalid: number
  created: number
  updated: number
  failed: number
  errors: string[]
  group_errors: string[]
  reconcile_enqueued: boolean
  matching_credential_rules?: MatchingCredentialRule[]
  suggested_target_query?: string
}

export async function importDevicesCommand(options: Record<string, any>): Promise<void> {
  const filePath = typeof options.file === "string" ? options.file.trim() : ""
  if (!filePath) {
    throw new Error("--file <cameras.json|cameras.csv> is required")
  }

  const dryRun = Boolean(options.dryRun ?? options["dry-run"])
  const defaultPartition = typeof options.partition === "string" ? options.partition.trim() : ""

  const format = detectFormat(filePath)
  const rawText = await readFile(filePath, "utf8")
  const devices = format === "csv" ? parseCsvDevices(rawText) : parseJsonDevices(rawText)

  if (devices.length === 0) {
    throw new Error(`no devices found in ${filePath}`)
  }

  const session = await requireAdminSession(options, "plugins.manage", ACCESS_HINT)
  const batches = chunkDevices(devices)
  const totalBatches = batches.length

  const summary: {
    file: string
    format: "json" | "csv"
    dry_run: boolean
    total_devices: number
    batches: number
    valid: number
    invalid: number
    created: number
    updated: number
    failed: number
    reconcile_enqueued: boolean
    errors: string[]
    group_errors: string[]
    matching_credential_rules?: MatchingCredentialRule[]
    suggested_target_query?: string
  } = {
    file: filePath,
    format,
    dry_run: dryRun,
    total_devices: devices.length,
    batches: totalBatches,
    valid: 0,
    invalid: 0,
    created: 0,
    updated: 0,
    failed: 0,
    reconcile_enqueued: false,
    errors: [],
    group_errors: [],
  }

  let hasRulePreview = false
  const ruleMatchesById = new Map<string, MatchingCredentialRule>()
  const batchSuggestions = new Set<string>()

  for (const [batchIndex, chunk] of batches.entries()) {
    const isFinalBatch = batchIndex === totalBatches - 1

    const body: Record<string, unknown> = {
      devices: chunk,
      dry_run: dryRun,
      reconcile: isFinalBatch && !dryRun,
    }
    if (defaultPartition) {
      body.default_partition = defaultPartition
    }

    const {status, payload} = await adminRequest(session, "POST", IMPORT_PATH, body, {
      acceptStatuses: [422],
      accessHint: ACCESS_HINT,
    })
    const result = parseBatchResponse(status, payload)

    summary.valid += result.valid
    summary.invalid += result.invalid
    summary.created += result.created
    summary.updated += result.updated
    summary.failed += result.failed
    summary.reconcile_enqueued = summary.reconcile_enqueued || result.reconcile_enqueued
    if (result.matching_credential_rules !== undefined) {
      hasRulePreview = true
      for (const rule of result.matching_credential_rules) {
        const existing = ruleMatchesById.get(rule.id)
        if (existing) {
          existing.matched_count += rule.matched_count
        } else {
          ruleMatchesById.set(rule.id, {...rule})
        }
      }
    }
    if (result.suggested_target_query !== undefined) {
      batchSuggestions.add(result.suggested_target_query)
    }
    for (const err of result.group_errors) {
      summary.group_errors.push(totalBatches > 1 ? `[batch ${batchIndex + 1}/${totalBatches}] ${err}` : err)
    }
    for (const err of result.errors) {
      summary.errors.push(totalBatches > 1 ? `[batch ${batchIndex + 1}/${totalBatches}] ${err}` : err)
    }

    if (!options.json && totalBatches > 1) {
      console.error(
        `Batch ${batchIndex + 1}/${totalBatches}: valid=${result.valid} created=${result.created} updated=${result.updated} failed=${result.failed}`,
      )
    }
  }

  if (batchSuggestions.size === 1) {
    summary.suggested_target_query = batchSuggestions.values().next().value
  }

  if (hasRulePreview) {
    summary.matching_credential_rules = Array.from(ruleMatchesById.values()).sort(
      (a, b) => a.priority - b.priority || b.matched_count - a.matched_count || a.name.localeCompare(b.name),
    )
  }

  if (options.json) {
    console.log(JSON.stringify(summary, null, 2))
  } else {
    printHumanSummary(summary)
  }

  if (summary.failed > 0 && summary.created + summary.updated === 0 && !dryRun) {
    process.exitCode = 1
  }
}

export async function templateCommand(options: Record<string, any>): Promise<void> {
  const format = String(options.format || "json").trim().toLowerCase()
  if (format === "csv") {
    console.log(
      [
        "ip,hostname,name,mac,vendor_name,model,type,zone,partition,tags",
        "192.0.2.10,cam-lobby-01,Lobby Entrance Camera,02:00:00:00:00:10,Axis,Camera Model A,IOT,site-alpha,default,vendor=axis|role=camera|site=site-alpha",
        "192.0.2.11,cam-dock-02,Loading Dock Camera,02:00:00:00:00:11,Axis,Camera Model B,IOT,site-alpha,default,vendor=axis|role=camera|site=site-alpha",
      ].join("\n"),
    )
    return
  }

  if (format !== "json") {
    throw new Error(`unsupported --format ${format} (expected json or csv)`)
  }

  console.log(
    JSON.stringify(
      {
        devices: [
          {
            ip: "192.0.2.10",
            hostname: "cam-lobby-01",
            name: "Lobby Entrance Camera",
            mac: "02:00:00:00:00:10",
            vendor_name: "Axis",
            model: "Camera Model A",
            type: "IOT",
            zone: "site-alpha",
            partition: "default",
            tags: ["vendor=axis", "role=camera", "site=site-alpha"],
            metadata: {building: "north"},
          },
          {
            ip: "192.0.2.11",
            hostname: "cam-dock-02",
            name: "Loading Dock Camera",
            mac: "02:00:00:00:00:11",
            vendor_name: "Axis",
            model: "Camera Model B",
            type: "IOT",
            zone: "site-alpha",
            partition: "default",
            tags: ["vendor=axis", "role=camera", "site=site-alpha"],
            metadata: {building: "south"},
          },
        ],
      },
      null,
      2,
    ),
  )
}

function chunkDevices(devices: DeviceImportRecord[]): DeviceImportRecord[][] {
  const batches: DeviceImportRecord[][] = []
  let current: DeviceImportRecord[] = []
  let hostnameOnly = 0

  for (const device of devices) {
    const needsResolution = isHostnameOnly(device)
    if (
      current.length === MAX_BATCH_SIZE ||
      (needsResolution && hostnameOnly === MAX_HOSTNAME_ONLY_PER_BATCH)
    ) {
      batches.push(current)
      current = []
      hostnameOnly = 0
    }
    current.push(device)
    if (needsResolution) hostnameOnly++
  }
  if (current.length > 0) batches.push(current)
  return batches
}

function isHostnameOnly(device: DeviceImportRecord): boolean {
  const text = (value: unknown) => (typeof value === "string" ? value.trim() : "")
  return text(device?.ip) === "" && text(device?.hostname) !== ""
}

function parseBatchResponse(status: number, payload: any): BatchImportResponse {
  const count = (key: string): number => {
    const value = payload?.[key]
    if (!Number.isInteger(value) || value < 0) {
      throw new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "${key}" field`)
    }
    return value
  }
  const flag = (key: string): boolean => {
    const value = payload?.[key]
    if (typeof value !== "boolean") {
      throw new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "${key}" field`)
    }
    return value
  }

  const errors = payload?.errors
  if (!Array.isArray(errors) || !errors.every((err) => typeof err === "string")) {
    throw new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "errors" field`)
  }

  const groupErrors = payload?.group_errors ?? []
  if (!Array.isArray(groupErrors) || !groupErrors.every((err) => typeof err === "string")) {
    throw new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "group_errors" field`)
  }

  const response: BatchImportResponse = {
    dry_run: flag("dry_run"),
    valid: count("valid"),
    invalid: count("invalid"),
    created: count("created"),
    updated: count("updated"),
    failed: count("failed"),
    errors,
    group_errors: groupErrors,
    reconcile_enqueued: flag("reconcile_enqueued"),
  }

  if (payload?.matching_credential_rules !== undefined) {
    const rules = payload.matching_credential_rules
    if (!Array.isArray(rules)) {
      throw new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "matching_credential_rules" field`)
    }
    response.matching_credential_rules = rules.map((rule: any) => parseMatchingRule(status, rule))
  }

  if (payload?.suggested_target_query !== undefined) {
    const query = payload.suggested_target_query
    if (typeof query !== "string" || query.trim() === "") {
      throw new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "suggested_target_query" field`)
    }
    response.suggested_target_query = query.trim()
  }

  return response
}

function parseMatchingRule(status: number, rule: any): MatchingCredentialRule {
  const invalid = (key: string) =>
    new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "matching_credential_rules[].${key}" field`)
  if (!rule || typeof rule !== "object" || Array.isArray(rule)) {
    throw new Error(`POST ${IMPORT_PATH} returned HTTP ${status} with an invalid "matching_credential_rules" entry`)
  }
  const text = (key: string, allowEmpty = false): string => {
    const value = rule[key]
    if (typeof value !== "string" || (!allowEmpty && value.trim() === "")) throw invalid(key)
    return value
  }
  const integer = (key: string, min?: number): number => {
    const value = rule[key]
    if (!Number.isInteger(value) || (min !== undefined && value < min)) throw invalid(key)
    return value
  }
  return {
    id: text("id"),
    name: text("name"),
    provider: text("provider"),
    purpose: text("purpose", true),
    target_query: text("target_query"),
    scope_type: text("scope_type"),
    scope_value: text("scope_value", true),
    priority: integer("priority"),
    matched_count: integer("matched_count", 0),
  }
}

function detectFormat(filePath: string): "json" | "csv" {
  const ext = extname(filePath).toLowerCase()
  if (ext === ".csv") return "csv"
  if (ext === ".json") return "json"
  throw new Error(`--file must end in .json or .csv: ${filePath}`)
}

function parseJsonDevices(rawText: string): DeviceImportRecord[] {
  const cleaned = rawText.replace(/^\uFEFF/, "")
  let parsed: any
  try {
    parsed = JSON.parse(cleaned)
  } catch (error) {
    throw new Error(`invalid JSON input: ${(error as Error).message}`)
  }

  if (parsed && typeof parsed === "object" && Array.isArray(parsed.devices)) {
    return parsed.devices
  }
  throw new Error("JSON input must be an object containing a `devices` array (see `serviceradar-cli devices template`)")
}

function parseCsvDevices(rawText: string): DeviceImportRecord[] {
  const rows = parseCsvRows(rawText.replace(/^\uFEFF/, ""))
  if (rows.length < 2) {
    return []
  }

  const headerMap = new Map<string, number>()
  rows[0].forEach((header, idx) => {
    const key = header.trim().toLowerCase()
    if (key && !headerMap.has(key)) {
      headerMap.set(key, idx)
    }
  })

  if (!headerMap.has("ip") && !headerMap.has("hostname")) {
    throw new Error("CSV input must include an `ip` or `hostname` column")
  }

  const out: DeviceImportRecord[] = []
  for (let i = 1; i < rows.length; i++) {
    const row = rows[i]
    if (row.every((cell) => cell.trim() === "")) continue

    const get = (col: string): string => {
      const idx = headerMap.get(col)
      return idx === undefined ? "" : (row[idx] ?? "").trim()
    }

    const record: DeviceImportRecord = {}
    for (const col of ["name", "hostname", "ip", "mac", "vendor_name", "model", "zone", "type", "partition", "device_groups"] as const) {
      const val = get(col)
      if (val) record[col] = val
    }

    const rawTags = get("tags")
    if (rawTags) {
      record.tags = rawTags
        .split("|")
        .map((t) => t.trim())
        .filter(Boolean)
    }

    const metadata: Record<string, string> = {}
    for (const [col, idx] of headerMap.entries()) {
      if (RESERVED_CSV_COLUMNS.has(col)) continue
      const val = (row[idx] ?? "").trim()
      if (val) metadata[col] = val
    }
    if (Object.keys(metadata).length > 0) {
      record.metadata = metadata
    }

    out.push(record)
  }

  return out
}

function parseCsvRows(text: string): string[][] {
  const rows: string[][] = []
  let row: string[] = []
  let field = ""
  let inQuotes = false

  for (let i = 0; i < text.length; i++) {
    const ch = text[i]
    if (inQuotes) {
      if (ch === '"') {
        if (text[i + 1] === '"') {
          field += '"'
          i++
        } else {
          inQuotes = false
        }
      } else {
        field += ch
      }
      continue
    }

    if (ch === '"' && field === "") {
      inQuotes = true
    } else if (ch === ",") {
      row.push(field)
      field = ""
    } else if (ch === "\r" || ch === "\n") {
      if (ch === "\r" && text[i + 1] === "\n") i++
      row.push(field)
      rows.push(row)
      row = []
      field = ""
    } else {
      field += ch
    }
  }

  if (inQuotes) {
    throw new Error("CSV input contains an unterminated quoted field")
  }
  if (field !== "" || row.length > 0) {
    row.push(field)
    rows.push(row)
  }
  return rows
}

function printHumanSummary(summary: {
  file: string
  dry_run: boolean
  total_devices: number
  valid: number
  invalid: number
  created: number
  updated: number
  failed: number
  reconcile_enqueued: boolean
  errors: string[]
  group_errors: string[]
  matching_credential_rules?: MatchingCredentialRule[]
  suggested_target_query?: string
}): void {
  if (summary.dry_run) {
    console.log(
      `Dry run for ${summary.file}: total=${summary.total_devices} valid=${summary.valid} invalid=${summary.invalid}`,
    )
  } else {
    console.log(
      `Imported ${summary.file}: total=${summary.total_devices} created=${summary.created} updated=${summary.updated} failed=${summary.failed} reconcile_enqueued=${summary.reconcile_enqueued}`,
    )
  }
  if (summary.matching_credential_rules !== undefined) {
    if (summary.matching_credential_rules.length > 0) {
      console.log(`Matching credential rules (${summary.matching_credential_rules.length}):`)
      for (const rule of summary.matching_credential_rules) {
        console.log(
          `  - ${rule.name} (${rule.provider}, ${rule.matched_count} matched): ${rule.target_query}`,
        )
      }
    } else {
      console.log("Matching credential rules: none")
    }
  }
  if (summary.suggested_target_query) {
    console.log(
      `  Create a rule for unmatched devices at /settings/networks/credentials/new with target query: ${summary.suggested_target_query}`,
    )
  }
  printBoundedErrors(summary.group_errors, "  Device groups: ")
  printBoundedErrors(summary.errors, "  - ")
}

const PRINTED_ERROR_LIMIT = 20
const SERVER_OVERFLOW = /\.\.\. and (\d+) more error\(s\)$/

function printBoundedErrors(errors: string[], prefix: string): void {
  for (const err of errors.slice(0, PRINTED_ERROR_LIMIT)) {
    console.error(`${prefix}${err}`)
  }
  const notShown = errors.slice(PRINTED_ERROR_LIMIT).reduce((count, err) => {
    const overflow = SERVER_OVERFLOW.exec(err)
    return count + (overflow ? Number(overflow[1]) : 1)
  }, 0)
  if (notShown > 0) {
    console.error(`  ... and ${notShown} more error(s)`)
  }
}
