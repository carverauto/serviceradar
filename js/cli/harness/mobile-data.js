// Sample rows for the mobile preview: which rows a panel or a map layer gets
// from the sample frames, and the conversions both use.

/** A number, or null for anything that is not one. The database sends some numbers as text. */
export function toNumber(value) {
  if (typeof value === "string" && value.trim() === "") return null
  if (typeof value !== "number" && typeof value !== "string") return null
  const number = Number(value)
  return Number.isFinite(number) ? number : null
}

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)

/** The value of `field` in a row: its own key first, else the dotted path through nested objects. */
export function fieldValue(row, field) {
  return lookup(row, field).value
}

/** Whether a row has `field`, as its own key or as a dotted path through nested objects. */
export function hasField(row, field) {
  return lookup(row, field).found
}

function lookup(row, field) {
  if (!isObject(row)) return {found: false, value: undefined}
  if (Object.hasOwn(row, field)) return {found: true, value: row[field]}
  let value = row
  for (const key of String(field).split(".")) {
    if (!isObject(value) || !Object.hasOwn(value, key)) return {found: false, value: undefined}
    value = value[key]
  }
  return {found: true, value}
}

/** "ap_count" -> "Ap count" */
export function readableName(field) {
  const words = String(field ?? "").replace(/[_.]+/g, " ").trim()
  return words.charAt(0).toUpperCase() + words.slice(1)
}

export function readableValue(value) {
  if (value === null || value === undefined || value === "") return "—"
  if (typeof value === "number") return value.toLocaleString("en-US", {maximumFractionDigits: 2})
  return typeof value === "object" ? JSON.stringify(value) : String(value)
}

/** The values to choose from; a stored dashboard may hold a single one without a list. */
export function variableOptions(variable) {
  return [variable?.options ?? []].flat().filter((option) => option !== null && option !== "")
}

/** The value each variable starts with: its default, or else its first option. */
export function initialVariables(view) {
  return Object.fromEntries(
    Object.entries(view?.variables || {})
      .map(([name, variable]) => [name, String(variable?.default ?? variableOptions(variable)[0] ?? "")]),
  )
}

/**
 * The sample rows of `source` (a panel or a layer) after its `where`, with
 * notes for what the preview cannot show the way the phone will.
 */
export function sampleRows(source, {frames, variables, manifest}) {
  if (!source.frame) {
    return {rows: [], notes: ["This panel has its own query. The preview only has rows for frames."]}
  }
  const sample = frames.find((frame) => frame?.id === source.frame)
  if (!sample) return {rows: [], notes: [`There is no sample frame "${source.frame}".`]}

  const notes = []
  let rows = (sample.results ?? sample.rows ?? []).filter((row) => row !== null && typeof row === "object")
  for (const [field, value] of Object.entries(source.where || {})) {
    const isVariable = typeof value === "string" && value.startsWith("$")
    const wanted = isVariable ? variables[value.slice(1)] ?? "" : value
    if (isVariable && wanted === "") continue
    // A query can filter by a field it does not return.
    if (rows.length > 0 && !rows.some((row) => hasField(row, field))) {
      notes.push(`The sample rows have no "${field}", so they are not filtered by it.`)
      continue
    }
    rows = rows.filter((row) => {
      const found = fieldValue(row, field)
      return found !== null && found !== undefined && String(found) === String(wanted)
    })
  }

  const limit = manifest?.data_frames?.find((frame) => frame.id === source.frame)?.limit
  if (limit && rows.length > limit) {
    rows = rows.slice(0, limit)
    notes.push(`Not all rows are shown: the limit is ${limit.toLocaleString("en-US")}.`)
  }
  return {rows, notes}
}
