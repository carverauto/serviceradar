import {readBoundedBody, worldExchange} from "./world_http"

const MAX_RESPONSE_BYTES = 262144
// The server accepts a freshness setting of at most one hour.
const MAX_FRESH_MS = 3_600_000
const UNMEASURED = [null, null, null, null]

function validRow(row) {
  return Array.isArray(row) && row.length === 4 &&
    row.every(value => value === null || (Number.isFinite(value) && value >= 0)) &&
    Number.isFinite(row[0] + row[1]) && Number.isFinite((row[2] + row[3]) * 8)
}

function validExpiry(expiry, row, servedAt) {
  return Array.isArray(expiry) && expiry.length === 4 && expiry.every((until, i) => (
    row[i] === null ? until === null : Number.isSafeInteger(until) && until - servedAt <= MAX_FRESH_MS
  ))
}

/** Adds known contributions. Null is unknown; a total is unknown only when every part is. */
export function sumMeasured(values) {
  if (values.length > 0 && values.every(value => value === null)) return null
  return values.reduce((total, value) => total + (Number(value) || 0), 0)
}

// The scene revision pins canonical relation IDs and orientation in Arrow
// order. Layout may group parallel relations or reverse a path for drawing.
export function sceneTrafficRates(rows, edge) {
  if (edge.sceneRow === undefined || edge.stale || edge.topologyClass === "inferred") return edge
  // An ineligible snapshot carries placeholder zeros, not measurements.
  const row = rows?.[edge.sceneRow] ?? (edge.telemetryEligible ? null : UNMEASURED)
  if (!row) return edge
  const [flowPpsAb, flowPpsBa] = row
  const [flowBpsAb, flowBpsBa] = row.slice(2).map(octets => octets === null ? null : octets * 8)
  return {...edge, telemetryEligible: row.some(value => value !== null),
    flowPps: sumMeasured([flowPpsAb, flowPpsBa]), flowBps: sumMeasured([flowBpsAb, flowBpsBa]),
    flowPpsAb, flowPpsBa, flowBpsAb, flowBpsBa}
}

/** Owns only the open page. Expiry or an unsuccessful refresh clears rates, never geometry. */
export class WorldSceneTraffic {
  constructor(params, headers, renderer, csrfToken) {
    this.revision = headers.get("x-sr-topology-traffic-revision")
    this.level = headers.get("x-sr-topology-level-id")
    this.params = {...params, traffic_revision: this.revision}
    this.renderer = renderer
    this.csrfToken = csrfToken
  }

  async poll(enabled) {
    if (!enabled) {
      this.cancel()
      this.renderer.setSceneTraffic(null)
      return
    }
    if (this.request || !this.level || !/^[a-f0-9]{64}$/.test(this.revision)) return
    const request = new globalThis.AbortController()
    this.request = request
    let sample = null
    try {
      sample = await this.read(request.signal)
    } catch {
      // This includes older replicas that return Arrow for an overlay request.
    } finally {
      if (this.request === request) {
        this.request = null
        this.show(sample)
      }
    }
  }

  async read(signal) {
    // Counting from the request start charges the whole transit time to the
    // sample, and comparing two server times avoids trusting the local clock.
    const requestedAt = performance.now()
    const {response} = await worldExchange("/topology/snapshot/latest", this.params, {signal, csrfToken: this.csrfToken})
    if (!response.ok) return null
    const result = JSON.parse(new TextDecoder().decode(await readBoundedBody(response, MAX_RESPONSE_BYTES)))
    const servedAt = Number(response.headers.get("x-sr-topology-server-time"))
    const {rates, fresh_until: freshUntil} = result
    const valid = result.layout_version === this.params.layout_version &&
      result.generation === Number(this.params.generation) &&
      result.level_id === this.level && result.revision === this.revision &&
      Number.isSafeInteger(servedAt) && servedAt > 0 &&
      Array.isArray(rates) && rates.length <= 256 && rates.every(validRow) &&
      Array.isArray(freshUntil) && freshUntil.length === rates.length &&
      freshUntil.every((expiry, i) => validExpiry(expiry, rates[i], servedAt))
    return valid ? {rates, freshUntil, clockOffset: requestedAt - servedAt} : null
  }

  show(sample) {
    clearTimeout(this.expiryTimer)
    if (!sample) {
      this.renderer.setSceneTraffic(null)
      return
    }
    const now = performance.now()
    let next = Infinity
    const rates = sample.rates.map((row, i) => row.map((value, j) => {
      if (value === null) return null
      const expiresAt = sample.freshUntil[i][j] + sample.clockOffset
      if (expiresAt <= now) return null
      next = Math.min(next, expiresAt)
      return value
    }))
    this.renderer.setSceneTraffic(rates)
    if (next < Infinity) this.expiryTimer = setTimeout(() => this.show(sample), Math.ceil(next - now))
  }

  cancel() {
    this.request?.abort()
    this.request = null
    clearTimeout(this.expiryTimer)
  }
}
