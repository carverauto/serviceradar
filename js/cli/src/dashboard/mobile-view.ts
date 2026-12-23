// The mobile view of a dashboard package: reads `mobile` from dashboard.config
// and puts it into the manifest as `mobile_view`, after the checks the server
// also makes. Every message starts with the path of the value it is about.

import {existsSync, readFileSync, statSync} from "node:fs"
import {extname, join, resolve} from "node:path"
import {pathToFileURL} from "node:url"

import type {ErrorObject} from "ajv"

import {SCHEMAS_DIR} from "../paths.js"
import {errorMessage} from "../utils.js"

const ROOT = "mobile_view"
const MAX_LAYER_ROWS = 20000
const DEFAULT_RADIUS = {min: 5, max: 24}
// The words the SRQL parser reads as part of the query itself, as the server lists them.
const CONTROL_WORDS = new Set([
  "agg", "bounded", "bucket", "context", "downsample", "in", "limit", "mode", "order", "other",
  "rollup_stats", "series", "sort", "stats", "time", "timeframe", "value_field", "window",
])

type Json = Record<string, any>

/**
 * Sets `manifest.mobile_view` from `config.mobile` and returns what is wrong
 * with it. A config without `mobile` leaves the manifest as it is.
 */
export async function addMobileView(projectDir: string, config: Json, manifest: Json): Promise<string[]> {
  if ("mobile_view" in manifest) {
    return ["manifest.mobile_view is written by the CLI; put the view in `mobile`, next to `manifest`"]
  }
  if (config.mobile === undefined) return []

  let view: unknown
  try {
    view = await loadMobileView(projectDir, config.mobile)
  } catch (error) {
    return [errorMessage(error)]
  }
  const failures = await checkMobileView(view, manifest)
  if (failures.length === 0) manifest.mobile_view = view
  return failures
}

/** The project path of a mobile view kept in its own file, or null for one written in the config. */
export function mobileViewPath(projectDir: string, spec: unknown): string | null {
  if (typeof spec !== "string") return null
  if (![".json", ".mjs"].includes(extname(spec))) {
    throw new Error(`mobile names "${spec}", which is neither a .json file nor a .mjs module`)
  }
  const path = resolve(projectDir, spec)
  if (!existsSync(path)) throw new Error(`mobile names "${spec}", which does not exist`)
  return path
}

async function loadMobileView(projectDir: string, spec: unknown): Promise<unknown> {
  const path = mobileViewPath(projectDir, spec)
  if (!path) return spec
  try {
    if (extname(path) === ".json") return JSON.parse(readFileSync(path, "utf8"))
    // The query makes `dashboard dev` read an edited module again.
    const module = await import(`${pathToFileURL(path).href}?changed=${statSync(path).mtimeMs}`)
    if (module.default === undefined) throw new Error("it has no default export")
    return module.default
  } catch (error) {
    throw new Error(`mobile could not be read from ${spec}: ${errorMessage(error)}`)
  }
}

export async function checkMobileView(view: any, manifest: Json): Promise<string[]> {
  if (!view || typeof view !== "object" || !Array.isArray(view.panels) || view.panels.length === 0) {
    return [`${ROOT} must have panels`]
  }
  // References are only worth checking in a view that has the right shape.
  const shape = await checkShape(view)
  return shape.length > 0 ? shape : checkReferences(view, manifest)
}

let compiledSchema: any = null

async function checkShape(view: unknown): Promise<string[]> {
  if (!compiledSchema) {
    const {default: Ajv2020} = await import("ajv/dist/2020.js")
    const schema = JSON.parse(readFileSync(join(SCHEMAS_DIR, "mobile-view.schema.json"), "utf8"))
    compiledSchema = new Ajv2020({allErrors: true, strict: false, verbose: true}).compile(schema)
  }
  if (compiledSchema(view)) return []
  const messages = (compiledSchema.errors as ErrorObject[])
    // "if" only repeats that one of the errors below it exists.
    .filter((error) => error.keyword !== "if")
    .map((error) => shapeMessage(error, view))
  return [...new Set(messages)]
}

function shapeMessage(error: ErrorObject, view: unknown): string {
  const path = readablePath(error.instancePath, view)
  const params = error.params as Json
  switch (error.keyword) {
    case "required":
      if (params.missingProperty === "frame" && !path.includes(".layers[")) return `${path} needs a frame or an srql_query`
      return `${path}.${params.missingProperty} is missing`
    case "dependentRequired":
      return `${path}.${params.property} needs ${params.missingProperty}`
    case "additionalProperties":
      return path.endsWith(".where")
        ? `${path}.${params.additionalProperty} is not an SRQL field name`
        : `${path}.${params.additionalProperty} is not a known key`
    case "enum":
      return `${path} must be one of ${params.allowedValues.filter((value: unknown) => value !== null).join(", ")}`
    case "const":
      return `${path} must be ${params.allowedValue}`
    case "type":
      return `${path} must be ${[params.type].flat().join(" or ")}`
    case "not":
      return `${path} ${(error.parentSchema as Json).$comment}`
    default:
      return `${path} ${error.message}`
  }
}

/** "/panels/2/layers/0" -> "mobile_view.panels[2].layers[0]" */
function readablePath(pointer: string, view: any): string {
  let path = ROOT
  let value = view
  for (const part of pointer.split("/").slice(1)) {
    const key = part.replace(/~1/g, "/").replace(/~0/g, "~")
    path += Array.isArray(value) ? `[${key}]` : `.${key}`
    value = value?.[key]
  }
  return path
}

function checkReferences(view: Json, manifest: Json): string[] {
  const failures: string[] = []
  if (!(manifest.capabilities || []).includes("srql.execute")) {
    failures.push(`${ROOT} needs the capability "srql.execute" in the manifest`)
  }

  const hidden = hiddenSettings(manifest)
  for (const name of Object.keys(view.variables || {})) {
    if (name.trim() === "") {
      failures.push(`${ROOT}.variables has a variable without a name`)
    } else if (hidden(name)) {
      failures.push(`${ROOT}.variables.${name} has the name of a setting that holds a credential or an upstream address`)
    }
  }

  const frames = new Map<string, Json>((manifest.data_frames || []).map((frame: Json) => [frame.id, frame]))
  const checkSource = (source: Json, path: string): Json | undefined => {
    for (const [field, value] of Object.entries(source.where || {})) {
      if (CONTROL_WORDS.has(field)) {
        failures.push(`${path}.where.${field} is an SRQL control word, not a field`)
      } else if (typeof value === "string" && value.startsWith("$") && !Object.hasOwn(view.variables || {}, value.slice(1))) {
        failures.push(`${path}.where.${field} names the variable "${value.slice(1)}", which is not in variables`)
      }
    }
    const frame = frames.get(source.frame)
    if (!frame) failures.push(`${path}.frame names "${source.frame}", which is not in data_frames`)
    return frame
  }

  view.panels.forEach((panel: Json, index: number) => {
    const path = `${ROOT}.panels[${index}]`
    if (panel.visual_type === "map") {
      const ids = new Set<string>()
      panel.layers.forEach((layer: Json, layerIndex: number) => {
        const layerPath = `${path}.layers[${layerIndex}]`
        if (ids.has(layer.id)) failures.push(`${layerPath}.id "${layer.id}" is used by another layer of this map`)
        ids.add(layer.id)
        const frame = checkSource(layer, layerPath)
        if (frame && !(frame.limit >= 1 && frame.limit <= MAX_LAYER_ROWS)) {
          failures.push(`${layerPath}.frame names "${layer.frame}", which must declare a limit of 1 to ${MAX_LAYER_ROWS} rows to be on a map`)
        }
        if (layer.radius_field && (layer.radius_min ?? DEFAULT_RADIUS.min) > (layer.radius_max ?? DEFAULT_RADIUS.max)) {
          failures.push(`${layerPath}.radius_min is above radius_max`)
        }
        failures.push(...unknownFields(layerFields(layer), frame, layerPath))
      })
    } else if (panel.frame) {
      failures.push(...unknownFields(panelFields(panel), checkSource(panel, path), path))
    }
  })
  return failures
}

function unknownFields(used: Array<[string, unknown]>, frame: Json | undefined, path: string): string[] {
  if (!frame?.fields?.length) return []
  const declared = new Set(frame.fields.map((field: any) => (typeof field === "string" ? field : field.name)))
  return used
    .filter(([, field]) => typeof field === "string" && field !== "" && !declared.has(field))
    .map(([key, field]) => `${path}.${key} names "${field}", which is not in the fields of frame "${frame.id}"`)
}

function layerFields(layer: Json): Array<[string, unknown]> {
  const list = (key: string, fields: string[] = []) => fields.map((field, index): [string, unknown] => [`${key}[${index}]`, field])
  return [
    ...list("position", layer.position),
    ...list("source_position", layer.source_position),
    ...list("target_position", layer.target_position),
    ...["fill_color_field", "color_field", "radius_field", "text_field"].map((key): [string, unknown] => [key, layer[key]]),
    ...list("cluster.aggregate_fields", layer.cluster?.aggregate_fields),
    ["sheet.title_field", layer.sheet?.title_field],
    ...list("sheet.fields", layer.sheet?.fields),
    ["sheet.link.field", layer.sheet?.link?.field],
  ]
}

function panelFields(panel: Json): Array<[string, unknown]> {
  const references = (key: string) => Object.entries(panel[key] || {})
    .filter(([name]) => name.endsWith("_field"))
    .map(([name, field]): [string, unknown] => [`${key}.${name}`, field])
  const thresholds = panel.visual_config?.thresholds
  return [
    ...references("data_binding"),
    ...references("visual_config"),
    ...(Array.isArray(thresholds) ? thresholds : [])
      .map((threshold: any, index: number): [string, unknown] => [`visual_config.thresholds[${index}].field`, threshold?.field]),
    ...(panel.display_config?.table_columns || [])
      .map((column: Json, index: number): [string, unknown] => [`display_config.table_columns[${index}].field`, column.field]),
  ]
}

/** Whether a variable of this name would start with a setting the phone must not see. */
function hiddenSettings(manifest: Json): (name: string) => boolean {
  const auth = manifest.api_proxy?.auth || {}
  const names = new Set(["api_key_secret_id", "api_base_url", auth.credential_setting, auth.base_url_setting])
  const root = manifest.settings_schema || {}
  return (name) => names.has(name) || holdsSecret(root.properties?.[name], root)
}

function holdsSecret(schema: any, root: Json, seen = new Set<unknown>()): boolean {
  if (!schema || typeof schema !== "object" || seen.has(schema)) return false
  seen.add(schema)
  if (schema.secretRef === true || schema.format === "password") return true
  const parts = [...(schema.allOf || []), ...(schema.anyOf || []), ...(schema.oneOf || [])]
  if (typeof schema.$ref === "string" && schema.$ref.startsWith("#/")) {
    parts.push(schema.$ref.slice(2).split("/").reduce((value: any, key: string) => value?.[key], root))
  }
  return parts.some((part) => holdsSecret(part, root, seen))
}
