import assert from "node:assert/strict"
import test from "node:test"

import {initialVariables, sampleRows} from "../harness/mobile-data.js"
import {colourOf, mapLayers, pointRadius, prepareMap, sheetFor, startView} from "../harness/mobile-map.js"
import {drawContent, panelContent} from "../harness/mobile-panels.js"

const SITES = [
  {name: "SITE01", region: "east", longitude: "10.0", latitude: 50, status: "up", aps: 16, uid: "sr:1"},
  {name: "SITE02", region: "east", longitude: 10.1, latitude: 50.1, status: "down", aps: "9", uid: null},
  {name: "SITE03", region: "west", longitude: -100, latitude: 40, status: "new", aps: null, uid: "sr:3"},
  {name: "SITE04", region: "west", longitude: null, latitude: 40, status: "up", aps: 4, uid: "sr:4"},
]
const POINTS = {
  id: "sites",
  type: "scatterplot",
  frame: "sites",
  position: ["longitude", "latitude"],
  fill_color_field: "status",
  fill_color_map: {up: "ok", down: {light: "#010203", dark: "#0a0b0c"}},
}

const context = (extra = {}) => ({frames: [{id: "sites", results: SITES}], variables: {}, manifest: {}, ...extra})
const prepare = (layer, extra) => prepareMap({layers: [{...POINTS, ...layer}]}, context(extra))
const names = ([{items}]) => items.map((item) => item.row.name)

test("rows without a usable position are left out and counted", () => {
  const prepared = prepare({})
  assert.deepEqual(names(prepared), ["SITE01", "SITE02", "SITE03"])
  assert.deepEqual(prepared[0].items[0].position, [10, 50])
  assert.match(prepared[0].notes.join(), /1 rows are left out/)
})

test("where filters by a value or a variable; an empty variable filters nothing", () => {
  assert.deepEqual(names(prepare({where: {region: "west"}})), ["SITE03"])
  assert.deepEqual(names(prepare({where: {region: "$region"}}, {variables: {region: "east"}})), ["SITE01", "SITE02"])
  assert.equal(names(prepare({where: {region: "$region"}}, {variables: {region: ""}})).length, 3)
})

test("a variable starts with its default, then its first option; an empty default means no filter", () => {
  const start = (variable) => initialVariables({variables: {region: variable}}).region
  assert.equal(start({options: ["east", "west"], default: "west"}), "west")
  assert.equal(start({options: ["east", "west"]}), "east")
  assert.equal(start({options: ["east", "west"], default: ""}), "")
  assert.equal(start({options: "east"}), "east")
  assert.equal(start(null), "")
})

test("a filter on a field the sample lacks does not empty the map", () => {
  const prepared = prepare({where: {country: "XX"}})
  assert.equal(names(prepared).length, 3)
  assert.match(prepared[0].notes.join(), /no "country"/)
})

test("rows above the frame's limit are cut, and the map says so", () => {
  const prepared = prepare({}, {manifest: {data_frames: [{id: "sites", limit: 2}]}})
  assert.deepEqual(names(prepared), ["SITE01", "SITE02"])
  assert.match(prepared[0].notes.join(), /Not all rows are shown/)
})

test("near points join into a cluster with sums until the map is zoomed in", () => {
  const prepared = prepare({cluster: {aggregate_fields: ["aps"], disable_at_zoom: 9}})
  const at = (zoom) => mapLayers(prepared, {zoom, theme: "light"})

  const [points, labels] = at(2)
  const [cluster, single] = points.props.data
  assert.equal(cluster.count, 2)
  assert.deepEqual(cluster.sums, {aps: 25})
  assert.ok(cluster.position[0] > 10 && cluster.position[0] < 10.1)
  assert.equal(single.row.name, "SITE03")
  assert.equal(labels.props.getText(cluster), "2\n25")

  assert.equal(at(8.9)[0].props.data.length, 3, "far enough apart at zoom 8")
  assert.equal(at(9).length, 1, "no cluster labels once clusters are off")
})

test("a layer is drawn only between its zoom limits", () => {
  const prepared = prepare({min_zoom: 3, max_zoom: 6})
  const count = (zoom) => mapLayers(prepared, {zoom, theme: "light"}).length
  assert.deepEqual([2.9, 3, 6, 6.1].map(count), [0, 1, 1, 0])
})

test("colour by value follows the theme and falls back for other values", () => {
  const [light, dark] = ["light", "dark"].map((theme) => colourOf(POINTS, "fill_color", theme))
  assert.deepEqual(light({status: "down"}), [1, 2, 3])
  assert.deepEqual(dark({status: "down"}), [10, 11, 12])
  const unknown = colourOf({fill_color: "unknown"}, "fill_color", "light")()
  assert.deepEqual(light({status: "constructor"}), unknown)
  const withDefault = colourOf({...POINTS, default_fill_color: "critical"}, "fill_color", "light")
  assert.notDeepEqual(withDefault({status: "other"}), unknown)
})

test("radius by number: square root, scale and limits", () => {
  const radius = (value, layer) => pointRadius({radius_field: "aps", ...layer}, {aps: value})
  assert.equal(radius("100"), 10)
  assert.equal(radius(100, {radius_scale: 2}), 20)
  assert.equal(radius(12, {radius_sqrt: false}), 12)
  assert.equal(radius(1e6), 24)
  assert.equal(radius(-9), 5)
  assert.equal(radius(null, {radius_min: 3}), 3)
})

test("lines and arcs need both ends and draw in one colour", () => {
  const link = {a_lng: 1, a_lat: 2, b_lng: 3, b_lat: 4}
  const layers = ["line", "arc"].map((type) => ({
    id: type, type, frame: "links", source_position: ["a_lng", "a_lat"], target_position: ["b_lng", "b_lat"], color: "warning",
  }))
  const prepared = prepareMap({layers}, context({frames: [{id: "links", results: [link, {...link, b_lat: null}]}]}))
  const [line, arc] = mapLayers(prepared, {zoom: 1, theme: "dark"})
  for (const {props} of [line, arc]) {
    assert.equal(props.data.length, 1)
    assert.deepEqual([props.getSourcePosition(props.data[0]), props.getTargetPosition(props.data[0])], [[1, 2], [3, 4]])
  }
  assert.deepEqual(arc.props.getSourceColor(arc.props.data[0]), arc.props.getTargetColor(arc.props.data[0]))
})

test("the map starts with every point in view, or at the panel's own view", () => {
  const size = {width: 340, height: 340}
  const fitted = startView({}, prepare({}), size)
  assert.ok(Math.abs(fitted.longitude - -44.95) < 0.01)
  // 110.1 degrees over the 260 pixels between the margins.
  assert.ok(Math.abs(fitted.zoom - Math.log2(260 / ((110.1 / 360) * 512))) < 0.001)
  assert.ok(startView({}, prepare({where: {name: "SITE01"}}), size).zoom <= 10, "one point is not zoomed in fully")

  const view = {longitude: 1, latitude: 2, zoom: 3}
  assert.deepEqual(startView({fit: false, view}, prepare({}), size), view)
  assert.ok(Number.isFinite(startView({}, prepare({where: {name: "none"}}), size).zoom), "a map without points")
})

test("a tap shows the sheet, a link only when the row has a target, and sums for a cluster", () => {
  const layer = {...POINTS, sheet: {title_field: "name", fields: ["aps"], link: {type: "device", field: "uid"}}}
  assert.deepEqual(sheetFor(layer, {row: SITES[0]}), {
    title: "SITE01", fields: [{label: "Aps", text: "16"}], link: {type: "device", target: "sr:1"},
  })
  assert.equal(sheetFor(layer, {row: SITES[1]}).link, null)
  assert.equal(sheetFor(POINTS, {row: SITES[0]}), null)
  assert.deepEqual(sheetFor(POINTS, {count: 2, sums: {aps: 25}}).fields, [{label: "Aps", text: "25"}])
})

test("panels show the bound field, aggregated as in the web editor", () => {
  const value = (visual_type, data_binding) =>
    panelContent({visual_type, data_binding, display_config: {unit: "APs"}}, SITES).text
  assert.equal(value("stat", {value_field: "aps"}), "29 APs")
  assert.equal(value("stat", {value_field: "aps", aggregate: "max"}), "16 APs")
  assert.equal(value("count", {value_field: "aps"}), "4 APs")
  assert.equal(value("count", {}), "4 APs")
  assert.equal(value("stat", {aggregate: "count"}), "4 APs")

  const list = panelContent({visual_type: "status_list", data_binding: {label_field: "name"}}, SITES)
  assert.deepEqual(list.items[1], {label: "SITE02", text: "down"})
  const table = panelContent({visual_type: "table", display_config: {table_columns: [{field: "name", label: "Site"}]}}, SITES)
  assert.deepEqual([table.columns, table.rows[0]], [["Site"], {cells: [{text: "SITE01", severity: null}], sheet: null}])
})

test("a map without points starts at its own view, and a tiny map still has a zoom", () => {
  const view = {longitude: 1, latitude: 2, zoom: 3}
  assert.deepEqual(startView({view}, prepare({where: {name: "none"}}), {width: 340, height: 340}), view)
  for (const size of [{width: 0, height: 0}, {width: 60, height: 300}]) {
    assert.ok(Number.isFinite(startView({}, prepare({}), size).zoom), JSON.stringify(size))
  }
})

test("a panel without a bound field aggregates the field it shows, and a line without numbers has no data", () => {
  const rows = [{name: "SITE01", aps: 3}, {name: "SITE02", aps: 7}]
  assert.equal(panelContent({visual_type: "stat", data_binding: {aggregate: "avg"}}, rows).text, "5")
  assert.equal(panelContent({visual_type: "stat", data_binding: {aggregate: "max"}}, rows).text, "7")
  assert.equal(panelContent({visual_type: "line"}, [{name: "SITE01", aps: null}]).kind, "empty")
})

test("an empty cell matches no filter value, and a sample row that is not an object is skipped", () => {
  const frames = [{id: "sites", results: [...SITES, null, "SITE05"]}]
  const filtered = (where) => sampleRows({frame: "sites", where}, {frames, variables: {}, manifest: {}}).rows
  assert.deepEqual(filtered({uid: "null"}), [])
  assert.deepEqual(filtered({region: "west"}).map((row) => row.name), ["SITE03", "SITE04"])
})

test("dotted fields reach into nested rows, and a literal key with a dot wins", () => {
  const nested = [
    {name: "SITE11", metadata: {site: "north", longitude: 20, latitude: 45, status: "up", aps: 4}},
    {name: "SITE12", metadata: {site: "south", longitude: 21, latitude: 46, status: "down", aps: 9}},
    {name: "SITE13", metadata: {site: "north"}},
    {name: "SITE14", "metadata.site": "north", metadata: {site: "south", longitude: 22, latitude: 47}},
  ]
  const layer = {
    ...POINTS,
    position: ["metadata.longitude", "metadata.latitude"],
    fill_color_field: "metadata.status",
    radius_field: "metadata.aps",
    radius_sqrt: false,
    sheet: {title_field: "name", fields: ["metadata.site"]},
  }
  const prepared = prepareMap({layers: [{...layer, where: {"metadata.site": "north"}}]}, context({frames: [{id: "sites", results: nested}]}))
  assert.deepEqual(names(prepared), ["SITE11", "SITE14"])
  assert.doesNotMatch(prepared[0].notes.join(), /no "metadata.site"/)
  assert.match(prepared[0].notes.join(), /1 rows are left out/)
  assert.deepEqual(prepared[0].items[0].position, [20, 45])
  assert.deepEqual(colourOf(layer, "fill_color", "light")(nested[0]), [0x0a, 0x70, 0x43])
  assert.equal(pointRadius(layer, nested[1]), 9)
  assert.deepEqual(sheetFor(layer, prepared[0].items[1]).fields, [{label: "Metadata site", text: "north"}])
  assert.equal(panelContent({visual_type: "stat", data_binding: {value_field: "metadata.aps"}}, nested).text, "13")
})

test("kpi_grid and multi-series line panels render from rows", () => {
  const rows = [
    {bucket: "2026-06-12T10:00:00Z", a: 10, b: 4},
    {bucket: "2026-06-12T11:00:00Z", a: 20, b: 8},
  ]

  const kpi = panelContent({
    visual_type: "kpi_grid",
    display_config: {
      kpi_items: [
        {field: "a", label: "Metric A", unit: "ms", aggregate: "avg", caption: "Average"},
        {field: "b", label: "Metric B", aggregate: "max"},
      ],
    },
  }, rows)
  assert.deepEqual(kpi, {
    kind: "kpi_grid",
    items: [
      {label: "Metric A", text: "15 ms", caption: "Average", severity: null},
      {label: "Metric B", text: "8", caption: null, severity: null},
    ],
  })

  const multi = panelContent({
    visual_type: "line",
    data_binding: {time_field: "bucket", series_fields: [{field: "a", label: "A"}, {field: "b"}]},
    display_config: {unit: "ms"},
  }, rows)
  assert.deepEqual(multi, {
    kind: "line",
    unit: "ms",
    series: [
      {name: "A", points: [10, 20]},
      {name: "B", points: [4, 8]},
    ],
    thresholds: [],
  })

  const gapped = panelContent({
    visual_type: "line",
    data_binding: {time_field: "bucket", series_fields: [{field: "a", label: "A"}, {field: "b", label: "B"}, {field: "c", label: "C"}]},
  }, [
    {bucket: "2026-06-12T10:00:00Z", a: 10, b: null, c: null},
    {bucket: "2026-06-12T11:00:00Z", a: 20, b: 8, c: null},
    {bucket: "2026-06-12T12:00:00Z", a: 30, b: 9, c: null},
  ])
  assert.deepEqual(gapped.series, [
    {name: "A", points: [10, 20, 30]},
    {name: "B", points: [null, 8, 9]},
    {name: "C", points: [null, null, null]},
  ])

  const descending = panelContent({
    visual_type: "line",
    data_binding: {time_field: "bucket", series_fields: [{field: "a", label: "A"}, {field: "b", label: "B"}]},
  }, [
    {bucket: "2026-06-12T12:00:00Z", a: 30, b: 9},
    {bucket: "2026-06-12T11:00:00Z", a: 20, b: 8},
    {bucket: "2026-06-12T10:00:00Z", a: 10},
  ])
  assert.deepEqual(descending.series, [
    {name: "A", points: [10, 20, 30]},
    {name: "B", points: [null, 8, 9]},
  ])

  const untimed = panelContent({
    visual_type: "area",
    data_binding: {time_field: "bucket", series_fields: [{field: "a", label: "A"}, {field: "b", label: "B"}]},
  }, [
    {bucket: "2026-06-12T10:00:00Z", a: 10, b: 4},
    {bucket: "late", a: 15, b: 6},
    {bucket: "2026-06-12T11:00:00Z", a: 20, b: 8},
  ])
  assert.deepEqual(untimed.series, [
    {name: "A", points: [10, 20]},
    {name: "B", points: [4, 8]},
  ])
})

test("stat and count panels take their tone from thresholds", () => {
  const rows = [{down_count: 2}, {down_count: 4}]
  const band = {direction: "lower_is_better", warning: 1, critical: 5}
  const stat = panelContent({visual_type: "stat", data_binding: {value_field: "down_count"}, display_config: {thresholds: band}}, rows)
  assert.deepEqual(stat, {kind: "value", text: "6", severity: "critical"})
  const count = panelContent({visual_type: "count", display_config: {thresholds: [{value: 3, tone: "warning"}]}}, rows)
  assert.deepEqual(count, {kind: "value", text: "2", severity: null})
  const plain = panelContent({visual_type: "stat", data_binding: {value_field: "down_count"}}, rows)
  assert.equal(plain.severity, null)
})

test("threshold bands colour KPI values and chart thresholds become reference lines", () => {
  const rows = [
    {bucket: "2026-06-12T10:00:00Z", name: "SITE01", ap_count: 16, down_count: 0},
    {bucket: "2026-06-12T11:00:00Z", name: "SITE02", ap_count: 9, down_count: 2},
    {bucket: "2026-06-12T12:00:00Z", name: "SITE03", ap_count: 4, down_count: 6},
  ]
  const lowerIsBetter = {direction: "lower_is_better", warning: 1, critical: 5}
  const kpi = panelContent({
    visual_type: "kpi_grid",
    display_config: {
      kpi_items: [
        {field: "down_count", label: "Down now", aggregate: "min", thresholds: lowerIsBetter},
        {field: "down_count", label: "Down peak", aggregate: "max", thresholds: lowerIsBetter},
        {field: "down_count", label: "Down mid", aggregate: "avg", thresholds: lowerIsBetter},
        {field: "ap_count", label: "APs", aggregate: "min", thresholds: {direction: "higher_is_better", warning: 10, critical: 5}},
      ],
    },
  }, rows)
  assert.deepEqual(kpi.items.map((item) => item.severity), ["ok", "critical", "warning", "critical"])

  const rules = [{value: 1, tone: "warning", label: "Warning"}, {value: 5, tone: "error", label: "Critical"}]
  const line = panelContent({
    visual_type: "line",
    data_binding: {time_field: "bucket", series_fields: [{field: "ap_count"}, {field: "down_count"}]},
    display_config: {thresholds: rules},
  }, rows)
  assert.deepEqual(line.thresholds, [
    {value: 1, severity: "warning", label: "Warning"},
    {value: 5, severity: "critical", label: "Critical"},
  ])

  const bars = panelContent({
    visual_type: "bar",
    data_binding: {label_field: "name", value_field: "down_count"},
    display_config: {thresholds: rules},
  }, rows)
  assert.deepEqual(bars.items.map((item) => [item.label, item.severity]), [["SITE01", null], ["SITE02", "warning"], ["SITE03", "critical"]])
  assert.deepEqual(bars.thresholds.map((entry) => entry.value), [1, 5])
})

test("table rows carry column threshold tones and the panel's detail sheet", () => {
  const rows = [
    {site_code: "S01", name: "SITE01", status: "up", ap_count: 16, down_count: 0, device_uid: "sr:device:example-1"},
    {site_code: "S02", name: "SITE02", status: "down", ap_count: 9, down_count: 7, device_uid: null},
  ]
  const table = panelContent({
    visual_type: "table",
    display_config: {
      table_columns: [
        {field: "name", label: "Site"},
        {field: "down_count", label: "Down", thresholds: {direction: "lower_is_better", warning: 1, critical: 5}},
      ],
    },
    sheet: {title_field: "name", fields: ["site_code", "ap_count"], link: {type: "device", field: "device_uid"}},
  }, rows)
  assert.deepEqual(table.rows[0].cells, [{text: "SITE01", severity: null}, {text: "0", severity: "ok"}])
  assert.equal(table.rows[1].cells[1].severity, "critical")
  assert.deepEqual(table.rows[0].sheet, {
    title: "SITE01",
    fields: [{label: "Site code", text: "S01"}, {label: "Ap count", text: "16"}],
    link: {type: "device", target: "sr:device:example-1"},
  })
  assert.equal(table.rows[1].sheet.link, null)
})

function withFakeDom(fn) {
  const createNode = (tag, namespaceURI = null) => ({
    tag,
    namespaceURI,
    attributes: {},
    children: [],
    setAttribute(name, value) {
      this.attributes[name] = value
    },
    append(...nodes) {
      this.children.push(...nodes)
    },
  })
  const previous = globalThis.document
  globalThis.document = {
    createElement: (tag) => createNode(tag),
    createElementNS: (ns, tag) => createNode(tag, ns),
  }
  try {
    return fn()
  } finally {
    if (previous === undefined) delete globalThis.document
    else globalThis.document = previous
  }
}

const findAll = (node, tag) => {
  if (!node || typeof node !== "object") return []
  const matches = node.tag === tag ? [node] : []
  return matches.concat((node.children || []).flatMap((child) => findAll(child, tag)))
}

test("line preview preserves all-null configured series order, color, and legend", () => {
  const panel = {
    visual_type: "line",
    data_binding: {
      time_field: "bucket",
      series_fields: [{field: "a", label: "A"}, {field: "b", label: "B"}],
    },
  }
  const content = panelContent(panel, [
    {bucket: "2026-06-12T10:00:00Z", a: null, b: null},
    {bucket: "2026-06-12T11:00:00Z", a: null, b: 8},
  ])
  assert.deepEqual(content, {
    kind: "line",
    unit: undefined,
    series: [
      {name: "A", points: [null, null]},
      {name: "B", points: [null, 8]},
    ],
    thresholds: [],
  })

  const empty = panelContent(panel, [
    {bucket: "2026-06-12T10:00:00Z", a: null, b: null},
    {bucket: "2026-06-12T11:00:00Z", a: null, b: null},
  ])
  assert.deepEqual(empty, {kind: "empty"})

  const root = withFakeDom(() => drawContent(content))
  const circles = findAll(root, "circle")
  const polylines = findAll(root, "polyline")
  assert.equal(polylines.length, 0)
  assert.equal(circles.length, 1)
  assert.deepEqual(circles[0].attributes, {cx: "100", cy: "0", r: "1.5", style: "fill: #0ea5e9"})

  const legend = findAll(root, "ul")[0]
  assert.ok(legend, "legend should stay visible when an earlier series is all-null")
  const items = findAll(legend, "li")
  assert.equal(items.length, 2)
  assert.equal(items[0].children[1], "A")
  assert.equal(items[0].children[0].attributes.style, "background: var(--brand)")
  assert.equal(items[1].children[1], "B")
  assert.equal(items[1].children[0].attributes.style, "background: #0ea5e9")
})

test("line preview draws circles for isolated finite samples and polylines only for runs", () => {
  const cases = [
    {points: [8], circles: [{cx: "0", cy: "0"}], polylines: 0},
    {points: [null, 8, null], circles: [{cx: "50", cy: "0"}], polylines: 0},
    {points: [8, null], circles: [{cx: "0", cy: "0"}], polylines: 0},
    {points: [1, null, 8, Number.NaN, 2, 4], circles: [{cx: "0", cy: "35"}, {cx: "40", cy: "0"}], polylines: 1},
  ]

  for (const {points, circles: expectedCircles, polylines: expectedPolylines} of cases) {
    const root = withFakeDom(() => drawContent({kind: "line", series: [{name: "S", points}], thresholds: []}))
    const circles = findAll(root, "circle")
    const polylines = findAll(root, "polyline")
    assert.equal(circles.length, expectedCircles.length, JSON.stringify(points))
    expectedCircles.forEach((coords, index) => {
      assert.equal(circles[index].attributes.cx, coords.cx, JSON.stringify(points))
      assert.equal(circles[index].attributes.cy, coords.cy, JSON.stringify(points))
      assert.ok(Number(circles[index].attributes.r) > 0)
      assert.equal(circles[index].attributes.style, "fill: var(--brand)")
    })
    assert.equal(polylines.length, expectedPolylines, JSON.stringify(points))
    for (const line of polylines) {
      assert.ok(line.attributes.points.split(" ").length >= 2, "polyline must have at least 2 points")
    }
  }
})
