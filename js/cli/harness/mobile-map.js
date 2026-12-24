// Turns a map panel and its sample rows into deck.gl layer properties, with the
// rules the phone apps follow. No deck.gl import here: the page creates the
// layers, so this module can be tested without a browser.

import {fieldValue, readableName, readableValue, sampleRows, toNumber} from "./mobile-data.js"

// The named colours and surfaces of the phone apps.
export const PALETTE = {
  light: {
    ok: "#0a7043", warning: "#8a5300", critical: "#c23b42", unknown: "#5d6977",
    brand: "#076b3e", ink: "#0b1720", muted: "#5d6977", surface: "#fcfdfd",
  },
  dark: {
    ok: "#74dfa6", warning: "#f1ca78", critical: "#f2666b", unknown: "#aab8b2",
    brand: "#3ecf87", ink: "#edf5f1", muted: "#aab8b2", surface: "#10191d",
  },
}

const TILE_SIZE = 512
const MAX_LATITUDE = 85.051129
const MAX_FIT_ZOOM = 10
const FIT_PADDING = 40
const WORLD_VIEW = {longitude: 0, latitude: 20, zoom: 0}

/** Rows with their positions, once per change of the view, the frames or the variables. */
export function prepareMap(panel, context) {
  return panel.layers.map((layer) => {
    const {rows, notes} = sampleRows(layer, context)
    const items = rows.map((row) => placeRow(layer, row)).filter(Boolean)
    if (items.length < rows.length) {
      notes.push(`${rows.length - items.length} rows are left out because they have no position.`)
    }
    return {layer, items, notes, clusters: new Map()}
  })
}

function placeRow(layer, row) {
  if (layer.position) {
    const position = readPosition(layer.position, row)
    return position && {row, position}
  }
  const source = readPosition(layer.source_position, row)
  const target = readPosition(layer.target_position, row)
  return source && target && {row, position: source, target}
}

function readPosition(fields, row) {
  const [longitude, latitude] = fields.map((field) => toNumber(fieldValue(row, field)))
  if (longitude === null || latitude === null) return null
  return Math.abs(longitude) <= 180 && Math.abs(latitude) <= 90 ? [longitude, latitude] : null
}

/** `{type, props}` for every deck.gl layer to draw at this zoom. */
export function mapLayers(prepared, {zoom, theme}) {
  return prepared
    .filter(({layer}) => zoom >= (layer.min_zoom ?? 0) && zoom <= (layer.max_zoom ?? 22))
    .flatMap((entry) => {
      switch (entry.layer.type) {
        case "scatterplot": return pointLayers(entry, zoom, theme)
        case "text": return [textLayer(entry, theme)]
        default: return [lineLayer(entry, theme)]
      }
    })
}

function pointLayers(entry, zoom, theme) {
  const {layer} = entry
  const data = clustersAt(entry, zoom)
  const fill = colourOf(layer, "fill_color", theme)
  const clusterFill = colour(layer.cluster?.fill_color ?? "brand", theme)
  const surface = colour("surface", theme)
  const layers = [{
    type: "scatterplot",
    props: {
      id: layer.id,
      data,
      pickable: true,
      stroked: true,
      radiusUnits: "pixels",
      lineWidthUnits: "pixels",
      getLineWidth: 1,
      getLineColor: surface,
      getPosition: (item) => item.position,
      getRadius: (item) => (item.count ? clusterRadius(item.count) : pointRadius(layer, item.row)),
      getFillColor: (item) => (item.count ? clusterFill : fill(item.row)),
      updateTriggers: {getFillColor: theme, getLineColor: theme},
    },
  }]
  const clusters = data.filter((item) => item.count)
  if (clusters.length > 0) {
    layers.push({
      type: "text",
      props: {
        id: `${layer.id}:clusters`,
        data: clusters,
        getPosition: (item) => item.position,
        getText: clusterText,
        getSize: 12,
        getColor: surface,
        fontWeight: 600,
        characterSet: "auto",
        updateTriggers: {getColor: theme},
      },
    })
  }
  return layers
}

function textLayer({layer, items}, theme) {
  const fill = colourOf(layer, "color", theme, "ink")
  return {
    type: "text",
    props: {
      id: layer.id,
      data: items,
      pickable: true,
      getPosition: (item) => item.position,
      getText: (item) => String(fieldValue(item.row, layer.text_field) ?? ""),
      getSize: layer.size ?? 12,
      getColor: (item) => fill(item.row),
      characterSet: "auto",
      updateTriggers: {getColor: theme},
    },
  }
}

function lineLayer({layer, items}, theme) {
  const fill = colourOf(layer, "color", theme)
  const getColor = (item) => fill(item.row)
  const shared = {
    id: layer.id,
    data: items,
    pickable: true,
    widthUnits: "pixels",
    getSourcePosition: (item) => item.position,
    getTargetPosition: (item) => item.target,
    getWidth: layer.width ?? 2,
  }
  if (layer.type === "line") return {type: "line", props: {...shared, getColor, updateTriggers: {getColor: theme}}}
  return {
    type: "arc",
    props: {
      ...shared,
      getSourceColor: getColor,
      getTargetColor: getColor,
      // deck.gl arcs rise towards the viewer. Tilted by 90 degrees they curve on the flat map.
      getTilt: 90,
      getHeight: 0.5,
      updateTriggers: {getSourceColor: theme, getTargetColor: theme},
    },
  }
}

export function pointRadius(layer, row) {
  if (!layer.radius_field) return layer.radius ?? 5
  const value = Math.max(toNumber(fieldValue(row, layer.radius_field)) ?? 0, 0)
  const size = (layer.radius_sqrt === false ? value : Math.sqrt(value)) * (layer.radius_scale ?? 1)
  return Math.min(Math.max(size, layer.radius_min ?? 5), layer.radius_max ?? 24)
}

function clusterRadius(count) {
  return Math.min(14 + Math.sqrt(count) * 2, 32)
}

function clusterText({count, sums}) {
  return [count, ...Object.values(sums)].map((value) => readableValue(value)).join("\n")
}

/** `(row) => [r, g, b]` for the colour `key` of a layer. */
export function colourOf(layer, key, theme, fallback = "brand") {
  const field = layer[`${key}_field`]
  if (!field) {
    const fixed = colour(layer[key] ?? fallback, theme)
    return () => fixed
  }
  const byValue = layer[`${key}_map`]
  const unmapped = layer[`default_${key}`] ?? "unknown"
  return (row) => {
    const value = String(fieldValue(row, field))
    return colour(Object.hasOwn(byValue, value) ? byValue[value] : unmapped, theme)
  }
}

function colour(literal, theme) {
  const hex = typeof literal === "string" ? PALETTE[theme][literal] : literal[theme]
  return [1, 3, 5].map((start) => parseInt(hex.slice(start, start + 2), 16))
}

/** The points of a layer, with neighbours joined into clusters while the map is zoomed out. */
function clustersAt(entry, zoom) {
  const {layer, items, clusters} = entry
  if (!layer.cluster || zoom >= (layer.cluster.disable_at_zoom ?? 7)) return items
  // Whole zoom levels only, so that groups do not reshuffle during a pinch.
  const level = Math.floor(zoom)
  if (!clusters.has(level)) clusters.set(level, joinPoints(items, level, layer.cluster))
  return clusters.get(level)
}

function joinPoints(items, level, {radius_pixels: cell = 50, aggregate_fields: fields = []}) {
  const groups = new Map()
  for (const item of items) {
    const [x, y] = toWorld(item.position, level)
    const key = `${Math.floor(x / cell)}:${Math.floor(y / cell)}`
    if (groups.has(key)) groups.get(key).push(item)
    else groups.set(key, [item])
  }
  return [...groups.values()].map((members) => {
    if (members.length === 1) return members[0]
    const mean = (axis) => members.reduce((sum, item) => sum + item.position[axis], 0) / members.length
    const sum = (field) => members.reduce((total, item) => total + (toNumber(fieldValue(item.row, field)) ?? 0), 0)
    return {
      count: members.length,
      position: [mean(0), mean(1)],
      sums: Object.fromEntries(fields.map((field) => [field, sum(field)])),
    }
  })
}

/** Where the map starts: all points in view, or the panel's own `view`. */
export function startView(panel, prepared, {width, height}) {
  if (panel.fit === false) return panel.view ?? WORLD_VIEW
  const points = prepared.flatMap(({items}) => items.flatMap((item) => [item.position, item.target].filter(Boolean)))
  if (points.length === 0) return panel.view ?? WORLD_VIEW

  const box = [Infinity, Infinity, -Infinity, -Infinity]
  for (const point of points) {
    const [x, y] = toWorld(point, 0)
    box[0] = Math.min(box[0], x)
    box[1] = Math.min(box[1], y)
    box[2] = Math.max(box[2], x)
    box[3] = Math.max(box[3], y)
  }
  const zoom = Math.log2(Math.min(
    Math.max(width - 2 * FIT_PADDING, 1) / (box[2] - box[0]),
    Math.max(height - 2 * FIT_PADDING, 1) / (box[3] - box[1]),
  ))
  const [longitude, latitude] = fromWorld([(box[0] + box[2]) / 2, (box[1] + box[3]) / 2])
  return {longitude, latitude, zoom: Math.min(Math.max(zoom, 0), MAX_FIT_ZOOM)}
}

/** Web Mercator pixels at a zoom level. */
function toWorld([longitude, latitude], zoom) {
  const size = TILE_SIZE * 2 ** zoom
  const angle = (Math.min(Math.max(latitude, -MAX_LATITUDE), MAX_LATITUDE) * Math.PI) / 180
  return [((longitude + 180) / 360) * size, ((1 - Math.asinh(Math.tan(angle)) / Math.PI) / 2) * size]
}

function fromWorld([x, y]) {
  const latitude = (Math.atan(Math.sinh(Math.PI * (1 - (2 * y) / TILE_SIZE))) * 180) / Math.PI
  return [(x / TILE_SIZE) * 360 - 180, latitude]
}

/** What a tap on `item` shows, or null when the layer has nothing to show. */
export function sheetFor(layer, item) {
  const fields = (row, names) => names.map((name) => ({label: readableName(name), text: readableValue(fieldValue(row, name))}))
  if (item.count) {
    return {title: `${item.count} points`, fields: fields(item.sums, Object.keys(item.sums)), link: null}
  }
  if (!layer.sheet) return null
  const {title_field: title, fields: names = [], link} = layer.sheet
  const target = link && fieldValue(item.row, link.field)
  return {
    title: readableValue(fieldValue(item.row, title)),
    fields: fields(item.row, names),
    link: target ? {type: link.type, target: String(target)} : null,
  }
}
