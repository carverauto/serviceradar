import test from "node:test"
import assert from "node:assert/strict"
import {
  MAX_TOUR_INTERVAL_SECONDS,
  MIN_TOUR_INTERVAL_SECONDS,
  buildSparklineGeometry,
  buildSrqlOverridesForMap,
  buildWeathermapViewModel,
  clampTourInterval,
  computeSiteLabelPositions,
  computeSplitArrowGeometry,
  formatBitrate,
  nextTourIndex,
  normalizeThemeMode,
  normalizeWeathermapConfig,
  parseImportedConfig,
  resolveEffectiveTheme,
  resolveRatePillCollisions,
  utilizationTone,
} from "./src/weathermap.js"
import {REGION_PRESETS, buildCountryPaths, computeViewport} from "./src/world-map.js"
import {getSyntheticScenario} from "./src/synthetic-preview.js"

test("formatBitrate renders NetMap compact units", () => {
  assert.equal(formatBitrate(0), "0")
  assert.equal(formatBitrate(293_000_000), "293M")
  assert.equal(formatBitrate(490_000_000), "490M")
  assert.equal(formatBitrate(1_000_000_000), "1.0G")
  assert.equal(formatBitrate(3_500_000_000), "3.5G")
  assert.equal(formatBitrate(39_000_000_000), "39G")
  assert.equal(formatBitrate(1_200_000_000_000), "1.2T")
})

test("utilizationTone applies configurable warn/crit thresholds and down status", () => {
  assert.equal(utilizationTone(24, 50, 80, "up").band, "healthy")
  assert.equal(utilizationTone(65, 50, 80, "up").band, "warning")
  assert.equal(utilizationTone(85, 50, 80, "up").band, "critical")
  const down = utilizationTone(10, 50, 80, "down")
  assert.equal(down.band, "down")
  assert.equal(down.dashed, true)
})

test("clampTourInterval and nextTourIndex enforce bounds and wrap-around", () => {
  assert.equal(clampTourInterval(1), MIN_TOUR_INTERVAL_SECONDS)
  assert.equal(clampTourInterval(999), MAX_TOUR_INTERVAL_SECONDS)
  assert.equal(clampTourInterval(25), 25)
  assert.equal(nextTourIndex(0, 3, 1), 1)
  assert.equal(nextTourIndex(2, 3, 1), 0)
  assert.equal(nextTourIndex(0, 3, -1), 2)
  assert.equal(nextTourIndex(0, 1, 1), 0)
})

test("normalizeWeathermapConfig seeds from pack settings, deduplicates IDs, and validates JSON import", () => {
  const seeded = normalizeWeathermapConfig(
    {
      devices_srql: "in:devices has_location:true tags.tier:core limit:250",
      tour_enabled: true,
      tour_interval_seconds: 30,
      utilization_warn_pct: 55,
      utilization_crit_pct: 85,
    },
    null,
  )
  assert.equal(seeded.tour_enabled, true)
  assert.equal(seeded.tour_interval_seconds, 30)
  assert.equal(seeded.maps.length, 3)
  assert.equal(seeded.maps[0].devices_query, "in:devices has_location:true tags.tier:core limit:250")
  assert.equal(seeded.maps[0].warn_pct, 55)

  const imported = parseImportedConfig(
    JSON.stringify({
      tour_enabled: true,
      tour_interval_seconds: 45,
      maps: [
        {id: "eu", name: "EU Core", devices_query: "in:devices site_code:(LON,FRA)"},
        {id: "eu", name: "EU Edge", devices_query: "in:devices site_code:(DUB,MAD)"},
      ],
    }),
  )
  assert.equal(imported.maps.length, 2)
  assert.notEqual(imported.maps[0].id, imported.maps[1].id)
  assert.equal(imported.tour_interval_seconds, 45)

  assert.throws(() => parseImportedConfig("{}"), /non-empty maps array/)
})

test("buildSrqlOverridesForMap emits primary query and per-frame SRQL overrides", () => {
  const overrides = buildSrqlOverridesForMap({
    devices_query: "in:devices has_location:true region:eu",
    interfaces_query: "in:interfaces if_oper_status:1",
    metrics_query: "in:snmp_metrics time:last_6h",
  })
  assert.equal(overrides.primaryQuery, "in:devices has_location:true region:eu")
  assert.deepEqual(overrides.frameQueries, {
    devices: "in:devices has_location:true region:eu",
    interfaces: "in:interfaces if_oper_status:1",
    snmp_metrics: "in:snmp_metrics time:last_6h",
  })
})

test("computeSplitArrowGeometry produces opposing directional spearheads and distinct label anchors", () => {
  const geom = computeSplitArrowGeometry({x: 100, y: 200}, {x: 400, y: 200}, 6, 4)
  assert.ok(geom)
  assert.ok(geom.forward.path.startsWith("M") && geom.forward.path.endsWith("Z"))
  assert.ok(geom.reverse.path.startsWith("M") && geom.reverse.path.endsWith("Z"))
  assert.ok(geom.forward.labelX < geom.midX)
  assert.ok(geom.reverse.labelX > geom.midX)
  assert.equal(computeSplitArrowGeometry({x: 100, y: 100}, {x: 104, y: 104}, 5, 5), null)
})

test("buildWeathermapViewModel aggregates live directional links and falls back to synthetic preview", () => {
  const live = buildWeathermapViewModel({
    devices: [
      {uid: "sr:a", hostname: "a.example.net", ip: "192.0.2.1", site_code: "LON", site_name: "London", latitude: 51.51, longitude: -0.13},
      {uid: "sr:b", hostname: "b.example.net", ip: "192.0.2.2", site_code: "AMS", site_name: "Amsterdam", latitude: 52.37, longitude: 4.9},
    ],
    liveEdges: [
      {id: "e1", source_uid: "sr:a", target_uid: "sr:b", tx_bps: 22_000_000_000, rx_bps: 39_000_000_000, capacity_bps: 100_000_000_000, status: "up"},
    ],
    activeMap: {warn_pct: 50, crit_pct: 80},
    syntheticScenario: getSyntheticScenario("europe"),
  })
  assert.equal(live.source, "live")
  assert.equal(live.sites.length, 2)
  assert.equal(live.links.length, 1)
  assert.equal(live.summary.totalBps, 61_000_000_000)

  const preview = buildWeathermapViewModel({
    devices: [],
    liveEdges: [],
    activeMap: {warn_pct: 50, crit_pct: 80},
    syntheticScenario: getSyntheticScenario("europe"),
  })
  assert.equal(preview.source, "preview")
  assert.equal(preview.sites.length, 8)
  assert.equal(preview.links.length, 10)
  assert.equal(preview.timeline.clock, "11:55")
  assert.ok(preview.summary.congestedCount >= 1)

  const spark = buildSparklineGeometry(preview.timeline.series, 184, 28)
  assert.ok(spark.areaPath.startsWith("M") && spark.areaPath.endsWith("Z"))
  assert.equal(spark.points.length, preview.timeline.series.length)
})

test("world vector projection and site label placement cover configured regions", () => {
  const preview = buildWeathermapViewModel({
    devices: [],
    liveEdges: [],
    syntheticScenario: getSyntheticScenario("europe"),
  })
  const vp = computeViewport(preview.sites, REGION_PRESETS.europe.id, 1120, 680)
  const paths = buildCountryPaths(vp)
  assert.ok(paths.length >= 15, `expected European country rings, got ${paths.length}`)

  const projected = new Map(preview.sites.map((s) => [s.site_id, vp.project(s.latitude, s.longitude)]))
  const placements = computeSiteLabelPositions(preview.sites, preview.links, projected)
  assert.equal(placements.size, preview.sites.length)

  const separated = resolveRatePillCollisions([
    {key: "a", x: 200, y: 100, w: 40, h: 20},
    {key: "b", x: 202, y: 102, w: 40, h: 20},
  ])
  const pa = separated.get("a")
  const pb = separated.get("b")
  assert.ok(Math.abs(pa.y - pb.y) >= 20, "overlapping pills should separate cleanly")
})

test("map theme and optional vector basemap settings resolve dark, light, and auto modes", () => {
  assert.equal(normalizeThemeMode("light"), "light")
  assert.equal(normalizeThemeMode("auto"), "auto")
  assert.equal(normalizeThemeMode("invalid", "dark"), "dark")

  assert.equal(resolveEffectiveTheme("dark", "light"), "dark")
  assert.equal(resolveEffectiveTheme("light", "dark"), "light")
  assert.equal(resolveEffectiveTheme("auto", "light"), "light")
  assert.equal(resolveEffectiveTheme("auto", "dark"), "dark")

  const seededLight = normalizeWeathermapConfig({map_theme: "light", show_basemap: false}, null)
  assert.equal(seededLight.map_theme, "light")
  assert.equal(seededLight.show_basemap, false)

  const overridden = normalizeWeathermapConfig(
    {map_theme: "dark", show_basemap: true},
    {map_theme: "auto", show_basemap: false},
  )
  assert.equal(overridden.map_theme, "auto")
  assert.equal(overridden.show_basemap, false)

  assert.notEqual(utilizationTone(20, 50, 80, "up", "dark").fill, utilizationTone(20, 50, 80, "up", "light").fill)
})
