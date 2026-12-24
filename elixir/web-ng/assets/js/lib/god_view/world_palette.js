import {GOD_VIEW_ADDITIVE_BLEND, GOD_VIEW_ALPHA_BLEND} from "./gpu_parameters"

// Colors of the tiled topology map, one set per theme. The dark set glows on
// a near-black canvas; the light set needs darker ink and denser strokes to
// keep the same contrast on a near-white one.
const DARK = {
  label: [220, 232, 242, 240],
  outage: [255, 42, 122, 240],
  degraded: [255, 154, 0, 240],
  healthy: [0, 230, 118, 240],
  unknownSeverity: [148, 163, 184, 240],
  external: [56, 189, 248, 240],
  available: [65, 195, 156, 240],
  unavailable: [245, 117, 88, 240],
  unknown: [120, 132, 151, 230],
  deviceFill: [232, 242, 237, 255],
  aggregateRing: [210, 226, 240, 230],
  glowAlpha: 35,
  staleEdge: [148, 163, 184],
  edge: {rgb: [55, 175, 124], mantleAlpha: 70, crustAlpha: 135},
  externalEdge: {rgb: [56, 189, 248], mantleAlpha: 75, crustAlpha: 180},
  unknownEdge: {rgb: [120, 132, 151], mantleAlpha: 30, crustAlpha: 100},
  packetCyan: [73, 231, 255, 255],
  packetMagenta: [244, 114, 255, 255],
  packetBlend: GOD_VIEW_ADDITIVE_BLEND,
}

const LIGHT = {
  label: [11, 23, 32, 240],
  outage: [220, 38, 38, 255],
  degraded: [217, 119, 6, 255],
  healthy: [5, 150, 105, 255],
  unknownSeverity: [100, 116, 139, 240],
  external: [2, 132, 199, 240],
  available: [5, 150, 105, 240],
  unavailable: [220, 60, 40, 240],
  unknown: [100, 116, 139, 230],
  deviceFill: [255, 255, 255, 255],
  aggregateRing: [51, 65, 85, 230],
  glowAlpha: 45,
  staleEdge: [100, 116, 139],
  edge: {rgb: [11, 130, 77], mantleAlpha: 45, crustAlpha: 220},
  externalEdge: {rgb: [2, 132, 199], mantleAlpha: 50, crustAlpha: 230},
  unknownEdge: {rgb: [100, 116, 139], mantleAlpha: 30, crustAlpha: 150},
  // Additive blending adds light, which vanishes on a light canvas.
  packetCyan: [7, 107, 62, 255],
  packetMagenta: [88, 28, 135, 255],
  packetBlend: GOD_VIEW_ALPHA_BLEND,
}

export function worldPalette(theme) {
  return theme === "light" ? LIGHT : DARK
}
