// Synthetic camera estate behind the dev harness camera mock: a generated
// airport camera fleet, the saved walls over it, and `camera.resolveSet`
// paging. Everything here is invented; no camera, wall or group is real.
//
// Lifecycle follows the host rule: retired cameras are never returned by a
// set, missing ones are returned with `lifecycle_state: "missing"`.

export const DEFAULT_HARNESS_CAMERA_COUNT = 60
export const MAX_CAMERA_SET_PAGE_SIZE = 100

const TERMINALS = ["A", "B", "C"]
const CAMS_PER_GATE = 3
const MISSING_EVERY = 11
const RETIRED_EVERY = 17

export const HARNESS_CAMERA_WALLS = Object.freeze([
  {wall_id: "all-cameras", name: "All cameras", panels: [{panel_id: "main", query: "in:cameras"}]},
  {
    wall_id: "concourses",
    name: "Concourses",
    panels: TERMINALS.map((terminal) => ({
      panel_id: terminal.toLowerCase(),
      query: `in:cameras group:${terminal}`,
    })),
  },
])

export function cameraSetError(code, message) {
  const error = new Error(message)
  error.name = "DashboardCameraError"
  error.code = code
  return error
}

function lifecycleFor(index) {
  if (index % RETIRED_EVERY === RETIRED_EVERY - 1) return "retired"
  if (index % MISSING_EVERY === MISSING_EVERY - 1) return "missing"
  return "active"
}

// `count` cameras spread over three terminals, three per gate: index 0 is
// "Terminal A Gate 1 Cam 1", index 3 "Terminal B Gate 1 Cam 1", index 9
// "Terminal A Gate 2 Cam 1". Every 11th camera is missing (inside the grace
// window) and every 17th retired.
export function harnessCameraEstate(count = DEFAULT_HARNESS_CAMERA_COUNT, now = new Date()) {
  return Array.from({length: count}, (_, index) => {
    const terminal = TERMINALS[Math.floor(index / CAMS_PER_GATE) % TERMINALS.length]
    const gate = Math.floor(index / (CAMS_PER_GATE * TERMINALS.length)) + 1
    const number = String(index + 1).padStart(3, "0")
    const lifecycle = lifecycleFor(index)
    const missingSince = lifecycle === "missing" ? new Date(now.getTime() - ((index % 20) + 1) * 30 * 60_000) : null

    return {
      camera_source_id: `harness-cam-${number}`,
      stream_profile_id: "main",
      label: `Terminal ${terminal} Gate ${gate} Cam ${(index % CAMS_PER_GATE) + 1}`,
      device_uid: `harness-device-${number}`,
      group: terminal,
      lifecycle_state: lifecycle,
      availability_status: lifecycle === "active" ? "online" : "offline",
      missing_since: missingSince ? missingSince.toISOString() : null,
    }
  })
}

// The subset of `in:cameras` the harness evaluates: the entity prefix and at
// most one `group:A|B|C`. Any other filter is refused rather than ignored.
function queryFilter(query) {
  const [entity, ...filters] = String(query || "").trim().split(/\s+/)
  if (entity !== "in:cameras") {
    throw cameraSetError("invalid_request", `camera sets resolve in:cameras queries, got "${query}"`)
  }

  const groups = TERMINALS.map((terminal) => `group:${terminal}`)
  if (filters.length > 1 || (filters.length === 1 && !groups.includes(filters[0]))) {
    throw cameraSetError("invalid_request", `the harness camera mock supports in:cameras with at most one of ${groups.join(", ")}, got "${query}"`)
  }

  const group = filters[0]?.slice("group:".length)
  return (camera) => group === undefined || camera.group === group
}

function wallPanelQuery(walls, wallId, panelId) {
  const wall = walls.find((candidate) => candidate.wall_id === String(wallId))
  if (!wall) throw cameraSetError("invalid_request", `unknown camera wall "${wallId}"`)
  if (panelId == null) return wall.panels[0].query

  const panel = wall.panels.find((candidate) => candidate.panel_id === String(panelId))
  if (!panel) throw cameraSetError("invalid_request", `camera wall "${wallId}" has no panel "${panelId}"`)
  return panel.query
}

const CURSOR_PREFIX = "harness:"
const CURSOR_PATTERN = new RegExp(`^${CURSOR_PREFIX}(0|[1-9]\\d*)$`)

function cursorOffset(cursor) {
  if (cursor == null) return 0
  const match = typeof cursor === "string" ? CURSOR_PATTERN.exec(cursor) : null
  if (!match) throw cameraSetError("invalid_request", `unknown camera set cursor "${cursor}"`)
  return Number(match[1])
}

function pageLimit(page) {
  const limit = page?.limit
  if (!Number.isInteger(limit) || limit < 1) throw cameraSetError("invalid_request", "page.limit must be a positive integer")
  return Math.min(limit, MAX_CAMERA_SET_PAGE_SIZE)
}

// One page of a camera set, as the host returns it. Exactly one of `query` or
// `wall_id` selects the set; a wall without `panel_id` resolves its first panel.
export function resolveHarnessCameraSet({estate, walls = HARNESS_CAMERA_WALLS}, request = {}) {
  const hasQuery = typeof request.query === "string" && request.query.trim() !== ""
  const hasWall = request.wall_id != null && String(request.wall_id) !== ""
  if (hasQuery === hasWall) throw cameraSetError("invalid_request", "a camera set needs exactly one of query or wall_id")

  const limit = pageLimit(request.page)
  const offset = cursorOffset(request.page?.cursor)
  const query = hasQuery ? request.query : wallPanelQuery(walls, request.wall_id, request.panel_id)
  const matches = queryFilter(query)
  const cameras = estate.filter((camera) => camera.lifecycle_state !== "retired" && matches(camera))
  const next = offset + limit

  return {
    cameras: cameras.slice(offset, next).map((camera) => ({...camera})),
    pagination: {next_cursor: next < cameras.length ? `${CURSOR_PREFIX}${next}` : null},
    total_count: cameras.length,
  }
}
