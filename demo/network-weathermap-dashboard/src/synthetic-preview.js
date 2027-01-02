// Synthetic RFC 5737 multi-map datasets for offline preview, Tour demos, and unit tests.
// Zero real customer data; all IPs use RFC 5737 documentation blocks and example.net domains.

function diurnalFactor(hourFloat, phaseShift = 0) {
  // Smooth realistic 24h traffic curve peaking late morning / mid-afternoon
  const h = (hourFloat + phaseShift + 24) % 24
  const wave1 = Math.sin(((h - 6.5) / 24) * Math.PI * 2)
  const wave2 = 0.35 * Math.sin(((h - 10.0) / 12) * Math.PI * 2)
  const base = 0.62 + 0.34 * wave1 + 0.14 * wave2
  return Math.max(0.18, Math.min(1.28, base))
}

function formatClock(minutesFromMidnight) {
  const m = ((Math.round(minutesFromMidnight) % 1440) + 1440) % 1440
  const hh = String(Math.floor(m / 60)).padStart(2, "0")
  const mm = String(m % 60).padStart(2, "0")
  return `${hh}:${mm}`
}

function buildScenarioTimeline(baseNodes, baseLinks, phaseShift = 0, burstLinkId = null, burstMinute = 715) {
  const bucketCount = 49 // 00:00 to 24:00 in 30-min steps (index 24 = 11:55)
  const frames = []
  const baseDayUtc = Date.UTC(2027, 0, 2, 0, 0, 0)

  for (let i = 0; i < bucketCount; i += 1) {
    const minute = i === 24 ? 715 : i * 30 // index 24 hits 11:55 exactly
    const hourFloat = minute / 60
    const globalScale = diurnalFactor(hourFloat, phaseShift)
    const edges = baseLinks.map((link, idx) => {
      const linkPhase = ((idx % 5) - 2) * 0.45
      const factor = i === 24 ? 1.0 : diurnalFactor(hourFloat, phaseShift + linkPhase) / diurnalFactor(11.92, phaseShift + linkPhase)
      const isBurst = burstLinkId && link.id === burstLinkId && Math.abs(minute - burstMinute) <= 90
      const burstBoost = isBurst && i !== 24 ? 1.15 : 1.0

      const txBps = Math.max(1_000_000, Math.round(link.tx_bps * factor * burstBoost))
      const rxBps = Math.max(1_000_000, Math.round(link.rx_bps * factor * (isBurst ? 1.0 : 1.0)))
      const cap = link.capacity_bps
      const maxPct = cap > 0 ? Math.min(99, Math.round((Math.max(txBps, rxBps) / cap) * 1000) / 10) : 0

      return {
        ...link,
        tx_bps: txBps,
        rx_bps: rxBps,
        utilization_pct: maxPct,
        tx_utilization_pct: cap > 0 ? Math.min(99, Math.round((txBps / cap) * 1000) / 10) : 0,
        rx_utilization_pct: cap > 0 ? Math.min(99, Math.round((rxBps / cap) * 1000) / 10) : 0,
      }
    })

    const totalBps = edges.reduce((acc, e) => acc + e.tx_bps + e.rx_bps, 0)
    frames.push({
      id: `bucket-${i}`,
      timestamp: new Date(baseDayUtc + minute * 60_000).toISOString(),
      clock: formatClock(minute),
      total_bps: totalBps,
      scale: globalScale,
      nodes: baseNodes,
      edges,
    })
  }

  return frames
}

const EU_NODES = [
  {uid: "sr:eu-dub-01", hostname: "dub-core-01.example.net", ip: "192.0.2.11", site_code: "DUB", site_name: "Dublin", latitude: 53.35, longitude: -6.26, is_available: true, alert_count: 0},
  {uid: "sr:eu-lon-01", hostname: "lon-core-01.example.net", ip: "192.0.2.12", site_code: "LON", site_name: "London", latitude: 51.51, longitude: -0.13, is_available: true, alert_count: 0},
  {uid: "sr:eu-ams-01", hostname: "ams-core-01.example.net", ip: "192.0.2.13", site_code: "AMS", site_name: "Amsterdam", latitude: 52.37, longitude: 4.9, is_available: true, alert_count: 0},
  {uid: "sr:eu-sto-01", hostname: "sto-core-01.example.net", ip: "192.0.2.14", site_code: "STO", site_name: "Stockholm", latitude: 59.33, longitude: 18.07, is_available: true, alert_count: 0},
  {uid: "sr:eu-par-01", hostname: "par-core-01.example.net", ip: "192.0.2.15", site_code: "PAR", site_name: "Paris", latitude: 48.86, longitude: 2.35, is_available: true, alert_count: 0},
  {uid: "sr:eu-fra-01", hostname: "fra-core-01.example.net", ip: "192.0.2.16", site_code: "FRA", site_name: "Frankfurt", latitude: 50.11, longitude: 8.68, is_available: true, alert_count: 0},
  {uid: "sr:eu-mil-01", hostname: "mil-core-01.example.net", ip: "192.0.2.17", site_code: "MIL", site_name: "Milan", latitude: 45.46, longitude: 9.19, is_available: true, alert_count: 0},
  {uid: "sr:eu-mad-01", hostname: "mad-core-01.example.net", ip: "192.0.2.18", site_code: "MAD", site_name: "Madrid", latitude: 40.42, longitude: -3.7, is_available: true, alert_count: 0},
]

const EU_LINKS = [
  {id: "dub-lon", source_uid: "sr:eu-dub-01", target_uid: "sr:eu-lon-01", source_if: "et-0/0/1", target_if: "et-0/0/1", capacity_bps: 10_000_000_000, tx_bps: 3_500_000_000, rx_bps: 293_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "lon-ams", source_uid: "sr:eu-lon-01", target_uid: "sr:eu-ams-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 22_000_000_000, rx_bps: 39_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "lon-par", source_uid: "sr:eu-lon-01", target_uid: "sr:eu-par-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 1_800_000_000, rx_bps: 21_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "ams-sto", source_uid: "sr:eu-ams-01", target_uid: "sr:eu-sto-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 40_000_000_000, tx_bps: 1_700_000_000, rx_bps: 8_100_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "ams-fra", source_uid: "sr:eu-ams-01", target_uid: "sr:eu-fra-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 23_000_000_000, rx_bps: 2_100_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "fra-sto", source_uid: "sr:eu-fra-01", target_uid: "sr:eu-sto-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 40_000_000_000, tx_bps: 5_400_000_000, rx_bps: 1_500_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "par-fra", source_uid: "sr:eu-par-01", target_uid: "sr:eu-fra-01", source_if: "et-0/0/2", target_if: "et-0/0/3", capacity_bps: 40_000_000_000, tx_bps: 14_000_000_000, rx_bps: 8_100_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "fra-mil", source_uid: "sr:eu-fra-01", target_uid: "sr:eu-mil-01", source_if: "et-0/0/4", target_if: "et-0/0/1", capacity_bps: 6_000_000_000, tx_bps: 490_000_000, rx_bps: 3_900_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "par-mad", source_uid: "sr:eu-par-01", target_uid: "sr:eu-mad-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 10_000_000_000, tx_bps: 3_800_000_000, rx_bps: 433_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "mil-mad", source_uid: "sr:eu-mil-01", target_uid: "sr:eu-mad-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 10_000_000_000, tx_bps: 1_100_000_000, rx_bps: 1_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
]

const NA_NODES = [
  {uid: "sr:na-sea-01", hostname: "sea-core-01.example.net", ip: "198.51.100.11", site_code: "SEA", site_name: "Seattle", latitude: 47.61, longitude: -122.33, is_available: true, alert_count: 0},
  {uid: "sr:na-sjc-01", hostname: "sjc-core-01.example.net", ip: "198.51.100.12", site_code: "SJC", site_name: "San Jose", latitude: 37.34, longitude: -121.89, is_available: true, alert_count: 0},
  {uid: "sr:na-den-01", hostname: "den-core-01.example.net", ip: "198.51.100.13", site_code: "DEN", site_name: "Denver", latitude: 39.74, longitude: -104.99, is_available: true, alert_count: 0},
  {uid: "sr:na-dfw-01", hostname: "dfw-core-01.example.net", ip: "198.51.100.14", site_code: "DFW", site_name: "Dallas", latitude: 32.78, longitude: -96.8, is_available: true, alert_count: 0},
  {uid: "sr:na-ord-01", hostname: "ord-core-01.example.net", ip: "198.51.100.15", site_code: "ORD", site_name: "Chicago", latitude: 41.88, longitude: -87.63, is_available: true, alert_count: 0},
  {uid: "sr:na-iad-01", hostname: "iad-core-01.example.net", ip: "198.51.100.16", site_code: "IAD", site_name: "Ashburn", latitude: 39.04, longitude: -77.49, is_available: true, alert_count: 0},
  {uid: "sr:na-nyc-01", hostname: "nyc-core-01.example.net", ip: "198.51.100.17", site_code: "NYC", site_name: "New York", latitude: 40.71, longitude: -74.01, is_available: true, alert_count: 0},
  {uid: "sr:na-atl-01", hostname: "atl-core-01.example.net", ip: "198.51.100.18", site_code: "ATL", site_name: "Atlanta", latitude: 33.75, longitude: -84.39, is_available: true, alert_count: 0},
]

const NA_LINKS = [
  {id: "sea-sjc", source_uid: "sr:na-sea-01", target_uid: "sr:na-sjc-01", source_if: "et-0/0/1", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 18_400_000_000, rx_bps: 11_200_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "sea-den", source_uid: "sr:na-sea-01", target_uid: "sr:na-den-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 40_000_000_000, tx_bps: 6_200_000_000, rx_bps: 4_800_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "sjc-den", source_uid: "sr:na-sjc-01", target_uid: "sr:na-den-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 100_000_000_000, tx_bps: 31_000_000_000, rx_bps: 14_500_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "sjc-dfw", source_uid: "sr:na-sjc-01", target_uid: "sr:na-dfw-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 24_000_000_000, rx_bps: 19_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "den-ord", source_uid: "sr:na-den-01", target_uid: "sr:na-ord-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 27_500_000_000, rx_bps: 16_200_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "dfw-ord", source_uid: "sr:na-dfw-01", target_uid: "sr:na-ord-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 40_000_000_000, tx_bps: 9_400_000_000, rx_bps: 12_100_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "dfw-atl", source_uid: "sr:na-dfw-01", target_uid: "sr:na-atl-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 40_000_000_000, tx_bps: 25_600_000_000, rx_bps: 8_200_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "ord-nyc", source_uid: "sr:na-ord-01", target_uid: "sr:na-nyc-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 44_000_000_000, rx_bps: 38_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "ord-iad", source_uid: "sr:na-ord-01", target_uid: "sr:na-iad-01", source_if: "et-0/0/4", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 21_000_000_000, rx_bps: 19_500_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "iad-nyc", source_uid: "sr:na-iad-01", target_uid: "sr:na-nyc-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 100_000_000_000, tx_bps: 56_000_000_000, rx_bps: 41_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "atl-iad", source_uid: "sr:na-atl-01", target_uid: "sr:na-iad-01", source_if: "et-0/0/2", target_if: "et-0/0/3", capacity_bps: 40_000_000_000, tx_bps: 13_800_000_000, rx_bps: 11_400_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
]

const GLOBAL_NODES = [
  {uid: "sr:gl-sjc-01", hostname: "sjc-edge-01.example.net", ip: "203.0.113.11", site_code: "SJC", site_name: "San Jose", latitude: 37.34, longitude: -121.89, is_available: true, alert_count: 0},
  {uid: "sr:gl-nyc-01", hostname: "nyc-edge-01.example.net", ip: "203.0.113.12", site_code: "NYC", site_name: "New York", latitude: 40.71, longitude: -74.01, is_available: true, alert_count: 0},
  {uid: "sr:gl-lon-01", hostname: "lon-edge-01.example.net", ip: "203.0.113.13", site_code: "LON", site_name: "London", latitude: 51.51, longitude: -0.13, is_available: true, alert_count: 0},
  {uid: "sr:gl-fra-01", hostname: "fra-edge-01.example.net", ip: "203.0.113.14", site_code: "FRA", site_name: "Frankfurt", latitude: 50.11, longitude: 8.68, is_available: true, alert_count: 0},
  {uid: "sr:gl-sin-01", hostname: "sin-edge-01.example.net", ip: "203.0.113.15", site_code: "SIN", site_name: "Singapore", latitude: 1.35, longitude: 103.82, is_available: true, alert_count: 0},
  {uid: "sr:gl-tyo-01", hostname: "tyo-edge-01.example.net", ip: "203.0.113.16", site_code: "TYO", site_name: "Tokyo", latitude: 35.68, longitude: 139.69, is_available: true, alert_count: 0},
  {uid: "sr:gl-syd-01", hostname: "syd-edge-01.example.net", ip: "203.0.113.17", site_code: "SYD", site_name: "Sydney", latitude: -33.87, longitude: 151.21, is_available: true, alert_count: 0},
]

const GLOBAL_LINKS = [
  {id: "sjc-nyc", source_uid: "sr:gl-sjc-01", target_uid: "sr:gl-nyc-01", source_if: "et-0/0/1", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 42_000_000_000, rx_bps: 37_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "nyc-lon", source_uid: "sr:gl-nyc-01", target_uid: "sr:gl-lon-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 64_000_000_000, rx_bps: 48_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "lon-fra", source_uid: "sr:gl-lon-01", target_uid: "sr:gl-fra-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 100_000_000_000, tx_bps: 34_000_000_000, rx_bps: 29_000_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "fra-sin", source_uid: "sr:gl-fra-01", target_uid: "sr:gl-sin-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 40_000_000_000, tx_bps: 15_200_000_000, rx_bps: 11_800_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "sin-tyo", source_uid: "sr:gl-sin-01", target_uid: "sr:gl-tyo-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 40_000_000_000, tx_bps: 18_500_000_000, rx_bps: 14_100_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "sin-syd", source_uid: "sr:gl-sin-01", target_uid: "sr:gl-syd-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 20_000_000_000, tx_bps: 6_400_000_000, rx_bps: 5_200_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
  {id: "tyo-syd", source_uid: "sr:gl-tyo-01", target_uid: "sr:gl-syd-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 20_000_000_000, tx_bps: 4_100_000_000, rx_bps: 3_700_000_000, status: "up", errors_per_sec: 0, discards_per_sec: 0},
]

export const SYNTHETIC_SCENARIOS = Object.freeze({
  europe: {
    id: "europe",
    name: "European Backbone",
    caption: "A day of traffic on a NetMap",
    region: "europe",
    defaultIndex: 24,
    frames: buildScenarioTimeline(EU_NODES, EU_LINKS, 0, "fra-mil", 715),
  },
  north_america: {
    id: "north_america",
    name: "North America Core",
    caption: "North America Core Backbone",
    region: "north_america",
    defaultIndex: 24,
    frames: buildScenarioTimeline(NA_NODES, NA_LINKS, -5, "iad-nyc", 715),
  },
  global: {
    id: "global",
    name: "Global Transoceanic Edge",
    caption: "Global Transoceanic Edge",
    region: "global",
    defaultIndex: 24,
    frames: buildScenarioTimeline(GLOBAL_NODES, GLOBAL_LINKS, 3, "nyc-lon", 715),
  },
})

export function getSyntheticScenario(regionOrId) {
  if (regionOrId && SYNTHETIC_SCENARIOS[regionOrId]) {
    return SYNTHETIC_SCENARIOS[regionOrId]
  }
  return SYNTHETIC_SCENARIOS.europe
}
