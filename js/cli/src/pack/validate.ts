// Solution Pack (`pack_format_version: 1`) directory and `.srpack` archive
// validator (`serviceradar pack validate`).

import {lstatSync, readFileSync} from "node:fs"
import {resolve} from "node:path"
import {checkMobileViewSync} from "../dashboard/mobile-view.js"
import {collectPackDirectoryFiles, readSrpackArchive} from "./archive.js"
import {
  compareUtf8Keys,
  isPlainObject,
  normalizeSha256Hex,
  sha256Hex,
  type PackValidationIssue,
} from "./canonical.js"
import {scanRawTextSecrets, validateSecretFree} from "./secret_free.js"
import {validateSvgContent} from "./svg.js"

const REVERSE_DNS_ID_REGEX = /^[a-z0-9]+(?:-[a-z0-9]+)*(?:\.[a-z0-9]+(?:-[a-z0-9]+)*)+$/
const DASHBOARD_PACKAGE_ID_REGEX = /^[a-z][a-z0-9_.-]*\.[a-z0-9_.-]+$/
const DASHBOARD_MANIFEST_ID_REGEX = /^[a-z0-9][a-z0-9._-]{1,127}$/
const DASHBOARD_ROUTE_SLUG_REGEX = /^[a-z0-9][a-z0-9-]{1,62}$/
const DASHBOARD_PKG_DIR_SLUG_REGEX = /^[a-z0-9][a-z0-9-]{0,126}$/
const PACK_SLUG_REGEX = /^[a-z0-9]+(?:-[a-z0-9]+)*$/
const CHECK_SLUG_REGEX = /^[a-z0-9][a-z0-9._-]{0,126}$/
const DASHBOARD_SLUG_REGEX = /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/
const SEMVER_PRERELEASE_ID = "(?:0|[1-9]\\d*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
const SEMVER_PRERELEASE = `(?:${SEMVER_PRERELEASE_ID}(?:\\.${SEMVER_PRERELEASE_ID})*)`
const SEMVER_BUILD = "[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*"
const SEMVER_REGEX = new RegExp(
  `^(?:0|[1-9]\\d*)\\.(?:0|[1-9]\\d*)\\.(?:0|[1-9]\\d*)(?:-${SEMVER_PRERELEASE})?(?:\\+${SEMVER_BUILD})?$`,
)
const PESSIMISTIC_SEMVER_REGEX = new RegExp(
  `^(?:0|[1-9]\\d*)\\.(?:0|[1-9]\\d*)(?:\\.(?:0|[1-9]\\d*)(?:-${SEMVER_PRERELEASE})?(?:\\+${SEMVER_BUILD})?)?$`,
)
const ALLOWED_DASHBOARD_RENDERER_FILENAMES = new Set([
  "renderer.js",
  "renderer.mjs",
  "renderer.wasm",
])
const SHA256_HEX_REGEX = /^[0-9a-f]{64}$/
const SHA256_HEX_CASE_INSENSITIVE_REGEX = /^[0-9a-fA-F]{64}$/
const CONFIG_KEY_REGEX = /^[a-zA-Z][a-zA-Z0-9_]{0,126}$/
const SLOT_ID_REGEX = /^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,126}$/
const ALLOWED_DASHBOARD_PLACEMENTS = new Set(["dashboard", "map", "custom"])
const MAX_DASHBOARD_MANIFEST_BYTES = 262_144

const ALLOWED_DASHBOARD_MANIFEST_ROOT_KEYS = new Set([
  "schema_version",
  "id",
  "name",
  "version",
  "description",
  "vendor",
  "renderer",
  "data_frames",
  "capabilities",
  "settings_schema",
  "source",
  "api_proxy",
  "mobile_view",
])

const ALLOWED_DASHBOARD_RENDERER_KEYS = new Set([
  "kind",
  "interface_version",
  "artifact",
  "sha256",
  "entrypoint",
  "exports",
  "trust",
])

const ALLOWED_DASHBOARD_FRAME_KEYS = new Set([
  "id",
  "query",
  "encoding",
  "required",
  "limit",
  "refresh_interval_ms",
  "fields",
  "coordinates",
])

const ALLOWED_DASHBOARD_COORDINATE_KEYS = new Set(["latitude", "longitude", "geometry"])
const ALLOWED_DASHBOARD_ENCODINGS = new Set(["json_rows", "arrow_ipc"])

const ALLOWED_DASHBOARD_CAPABILITIES = new Set([
  "srql.execute",
  "saved_queries.read",
  "dashboard.preferences.read",
  "dashboard.preferences.write",
  "navigation.open",
  "popup.open",
  "details.open",
  "map.basemap.read",
  "map.deck.render",
  "camera.stream.view",
  "actions.invoke",
  "events.subscribe",
  "api.proxy",
])

const ALLOWED_CONFIG_SCHEMA_ROOT_KEYS = new Set([
  "$schema",
  "$defs",
  "type",
  "title",
  "description",
  "properties",
  "required",
  "additionalProperties",
])

const ALLOWED_CONFIG_SCHEMA_PROP_KEYS = new Set([
  "$ref",
  "type",
  "title",
  "description",
  "default",
  "enum",
  "minimum",
  "maximum",
  "minLength",
  "maxLength",
  "pattern",
  "format",
  "items",
  "minItems",
  "maxItems",
  "uniqueItems",
  "minProperties",
  "maxProperties",
  "dependentRequired",
  "properties",
  "required",
  "additionalProperties",
  "secretRef",
  "credentialKind",
])

const ALLOWED_CONFIG_SCHEMA_TYPES = new Set(["string", "integer", "number", "boolean", "array", "object"])
const ALLOWED_CONFIG_SCHEMA_FORMATS = new Set(["uri", "email", "password"])
const ALLOWED_CONFIG_SCHEMA_CREDENTIAL_KINDS = new Set([
  "api_token",
  "username_password",
  "ssh_private_key",
  "certificate",
  "snmp",
  "opaque",
])
const LOCAL_DEFS_REF_REGEX = /^#\/\$defs\/[A-Za-z0-9_.-]{1,128}$/
const DEF_NAME_REGEX = /^[A-Za-z0-9_.-]{1,128}$/

const ALLOWED_PROXY_ROOT_KEYS = new Set(["allowed_hosts", "auth", "routes"])
const ALLOWED_PROXY_AUTH_KEYS = new Set([
  "type",
  "header",
  "prefix",
  "credential_setting",
  "base_url_setting",
  "integration",
])
const ALLOWED_PROXY_ROUTE_KEYS = new Set(["method", "path", "permission", "params"])
const ALLOWED_PROXY_METHODS = new Set(["GET", "POST", "PATCH", "DELETE"])
const ALLOWED_PROXY_AUTH_TYPES = new Set(["bearer", "header", "none"])
const ALLOWED_PROXY_INTEGRATIONS = new Set(["horizon"])
const ALLOWED_PROXY_PARAM_TYPES = new Set(["id", "asn", "slug", "uuid", "int"])
const FORBIDDEN_PROXY_HEADERS = new Set([
  "host",
  "cookie",
  "content-length",
  "transfer-encoding",
  "connection",
  "upgrade",
])
const PROXY_HOST_REGEX = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$/i
const PROXY_HEADER_REGEX = /^[a-z][a-z0-9-]{0,63}$/i
const PROXY_SETTING_KEY_REGEX = /^[a-z][a-z0-9_]{0,63}$/
const PROXY_PERMISSION_REGEX = /^[a-z][a-z0-9_.-]{1,127}$/
const PROXY_LITERAL_SEGMENT_REGEX = /^[A-Za-z0-9._-]{1,128}$/
const PROXY_PARAM_SEGMENT_REGEX = /^:([a-z][a-z0-9_]{0,31})$/
const IPV4_STRICT_REGEX = /^(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)$/
const MAX_PROXY_HOSTS = 16
const MAX_PROXY_ROUTES = 128

const ALLOWED_CONFIG_TYPES = new Set([
  "string",
  "integer",
  "number",
  "boolean",
  "duration_seconds",
  "srql_filter",
])

const ALLOWED_CHECK_NODE_KINDS = new Set([
  "srql_query",
  "platform_posture",
  "vantage_point",
  "device_metadata",
  "http_request",
  "http_journey",
  "tcp_connect",
  "tls_handshake",
  "dns_lookup",
  "extract_field",
  "threshold_assert",
  "decision_table",
  "alert_output",
])

const ALLOWED_RULE_KINDS = new Set(["stateful_alert_rule", "event_rule", "zen_rule"])
const ALLOWED_INSTALL_STATES = new Set(["enabled", "paused"])

// The keys the alert engine reads from a stateful rule's `match`. It ignores any
// other key, so a rule written with one matches every record instead of none.
// Mirrors ServiceRadar.Observability.StatefulAlertEngine.RuleMatcher.
const STATEFUL_RULE_MATCH_KEYS = new Set([
  "always",
  "recovery",
  "subject_prefix",
  "service_name",
  "body_contains",
  "severity_number_min",
  "severity_number_max",
  "severity_text",
  "attribute_equals",
  "resource_attribute_equals",
  "metric_name",
  "metric_type",
  "unit",
  "device_id",
  "agent_id",
  "gateway_id",
  "partition",
  "series_key",
  "tag_equals",
  "metadata_equals",
  "condition",
  "metric_condition",
  "threshold_condition",
])

const ALLOWED_DASHBOARD_VISUAL_TYPES = new Set([
  "table",
  "stat",
  "count",
  "gauge",
  "availability",
  "line",
  "area",
  "bar",
  "category",
  "status_list",
  "pivot",
  "camera_grid",
])

const DASHBOARD_GRID_COLUMNS = 12

export interface ValidatedPackResult {
  manifest: Record<string, unknown>
  files: Map<string, Buffer>
  computedFileDigests: Record<string, string>
  resourceCounts: {
    checks: number
    rules: number
    dashboards: number
    dashboard_packages: number
  }
}

export class PackValidationError extends Error {
  readonly issues: PackValidationIssue[]

  constructor(issues: PackValidationIssue[]) {
    const summary = issues
      .map((issue) => `  - [${issue.code}] ${issue.file} (${issue.path}): ${issue.message}`)
      .join("\n")
    super(`Solution Pack validation failed (${issues.length} issue${issues.length === 1 ? "" : "s"}):\n${summary}`)
    this.name = "PackValidationError"
    this.issues = issues
  }
}

export function loadPackSource(targetPath: string): {
  kind: "directory" | "archive"
  resolvedPath: string
  files: Map<string, Buffer>
} {
  const resolvedPath = resolve(targetPath)
  const st = lstatSync(resolvedPath)
  if (st.isSymbolicLink()) {
    throw new Error(`unsafe symlink target "${targetPath}"`)
  }
  if (st.isDirectory()) {
    return {
      kind: "directory",
      resolvedPath,
      files: collectPackDirectoryFiles(resolvedPath),
    }
  }
  if (st.isFile()) {
    const raw = readFileSync(resolvedPath)
    return {
      kind: "archive",
      resolvedPath,
      files: readSrpackArchive(raw),
    }
  }
  throw new Error(`pack path "${targetPath}" is neither a directory nor a .srpack file`)
}

export function computePackFileDigests(files: Map<string, Buffer>): Record<string, string> {
  const paths = Array.from(files.keys())
    .filter((path) => path !== "manifest.json")
    .sort(compareUtf8Keys)
  const out: Record<string, string> = {}
  for (const path of paths) {
    const content = files.get(path)
    if (content) {
      out[path] = sha256Hex(content)
    }
  }
  return out
}

export function validatePackFiles(
  files: Map<string, Buffer>,
  options: {verifyHashes?: boolean} = {},
):
  | {ok: true; result: ValidatedPackResult; issues?: undefined}
  | {ok: false; issues: PackValidationIssue[]; result?: undefined} {
  const verifyHashes = options.verifyHashes !== false
  const issues: PackValidationIssue[] = []

  const manifestBuf = files.get("manifest.json")
  if (!manifestBuf) {
    issues.push({
      file: "manifest.json",
      path: "$",
      code: "missing_manifest",
      message: "pack is missing required root manifest.json",
    })
    return {ok: false, issues}
  }

  let manifestRaw: unknown
  try {
    manifestRaw = JSON.parse(manifestBuf.toString("utf8"))
  } catch (err: any) {
    issues.push({
      file: "manifest.json",
      path: "$",
      code: "invalid_json",
      message: `manifest.json is not valid JSON: ${err?.message || String(err)}`,
    })
    return {ok: false, issues}
  }

  if (!isPlainObject(manifestRaw)) {
    issues.push({
      file: "manifest.json",
      path: "$",
      code: "invalid_manifest_type",
      message: "manifest.json root must be a JSON object",
    })
    return {ok: false, issues}
  }

  issues.push(...validateSecretFree(manifestRaw, "manifest.json", {isManifest: true}))

  // 1. Validate pack_format_version
  if (manifestRaw.pack_format_version !== 1) {
    issues.push({
      file: "manifest.json",
      path: "$.pack_format_version",
      code: "unsupported_pack_format_version",
      message: `unsupported pack_format_version ${JSON.stringify(manifestRaw.pack_format_version)}; expected 1`,
    })
  }

  // 2. Identity & metadata fields
  if (typeof manifestRaw.id !== "string" || !REVERSE_DNS_ID_REGEX.test(manifestRaw.id)) {
    issues.push({
      file: "manifest.json",
      path: "$.id",
      code: "invalid_pack_id",
      message: `pack id ${JSON.stringify(manifestRaw.id)} must be reverse-DNS lowercase alphanumeric (e.g. "io.serviceradar.my-pack")`,
    })
  }

  if (typeof manifestRaw.slug !== "string" || !PACK_SLUG_REGEX.test(manifestRaw.slug)) {
    issues.push({
      file: "manifest.json",
      path: "$.slug",
      code: "invalid_pack_slug",
      message: `pack slug ${JSON.stringify(manifestRaw.slug)} must be lowercase kebab-case`,
    })
  }

  if (typeof manifestRaw.name !== "string" || manifestRaw.name.trim() === "") {
    issues.push({
      file: "manifest.json",
      path: "$.name",
      code: "missing_pack_name",
      message: "manifest.name must be a non-empty string",
    })
  }

  if (typeof manifestRaw.version !== "string" || !SEMVER_REGEX.test(manifestRaw.version)) {
    issues.push({
      file: "manifest.json",
      path: "$.version",
      code: "invalid_pack_version",
      message: `manifest.version ${JSON.stringify(manifestRaw.version)} must be a valid SemVer string`,
    })
  }

  for (const strKey of ["author", "license", "description"] as const) {
    if (manifestRaw[strKey] !== undefined) {
      if (typeof manifestRaw[strKey] !== "string" || (manifestRaw[strKey] as string).trim() === "") {
        issues.push({
          file: "manifest.json",
          path: `$.${strKey}`,
          code: "invalid_string_field",
          message: `manifest.${strKey} must be a non-empty string when provided`,
        })
      }
    }
  }

  if (manifestRaw.min_serviceradar_version !== undefined) {
    if (
      typeof manifestRaw.min_serviceradar_version !== "string" ||
      !SEMVER_REGEX.test(manifestRaw.min_serviceradar_version)
    ) {
      issues.push({
        file: "manifest.json",
        path: "$.min_serviceradar_version",
        code: "invalid_min_serviceradar_version",
        message: "manifest.min_serviceradar_version must be a valid SemVer string",
      })
    }
  }

  if (manifestRaw.categories !== undefined) {
    if (
      !Array.isArray(manifestRaw.categories) ||
      manifestRaw.categories.some((cat) => typeof cat !== "string" || cat.trim() === "")
    ) {
      issues.push({
        file: "manifest.json",
        path: "$.categories",
        code: "invalid_categories",
        message: "manifest.categories must be an array of non-empty strings",
      })
    }
  }

  if (manifestRaw.icon !== undefined) {
    if (typeof manifestRaw.icon !== "string") {
      issues.push({
        file: "manifest.json",
        path: "$.icon",
        code: "invalid_icon",
        message: "manifest.icon must be an inline <svg> or data:image/svg+xml;base64,... string",
      })
    } else {
      issues.push(...validateSvgContent(manifestRaw.icon, "manifest.json", "$.icon", {allowDataUri: true}))
    }
  }

  // 3. Config parameters
  const declaredConfigKeys = new Set<string>()
  const configParamMeta = new Map<string, {type: string; hasDefault: boolean; defaultValue: unknown}>()
  if (manifestRaw.config !== undefined) {
    if (!Array.isArray(manifestRaw.config)) {
      issues.push({
        file: "manifest.json",
        path: "$.config",
        code: "invalid_config",
        message: "manifest.config must be an array",
      })
    } else {
      manifestRaw.config.forEach((entry, idx) => {
        const entryPath = `$.config[${idx}]`
        if (!isPlainObject(entry)) {
          issues.push({
            file: "manifest.json",
            path: entryPath,
            code: "invalid_config_entry",
            message: "config entry must be an object",
          })
          return
        }
        const key = entry.key
        const isNewKey =
          typeof key === "string" &&
          CONFIG_KEY_REGEX.test(key) &&
          !declaredConfigKeys.has(key)
        if (typeof key !== "string" || !CONFIG_KEY_REGEX.test(key)) {
          issues.push({
            file: "manifest.json",
            path: `${entryPath}.key`,
            code: "invalid_config_key",
            message: `config key ${JSON.stringify(key)} is invalid`,
          })
        } else if (declaredConfigKeys.has(key)) {
          issues.push({
            file: "manifest.json",
            path: `${entryPath}.key`,
            code: "duplicate_config_key",
            message: `duplicate config key "${key}"`,
          })
        } else {
          declaredConfigKeys.add(key)
        }

        const type = entry.type
        let hasValidDefault = false
        if (typeof type !== "string" || !ALLOWED_CONFIG_TYPES.has(type)) {
          issues.push({
            file: "manifest.json",
            path: `${entryPath}.type`,
            code: "invalid_config_type",
            message: `unsupported config type ${JSON.stringify(type)}`,
          })
        } else if (entry.default !== undefined && entry.default !== null) {
          hasValidDefault = validateConfigScalarValue(entry.default, type, `${entryPath}.default`, issues)
        }
        if (isNewKey && typeof key === "string" && typeof type === "string") {
          configParamMeta.set(key, {
            type,
            hasDefault: hasValidDefault,
            defaultValue: hasValidDefault ? entry.default : undefined,
          })
        }
      })
    }
  }

  // 4. Credential slots
  if (manifestRaw.credential_slots !== undefined) {
    if (!Array.isArray(manifestRaw.credential_slots)) {
      issues.push({
        file: "manifest.json",
        path: "$.credential_slots",
        code: "invalid_credential_slots",
        message: "manifest.credential_slots must be an array",
      })
    } else {
      const seenSlots = new Set<string>()
      manifestRaw.credential_slots.forEach((slotEntry, idx) => {
        const slotPath = `$.credential_slots[${idx}]`
        if (!isPlainObject(slotEntry)) {
          issues.push({
            file: "manifest.json",
            path: slotPath,
            code: "invalid_credential_slot",
            message: "credential_slot entry must be an object",
          })
          return
        }
        if (typeof slotEntry.slot !== "string" || !SLOT_ID_REGEX.test(slotEntry.slot)) {
          issues.push({
            file: "manifest.json",
            path: `${slotPath}.slot`,
            code: "invalid_credential_slot_name",
            message: "credential_slot.slot must be a valid identifier",
          })
        } else if (seenSlots.has(slotEntry.slot)) {
          issues.push({
            file: "manifest.json",
            path: `${slotPath}.slot`,
            code: "duplicate_credential_slot",
            message: `duplicate credential_slot "${slotEntry.slot}"`,
          })
        } else {
          seenSlots.add(slotEntry.slot)
        }
        if (typeof slotEntry.provider !== "string" || slotEntry.provider.trim() === "") {
          issues.push({
            file: "manifest.json",
            path: `${slotPath}.provider`,
            code: "missing_credential_provider",
            message: "credential_slot.provider must be a non-empty string",
          })
        }
      })
    }
  }

  // 5. Plugin dependencies
  if (manifestRaw.plugin_dependencies !== undefined) {
    if (!Array.isArray(manifestRaw.plugin_dependencies)) {
      issues.push({
        file: "manifest.json",
        path: "$.plugin_dependencies",
        code: "invalid_plugin_dependencies",
        message: "manifest.plugin_dependencies must be an array",
      })
    } else {
      manifestRaw.plugin_dependencies.forEach((dep, idx) => {
        const depPath = `$.plugin_dependencies[${idx}]`
        if (!isPlainObject(dep)) {
          issues.push({
            file: "manifest.json",
            path: depPath,
            code: "invalid_plugin_dependency",
            message: "plugin_dependencies entry must be an object",
          })
          return
        }
        if (typeof dep.package_id !== "string" || dep.package_id.trim() === "") {
          issues.push({
            file: "manifest.json",
            path: `${depPath}.package_id`,
            code: "missing_plugin_package_id",
            message: "plugin_dependencies.package_id must be a non-empty string",
          })
        }
        if (typeof dep.version_constraint !== "string" || dep.version_constraint.trim() === "") {
          issues.push({
            file: "manifest.json",
            path: `${depPath}.version_constraint`,
            code: "missing_plugin_version_constraint",
            message: "plugin_dependencies.version_constraint must be a non-empty string",
          })
        }
      })
    }
  }

  // 5b. Dashboard package dependencies
  const seenDashboardRouteSlugs = new Set<string>()
  if (manifestRaw.dashboard_package_dependencies !== undefined) {
    if (!Array.isArray(manifestRaw.dashboard_package_dependencies)) {
      issues.push({
        file: "manifest.json",
        path: "$.dashboard_package_dependencies",
        code: "invalid_dashboard_package_dependencies",
        message: "manifest.dashboard_package_dependencies must be an array",
      })
    } else {
      manifestRaw.dashboard_package_dependencies.forEach((dep, idx) => {
        const depPath = `$.dashboard_package_dependencies[${idx}]`
        if (!isPlainObject(dep)) {
          issues.push({
            file: "manifest.json",
            path: depPath,
            code: "invalid_dashboard_package_dependency",
            message: "dashboard_package_dependencies entry must be an object",
          })
          return
        }
        validateDashboardPackageId(dep.dashboard_id, `${depPath}.dashboard_id`, issues)
        if (typeof dep.version_constraint !== "string" || dep.version_constraint.trim() === "") {
          issues.push({
            file: "manifest.json",
            path: `${depPath}.version_constraint`,
            code: "missing_dashboard_version_constraint",
            message: "dashboard_package_dependencies.version_constraint must be a non-empty string",
          })
        } else if (!isValidVersionRequirement(dep.version_constraint)) {
          issues.push({
            file: "manifest.json",
            path: `${depPath}.version_constraint`,
            code: "invalid_version_constraint",
            message: `invalid SemVer requirement ${JSON.stringify(dep.version_constraint)}`,
          })
        }
        validateDashboardPackagePlacement(
          dep,
          depPath,
          seenDashboardRouteSlugs,
          declaredConfigKeys,
          configParamMeta,
          issues,
        )
      })
    }
  }

  // 6. Resources inventory
  const declaredCheckFiles = new Map<string, {slug: string; index: number}>()
  const declaredRuleFiles = new Map<
    string,
    {kind: string; name: string; install_state?: string; index: number}
  >()
  const declaredDashboardFiles = new Map<string, {slug: string; index: number}>()
  const declaredDashboardPackages: Array<{
    dashboardId: string
    version: string
    manifestFile: string
    rendererFile: string
    index: number
  }> = []
  const declaredDashboardPackageFiles = new Set<string>()

  if (!isPlainObject(manifestRaw.resources)) {
    issues.push({
      file: "manifest.json",
      path: "$.resources",
      code: "missing_resources",
      message: "manifest.resources must be a JSON object",
    })
  } else {
    const res = manifestRaw.resources
    const checksList = res.checks ?? []
    const rulesList = res.rules ?? []
    const dashboardsList = res.dashboards ?? []

    if (!Array.isArray(checksList)) {
      issues.push({
        file: "manifest.json",
        path: "$.resources.checks",
        code: "invalid_resources_checks",
        message: "manifest.resources.checks must be an array",
      })
    } else {
      checksList.forEach((item, idx) => {
        const p = `$.resources.checks[${idx}]`
        if (!isPlainObject(item)) {
          issues.push({file: "manifest.json", path: p, code: "invalid_check_ref", message: "must be an object"})
          return
        }
        const file = item.file
        const slug = item.slug
        if (typeof file !== "string" || !/^checks\/[A-Za-z0-9._-]+\.json$/.test(file)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.file`,
            code: "invalid_check_file_path",
            message: `check file ${JSON.stringify(file)} must match "checks/<name>.json"`,
          })
        } else if (declaredCheckFiles.has(file)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.file`,
            code: "duplicate_resource_file",
            message: `duplicate check file "${file}" in manifest.resources.checks`,
          })
        } else if (typeof slug !== "string" || !CHECK_SLUG_REGEX.test(slug)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.slug`,
            code: "invalid_check_slug",
            message: `check slug ${JSON.stringify(slug)} is invalid`,
          })
        } else {
          declaredCheckFiles.set(file, {slug, index: idx})
        }
      })
    }

    if (!Array.isArray(rulesList)) {
      issues.push({
        file: "manifest.json",
        path: "$.resources.rules",
        code: "invalid_resources_rules",
        message: "manifest.resources.rules must be an array",
      })
    } else {
      rulesList.forEach((item, idx) => {
        const p = `$.resources.rules[${idx}]`
        if (!isPlainObject(item)) {
          issues.push({file: "manifest.json", path: p, code: "invalid_rule_ref", message: "must be an object"})
          return
        }
        const file = item.file
        const kind = item.kind
        const name = item.name
        const installState = item.install_state
        if (typeof file !== "string" || !/^rules\/[A-Za-z0-9._-]+\.json$/.test(file)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.file`,
            code: "invalid_rule_file_path",
            message: `rule file ${JSON.stringify(file)} must match "rules/<name>.json"`,
          })
          return
        }
        if (declaredRuleFiles.has(file)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.file`,
            code: "duplicate_resource_file",
            message: `duplicate rule file "${file}" in manifest.resources.rules`,
          })
          return
        }
        if (typeof kind !== "string" || !ALLOWED_RULE_KINDS.has(kind)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.kind`,
            code: "invalid_rule_kind",
            message: `rule kind ${JSON.stringify(kind)} must be stateful_alert_rule, event_rule, or zen_rule`,
          })
        }
        if (typeof name !== "string" || name.trim() === "") {
          issues.push({
            file: "manifest.json",
            path: `${p}.name`,
            code: "missing_rule_name",
            message: "rule entry requires a non-empty name",
          })
        }
        if (
          installState !== undefined &&
          (typeof installState !== "string" || !ALLOWED_INSTALL_STATES.has(installState))
        ) {
          issues.push({
            file: "manifest.json",
            path: `${p}.install_state`,
            code: "invalid_install_state",
            message: `install_state ${JSON.stringify(installState)} must be "enabled" or "paused"`,
          })
        }
        if (typeof kind === "string" && typeof name === "string") {
          declaredRuleFiles.set(file, {
            kind,
            name,
            install_state: typeof installState === "string" ? installState : undefined,
            index: idx,
          })
        }
      })
    }

    if (!Array.isArray(dashboardsList)) {
      issues.push({
        file: "manifest.json",
        path: "$.resources.dashboards",
        code: "invalid_resources_dashboards",
        message: "manifest.resources.dashboards must be an array",
      })
    } else {
      dashboardsList.forEach((item, idx) => {
        const p = `$.resources.dashboards[${idx}]`
        if (!isPlainObject(item)) {
          issues.push({file: "manifest.json", path: p, code: "invalid_dashboard_ref", message: "must be an object"})
          return
        }
        const file = item.file
        const slug = item.slug
        if (typeof file !== "string" || !/^dashboards\/[A-Za-z0-9._-]+\.json$/.test(file)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.file`,
            code: "invalid_dashboard_file_path",
            message: `dashboard file ${JSON.stringify(file)} must match "dashboards/<name>.json"`,
          })
        } else if (declaredDashboardFiles.has(file)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.file`,
            code: "duplicate_resource_file",
            message: `duplicate dashboard file "${file}" in manifest.resources.dashboards`,
          })
        } else if (typeof slug !== "string" || !DASHBOARD_SLUG_REGEX.test(slug)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.slug`,
            code: "invalid_dashboard_slug",
            message: `dashboard slug ${JSON.stringify(slug)} must be lowercase kebab-case`,
          })
        } else {
          declaredDashboardFiles.set(file, {slug, index: idx})
        }
      })
    }

    const hasDashboardPackages = Object.prototype.hasOwnProperty.call(res, "dashboard_packages")
    const dashboardPackagesList = hasDashboardPackages ? res.dashboard_packages : []
    if (!Array.isArray(dashboardPackagesList)) {
      issues.push({
        file: "manifest.json",
        path: "$.resources.dashboard_packages",
        code: "invalid_resources_dashboard_packages",
        message: "manifest.resources.dashboard_packages must be an array",
      })
    } else {
      const seenPackageVersions = new Set<string>()
      dashboardPackagesList.forEach((item, idx) => {
        const p = `$.resources.dashboard_packages[${idx}]`
        if (!isPlainObject(item)) {
          issues.push({
            file: "manifest.json",
            path: p,
            code: "invalid_dashboard_package_ref",
            message: "dashboard_packages entry must be an object",
          })
          return
        }

        const dashboardIdOk = validateDashboardPackageId(
          item.dashboard_id,
          `${p}.dashboard_id`,
          issues,
        )
        const versionOk =
          typeof item.version === "string" && SEMVER_REGEX.test(item.version)
        if (!versionOk) {
          issues.push({
            file: "manifest.json",
            path: `${p}.version`,
            code: "invalid_dashboard_package_version",
            message: `dashboard_packages.version ${JSON.stringify(item.version)} must be a valid SemVer string`,
          })
        }

        if (dashboardIdOk && versionOk) {
          const idVerKey = `${String(item.dashboard_id)}@${String(item.version)}`
          if (seenPackageVersions.has(idVerKey)) {
            issues.push({
              file: "manifest.json",
              path: p,
              code: "duplicate_dashboard_package",
              message: `duplicate bundled dashboard package "${idVerKey}" in manifest.resources.dashboard_packages`,
            })
          } else {
            seenPackageVersions.add(idVerKey)
          }
        }

        const manifestSlug = extractDashboardManifestSlug(item.manifest_file)
        const manifestFileOk = manifestSlug !== null
        if (!manifestFileOk) {
          issues.push({
            file: "manifest.json",
            path: `${p}.manifest_file`,
            code: "invalid_dashboard_package_manifest_path",
            message: `dashboard_packages.manifest_file ${JSON.stringify(item.manifest_file)} must match "dashboard_packages/<slug>/manifest.json"`,
          })
        } else if (declaredDashboardPackageFiles.has(item.manifest_file as string)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.manifest_file`,
            code: "duplicate_resource_file",
            message: `duplicate dashboard package file "${item.manifest_file}" in manifest.resources.dashboard_packages`,
          })
        } else {
          declaredDashboardPackageFiles.add(item.manifest_file as string)
        }

        const rendererSlug = extractDashboardRendererSlug(item.renderer_file)
        const rendererFileOk =
          rendererSlug !== null && (manifestSlug === null || rendererSlug === manifestSlug)
        if (rendererSlug === null) {
          issues.push({
            file: "manifest.json",
            path: `${p}.renderer_file`,
            code: "invalid_dashboard_package_renderer_path",
            message: `dashboard_packages.renderer_file ${JSON.stringify(item.renderer_file)} must match "dashboard_packages/<slug>/renderer.{js,mjs,wasm}"`,
          })
        } else if (manifestSlug !== null && rendererSlug !== manifestSlug) {
          issues.push({
            file: "manifest.json",
            path: `${p}.renderer_file`,
            code: "invalid_dashboard_package_renderer_path",
            message: `dashboard_packages.renderer_file ${JSON.stringify(item.renderer_file)} must be in the same dashboard_packages/${manifestSlug}/ directory as manifest_file`,
          })
        } else if (declaredDashboardPackageFiles.has(item.renderer_file as string)) {
          issues.push({
            file: "manifest.json",
            path: `${p}.renderer_file`,
            code: "duplicate_resource_file",
            message: `duplicate dashboard package file "${item.renderer_file}" in manifest.resources.dashboard_packages`,
          })
        } else {
          declaredDashboardPackageFiles.add(item.renderer_file as string)
        }

        validateDashboardPackagePlacement(
          item,
          p,
          seenDashboardRouteSlugs,
          declaredConfigKeys,
          configParamMeta,
          issues,
        )

        if (dashboardIdOk && versionOk && manifestFileOk && rendererFileOk) {
          declaredDashboardPackages.push({
            dashboardId: String(item.dashboard_id),
            version: String(item.version),
            manifestFile: String(item.manifest_file),
            rendererFile: String(item.renderer_file),
            index: idx,
          })
        }
      })
    }
  }

  // 7. File layout, unlisted-file guard, and SHA-256 `manifest.files` verification
  const computedFileDigests = computePackFileDigests(files)

  for (const relPath of Object.keys(computedFileDigests)) {
    if (relPath === "README.md") {
      continue
    }
    if (relPath.startsWith("checks/")) {
      if (!declaredCheckFiles.has(relPath)) {
        issues.push({
          file: relPath,
          path: "$",
          code: "unlisted_resource_file",
          message: `check file "${relPath}" is not declared in manifest.resources.checks`,
        })
      }
      continue
    }
    if (relPath.startsWith("rules/")) {
      if (!declaredRuleFiles.has(relPath)) {
        issues.push({
          file: relPath,
          path: "$",
          code: "unlisted_resource_file",
          message: `rule file "${relPath}" is not declared in manifest.resources.rules`,
        })
      }
      continue
    }
    if (relPath.startsWith("dashboards/")) {
      if (!declaredDashboardFiles.has(relPath)) {
        issues.push({
          file: relPath,
          path: "$",
          code: "unlisted_resource_file",
          message: `dashboard file "${relPath}" is not declared in manifest.resources.dashboards`,
        })
      }
      continue
    }
    if (relPath.startsWith("dashboard_packages/")) {
      if (!declaredDashboardPackageFiles.has(relPath)) {
        issues.push({
          file: relPath,
          path: "$",
          code: "unlisted_file",
          message: `dashboard package file "${relPath}" is not declared in manifest.resources.dashboard_packages`,
        })
      }
      continue
    }
    if (relPath.startsWith("assets/")) {
      continue
    }
    issues.push({
      file: relPath,
      path: "$",
      code: "unlisted_file",
      message: `unexpected file "${relPath}" outside allowed pack directories (README.md, checks/, rules/, dashboards/, dashboard_packages/, assets/)`,
    })
  }

  if (verifyHashes) {
    if (!isPlainObject(manifestRaw.files)) {
      issues.push({
        file: "manifest.json",
        path: "$.files",
        code: "missing_files_table",
        message: "manifest.files must be an object mapping relative paths to lowercase SHA-256 digests",
      })
    } else {
      const manifestFiles = manifestRaw.files
      if ("manifest.json" in manifestFiles) {
        issues.push({
          file: "manifest.json",
          path: "$.files[\"manifest.json\"]",
          code: "invalid_files_entry",
          message: "manifest.files must not list manifest.json itself",
        })
      }

      for (const [listedPath, expectedRaw] of Object.entries(manifestFiles)) {
        if (listedPath === "manifest.json") continue
        if (typeof expectedRaw !== "string" || !SHA256_HEX_REGEX.test(normalizeSha256Hex(expectedRaw))) {
          issues.push({
            file: "manifest.json",
            path: `$.files[${JSON.stringify(listedPath)}]`,
            code: "invalid_sha256_digest",
            message: `manifest.files entry "${listedPath}" must be a 64-character lowercase SHA-256 hex digest`,
          })
          continue
        }
        const actual = computedFileDigests[listedPath]
        if (!actual) {
          issues.push({
            file: "manifest.json",
            path: `$.files[${JSON.stringify(listedPath)}]`,
            code: "missing_pack_file",
            message: `file "${listedPath}" listed in manifest.files is missing from pack`,
          })
          continue
        }
        const expected = normalizeSha256Hex(expectedRaw)
        if (actual !== expected) {
          issues.push({
            file: listedPath,
            path: `$.files[${JSON.stringify(listedPath)}]`,
            code: "file_digest_mismatch",
            message: `SHA-256 digest mismatch for "${listedPath}": manifest.files has ${expected}, actual is ${actual}`,
          })
        }
      }

      for (const actualPath of Object.keys(computedFileDigests)) {
        if (!(actualPath in manifestFiles)) {
          issues.push({
            file: actualPath,
            path: "$.files",
            code: "unlisted_file",
            message: `pack file "${actualPath}" is omitted from manifest.files`,
          })
        }
      }
    }
  }

  // 8. Validate README.md and assets/*
  const readmeBuf = files.get("README.md")
  if (readmeBuf) {
    const readmeText = readmeBuf.toString("utf8")
    issues.push(...scanRawTextSecrets(readmeText, "README.md"))
    if (/<script\b/i.test(readmeText)) {
      issues.push({
        file: "README.md",
        path: "$",
        code: "forbidden_markdown_script",
        message: "README.md must not embed <script> tags",
      })
    }
  }

  for (const [filePath, buf] of files.entries()) {
    if (filePath.startsWith("assets/") && filePath.toLowerCase().endsWith(".svg")) {
      const svgText = buf.toString("utf8")
      issues.push(...scanRawTextSecrets(svgText, filePath))
      issues.push(...validateSvgContent(svgText, filePath, "$", {allowDataUri: false}))
    }
  }

  // 9. Validate declared check documents
  for (const [checkFile, meta] of declaredCheckFiles.entries()) {
    const buf = files.get(checkFile)
    if (!buf) {
      issues.push({
        file: "manifest.json",
        path: `$.resources.checks[${meta.index}].file`,
        code: "missing_resource_file",
        message: `declared check file "${checkFile}" does not exist`,
      })
      continue
    }
    validateCheckFile(buf, checkFile, meta.slug, declaredConfigKeys, issues)
  }

  // 10. Validate declared rule documents
  for (const [ruleFile, meta] of declaredRuleFiles.entries()) {
    const buf = files.get(ruleFile)
    if (!buf) {
      issues.push({
        file: "manifest.json",
        path: `$.resources.rules[${meta.index}].file`,
        code: "missing_resource_file",
        message: `declared rule file "${ruleFile}" does not exist`,
      })
      continue
    }
    validateRuleFile(buf, ruleFile, meta.kind, meta.name, declaredConfigKeys, issues)
  }

  // 11. Validate declared dashboard documents
  for (const [dashFile, meta] of declaredDashboardFiles.entries()) {
    const buf = files.get(dashFile)
    if (!buf) {
      issues.push({
        file: "manifest.json",
        path: `$.resources.dashboards[${meta.index}].file`,
        code: "missing_resource_file",
        message: `declared dashboard file "${dashFile}" does not exist`,
      })
      continue
    }
    validateDashboardFile(buf, dashFile, meta.slug, declaredConfigKeys, issues)
  }

  // 12. Validate declared bundled SDK dashboard packages
  for (const pkg of declaredDashboardPackages) {
    validateBundledDashboardPackage(pkg, files, issues)
  }

  if (issues.length > 0) {
    return {ok: false, issues}
  }

  return {
    ok: true,
    result: {
      manifest: manifestRaw,
      files,
      computedFileDigests,
      resourceCounts: {
        checks: declaredCheckFiles.size,
        rules: declaredRuleFiles.size,
        dashboards: declaredDashboardFiles.size,
        dashboard_packages: declaredDashboardPackages.length,
      },
    },
  }
}

function isValidVersionRequirement(raw: string): boolean {
  const trimmed = raw.trim()
  if (!trimmed) return false
  const atoms = trimmed.split(/\s+(?:and|or)\s+/)
  if (atoms.length === 0) return false
  for (const atom of atoms) {
    const part = atom.trim()
    if (!part) return false
    const match = /^(==|!=|<=|>=|<|>|~>)?\s*(.+)$/.exec(part)
    if (!match) return false
    const op = match[1] || ""
    const ver = match[2].trim()
    if (op === "~>") {
      if (!PESSIMISTIC_SEMVER_REGEX.test(ver)) return false
    } else if (!SEMVER_REGEX.test(ver)) {
      return false
    }
  }
  return true
}

function extractDashboardManifestSlug(value: unknown): string | null {
  if (typeof value !== "string" || value.trim() === "") return null
  if (value.includes("\\") || value.includes("\0") || value.startsWith("/") || value.endsWith("/")) {
    return null
  }
  const segments = value.split("/")
  if (segments.length !== 3) return null
  const [root, slug, filename] = segments
  if (root !== "dashboard_packages") return null
  if (!DASHBOARD_PKG_DIR_SLUG_REGEX.test(slug)) return null
  if (filename !== "manifest.json") return null
  return slug
}

function extractDashboardRendererSlug(value: unknown): string | null {
  if (typeof value !== "string" || value.trim() === "") return null
  if (value.includes("\\") || value.includes("\0") || value.startsWith("/") || value.endsWith("/")) {
    return null
  }
  const segments = value.split("/")
  if (segments.length !== 3) return null
  const [root, slug, filename] = segments
  if (root !== "dashboard_packages") return null
  if (!DASHBOARD_PKG_DIR_SLUG_REGEX.test(slug)) return null
  if (!ALLOWED_DASHBOARD_RENDERER_FILENAMES.has(filename)) return null
  return slug
}

function validateDashboardPackageId(
  value: unknown,
  path: string,
  issues: PackValidationIssue[],
): boolean {
  if (typeof value !== "string" || !DASHBOARD_PACKAGE_ID_REGEX.test(value)) {
    issues.push({
      file: "manifest.json",
      path,
      code: "invalid_dashboard_id",
      message: `dashboard_id ${JSON.stringify(value)} must be a reverse-DNS string (e.g. "io.serviceradar.example-dashboard")`,
    })
    return false
  }
  return true
}

function validateDashboardPackagePlacement(
  entry: Record<string, unknown>,
  path: string,
  seenRouteSlugs: Set<string>,
  declaredConfigKeys: Set<string>,
  configParamMeta: Map<string, {type: string; hasDefault: boolean; defaultValue: unknown}>,
  issues: PackValidationIssue[],
): void {
  if (entry.required !== undefined && typeof entry.required !== "boolean") {
    issues.push({
      file: "manifest.json",
      path: `${path}.required`,
      code: "invalid_dashboard_package_required",
      message: "required must be a boolean when provided",
    })
  }

  if (entry.route_slug !== undefined) {
    if (typeof entry.route_slug !== "string" || !DASHBOARD_ROUTE_SLUG_REGEX.test(entry.route_slug)) {
      issues.push({
        file: "manifest.json",
        path: `${path}.route_slug`,
        code: "invalid_route_slug",
        message: `route_slug ${JSON.stringify(entry.route_slug)} must match ^[a-z0-9][a-z0-9-]{1,62}$`,
      })
    } else if (seenRouteSlugs.has(entry.route_slug)) {
      issues.push({
        file: "manifest.json",
        path: `${path}.route_slug`,
        code: "duplicate_dashboard_route_slug",
        message: `duplicate route_slug "${entry.route_slug}" across dashboard_package_dependencies and resources.dashboard_packages`,
      })
    } else {
      seenRouteSlugs.add(entry.route_slug)
    }
  }

  if (entry.placement !== undefined) {
    if (typeof entry.placement !== "string" || !ALLOWED_DASHBOARD_PLACEMENTS.has(entry.placement)) {
      issues.push({
        file: "manifest.json",
        path: `${path}.placement`,
        code: "invalid_placement",
        message: `placement ${JSON.stringify(entry.placement)} must be one of: dashboard, map, custom`,
      })
    }
  }

  if (entry.name !== undefined) {
    if (typeof entry.name === "string") {
      if (entry.name.trim() === "") {
        issues.push({
          file: "manifest.json",
          path: `${path}.name`,
          code: "invalid_string_field",
          message: "name must be a non-empty string or $pack_param reference when provided",
        })
      }
    } else if (isPlainObject(entry.name) && "$pack_param" in entry.name) {
      const refIssuesStart = issues.length
      validatePackParamRefs(entry.name, "manifest.json", `${path}.name`, declaredConfigKeys, issues)
      if (issues.length === refIssuesStart) {
        const paramKey = String(entry.name.$pack_param)
        const meta = configParamMeta.get(paramKey)
        if (!meta || !meta.hasDefault) {
          issues.push({
            file: "manifest.json",
            path: `${path}.name`,
            code: "missing_pack_param_default",
            message: `name $pack_param "${paramKey}" must declare a usable default value`,
          })
        } else if (
          meta.type !== "string" ||
          typeof meta.defaultValue !== "string" ||
          meta.defaultValue.trim() === ""
        ) {
          issues.push({
            file: "manifest.json",
            path: `${path}.name`,
            code: "invalid_pack_param_type",
            message: `name $pack_param "${paramKey}" must be a string parameter with a non-empty default (got type "${meta.type}")`,
          })
        }
      }
    } else {
      issues.push({
        file: "manifest.json",
        path: `${path}.name`,
        code: "invalid_string_field",
        message: "name must be a non-empty string or $pack_param reference when provided",
      })
    }
  }

  if (entry.settings !== undefined) {
    if (!isPlainObject(entry.settings)) {
      issues.push({
        file: "manifest.json",
        path: `${path}.settings`,
        code: "invalid_dashboard_package_settings",
        message: "settings must be a JSON object when provided",
      })
    } else if ("$pack_param" in entry.settings) {
      issues.push({
        file: "manifest.json",
        path: `${path}.settings`,
        code: "invalid_dashboard_package_settings",
        message: "settings must be an object; whole-settings $pack_param references are not supported because config parameters are scalars",
      })
    } else {
      validatePackParamRefs(entry.settings, "manifest.json", `${path}.settings`, declaredConfigKeys, issues, configParamMeta)
    }
  }
}

function validateBundledDashboardPackage(
  pkg: {
    dashboardId: string
    version: string
    manifestFile: string
    rendererFile: string
    index: number
  },
  files: Map<string, Buffer>,
  issues: PackValidationIssue[],
): void {
  const manifestBuf = files.get(pkg.manifestFile)
  if (!manifestBuf) {
    issues.push({
      file: "manifest.json",
      path: `$.resources.dashboard_packages[${pkg.index}].manifest_file`,
      code: "missing_resource_file",
      message: `declared dashboard package manifest "${pkg.manifestFile}" does not exist`,
    })
  }

  const rendererBuf = files.get(pkg.rendererFile)
  if (!rendererBuf) {
    issues.push({
      file: "manifest.json",
      path: `$.resources.dashboard_packages[${pkg.index}].renderer_file`,
      code: "missing_resource_file",
      message: `declared dashboard package renderer "${pkg.rendererFile}" does not exist`,
    })
  }

  if (!manifestBuf) return

  if (manifestBuf.byteLength > MAX_DASHBOARD_MANIFEST_BYTES) {
    issues.push({
      file: pkg.manifestFile,
      path: "$",
      code: "dashboard_manifest_too_large",
      message: `bundled dashboard package manifest exceeds maximum size of ${MAX_DASHBOARD_MANIFEST_BYTES} bytes`,
    })
    return
  }

  let doc: unknown
  try {
    doc = JSON.parse(manifestBuf.toString("utf8"))
  } catch (err: any) {
    issues.push({
      file: pkg.manifestFile,
      path: "$",
      code: "invalid_json",
      message: `invalid JSON: ${err?.message || String(err)}`,
    })
    return
  }

  if (!isPlainObject(doc)) {
    issues.push({
      file: pkg.manifestFile,
      path: "$",
      code: "invalid_dashboard_package_manifest",
      message: "bundled dashboard package manifest must be a JSON object",
    })
    return
  }

  issues.push(...validateSecretFree(doc, pkg.manifestFile))

  const manifestIssuesStart = issues.length

  for (const key of Object.keys(doc)) {
    if (!ALLOWED_DASHBOARD_MANIFEST_ROOT_KEYS.has(key)) {
      issues.push({
        file: pkg.manifestFile,
        path: `$.${key}`,
        code: "unsupported_dashboard_manifest_key",
        message: `manifest contains unsupported key ${JSON.stringify(key)}`,
      })
    }
  }

  if (doc.schema_version !== undefined && doc.schema_version !== null) {
    if (!isPositiveIntValue(doc.schema_version)) {
      issues.push({
        file: pkg.manifestFile,
        path: "$.schema_version",
        code: "invalid_dashboard_schema_version",
        message: "schema_version must be a positive integer",
      })
    }
  }

  if (typeof doc.id !== "string" || !DASHBOARD_MANIFEST_ID_REGEX.test(doc.id.trim())) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.id",
      code: "invalid_dashboard_id",
      message: `bundled manifest id ${JSON.stringify(doc.id)} must match ^[a-z0-9][a-z0-9._-]{1,127}$`,
    })
  } else if (doc.id.trim() !== pkg.dashboardId) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.id",
      code: "dashboard_package_id_mismatch",
      message: `bundled manifest id ${JSON.stringify(doc.id)} does not match resources.dashboard_packages dashboard_id "${pkg.dashboardId}"`,
    })
  }

  if (typeof doc.name !== "string" || doc.name.trim() === "") {
    issues.push({
      file: pkg.manifestFile,
      path: "$.name",
      code: "missing_dashboard_package_name",
      message: "bundled dashboard package manifest requires a non-empty name",
    })
  }

  if (typeof doc.version !== "string" || !SEMVER_REGEX.test(doc.version.trim())) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.version",
      code: "invalid_dashboard_package_version",
      message: `bundled manifest version ${JSON.stringify(doc.version)} must be a valid SemVer string`,
    })
  } else if (doc.version.trim() !== pkg.version) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.version",
      code: "dashboard_package_version_mismatch",
      message: `bundled manifest version "${doc.version}" does not match resources.dashboard_packages version "${pkg.version}"`,
    })
  }

  if (doc.description !== undefined && doc.description !== null && typeof doc.description !== "string") {
    issues.push({
      file: pkg.manifestFile,
      path: "$.description",
      code: "invalid_dashboard_description",
      message: "description must be a string",
    })
  }

  if (doc.vendor !== undefined && doc.vendor !== null && typeof doc.vendor !== "string") {
    issues.push({
      file: pkg.manifestFile,
      path: "$.vendor",
      code: "invalid_dashboard_vendor",
      message: "vendor must be a string",
    })
  }

  if (doc.source !== undefined && doc.source !== null && !isPlainObject(doc.source)) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.source",
      code: "invalid_dashboard_source",
      message: "source must be a JSON object",
    })
  }

  validateBundledDashboardRenderer(doc.renderer, pkg, rendererBuf, issues)
  validateBundledDashboardDataFrames(doc.data_frames, pkg.manifestFile, issues)
  validateBundledDashboardCapabilities(doc.capabilities, pkg.manifestFile, issues)
  validateBundledSettingsSchema(doc.settings_schema, pkg.manifestFile, issues)
  validateBundledApiProxy(doc.api_proxy, pkg.manifestFile, issues)

  if ("mobile_view" in doc && issues.length === manifestIssuesStart) {
    const mobileFailures = checkMobileViewSync(doc.mobile_view, doc)
    for (const msg of mobileFailures) {
      issues.push({
        file: pkg.manifestFile,
        path: "$.mobile_view",
        code: "invalid_dashboard_mobile_view",
        message: msg,
      })
    }
  }
}

function isPositiveIntValue(val: unknown): boolean {
  if (typeof val === "number") return Number.isInteger(val) && val > 0
  if (typeof val === "string") {
    const trimmed = val.trim()
    return /^[1-9]\d*$/.test(trimmed)
  }
  return false
}

function validateBundledDashboardRenderer(
  rawRenderer: unknown,
  pkg: {manifestFile: string; rendererFile: string},
  rendererBuf: Buffer | undefined,
  issues: PackValidationIssue[],
): void {
  if (rawRenderer === undefined || rawRenderer === null) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.renderer",
      code: "missing_dashboard_package_renderer",
      message: "bundled dashboard package manifest requires a renderer object",
    })
    return
  }

  if (!isPlainObject(rawRenderer)) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.renderer",
      code: "invalid_dashboard_package_renderer",
      message: "renderer must be an object",
    })
    return
  }

  for (const key of Object.keys(rawRenderer)) {
    if (!ALLOWED_DASHBOARD_RENDERER_KEYS.has(key)) {
      issues.push({
        file: pkg.manifestFile,
        path: `$.renderer.${key}`,
        code: "unsupported_dashboard_renderer_key",
        message: `renderer contains unsupported key ${JSON.stringify(key)}`,
      })
    }
  }

  const kind = rawRenderer.kind
  if (kind === "browser_module") {
    if (rawRenderer.interface_version !== "dashboard-browser-module-v1") {
      issues.push({
        file: pkg.manifestFile,
        path: "$.renderer.interface_version",
        code: "invalid_dashboard_renderer_interface",
        message: `browser_module renderer requires interface_version "dashboard-browser-module-v1", got ${JSON.stringify(rawRenderer.interface_version)}`,
      })
    }
    if (rawRenderer.trust !== "trusted") {
      issues.push({
        file: pkg.manifestFile,
        path: "$.renderer.trust",
        code: "invalid_dashboard_renderer_trust",
        message: `browser_module renderer requires trust "trusted", got ${JSON.stringify(rawRenderer.trust)}`,
      })
    }
  } else if (kind === "browser_wasm") {
    if (rawRenderer.interface_version !== "dashboard-wasm-v1") {
      issues.push({
        file: pkg.manifestFile,
        path: "$.renderer.interface_version",
        code: "invalid_dashboard_renderer_interface",
        message: `browser_wasm renderer requires interface_version "dashboard-wasm-v1", got ${JSON.stringify(rawRenderer.interface_version)}`,
      })
    }
    if (rawRenderer.trust !== undefined && rawRenderer.trust !== null) {
      issues.push({
        file: pkg.manifestFile,
        path: "$.renderer.trust",
        code: "invalid_dashboard_renderer_trust",
        message: "renderer.trust is only supported for browser_module and built_in renderers",
      })
    }
  } else {
    issues.push({
      file: pkg.manifestFile,
      path: "$.renderer.kind",
      code: "invalid_dashboard_renderer_kind",
      message: `unsupported renderer.kind ${JSON.stringify(kind)}; expected "browser_module" or "browser_wasm"`,
    })
  }

  const expectedArtifactBasename = pkg.rendererFile.split("/").pop() ?? ""
  if (typeof rawRenderer.artifact !== "string" || rawRenderer.artifact.trim() === "") {
    issues.push({
      file: pkg.manifestFile,
      path: "$.renderer.artifact",
      code: "missing_dashboard_renderer_artifact",
      message: "renderer.artifact must be a non-empty string",
    })
  } else if (rawRenderer.artifact.trim() !== expectedArtifactBasename) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.renderer.artifact",
      code: "dashboard_renderer_artifact_mismatch",
      message: `renderer.artifact ${JSON.stringify(rawRenderer.artifact)} must equal bundled renderer basename ${JSON.stringify(expectedArtifactBasename)}`,
    })
  }

  if (
    rawRenderer.entrypoint !== undefined &&
    rawRenderer.entrypoint !== null &&
    typeof rawRenderer.entrypoint !== "string"
  ) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.renderer.entrypoint",
      code: "invalid_dashboard_renderer_entrypoint",
      message: "renderer.entrypoint must be a string",
    })
  }

  if (rawRenderer.exports !== undefined && rawRenderer.exports !== null) {
    if (
      !Array.isArray(rawRenderer.exports) ||
      rawRenderer.exports.some((e) => typeof e !== "string" || e.trim() === "")
    ) {
      issues.push({
        file: pkg.manifestFile,
        path: "$.renderer.exports",
        code: "invalid_dashboard_renderer_exports",
        message: "renderer.exports must be a list of non-empty strings",
      })
    }
  }

  if (
    typeof rawRenderer.sha256 !== "string" ||
    !SHA256_HEX_CASE_INSENSITIVE_REGEX.test(rawRenderer.sha256.trim())
  ) {
    issues.push({
      file: pkg.manifestFile,
      path: "$.renderer.sha256",
      code: "invalid_sha256_digest",
      message: "renderer.sha256 must be a 64-character hex digest",
    })
    return
  }

  if (rendererBuf) {
    const actualSha = sha256Hex(rendererBuf)
    const expectedSha = rawRenderer.sha256.trim().toLowerCase()
    if (actualSha !== expectedSha) {
      issues.push({
        file: pkg.rendererFile,
        path: "$.renderer.sha256",
        code: "renderer_digest_mismatch",
        message: `SHA-256 digest mismatch for "${pkg.rendererFile}": renderer.sha256 has ${expectedSha}, actual is ${actualSha}`,
      })
    }
  }
}

function validateBundledDashboardDataFrames(
  rawFrames: unknown,
  file: string,
  issues: PackValidationIssue[],
): void {
  if (rawFrames === undefined || rawFrames === null) {
    issues.push({
      file,
      path: "$.data_frames",
      code: "missing_dashboard_data_frames",
      message: "missing required field: data_frames",
    })
    return
  }

  if (!Array.isArray(rawFrames)) {
    issues.push({
      file,
      path: "$.data_frames",
      code: "invalid_dashboard_data_frames",
      message: "data_frames must be a list",
    })
    return
  }

  const seenIds = new Set<string>()
  rawFrames.forEach((frame, idx) => {
    const path = `$.data_frames[${idx}]`
    if (!isPlainObject(frame)) {
      issues.push({
        file,
        path,
        code: "invalid_dashboard_data_frame",
        message: `data_frames[${idx}] must be an object`,
      })
      return
    }

    for (const key of Object.keys(frame)) {
      if (!ALLOWED_DASHBOARD_FRAME_KEYS.has(key)) {
        issues.push({
          file,
          path: `${path}.${key}`,
          code: "unsupported_dashboard_frame_key",
          message: `data_frames[${idx}] contains unsupported key ${JSON.stringify(key)}`,
        })
      }
    }

    if (typeof frame.id !== "string" || frame.id.trim() === "") {
      issues.push({
        file,
        path: `${path}.id`,
        code: "missing_dashboard_frame_id",
        message: `data_frames[${idx}].id must be a non-empty string`,
      })
    } else {
      const id = frame.id.trim()
      if (seenIds.has(id)) {
        issues.push({
          file,
          path: `${path}.id`,
          code: "duplicate_dashboard_frame_id",
          message: `data_frames contain duplicate id ${JSON.stringify(id)}`,
        })
      } else {
        seenIds.add(id)
      }
    }

    if (typeof frame.query !== "string" || frame.query.trim() === "") {
      issues.push({
        file,
        path: `${path}.query`,
        code: "missing_dashboard_frame_query",
        message: `data_frames[${idx}].query must be a non-empty string`,
      })
    }

    if (typeof frame.encoding !== "string" || !ALLOWED_DASHBOARD_ENCODINGS.has(frame.encoding)) {
      issues.push({
        file,
        path: `${path}.encoding`,
        code: "invalid_dashboard_frame_encoding",
        message: `data_frames[${idx}].encoding must be one of: json_rows, arrow_ipc`,
      })
    }

    if ("required" in frame && typeof frame.required !== "boolean") {
      issues.push({
        file,
        path: `${path}.required`,
        code: "invalid_dashboard_frame_required",
        message: `data_frames[${idx}].required must be a boolean`,
      })
    }

    if (frame.limit !== undefined && frame.limit !== null && !isPositiveIntValue(frame.limit)) {
      issues.push({
        file,
        path: `${path}.limit`,
        code: "invalid_dashboard_frame_limit",
        message: `data_frames[${idx}].limit must be a positive integer`,
      })
    }

    if (
      frame.refresh_interval_ms !== undefined &&
      frame.refresh_interval_ms !== null &&
      !isPositiveIntValue(frame.refresh_interval_ms)
    ) {
      issues.push({
        file,
        path: `${path}.refresh_interval_ms`,
        code: "invalid_dashboard_frame_refresh",
        message: `data_frames[${idx}].refresh_interval_ms must be a positive integer`,
      })
    }

    if (frame.fields !== undefined && frame.fields !== null) {
      if (
        !Array.isArray(frame.fields) ||
        frame.fields.some((f) => typeof f !== "string" || f.trim() === "")
      ) {
        issues.push({
          file,
          path: `${path}.fields`,
          code: "invalid_dashboard_frame_fields",
          message: `data_frames[${idx}].fields must be a list of non-empty strings`,
        })
      }
    }

    if (frame.coordinates !== undefined && frame.coordinates !== null) {
      if (!isPlainObject(frame.coordinates)) {
        issues.push({
          file,
          path: `${path}.coordinates`,
          code: "invalid_dashboard_frame_coordinates",
          message: `data_frames[${idx}].coordinates must be an object`,
        })
      } else {
        for (const key of Object.keys(frame.coordinates)) {
          if (!ALLOWED_DASHBOARD_COORDINATE_KEYS.has(key)) {
            issues.push({
              file,
              path: `${path}.coordinates.${key}`,
              code: "unsupported_dashboard_coordinate_key",
              message: `data_frames[${idx}].coordinates contains unsupported key ${JSON.stringify(key)}`,
            })
          }
        }
        const validCoords = ["latitude", "longitude", "geometry"].filter((k) => {
          const v = frame.coordinates[k]
          return typeof v === "string" && v.trim() !== ""
        })
        if (validCoords.length === 0) {
          issues.push({
            file,
            path: `${path}.coordinates`,
            code: "invalid_dashboard_frame_coordinates",
            message: `data_frames[${idx}].coordinates must include latitude/longitude or geometry field names`,
          })
        }
      }
    }
  })
}

function validateBundledDashboardCapabilities(
  rawCaps: unknown,
  file: string,
  issues: PackValidationIssue[],
): void {
  if (rawCaps === undefined || rawCaps === null) {
    issues.push({
      file,
      path: "$.capabilities",
      code: "missing_dashboard_capabilities",
      message: "missing required field: capabilities",
    })
    return
  }

  if (!Array.isArray(rawCaps) || rawCaps.length === 0) {
    issues.push({
      file,
      path: "$.capabilities",
      code: "invalid_dashboard_capabilities",
      message: "capabilities must be a non-empty list of strings",
    })
    return
  }

  const seen = new Set<string>()
  const unsupported: string[] = []
  let invalidItem = false

  for (const cap of rawCaps) {
    if (typeof cap !== "string" || cap.trim() === "") {
      invalidItem = true
      continue
    }
    const trimmed = cap.trim()
    if (seen.has(trimmed)) {
      invalidItem = true
      continue
    }
    seen.add(trimmed)
    if (!ALLOWED_DASHBOARD_CAPABILITIES.has(trimmed)) {
      unsupported.push(trimmed)
    }
  }

  if (invalidItem) {
    issues.push({
      file,
      path: "$.capabilities",
      code: "invalid_dashboard_capabilities",
      message: "capabilities must contain only unique non-empty strings",
    })
  } else if (unsupported.length > 0) {
    issues.push({
      file,
      path: "$.capabilities",
      code: "unsupported_dashboard_capabilities",
      message: `capabilities contain unsupported values: ${unsupported.join(", ")}`,
    })
  }
}

function validateBundledSettingsSchema(
  rawSchema: unknown,
  file: string,
  issues: PackValidationIssue[],
): void {
  if (rawSchema === undefined || rawSchema === null) return
  if (!isPlainObject(rawSchema)) {
    issues.push({
      file,
      path: "$.settings_schema",
      code: "invalid_settings_schema",
      message: "settings_schema must be an object",
    })
    return
  }
  if (Object.keys(rawSchema).length === 0) return

  if (rawSchema.type !== "object") {
    issues.push({
      file,
      path: "$.settings_schema.type",
      code: "invalid_settings_schema",
      message: 'settings_schema.type must be "object"',
    })
  }

  for (const key of Object.keys(rawSchema)) {
    if (!ALLOWED_CONFIG_SCHEMA_ROOT_KEYS.has(key) && !key.startsWith("x-")) {
      issues.push({
        file,
        path: `$.settings_schema.${key}`,
        code: "invalid_settings_schema",
        message: `settings_schema contains unsupported key ${JSON.stringify(key)}`,
      })
    }
  }

  validateSchemaRequiredAndAdditional(rawSchema, "$.settings_schema", file, issues)
  validateSchemaProperties(rawSchema.properties, "$.settings_schema.properties", file, issues)

  if (rawSchema.$defs !== undefined && rawSchema.$defs !== null) {
    if (!isPlainObject(rawSchema.$defs)) {
      issues.push({
        file,
        path: "$.settings_schema.$defs",
        code: "invalid_settings_schema",
        message: "settings_schema.$defs must be an object",
      })
    } else {
      for (const [defName, defSchema] of Object.entries(rawSchema.$defs)) {
        const defPath = `$.settings_schema.$defs.${defName}`
        if (!DEF_NAME_REGEX.test(defName)) {
          issues.push({
            file,
            path: defPath,
            code: "invalid_settings_schema",
            message: "$defs contains an invalid definition name",
          })
        } else if (!isPlainObject(defSchema)) {
          issues.push({
            file,
            path: defPath,
            code: "invalid_settings_schema",
            message: `${defPath} must be an object`,
          })
        } else {
          validateSchemaProperty(defSchema, defPath, file, issues)
        }
      }
    }
  }
}

function validateSchemaRequiredAndAdditional(
  schema: Record<string, unknown>,
  path: string,
  file: string,
  issues: PackValidationIssue[],
): void {
  if (schema.required !== undefined && schema.required !== null) {
    if (!Array.isArray(schema.required) || schema.required.some((r) => typeof r !== "string")) {
      issues.push({
        file,
        path: `${path}.required`,
        code: "invalid_settings_schema",
        message: `${path}.required must be a list of strings`,
      })
    }
  }
  if (
    schema.additionalProperties !== undefined &&
    schema.additionalProperties !== null &&
    typeof schema.additionalProperties !== "boolean"
  ) {
    issues.push({
      file,
      path: `${path}.additionalProperties`,
      code: "invalid_settings_schema",
      message: `${path}.additionalProperties must be a boolean`,
    })
  }
}

function validateSchemaProperties(
  props: unknown,
  path: string,
  file: string,
  issues: PackValidationIssue[],
): void {
  if (props === undefined || props === null) return
  if (!isPlainObject(props)) {
    issues.push({
      file,
      path,
      code: "invalid_settings_schema",
      message: `${path} must be an object`,
    })
    return
  }
  for (const [key, propSchema] of Object.entries(props)) {
    const propPath = `${path}.${key}`
    if (!isPlainObject(propSchema)) {
      issues.push({
        file,
        path: propPath,
        code: "invalid_settings_schema",
        message: `${propPath} must be an object`,
      })
    } else {
      validateSchemaProperty(propSchema, propPath, file, issues)
    }
  }
}

function validateSchemaProperty(
  prop: Record<string, unknown>,
  path: string,
  file: string,
  issues: PackValidationIssue[],
): void {
  for (const key of Object.keys(prop)) {
    if (!ALLOWED_CONFIG_SCHEMA_PROP_KEYS.has(key) && !key.startsWith("x-")) {
      issues.push({
        file,
        path: `${path}.${key}`,
        code: "invalid_settings_schema",
        message: `${path} contains unsupported key ${JSON.stringify(key)}`,
      })
    }
  }

  const type = prop.type
  const ref = prop.$ref
  if (type === undefined || type === null) {
    if (typeof ref === "string") {
      if (!LOCAL_DEFS_REF_REGEX.test(ref)) {
        issues.push({
          file,
          path: `${path}.$ref`,
          code: "invalid_settings_schema",
          message: `${path}.$ref must reference #/$defs/<name>`,
        })
      }
    } else {
      issues.push({
        file,
        path: `${path}.type`,
        code: "invalid_settings_schema",
        message: `${path}.type is required`,
      })
    }
  } else if (typeof type !== "string" || !ALLOWED_CONFIG_SCHEMA_TYPES.has(type)) {
    issues.push({
      file,
      path: `${path}.type`,
      code: "invalid_settings_schema",
      message: `${path}.type must be one of: string, integer, number, boolean, array, object`,
    })
  }

  if (prop.enum !== undefined && prop.enum !== null) {
    if (!Array.isArray(prop.enum) || prop.enum.length === 0) {
      issues.push({
        file,
        path: `${path}.enum`,
        code: "invalid_settings_schema",
        message: `${path}.enum must be a non-empty list`,
      })
    }
  }

  if (prop.format !== undefined && prop.format !== null) {
    if (typeof prop.format !== "string" || !ALLOWED_CONFIG_SCHEMA_FORMATS.has(prop.format)) {
      issues.push({
        file,
        path: `${path}.format`,
        code: "invalid_settings_schema",
        message: `${path}.format must be one of: uri, email, password`,
      })
    }
  }

  if (prop.secretRef !== undefined && prop.secretRef !== null && typeof prop.secretRef !== "boolean") {
    issues.push({
      file,
      path: `${path}.secretRef`,
      code: "invalid_settings_schema",
      message: `${path}.secretRef must be a boolean`,
    })
  }

  if (prop.credentialKind !== undefined && prop.credentialKind !== null) {
    if (prop.secretRef !== true) {
      issues.push({
        file,
        path: `${path}.credentialKind`,
        code: "invalid_settings_schema",
        message: `${path}.credentialKind requires secretRef: true`,
      })
    } else if (
      typeof prop.credentialKind !== "string" ||
      !ALLOWED_CONFIG_SCHEMA_CREDENTIAL_KINDS.has(prop.credentialKind)
    ) {
      issues.push({
        file,
        path: `${path}.credentialKind`,
        code: "invalid_settings_schema",
        message: `${path}.credentialKind is unsupported`,
      })
    }
  }

  if (type === "string") {
    validateNonNegIntField(prop, "minLength", path, file, issues)
    validateNonNegIntField(prop, "maxLength", path, file, issues)
  }

  if (type === "integer" || type === "number") {
    for (const k of ["minimum", "maximum"] as const) {
      if (prop[k] !== undefined && prop[k] !== null && (typeof prop[k] !== "number" || !Number.isFinite(prop[k]))) {
        issues.push({
          file,
          path: `${path}.${k}`,
          code: "invalid_settings_schema",
          message: `${path}.${k} must be a number`,
        })
      }
    }
  }

  if (type === "array") {
    validateNonNegIntField(prop, "minItems", path, file, issues)
    validateNonNegIntField(prop, "maxItems", path, file, issues)
    if (
      typeof prop.minItems === "number" &&
      typeof prop.maxItems === "number" &&
      prop.minItems > prop.maxItems
    ) {
      issues.push({
        file,
        path: `${path}.minItems`,
        code: "invalid_settings_schema",
        message: `${path}.minItems must be less than or equal to maxItems`,
      })
    }
    if (prop.uniqueItems !== undefined && prop.uniqueItems !== null && typeof prop.uniqueItems !== "boolean") {
      issues.push({
        file,
        path: `${path}.uniqueItems`,
        code: "invalid_settings_schema",
        message: `${path}.uniqueItems must be a boolean`,
      })
    }
    if (prop.items === undefined || prop.items === null) {
      issues.push({
        file,
        path: `${path}.items`,
        code: "invalid_settings_schema",
        message: `${path}.items is required for array types`,
      })
    } else if (!isPlainObject(prop.items)) {
      issues.push({
        file,
        path: `${path}.items`,
        code: "invalid_settings_schema",
        message: `${path}.items must be an object`,
      })
    } else {
      validateSchemaProperty(prop.items, `${path}.items`, file, issues)
    }
  }

  if (type === "object") {
    validateNonNegIntField(prop, "minProperties", path, file, issues)
    validateNonNegIntField(prop, "maxProperties", path, file, issues)
    if (
      typeof prop.minProperties === "number" &&
      typeof prop.maxProperties === "number" &&
      prop.minProperties > prop.maxProperties
    ) {
      issues.push({
        file,
        path: `${path}.minProperties`,
        code: "invalid_settings_schema",
        message: `${path}.minProperties must be less than or equal to maxProperties`,
      })
    }
    if (prop.dependentRequired !== undefined && prop.dependentRequired !== null) {
      if (!isPlainObject(prop.dependentRequired)) {
        issues.push({
          file,
          path: `${path}.dependentRequired`,
          code: "invalid_settings_schema",
          message: `${path}.dependentRequired must be an object`,
        })
      } else {
        for (const [, vals] of Object.entries(prop.dependentRequired)) {
          if (!Array.isArray(vals) || vals.length === 0 || vals.some((v) => typeof v !== "string")) {
            issues.push({
              file,
              path: `${path}.dependentRequired`,
              code: "invalid_settings_schema",
              message: `${path}.dependentRequired must map property names to non-empty string lists`,
            })
          }
        }
      }
    }
    validateSchemaRequiredAndAdditional(prop, path, file, issues)
    validateSchemaProperties(prop.properties, `${path}.properties`, file, issues)
  }
}

function validateNonNegIntField(
  obj: Record<string, unknown>,
  key: string,
  path: string,
  file: string,
  issues: PackValidationIssue[],
): void {
  const val = obj[key]
  if (val !== undefined && val !== null && (typeof val !== "number" || !Number.isInteger(val) || val < 0)) {
    issues.push({
      file,
      path: `${path}.${key}`,
      code: "invalid_settings_schema",
      message: `${path}.${key} must be a non-negative integer`,
    })
  }
}

function validateBundledApiProxy(
  rawProxy: unknown,
  file: string,
  issues: PackValidationIssue[],
): void {
  if (rawProxy === undefined || rawProxy === null) return
  if (!isPlainObject(rawProxy)) {
    issues.push({
      file,
      path: "$.api_proxy",
      code: "invalid_api_proxy",
      message: "api_proxy must be an object",
    })
    return
  }

  for (const key of Object.keys(rawProxy)) {
    if (!ALLOWED_PROXY_ROOT_KEYS.has(key)) {
      issues.push({
        file,
        path: `$.api_proxy.${key}`,
        code: "invalid_api_proxy",
        message: `api_proxy contains unsupported key ${JSON.stringify(key)}`,
      })
    }
  }

  const hosts: string[] = []
  if (rawProxy.allowed_hosts !== undefined && rawProxy.allowed_hosts !== null) {
    if (!Array.isArray(rawProxy.allowed_hosts)) {
      issues.push({
        file,
        path: "$.api_proxy.allowed_hosts",
        code: "invalid_api_proxy",
        message: "api_proxy.allowed_hosts must be a list of hostnames",
      })
    } else {
      if (rawProxy.allowed_hosts.length > MAX_PROXY_HOSTS) {
        issues.push({
          file,
          path: "$.api_proxy.allowed_hosts",
          code: "invalid_api_proxy",
          message: `api_proxy.allowed_hosts exceeds maximum of ${MAX_PROXY_HOSTS} hosts`,
        })
      }
      rawProxy.allowed_hosts.forEach((rawHost, idx) => {
        if (typeof rawHost !== "string" || rawHost.trim() === "") {
          issues.push({
            file,
            path: `$.api_proxy.allowed_hosts[${idx}]`,
            code: "invalid_api_proxy",
            message: `api_proxy.allowed_hosts[${idx}] must be a non-empty hostname`,
          })
          return
        }
        const down = rawHost.trim().toLowerCase()
        if (!PROXY_HOST_REGEX.test(down) || IPV4_STRICT_REGEX.test(down)) {
          issues.push({
            file,
            path: `$.api_proxy.allowed_hosts[${idx}]`,
            code: "invalid_api_proxy",
            message: `api_proxy.allowed_hosts[${idx}] must be a valid DNS hostname`,
          })
        } else {
          hosts.push(down)
        }
      })
    }
  }

  let hasIntegration = false
  if (rawProxy.auth !== undefined && rawProxy.auth !== null) {
    if (!isPlainObject(rawProxy.auth)) {
      issues.push({
        file,
        path: "$.api_proxy.auth",
        code: "invalid_api_proxy",
        message: "api_proxy.auth must be an object",
      })
    } else {
      const auth = rawProxy.auth
      for (const key of Object.keys(auth)) {
        if (!ALLOWED_PROXY_AUTH_KEYS.has(key)) {
          issues.push({
            file,
            path: `$.api_proxy.auth.${key}`,
            code: "invalid_api_proxy",
            message: `api_proxy.auth contains unsupported key ${JSON.stringify(key)}`,
          })
        }
      }
      const authType =
        typeof auth.type === "string" && auth.type.trim() !== "" ? auth.type.trim() : "bearer"
      if (auth.type !== undefined && auth.type !== null && typeof auth.type !== "string") {
        issues.push({
          file,
          path: "$.api_proxy.auth.type",
          code: "invalid_api_proxy",
          message: "api_proxy.auth.type must be a string",
        })
      } else if (!ALLOWED_PROXY_AUTH_TYPES.has(authType)) {
        issues.push({
          file,
          path: "$.api_proxy.auth.type",
          code: "invalid_api_proxy",
          message: "api_proxy.auth.type must be one of: bearer, header, none",
        })
      }

      if (auth.header === undefined || auth.header === null) {
        if (authType === "header") {
          issues.push({
            file,
            path: "$.api_proxy.auth.header",
            code: "invalid_api_proxy",
            message: "api_proxy.auth.header is required when api_proxy.auth.type is header",
          })
        }
      } else if (typeof auth.header !== "string") {
        issues.push({
          file,
          path: "$.api_proxy.auth.header",
          code: "invalid_api_proxy",
          message: "api_proxy.auth.header must be a string",
        })
      } else {
        const down = auth.header.trim().toLowerCase()
        if (!PROXY_HEADER_REGEX.test(down)) {
          issues.push({
            file,
            path: "$.api_proxy.auth.header",
            code: "invalid_api_proxy",
            message: "api_proxy.auth.header must be a valid HTTP header name",
          })
        } else if (FORBIDDEN_PROXY_HEADERS.has(down)) {
          issues.push({
            file,
            path: "$.api_proxy.auth.header",
            code: "invalid_api_proxy",
            message: `api_proxy.auth.header ${down} is forbidden`,
          })
        }
      }

      if (auth.prefix !== undefined && auth.prefix !== null) {
        if (
          typeof auth.prefix !== "string" ||
          auth.prefix.length > 32 ||
          /[\x00-\x1F\x7F]/.test(auth.prefix)
        ) {
          issues.push({
            file,
            path: "$.api_proxy.auth.prefix",
            code: "invalid_api_proxy",
            message: "api_proxy.auth.prefix must be at most 32 printable characters",
          })
        }
      }

      for (const settingKey of ["credential_setting", "base_url_setting"] as const) {
        const val = auth[settingKey]
        if (val !== undefined && val !== null) {
          if (typeof val !== "string" || !PROXY_SETTING_KEY_REGEX.test(val.trim())) {
            issues.push({
              file,
              path: `$.api_proxy.auth.${settingKey}`,
              code: "invalid_api_proxy",
              message: `api_proxy.auth.${settingKey} must match ^[a-z][a-z0-9_]{0,63}$`,
            })
          }
        }
      }

      if (auth.integration !== undefined && auth.integration !== null) {
        if (
          typeof auth.integration !== "string" ||
          !ALLOWED_PROXY_INTEGRATIONS.has(auth.integration.trim().toLowerCase())
        ) {
          issues.push({
            file,
            path: "$.api_proxy.auth.integration",
            code: "invalid_api_proxy",
            message: "api_proxy.auth.integration must be one of: horizon",
          })
        } else {
          hasIntegration = true
        }
      }
    }
  }

  if (!hasIntegration && hosts.length === 0) {
    issues.push({
      file,
      path: "$.api_proxy.allowed_hosts",
      code: "invalid_api_proxy",
      message: "api_proxy.allowed_hosts must be non-empty unless api_proxy.auth.integration is set",
    })
  }

  if (!Array.isArray(rawProxy.routes) || rawProxy.routes.length === 0) {
    issues.push({
      file,
      path: "$.api_proxy.routes",
      code: "invalid_api_proxy",
      message: "api_proxy.routes must be a non-empty list",
    })
    return
  }

  if (rawProxy.routes.length > MAX_PROXY_ROUTES) {
    issues.push({
      file,
      path: "$.api_proxy.routes",
      code: "invalid_api_proxy",
      message: `api_proxy.routes exceeds maximum of ${MAX_PROXY_ROUTES} routes`,
    })
  }

  rawProxy.routes.forEach((route, idx) => {
    const rPath = `$.api_proxy.routes[${idx}]`
    if (!isPlainObject(route)) {
      issues.push({
        file,
        path: rPath,
        code: "invalid_api_proxy",
        message: `api_proxy.routes[${idx}] must be an object`,
      })
      return
    }
    for (const key of Object.keys(route)) {
      if (!ALLOWED_PROXY_ROUTE_KEYS.has(key)) {
        issues.push({
          file,
          path: `${rPath}.${key}`,
          code: "invalid_api_proxy",
          message: `api_proxy.routes[${idx}] contains unsupported key ${JSON.stringify(key)}`,
        })
      }
    }
    if (
      typeof route.method !== "string" ||
      !ALLOWED_PROXY_METHODS.has(route.method.trim().toUpperCase())
    ) {
      issues.push({
        file,
        path: `${rPath}.method`,
        code: "invalid_api_proxy",
        message: `api_proxy.routes[${idx}].method must be one of: GET, POST, PATCH, DELETE`,
      })
    }

    const paramNames: string[] = []
    if (typeof route.path !== "string" || route.path.trim() === "") {
      issues.push({
        file,
        path: `${rPath}.path`,
        code: "invalid_api_proxy",
        message: `api_proxy.routes[${idx}].path must be a non-empty string`,
      })
    } else {
      const rp = route.path.trim()
      if (!rp.startsWith("/")) {
        issues.push({
          file,
          path: `${rPath}.path`,
          code: "invalid_api_proxy",
          message: `api_proxy.routes[${idx}].path must start with /`,
        })
      } else if (/(?:\.\.|[?#%\\\0\r\n ])/.test(rp)) {
        issues.push({
          file,
          path: `${rPath}.path`,
          code: "invalid_api_proxy",
          message: `api_proxy.routes[${idx}].path contains forbidden characters`,
        })
      } else {
        const segs = rp.replace(/^\/+/, "").split("/")
        if (segs.length === 1 && segs[0] === "") {
          issues.push({
            file,
            path: `${rPath}.path`,
            code: "invalid_api_proxy",
            message: `api_proxy.routes[${idx}].path must contain at least one path segment`,
          })
        } else {
          const seenParams = new Set<string>()
          for (const seg of segs) {
            if (!seg || seg === "." || seg === "..") {
              issues.push({
                file,
                path: `${rPath}.path`,
                code: "invalid_api_proxy",
                message: `api_proxy.routes[${idx}].path contains an empty or traversal segment`,
              })
            } else {
              const pm = PROXY_PARAM_SEGMENT_REGEX.exec(seg)
              if (pm) {
                if (seenParams.has(pm[1])) {
                  issues.push({
                    file,
                    path: `${rPath}.path`,
                    code: "invalid_api_proxy",
                    message: `api_proxy.routes[${idx}].path contains duplicate path parameters`,
                  })
                } else {
                  seenParams.add(pm[1])
                  paramNames.push(pm[1])
                }
              } else if (!PROXY_LITERAL_SEGMENT_REGEX.test(seg)) {
                issues.push({
                  file,
                  path: `${rPath}.path`,
                  code: "invalid_api_proxy",
                  message: `api_proxy.routes[${idx}].path contains invalid segment ${JSON.stringify(seg)}`,
                })
              }
            }
          }
        }
      }
    }

    if (
      typeof route.permission !== "string" ||
      !PROXY_PERMISSION_REGEX.test(route.permission.trim())
    ) {
      issues.push({
        file,
        path: `${rPath}.permission`,
        code: "invalid_api_proxy",
        message: `api_proxy.routes[${idx}].permission must be a valid permission identifier`,
      })
    }

    if (route.params !== undefined && route.params !== null) {
      if (!isPlainObject(route.params)) {
        issues.push({
          file,
          path: `${rPath}.params`,
          code: "invalid_api_proxy",
          message: `api_proxy.routes[${idx}].params must be an object`,
        })
      } else {
        const allowedSet = new Set(paramNames)
        for (const [k, v] of Object.entries(route.params)) {
          if (!allowedSet.has(k)) {
            issues.push({
              file,
              path: `${rPath}.params.${k}`,
              code: "invalid_api_proxy",
              message: `api_proxy.routes[${idx}].params.${k} does not match any path parameter`,
            })
          } else if (typeof v !== "string" || !ALLOWED_PROXY_PARAM_TYPES.has(v.trim())) {
            issues.push({
              file,
              path: `${rPath}.params.${k}`,
              code: "invalid_api_proxy",
              message: `api_proxy.routes[${idx}].params.${k} must be one of: id, asn, slug, uuid, int`,
            })
          }
        }
      }
    }
  })
}

function validateConfigScalarValue(
  val: unknown,
  type: string,
  path: string,
  issues: PackValidationIssue[],
): boolean {
  const ok =
    (type === "string" || type === "srql_filter")
      ? typeof val === "string"
      : (type === "integer" || type === "duration_seconds")
        ? typeof val === "number" && Number.isInteger(val)
        : type === "number"
          ? typeof val === "number" && Number.isFinite(val)
          : type === "boolean"
            ? typeof val === "boolean"
            : false

  if (!ok) {
    issues.push({
      file: "manifest.json",
      path,
      code: "invalid_config_default",
      message: `value ${JSON.stringify(val)} does not match declared config type "${type}"`,
    })
  }
  return ok
}

function validatePackParamRefs(
  value: unknown,
  file: string,
  path: string,
  declaredConfigKeys: Set<string>,
  issues: PackValidationIssue[],
  requireDefaultMeta?: Map<string, {type: string; hasDefault: boolean; defaultValue: unknown}>,
): void {
  if (Array.isArray(value)) {
    value.forEach((child, idx) =>
      validatePackParamRefs(child, file, `${path}[${idx}]`, declaredConfigKeys, issues, requireDefaultMeta),
    )
    return
  }
  if (!isPlainObject(value)) {
    return
  }
  if ("$pack_param" in value) {
    const keys = Object.keys(value)
    const paramKey = value.$pack_param
    if (keys.length !== 1 || typeof paramKey !== "string" || paramKey.trim() === "") {
      issues.push({
        file,
        path,
        code: "invalid_pack_param_ref",
        message: '$pack_param reference must have exact shape {"$pack_param": "<config_key>"}',
      })
      return
    }
    if (!declaredConfigKeys.has(paramKey)) {
      issues.push({
        file,
        path,
        code: "undeclared_pack_param",
        message: `$pack_param references undeclared manifest.config key "${paramKey}"`,
      })
      return
    }
    if (requireDefaultMeta) {
      const meta = requireDefaultMeta.get(paramKey)
      if (!meta || !meta.hasDefault) {
        issues.push({
          file,
          path,
          code: "missing_pack_param_default",
          message: `$pack_param "${paramKey}" must declare a usable default value`,
        })
      }
    }
    return
  }
  for (const [k, child] of Object.entries(value)) {
    validatePackParamRefs(child, file, `${path}.${k}`, declaredConfigKeys, issues, requireDefaultMeta)
  }
}

function validateCheckFile(
  buf: Buffer,
  file: string,
  expectedSlug: string,
  declaredConfigKeys: Set<string>,
  issues: PackValidationIssue[],
): void {
  let doc: unknown
  try {
    doc = JSON.parse(buf.toString("utf8"))
  } catch (err: any) {
    issues.push({
      file,
      path: "$",
      code: "invalid_json",
      message: `invalid JSON: ${err?.message || String(err)}`,
    })
    return
  }
  if (!isPlainObject(doc)) {
    issues.push({file, path: "$", code: "invalid_check", message: "check document must be a JSON object"})
    return
  }

  issues.push(...validateSecretFree(doc, file))
  validatePackParamRefs(doc, file, "$", declaredConfigKeys, issues)

  if (doc.schema_version !== 1) {
    issues.push({
      file,
      path: "$.schema_version",
      code: "unsupported_check_schema_version",
      message: `check schema_version must be 1, got ${JSON.stringify(doc.schema_version)}`,
    })
  }

  if (doc.slug !== expectedSlug) {
    issues.push({
      file,
      path: "$.slug",
      code: "check_slug_mismatch",
      message: `check slug ${JSON.stringify(doc.slug)} does not match manifest.resources.checks slug "${expectedSlug}"`,
    })
  }

  if (!Array.isArray(doc.nodes) || doc.nodes.length === 0) {
    issues.push({
      file,
      path: "$.nodes",
      code: "missing_check_nodes",
      message: "declarative check must define a non-empty nodes array",
    })
    return
  }

  const nodeIds = new Set<string>()
  doc.nodes.forEach((node, idx) => {
    const np = `$.nodes[${idx}]`
    if (!isPlainObject(node)) {
      issues.push({file, path: np, code: "invalid_node", message: "node must be an object"})
      return
    }
    if (typeof node.id !== "string" || node.id.trim() === "") {
      issues.push({file, path: `${np}.id`, code: "missing_node_id", message: "node.id must be a non-empty string"})
    } else if (nodeIds.has(node.id)) {
      issues.push({file, path: `${np}.id`, code: "duplicate_node_id", message: `duplicate node.id "${node.id}"`})
    } else {
      nodeIds.add(node.id)
    }

    if (typeof node.kind !== "string" || !ALLOWED_CHECK_NODE_KINDS.has(node.kind)) {
      issues.push({
        file,
        path: `${np}.kind`,
        code: "invalid_node_kind",
        message: `unsupported declarative check node kind ${JSON.stringify(node.kind)}`,
      })
    }
  })

  const edges = doc.edges ?? []
  if (!Array.isArray(edges)) {
    issues.push({file, path: "$.edges", code: "invalid_edges", message: "check edges must be an array"})
    return
  }

  const adjacency = new Map<string, string[]>()
  const inDegree = new Map<string, number>()
  for (const id of nodeIds) {
    adjacency.set(id, [])
    inDegree.set(id, 0)
  }

  edges.forEach((edge, idx) => {
    const ep = `$.edges[${idx}]`
    if (!isPlainObject(edge)) {
      issues.push({file, path: ep, code: "invalid_edge", message: "edge must be an object"})
      return
    }
    const src = edge.source
    const dst = edge.target
    if (typeof src !== "string" || !nodeIds.has(src)) {
      issues.push({
        file,
        path: `${ep}.source`,
        code: "unknown_edge_source",
        message: `edge source ${JSON.stringify(src)} does not match any node.id`,
      })
    }
    if (typeof dst !== "string" || !nodeIds.has(dst)) {
      issues.push({
        file,
        path: `${ep}.target`,
        code: "unknown_edge_target",
        message: `edge target ${JSON.stringify(dst)} does not match any node.id`,
      })
    }
    if (typeof src === "string" && typeof dst === "string" && nodeIds.has(src) && nodeIds.has(dst)) {
      adjacency.get(src)!.push(dst)
      inDegree.set(dst, (inDegree.get(dst) || 0) + 1)
    }
  })

  // Cycle detection via Kahn's topological sort
  const queue: string[] = []
  for (const [id, deg] of inDegree.entries()) {
    if (deg === 0) queue.push(id)
  }
  let visited = 0
  while (queue.length > 0) {
    const cur = queue.shift()!
    visited += 1
    for (const next of adjacency.get(cur) || []) {
      const nextDeg = (inDegree.get(next) || 0) - 1
      inDegree.set(next, nextDeg)
      if (nextDeg === 0) queue.push(next)
    }
  }
  if (visited !== nodeIds.size) {
    issues.push({
      file,
      path: "$.edges",
      code: "cyclic_check_dag",
      message: "declarative check graph contains a cycle",
    })
  }
}

function validateRuleFile(
  buf: Buffer,
  file: string,
  expectedKind: string,
  expectedName: string,
  declaredConfigKeys: Set<string>,
  issues: PackValidationIssue[],
): void {
  let doc: unknown
  try {
    doc = JSON.parse(buf.toString("utf8"))
  } catch (err: any) {
    issues.push({
      file,
      path: "$",
      code: "invalid_json",
      message: `invalid JSON: ${err?.message || String(err)}`,
    })
    return
  }
  if (!isPlainObject(doc)) {
    issues.push({file, path: "$", code: "invalid_rule", message: "rule document must be a JSON object"})
    return
  }

  issues.push(...validateSecretFree(doc, file))
  validatePackParamRefs(doc, file, "$", declaredConfigKeys, issues)

  if (doc.name !== expectedName) {
    issues.push({
      file,
      path: "$.name",
      code: "rule_name_mismatch",
      message: `rule name ${JSON.stringify(doc.name)} does not match manifest.resources.rules name "${expectedName}"`,
    })
  }

  if (doc.kind !== undefined && doc.kind !== expectedKind) {
    issues.push({
      file,
      path: "$.kind",
      code: "rule_kind_mismatch",
      message: `rule kind ${JSON.stringify(doc.kind)} does not match manifest.resources.rules kind "${expectedKind}"`,
    })
  }

  if (
    doc.install_state !== undefined &&
    (typeof doc.install_state !== "string" || !ALLOWED_INSTALL_STATES.has(doc.install_state))
  ) {
    issues.push({
      file,
      path: "$.install_state",
      code: "invalid_install_state",
      message: `rule install_state ${JSON.stringify(doc.install_state)} must be "enabled" or "paused"`,
    })
  }

  if (expectedKind === "stateful_alert_rule" && isPlainObject(doc.match)) {
    const clauses: Array<[string, Record<string, unknown>, boolean]> = [["$.match", doc.match, true]]
    if (isPlainObject(doc.match.recovery)) {
      clauses.push(["$.match.recovery", doc.match.recovery, false])
    }
    for (const [path, clause, allowRecovery] of clauses) {
      for (const key of Object.keys(clause).sort()) {
        if (!STATEFUL_RULE_MATCH_KEYS.has(key) || (key === "recovery" && !allowRecovery)) {
          issues.push({
            file,
            path: `${path}.${key}`,
            code: "unknown_match_key",
            message: `the alert engine does not read match key ${JSON.stringify(key)}; put record fields under attribute_equals`,
          })
        }
      }
    }
  }

  if (expectedKind === "zen_rule") {
    if (typeof doc.subject !== "string" || doc.subject.trim() === "") {
      issues.push({
        file,
        path: "$.subject",
        code: "missing_zen_subject",
        message: "zen_rule template requires a non-empty subject",
      })
    }
    if (typeof doc.template !== "string" && !isPlainObject(doc.jdm_definition)) {
      issues.push({
        file,
        path: "$",
        code: "missing_zen_definition",
        message: "zen_rule requires either a template name or jdm_definition object",
      })
    }
  }
}

function validateDashboardFile(
  buf: Buffer,
  file: string,
  expectedSlug: string,
  declaredConfigKeys: Set<string>,
  issues: PackValidationIssue[],
): void {
  let doc: unknown
  try {
    doc = JSON.parse(buf.toString("utf8"))
  } catch (err: any) {
    issues.push({
      file,
      path: "$",
      code: "invalid_json",
      message: `invalid JSON: ${err?.message || String(err)}`,
    })
    return
  }
  if (!isPlainObject(doc)) {
    issues.push({
      file,
      path: "$",
      code: "invalid_dashboard",
      message: "dashboard definition must be a JSON object",
    })
    return
  }

  issues.push(...validateSecretFree(doc, file))
  validatePackParamRefs(doc, file, "$", declaredConfigKeys, issues)

  if (doc.version !== 1) {
    issues.push({
      file,
      path: "$.version",
      code: "unsupported_dashboard_version",
      message: `dashboard definition version must be 1, got ${JSON.stringify(doc.version)}`,
    })
  }

  if (doc.slug !== expectedSlug) {
    issues.push({
      file,
      path: "$.slug",
      code: "dashboard_slug_mismatch",
      message: `dashboard slug ${JSON.stringify(doc.slug)} does not match manifest.resources.dashboards slug "${expectedSlug}"`,
    })
  } else if (typeof doc.slug !== "string" || !DASHBOARD_SLUG_REGEX.test(doc.slug)) {
    issues.push({
      file,
      path: "$.slug",
      code: "invalid_dashboard_slug",
      message: `dashboard slug ${JSON.stringify(doc.slug)} must be lowercase kebab-case`,
    })
  }

  if (typeof doc.title !== "string" || doc.title.trim() === "") {
    issues.push({
      file,
      path: "$.title",
      code: "missing_dashboard_title",
      message: "dashboard requires a non-empty title",
    })
  }

  if (!Array.isArray(doc.panels) || doc.panels.length === 0) {
    issues.push({
      file,
      path: "$.panels",
      code: "missing_dashboard_panels",
      message: "dashboard panels must be a non-empty array",
    })
    return
  }

  const occupiedCells = new Set<string>()
  let sawOverlap = false

  doc.panels.forEach((panel, idx) => {
    const pp = `$.panels[${idx}]`
    if (!isPlainObject(panel)) {
      issues.push({file, path: pp, code: "invalid_panel", message: "panel must be an object"})
      return
    }
    if (typeof panel.title !== "string" || panel.title.trim() === "") {
      issues.push({file, path: `${pp}.title`, code: "missing_panel_title", message: "panel requires a non-empty title"})
    }
    const query = panel.srql_query
    if (typeof query !== "string" || query.trim() === "") {
      issues.push({
        file,
        path: `${pp}.srql_query`,
        code: "missing_panel_query",
        message: "panel requires a non-empty srql_query",
      })
    }
    if (typeof panel.visual_type !== "string" || !ALLOWED_DASHBOARD_VISUAL_TYPES.has(panel.visual_type)) {
      issues.push({
        file,
        path: `${pp}.visual_type`,
        code: "invalid_panel_visual_type",
        message: `panel visual_type ${JSON.stringify(panel.visual_type)} is not supported`,
      })
    }

    const layout = panel.layout
    if (!isPlainObject(layout)) {
      issues.push({
        file,
        path: `${pp}.layout`,
        code: "missing_panel_layout",
        message: "panel requires a grid layout {x, y, w, h}",
      })
    } else {
      const {x, y, w, h} = layout
      if (
        typeof x !== "number" ||
        !Number.isInteger(x) ||
        typeof y !== "number" ||
        !Number.isInteger(y) ||
        typeof w !== "number" ||
        !Number.isInteger(w) ||
        typeof h !== "number" ||
        !Number.isInteger(h)
      ) {
        issues.push({
          file,
          path: `${pp}.layout`,
          code: "invalid_panel_layout",
          message: "panel layout requires integer x, y, w, and h",
        })
      } else if (x < 0 || x >= DASHBOARD_GRID_COLUMNS || w < 1 || x + w > DASHBOARD_GRID_COLUMNS || y < 0 || h < 1) {
        issues.push({
          file,
          path: `${pp}.layout`,
          code: "panel_layout_out_of_bounds",
          message: `panel layout {x:${x}, y:${y}, w:${w}, h:${h}} overflows the ${DASHBOARD_GRID_COLUMNS}-column grid`,
        })
      } else {
        for (let cx = x; cx < x + w; cx += 1) {
          for (let cy = y; cy < y + h; cy += 1) {
            const cellKey = `${cx},${cy}`
            if (occupiedCells.has(cellKey)) {
              sawOverlap = true
            }
            occupiedCells.add(cellKey)
          }
        }
      }
    }

    if (panel.data_binding !== undefined && typeof query === "string") {
      if (!isPlainObject(panel.data_binding)) {
        issues.push({
          file,
          path: `${pp}.data_binding`,
          code: "invalid_panel_binding",
          message: "panel data_binding must be a JSON object",
        })
      } else {
        for (const [bindKey, field] of Object.entries(panel.data_binding)) {
          if (typeof field !== "string" || !srqlQuerySelectsField(query, field)) {
            issues.push({
              file,
              path: `${pp}.data_binding.${bindKey}`,
              code: "unbound_panel_field",
              message: `panel data_binding "${bindKey}" names "${String(field)}", which is not selected by srql_query`,
            })
          }
        }
      }
    }
  })

  if (sawOverlap) {
    issues.push({
      file,
      path: "$.panels",
      code: "overlapping_dashboard_panels",
      message: "dashboard panels overlap in the 12-column grid",
    })
  }
}

function srqlQuerySelectsField(query: string, field: string): boolean {
  const escaped = field.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
  if (new RegExp(` as ${escaped}(?!\\w)`).test(query)) {
    return true
  }
  if (extractGroupDimensions(query).includes(field)) {
    return true
  }
  if (field === "bucket" && query.includes("by time:")) {
    return true
  }
  return false
}

function extractGroupDimensions(query: string): string[] {
  const idx = query.indexOf(" by ")
  if (idx === -1) return []
  const afterBy = query.slice(idx + 4)
  const head = afterBy.split(/ sort:| limit:/)[0] || ""
  return head
    .split(/[ ,]+/)
    .map((tok) => tok.replace(/^["']+|["']+$/g, ""))
    .filter((tok) => tok.length > 0)
}

export async function validateCommand(options: Record<string, unknown>): Promise<void> {
  const positional = (options._ as string[] | undefined) || []
  const target = (positional[0] || options.dir || options.bundle || options.pack || process.cwd()) as string
  const source = loadPackSource(target)
  const outcome = validatePackFiles(source.files, {verifyHashes: true})

  if (!outcome.ok) {
    throw new PackValidationError(outcome.issues)
  }

  const {manifest, resourceCounts, computedFileDigests} = outcome.result
  const fileCount = Object.keys(computedFileDigests).length

  if (options.json) {
    console.log(
      JSON.stringify(
        {
          valid: true,
          source_kind: source.kind,
          path: source.resolvedPath,
          id: manifest.id,
          slug: manifest.slug,
          version: manifest.version,
          resource_counts: resourceCounts,
          file_count: fileCount,
        },
        null,
        2,
      ),
    )
    return
  }

  console.log(
    `Pack is valid: ${String(manifest.id)}@${String(manifest.version)} (${resourceCounts.checks} checks, ${resourceCounts.rules} rules, ${resourceCounts.dashboards} dashboards, ${resourceCounts.dashboard_packages} dashboard packages, ${fileCount} files)`,
  )
}
