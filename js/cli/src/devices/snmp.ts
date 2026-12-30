// Display the same stored observations as Device Details without requesting a walk.
import {adminRequest, requireAdminSession} from "../api.js"
import {printJson, printTable, wantsJson} from "../edge/output.js"

function text(value: unknown): string {
  // Device supplied strings may include newlines or terminal controls.
  return String(value ?? "").replace(/[\p{Cc}]/gu, " ")
}

export async function deviceSnmpCommand(options: Record<string, any>): Promise<void> {
  const uid = options.uid
  if (typeof uid !== "string" || !/^[A-Za-z0-9][A-Za-z0-9:._-]{0,199}$/.test(uid)) {
    throw new Error("--uid <device UID> is required")
  }
  const page = Object.hasOwn(options, "page") ? options.page : "1"
  if (typeof page !== "string" || !/^[1-9][0-9]{0,5}$/.test(page) || Number(page) > 100000) {
    throw new Error("--page must be an integer between 1 and 100000")
  }

  const session = await requireAdminSession(options, "snmp.read")
  const {payload} = await adminRequest(session, "GET", `/api/devices/${encodeURIComponent(uid)}/snmp?page=${page}`, undefined, {
    rejectRedirects: true,
    accessHint: "Reading SNMP requires devices.view and observability.metrics.view. Request snmp.read for CLI login.",
  })
  if (payload?.device_uid !== uid || !Array.isArray(payload.data) ||
      payload.pagination?.page !== Number(page) || typeof payload.pagination.has_more !== "boolean") {
    throw new Error("Invalid SNMP readings response")
  }
  if (wantsJson(options)) {
    printJson(payload)
    return
  }

  printTable(payload.data, [
    {header: "GROUP", value: (r) => text(r.group)},
    {header: "NAME", value: (r) => text(r.name)},
    {header: "INDEX", value: (r) => text(r.oid_index)},
    {header: "LABEL", value: (r) => text(r.label)},
    {header: "VALUE", value: (r) => [text(r.value ?? "Unavailable"), text(r.unit), text(r.state), r.capacity_bytes ? `(${text(r.capacity_bytes)} bytes)` : ""].filter(Boolean).join(" ")},
    {header: "FRESHNESS", value: (r) => text(r.freshness)},
    {header: "PROFILE", value: (r) => text(r.profile_name)},
    {header: "OBSERVED", value: (r) => text(r.observed_at)},
  ], "No SNMP readings on this page.")
  if (payload.pagination.has_more) console.log(`More readings available with --page ${Number(page) + 1}`)
}
