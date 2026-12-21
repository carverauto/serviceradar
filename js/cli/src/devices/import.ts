// `serviceradar-cli devices import` and `devices template`.
//
// Reads a JSON or CSV device/camera manifest and sends bounded batches to
// `POST /api/admin/devices/import`, triggering a single coalesced SRQL
// credential-rule reconciliation on the final batch.

import {readFile} from "node:fs/promises"
import {extname} from "node:path"

import {adminRequest, requireAdminSession} from "../api.js"

const DEFAULT_BATCH_SIZE = 250
const MAX_BATCH_SIZE = 500
const RESERVED_CSV_COLUMNS = new Set([
  "name",
  "hostname",
  "ip",
  "mac",
  "vendor_name",
  "model",
  "zone",
  "type",
  "tags",
  "partition",
])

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
  tags?: string[] | Record<string, string | null>
  metadata?: Record<string, unknown>
}

interface BatchImportResponse {
  dry_run: boolean
  valid: number
  invalid: number
  created: number
  updated: number
  failed: number
  errors: string[]
  reconcile_enqueued: boolean
}

export async function importDevicesCommand(options: Record<string, any>): Promise<void> {
  const filePath = String(options.file || options._?.[0] || "").trim()
  if (!filePath) {
    throw new Error("--file <cameras.json|cameras.csv> is required")
  }

  const batchSize = parseBatchSize(options.batchSize ?? options["batch-size"])
  const dryRun = Boolean(options.dryRun ?? options["dry-run"])
  const reconcile = !(options.noReconcile ?? options["no-reconcile"])
  const defaultPartition = typeof options.partition === "string" ? options.partition.trim() : ""

  const rawText = await readFile(filePath, "utf8")
  const format = detectFormat(filePath, options.format, rawText)
  const devices = format === "csv" ? parseCsvDevices(rawText) : parseJsonDevices(rawText)

  if (devices.length === 0) {
    throw new Error(`no devices found in ${filePath}`)
  }

  const session = await requireAdminSession(options)
  const totalBatches = Math.ceil(devices.length / batchSize)

  const summary = {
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
    errors: [] as string[],
  }

  for (let batchIndex = 0; batchIndex < totalBatches; batchIndex++) {
    const start = batchIndex * batchSize
    const chunk = devices.slice(start, start + batchSize)
    const isFinalBatch = batchIndex === totalBatches - 1

    const body: Record<string, unknown> = {
      devices: chunk,
      dry_run: dryRun,
      reconcile: isFinalBatch && reconcile,
    }
    if (defaultPartition) {
      body.default_partition = defaultPartition
    }

    const {payload} = await adminRequest(session, "POST", "/api/admin/devices/import", body)
    const result = payload as BatchImportResponse

    summary.valid += Number(result?.valid || 0)
    summary.invalid += Number(result?.invalid || 0)
    summary.created += Number(result?.created || 0)
    summary.updated += Number(result?.updated || 0)
    summary.failed += Number(result?.failed || 0)
    summary.reconcile_enqueued = summary.reconcile_enqueued || Boolean(result?.reconcile_enqueued)
    if (Array.isArray(result?.errors)) {
      for (const err of result.errors) {
        summary.errors.push(
          totalBatches > 1 ? `[batch ${batchIndex + 1}/${totalBatches}] ${String(err)}` : String(err),
        )
      }
    }

    if (!options.json && totalBatches > 1) {
      console.error(
        `Batch ${batchIndex + 1}/${totalBatches}: valid=${result?.valid ?? 0} created=${result?.created ?? 0} updated=${result?.updated ?? 0} failed=${result?.failed ?? 0}`,
      )
    }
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
        "192.0.2.10,cam-lobby-01,Lobby Entrance Camera,02:00:00:00:00:10,Axis,Camera Model A,IOT,site-alpha,default,vendor=axis|role=camera",
        "192.0.2.11,cam-dock-02,Loading Dock Camera,02:00:00:00:00:11,Axis,Camera Model B,IOT,site-alpha,default,vendor=axis|role=camera",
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
            tags: ["vendor=axis", "role=camera"],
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
            tags: ["vendor=axis", "role=camera"],
            metadata: {building: "south"},
          },
        ],
      },
      null,
      2,
    ),
  )
}

function parseBatchSize(raw: unknown): number {
  if (raw === undefined || raw === null || raw === "") {
    return DEFAULT_BATCH_SIZE
  }
  const parsed = Number(raw)
  if (!Number.isInteger(parsed) || parsed < 1 || parsed > MAX_BATCH_SIZE) {
    throw new Error(`--batch-size must be an integer between 1 and ${MAX_BATCH_SIZE}`)
  }
  return parsed
}

function detectFormat(filePath: string, explicitFormat: unknown, content: string): "json" | "csv" {
  if (typeof explicitFormat === "string" && explicitFormat.trim() !== "") {
    const normalized = explicitFormat.trim().toLowerCase()
    if (normalized === "json" || normalized === "csv") return normalized
    throw new Error(`unsupported --format ${explicitFormat} (expected json or csv)`)
  }
  const ext = extname(filePath).toLowerCase()
  if (ext === ".csv") return "csv"
  if (ext === ".json") return "json"
  const trimmed = content.replace(/^\uFEFF/, "").trimStart()
  return trimmed.startsWith("{") || trimmed.startsWith("[") ? "json" : "csv"
}

function parseJsonDevices(rawText: string): DeviceImportRecord[] {
  const cleaned = rawText.replace(/^\uFEFF/, "")
  let parsed: any
  try {
    parsed = JSON.parse(cleaned)
  } catch (error) {
    throw new Error(`invalid JSON input: ${(error as Error).message}`)
  }

  if (Array.isArray(parsed)) return parsed
  if (parsed && typeof parsed === "object") {
    if (Array.isArray(parsed.devices)) return parsed.devices
    if (Array.isArray(parsed.cameras)) return parsed.cameras
  }
  throw new Error("JSON input must be an array or an object containing a `devices` or `cameras` array")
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
    for (const col of ["name", "hostname", "ip", "mac", "vendor_name", "model", "zone", "type", "partition"] as const) {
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
  if (summary.errors.length > 0) {
    for (const err of summary.errors.slice(0, 20)) {
      console.error(`  - ${err}`)
    }
    if (summary.errors.length > 20) {
      console.error(`  ... and ${summary.errors.length - 20} more error(s)`)
    }
  }
}
