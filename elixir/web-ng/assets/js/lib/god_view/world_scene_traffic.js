import {worldJsonParams} from "./world_http"

function validRow(row) {
  return Array.isArray(row) && row.length === 4 &&
    row.every(value => value === null || (Number.isFinite(value) && value >= 0)) &&
    Number.isFinite(row[0] + row[1]) && Number.isFinite((row[2] + row[3]) * 8)
}

// The scene revision pins canonical relation IDs and orientation in Arrow
// order. Layout may group parallel relations or reverse a path for drawing.
export function sceneTrafficRates(rows, edge) {
  const row = rows?.[edge.sceneRow]
  if (!row || edge.stale || edge.topologyClass === "inferred") return edge
  const [ppsAb, ppsBa, octetsAb, octetsBa] = row
  const flowPps = (ppsAb ?? 0) + (ppsBa ?? 0)
  const flowBps = ((octetsAb ?? 0) + (octetsBa ?? 0)) * 8
  if (flowPps + flowBps === 0) return edge
  return {...edge, telemetryEligible: true, flowPps, flowBps,
    flowPpsAb: ppsAb ?? 0, flowPpsBa: ppsBa ?? 0,
    flowBpsAb: (octetsAb ?? 0) * 8, flowBpsBa: (octetsBa ?? 0) * 8}
}

/** Owns only the open page. An unsuccessful refresh clears rates, never geometry. */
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
    let rates = null
    try {
      const result = await worldJsonParams("/topology/snapshot/latest", this.params, {
        signal: request.signal, csrfToken: this.csrfToken,
      })
      if (result.layout_version === this.params.layout_version && result.generation === Number(this.params.generation) &&
          result.level_id === this.level && result.revision === this.revision &&
          Array.isArray(result.rates) && result.rates.length <= 256 && result.rates.every(validRow)) {
        rates = result.rates
      }
    } catch {
      // This includes older replicas that return Arrow for an overlay request.
    } finally {
      if (this.request === request) {
        this.request = null
        this.renderer.setSceneTraffic(rates)
      }
    }
  }

  cancel() {
    this.request?.abort()
    this.request = null
  }
}
