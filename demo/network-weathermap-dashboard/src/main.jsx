import React, {useCallback, useEffect, useMemo, useRef, useState} from "react"
import {
  mountReactDashboard,
  useDashboardApi,
  useDashboardCapability,
  useDashboardNavigation,
  useDashboardPreferences,
  useDashboardSettings,
  useDashboardSrql,
  useDashboardTheme,
  useFrameRows,
} from "@carverauto/serviceradar-dashboard-sdk/react"
import {
  MAP_THEMES,
  PREFERENCE_KEY,
  TOUR_INTERVAL_PRESETS,
  buildSparklineGeometry,
  buildSrqlOverridesForMap,
  buildWeathermapViewModel,
  clampThreshold,
  clampTourInterval,
  computeSiteLabelPositions,
  computeSplitArrowGeometry,
  createDefaultMaps,
  decodeTopologyReplayResponse,
  formatBitrate,
  nextTourIndex,
  normalizeThemeMode,
  normalizeWeathermapConfig,
  parseImportedConfig,
  resolveEffectiveTheme,
  resolveRatePillCollisions,
} from "./weathermap.js"
import {REGION_PRESETS, buildCountryPaths, computeViewport} from "./world-map.js"
import {getSyntheticScenario} from "./synthetic-preview.js"

const CSS = `
.sr-wm-root {
  --wm-bg: radial-gradient(circle at 50% 44%, #111c2c 0%, #0b131e 68%, #070d15 100%);
  --wm-land: #152233;
  --wm-border: #3c5672;
  --wm-grid: rgba(148, 163, 184, 0.08);
  --wm-text: #e6eef7;
  --wm-text-strong: #f8fafc;
  --wm-text-muted: #9fb3c8;
  --wm-caption: #cbd5e1;
  --wm-surface: rgba(12, 20, 31, 0.86);
  --wm-surface-solid: #0e1724;
  --wm-surface-deep: #0a121c;
  --wm-surface-card: rgba(16, 27, 42, 0.65);
  --wm-surface-border: rgba(148, 163, 184, 0.26);
  --wm-btn-bg: rgba(18, 29, 44, 0.8);
  --wm-btn-hover: rgba(30, 48, 72, 0.92);
  --wm-btn-border: rgba(226, 232, 240, 0.28);
  --wm-btn-active-bg: rgba(79, 154, 98, 0.24);
  --wm-btn-active-border: #5bc274;
  --wm-btn-active-text: #dcfce7;
  --wm-pill-bg: #0f1824;
  --wm-pill-border: rgba(226, 232, 240, 0.56);
  --wm-pill-text: #f1f5f9;
  --wm-node-halo: #0b131e;
  --wm-node-core: #0c1522;
  --wm-node-label: #f1f5f9;
  --wm-node-label-stroke: #0b131e;
  --wm-playhead: #ffffff;
  --wm-spark-fill: #4f9a62;
  --wm-spark-stroke: #76c88a;
  --wm-focus: #6ee78b;
  --wm-arrow-stroke: rgba(11, 19, 30, 0.45);
  --wm-backdrop: rgba(4, 8, 14, 0.68);
  color-scheme: dark;
  position: relative;
  width: 100%;
  height: 100%;
  min-height: 640px;
  overflow: hidden;
  background: var(--wm-bg);
  color: var(--wm-text);
  font-family: -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", Roboto, sans-serif;
  user-select: none;
  border-radius: 6px;
}

.sr-wm-root[data-theme="light"] {
  --wm-bg: radial-gradient(circle at 50% 44%, #eef4fa 0%, #e4edf6 70%, #d8e4f0 100%);
  --wm-land: #f9fbfd;
  --wm-border: #8fa6bf;
  --wm-grid: rgba(51, 65, 85, 0.08);
  --wm-text: #0f172a;
  --wm-text-strong: #020617;
  --wm-text-muted: #475569;
  --wm-caption: #334155;
  --wm-surface: rgba(255, 255, 255, 0.92);
  --wm-surface-solid: #ffffff;
  --wm-surface-deep: #f8fafc;
  --wm-surface-card: #f1f5f9;
  --wm-surface-border: rgba(71, 85, 105, 0.28);
  --wm-btn-bg: #ffffff;
  --wm-btn-hover: #f1f5f9;
  --wm-btn-border: rgba(71, 85, 105, 0.36);
  --wm-btn-active-bg: rgba(47, 125, 70, 0.14);
  --wm-btn-active-border: #2f7d46;
  --wm-btn-active-text: #14532d;
  --wm-pill-bg: #ffffff;
  --wm-pill-border: #475569;
  --wm-pill-text: #0f172a;
  --wm-node-halo: #e4edf6;
  --wm-node-core: #ffffff;
  --wm-node-label: #0f172a;
  --wm-node-label-stroke: #f8fafc;
  --wm-playhead: #0f172a;
  --wm-spark-fill: #2f7d46;
  --wm-spark-stroke: #1f6334;
  --wm-focus: #1f6334;
  --wm-arrow-stroke: rgba(255, 255, 255, 0.65);
  --wm-backdrop: rgba(15, 23, 42, 0.45);
  color-scheme: light;
}

.sr-wm-stage {
  position: absolute;
  inset: 0;
  cursor: grab;
  touch-action: none;
}

.sr-wm-stage[data-dragging="true"] {
  cursor: grabbing;
}

.sr-wm-svg {
  width: 100%;
  height: 100%;
  display: block;
}

.sr-wm-country {
  fill: var(--wm-land);
  stroke: var(--wm-border);
  stroke-width: 0.9;
  stroke-linejoin: round;
  vector-effect: non-scaling-stroke;
}

.sr-wm-arrow {
  transition: opacity 120ms ease, filter 120ms ease;
  cursor: pointer;
}

.sr-wm-arrow:hover {
  filter: brightness(1.12);
}

.sr-wm-rate-box {
  fill: var(--wm-pill-bg);
  fill-opacity: 0.95;
  stroke: var(--wm-pill-border);
  stroke-width: 1;
}

.sr-wm-rate-text {
  fill: var(--wm-pill-text);
  font-size: 11px;
  font-weight: 600;
  font-variant-numeric: tabular-nums;
  pointer-events: none;
}

.sr-wm-node-label {
  fill: var(--wm-node-label);
  font-size: 14.5px;
  font-weight: 600;
  letter-spacing: -0.01em;
  paint-order: stroke;
  stroke: var(--wm-node-label-stroke);
  stroke-width: 3.6px;
  stroke-linejoin: round;
  pointer-events: none;
}

.sr-wm-hud-top {
  position: absolute;
  top: 14px;
  right: 14px;
  z-index: 10;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: flex-end;
  gap: 8px;
  pointer-events: none;
}

.sr-wm-hud-group {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  background: var(--wm-surface);
  backdrop-filter: blur(8px);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 4px 6px;
  pointer-events: auto;
}

.sr-wm-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  min-block-size: 28px;
  min-inline-size: 28px;
  padding: 4px 10px;
  border-radius: 4px;
  border: 1px solid var(--wm-btn-border);
  background: var(--wm-btn-bg);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12px;
  font-weight: 500;
  line-height: 1.2;
  cursor: pointer;
  transition: background-color 120ms ease, border-color 120ms ease;
}

.sr-wm-btn:hover {
  background: var(--wm-btn-hover);
}

.sr-wm-btn[aria-pressed="true"] {
  background: var(--wm-btn-active-bg);
  border-color: var(--wm-btn-active-border);
  color: var(--wm-btn-active-text);
}

.sr-wm-btn:focus-visible,
.sr-wm-select:focus-visible,
.sr-wm-input:focus-visible,
.sr-wm-textarea:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 2px;
}

.sr-wm-btn-ghost {
  border-color: transparent;
  background: transparent;
  padding: 4px 6px;
}

.sr-wm-btn-ghost:hover {
  background: rgba(148, 163, 184, 0.18);
  border-color: transparent;
}

.sr-wm-btn-primary {
  background: #2f7d46;
  border-color: #2f7d46;
  color: #ffffff;
}

.sr-wm-btn-primary:hover {
  background: #3b9155;
}

.sr-wm-btn-danger {
  border-color: rgba(220, 38, 38, 0.45);
  color: #ef4444;
}

.sr-wm-root[data-theme="dark"] .sr-wm-btn-danger {
  color: #fecaca;
}

.sr-wm-btn-danger:hover {
  background: rgba(220, 38, 38, 0.18);
}

.sr-wm-select {
  min-block-size: 28px;
  padding: 3px 8px;
  border-radius: 4px;
  border: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12px;
  font-weight: 500;
}

.sr-wm-tour-dot {
  width: 7px;
  height: 7px;
  border-radius: 999px;
  background: #52c46d;
  box-shadow: 0 0 0 2px rgba(82, 196, 109, 0.28);
}

.sr-wm-inspector {
  position: absolute;
  top: 14px;
  left: 14px;
  z-index: 10;
  width: 288px;
  max-width: calc(100% - 28px);
  background: var(--wm-surface);
  backdrop-filter: blur(8px);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 10px 12px;
  font-size: 12px;
  color: var(--wm-text);
  user-select: text;
}

.sr-wm-inspector-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  margin-bottom: 6px;
}

.sr-wm-inspector-title {
  margin: 0;
  font-size: 13px;
  font-weight: 600;
  color: var(--wm-text-strong);
}

.sr-wm-inspector-grid {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 6px;
  margin-top: 6px;
  font-variant-numeric: tabular-nums;
}

.sr-wm-metric-pill {
  border: 1px solid var(--wm-surface-border);
  border-radius: 4px;
  padding: 5px 7px;
  background: var(--wm-surface-card);
}

.sr-wm-metric-label {
  display: block;
  font-size: 10.5px;
  color: var(--wm-text-muted);
  margin-bottom: 2px;
}

.sr-wm-metric-val {
  font-size: 13px;
  font-weight: 600;
  color: var(--wm-text-strong);
}

.sr-wm-bottom-wrap {
  position: absolute;
  left: 0;
  right: 0;
  bottom: 16px;
  z-index: 10;
  display: flex;
  justify-content: center;
  padding: 0 16px;
  pointer-events: none;
}

.sr-wm-bottom-bar {
  position: relative;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 14px;
  padding: 8px 16px;
  background: var(--wm-surface);
  backdrop-filter: blur(8px);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  pointer-events: auto;
  max-width: 100%;
  overflow: hidden;
}

.sr-wm-pause-btn {
  min-inline-size: 74px;
  min-block-size: 32px;
  padding: 4px 14px;
  border-radius: 3px;
  border: 1px solid var(--wm-btn-border);
  background: var(--wm-btn-bg);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 13.5px;
  font-weight: 500;
  cursor: pointer;
}

.sr-wm-pause-btn:hover {
  background: var(--wm-btn-hover);
}

.sr-wm-pause-btn:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 2px;
}

.sr-wm-scrubber-box {
  position: relative;
  width: 184px;
  height: 32px;
  display: flex;
  align-items: center;
}

.sr-wm-sparkline-svg {
  width: 100%;
  height: 28px;
  display: block;
  pointer-events: none;
}

.sr-wm-range {
  --slider-track-size: 28px;
  --slider-thumb-size: 4px;
  appearance: none;
  position: absolute;
  inset: 0;
  inline-size: 100%;
  block-size: 32px;
  margin: 0;
  padding: 0;
  border: 0;
  background: transparent;
  cursor: ew-resize;
}

.sr-wm-range::-webkit-slider-runnable-track {
  block-size: var(--slider-track-size);
  border: 0;
  background: transparent;
}

.sr-wm-range::-webkit-slider-thumb {
  -webkit-appearance: none;
  appearance: none;
  inline-size: 3px;
  block-size: 30px;
  margin-block-start: -1px;
  border: 0;
  border-radius: 1px;
  background: var(--wm-playhead);
}

.sr-wm-range::-moz-range-track {
  block-size: var(--slider-track-size);
  border: 0;
  background: transparent;
}

.sr-wm-range::-moz-range-thumb {
  inline-size: 3px;
  block-size: 30px;
  border: 0;
  border-radius: 1px;
  background: var(--wm-playhead);
}

.sr-wm-range:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 3px;
  border-radius: 3px;
}

.sr-wm-clock {
  font-size: 14px;
  font-weight: 700;
  font-variant-numeric: tabular-nums;
  color: var(--wm-text-strong);
  min-width: 44px;
}

.sr-wm-caption {
  font-size: 14px;
  font-weight: 400;
  color: var(--wm-caption);
  white-space: nowrap;
}

.sr-wm-tour-chip {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 2px 8px;
  border-radius: 999px;
  background: var(--wm-btn-active-bg);
  border: 1px solid var(--wm-btn-active-border);
  color: var(--wm-btn-active-text);
  font-size: 11.5px;
  font-weight: 600;
  font-variant-numeric: tabular-nums;
}

.sr-wm-tour-progress {
  position: absolute;
  left: 0;
  right: 0;
  bottom: 0;
  height: 2px;
  background: rgba(148, 163, 184, 0.16);
}

.sr-wm-tour-progress-fill {
  height: 100%;
  background: #4f9a62;
  transition: width 250ms linear;
}

.sr-wm-zoom-group {
  position: absolute;
  right: 14px;
  bottom: 72px;
  z-index: 9;
  display: flex;
  flex-direction: column;
  gap: 4px;
  background: var(--wm-surface);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 4px;
}

/* Native <dialog> slide-over drawer following modern-web-guidance dialog rules */
dialog.sr-wm-dialog {
  margin: 0 0 0 auto;
  padding: 0;
  width: min(520px, 96vw);
  max-width: 100vw;
  height: 100dvh;
  max-height: 100dvh;
  border: 0;
  border-left: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-solid);
  color: var(--wm-text);
  user-select: text;
}

dialog.sr-wm-dialog[open] {
  display: flex;
  flex-direction: column;
}

dialog.sr-wm-dialog:modal {
  overscroll-behavior: contain;
}

dialog.sr-wm-dialog::backdrop {
  background: var(--wm-backdrop);
  backdrop-filter: blur(3px);
  overflow: hidden;
  overscroll-behavior: contain;
}

.sr-wm-dialog-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 14px 18px;
  border-bottom: 1px solid var(--wm-surface-border);
}

.sr-wm-dialog-title {
  margin: 0;
  font-size: 16px;
  font-weight: 600;
  color: var(--wm-text-strong);
}

.sr-wm-dialog-body {
  flex: 1;
  overflow-y: auto;
  padding: 16px 18px;
  display: flex;
  flex-direction: column;
  gap: 16px;
}

.sr-wm-dialog-footer {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 12px 18px;
  border-top: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
}

.sr-wm-section {
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 12px;
  background: var(--wm-surface-card);
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.sr-wm-section-title {
  margin: 0;
  font-size: 13px;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.04em;
  color: var(--wm-text-muted);
}

.sr-wm-field {
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.sr-wm-field label {
  font-size: 12px;
  font-weight: 500;
  color: var(--wm-text);
}

.sr-wm-hint {
  font-size: 11px;
  color: var(--wm-text-muted);
}

.sr-wm-input,
.sr-wm-textarea {
  width: 100%;
  box-sizing: border-box;
  padding: 7px 9px;
  border-radius: 4px;
  border: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12.5px;
}

.sr-wm-textarea {
  font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
  font-size: 11.5px;
  resize: vertical;
  min-height: 48px;
}

.sr-wm-row {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 10px;
}

.sr-wm-check-row {
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 13px;
  color: var(--wm-text-strong);
}

.sr-wm-check-row input[type="checkbox"] {
  accent-color: #2f7d46;
  width: 16px;
  height: 16px;
}

.sr-wm-preset-row {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}

.sr-wm-map-list {
  list-style: none;
  margin: 0;
  padding: 0;
  display: flex;
  flex-direction: column;
  gap: 6px;
}

.sr-wm-map-item {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 7px 9px;
  border-radius: 4px;
  border: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
}

.sr-wm-map-item[data-selected="true"] {
  border-color: var(--wm-btn-active-border);
  background: var(--wm-btn-active-bg);
}

.sr-wm-map-item-btn {
  flex: 1;
  text-align: left;
  background: transparent;
  border: 0;
  padding: 2px 4px;
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12.5px;
  font-weight: 500;
  cursor: pointer;
}

.sr-wm-map-item-btn:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 2px;
  border-radius: 3px;
}

.sr-wm-table {
  width: 100%;
  border-collapse: collapse;
  font-size: 11.5px;
  font-variant-numeric: tabular-nums;
}

.sr-wm-table th,
.sr-wm-table td {
  padding: 5px 6px;
  border-bottom: 1px solid var(--wm-surface-border);
  text-align: left;
}

.sr-wm-table th {
  color: var(--wm-text-muted);
  font-weight: 600;
}

.sr-wm-sr-only {
  position: absolute !important;
  clip-path: inset(50%) !important;
  overflow: hidden !important;
  width: 1px !important;
  height: 1px !important;
  margin: -1px !important;
  padding: 0 !important;
  border: 0 !important;
  white-space: nowrap !important;
}

@media (forced-colors: active) {
  .sr-wm-btn,
  .sr-wm-pause-btn,
  .sr-wm-hud-group,
  .sr-wm-bottom-bar,
  dialog.sr-wm-dialog {
    border: 1px solid ButtonText;
  }
  .sr-wm-range:focus-visible,
  .sr-wm-btn:focus-visible {
    outline: 2px solid Highlight;
  }
}
`

function pillWidthForLabel(label) {
  const len = String(label || "").length
  return Math.max(36, len * 7.2 + 12)
}

export function NetworkWeathermapDashboard() {
  const api = useDashboardApi()
  const settings = useDashboardSettings()
  const preferences = useDashboardPreferences()
  const srql = useDashboardSrql()
  const navigation = useDashboardNavigation()
  const hostTheme = useDashboardTheme()
  const canWritePrefs = useDashboardCapability("dashboard.preferences.write")
  const canNavigate = useDashboardCapability("navigation.open")

  const devices = useFrameRows("devices", {decode: "auto"})

  const initialConfig = useMemo(() => {
    let stored = null
    try {
      stored = preferences.get(PREFERENCE_KEY, null)
    } catch (_err) {
      stored = null
    }
    return normalizeWeathermapConfig(settings, stored)
  }, [settings, preferences])

  const [config, setConfig] = useState(initialConfig)
  const [liveEdges, setLiveEdges] = useState([])
  const [replayFrames, setReplayFrames] = useState([])
  const [timelinePlaying, setTimelinePlaying] = useState(false)
  const [timelineIndex, setTimelineIndex] = useState(null)
  const [forcePreview, setForcePreview] = useState(false)
  const [hoveredItem, setHoveredItem] = useState(null)
  const [selectedItem, setSelectedItem] = useState(null)
  const [announcement, setAnnouncement] = useState("")
  const [camera, setCamera] = useState({zoom: 1, panX: 0, panY: 0})
  const [dragging, setDragging] = useState(false)
  const [stageHover, setStageHover] = useState(false)
  const [stageSize, setStageSize] = useState({width: 1120, height: 680})

  // Tour timer state
  const [tourSecondsLeft, setTourSecondsLeft] = useState(config.tour_interval_seconds)

  // Configuration dialog draft state
  const [drawerOpen, setDrawerOpen] = useState(false)
  const [draftConfig, setDraftConfig] = useState(config)
  const [editingMapId, setEditingMapId] = useState(config.active_map_id)
  const [importText, setImportText] = useState("")
  const [importError, setImportError] = useState("")

  const stageRef = useRef(null)
  const dialogRef = useRef(null)
  const dragStateRef = useRef(null)
  const lastPushedQueryRef = useRef("")

  // ResizeObserver for responsive Mercator projection
  useEffect(() => {
    const el = stageRef.current
    if (!el || typeof ResizeObserver === "undefined") return undefined
    const update = () => {
      const rect = el.getBoundingClientRect()
      if (rect.width > 120 && rect.height > 120) {
        setStageSize({width: Math.round(rect.width), height: Math.round(rect.height)})
      }
    }
    update()
    const observer = new ResizeObserver(update)
    observer.observe(el)
    return () => observer.disconnect()
  }, [])

  // Fetch topology replay live edges & historical frames
  useEffect(() => {
    const transport = typeof api?.fetch === "function" ? api.fetch : typeof fetch === "function" ? fetch : null
    if (!transport) return undefined

    let active = true
    transport("/api/v1/topology/replay", {
      credentials: "same-origin",
      headers: {accept: "application/json"},
    })
      .then((res) => (res && res.ok ? res.json() : null))
      .then((payload) => {
        if (!active || !payload) return
        const decoded = decodeTopologyReplayResponse(payload)
        if (Array.isArray(decoded.live?.edges)) setLiveEdges(decoded.live.edges)
        if (Array.isArray(decoded.frames)) setReplayFrames(decoded.frames)
      })
      .catch(() => {})
    return () => {
      active = false
    }
  }, [api])

  const activeMapIndex = useMemo(() => {
    const idx = config.maps.findIndex((m) => m.id === config.active_map_id)
    return idx >= 0 ? idx : 0
  }, [config.maps, config.active_map_id])

  const activeMap = config.maps[activeMapIndex] || config.maps[0]

  const persistConfig = useCallback(
    (next) => {
      setConfig(next)
      if (!canWritePrefs) return
      try {
        preferences.set(PREFERENCE_KEY, next)
      } catch (_err) {
        // Read-only viewer or offline harness without write capability
      }
    },
    [canWritePrefs, preferences],
  )

  const applyMapSrql = useCallback(
    (mapDef) => {
      if (!mapDef || typeof srql?.update !== "function") return
      const {primaryQuery, frameQueries} = buildSrqlOverridesForMap(mapDef)
      const signature = JSON.stringify({primaryQuery, frameQueries})
      if (signature === lastPushedQueryRef.current) return
      lastPushedQueryRef.current = signature
      try {
        srql.update(primaryQuery, frameQueries)
      } catch (_err) {
        // Ignore in static preview contexts without live SRQL channel
      }
    },
    [srql],
  )

  const switchToMapByIndex = useCallback(
    (nextIndex, {announce = false} = {}) => {
      const target = config.maps[nextIndex]
      if (!target) return
      const next = {...config, active_map_id: target.id}
      persistConfig(next)
      setCamera({zoom: 1, panX: 0, panY: 0})
      setSelectedItem(null)
      setHoveredItem(null)
      setTimelineIndex(null)
      setTourSecondsLeft(next.tour_interval_seconds)
      applyMapSrql(target)
      if (announce) {
        setAnnouncement(`Switched weathermap to ${target.name}`)
      }
    },
    [config, persistConfig, applyMapSrql],
  )

  // Tour countdown and auto-cycle timer
  useEffect(() => {
    setTourSecondsLeft(config.tour_interval_seconds)
  }, [config.tour_interval_seconds, config.active_map_id, config.tour_enabled])

  useEffect(() => {
    if (!config.tour_enabled || config.maps.length <= 1 || drawerOpen) return undefined
    const pausedByHover = config.pause_tour_on_hover && stageHover
    if (pausedByHover) return undefined

    const timer = setInterval(() => {
      setTourSecondsLeft((prev) => {
        if (prev <= 1) {
          const nextIdx = nextTourIndex(activeMapIndex, config.maps.length, 1)
          const target = config.maps[nextIdx]
          if (target) {
            setConfig((curr) => {
              const updated = {...curr, active_map_id: target.id}
              if (canWritePrefs) {
                try {
                  preferences.set(PREFERENCE_KEY, updated)
                } catch (_err) {}
              }
              return updated
            })
            setCamera({zoom: 1, panX: 0, panY: 0})
            setSelectedItem(null)
            setTimelineIndex(null)
            applyMapSrql(target)
            setAnnouncement(`Tour advanced to ${target.name}`)
          }
          return config.tour_interval_seconds
        }
        return prev - 1
      })
    }, 1000)

    return () => clearInterval(timer)
  }, [
    config.tour_enabled,
    config.tour_interval_seconds,
    config.pause_tour_on_hover,
    config.maps,
    activeMapIndex,
    drawerOpen,
    stageHover,
    canWritePrefs,
    preferences,
    applyMapSrql,
  ])

  const syntheticScenario = useMemo(
    () => getSyntheticScenario(activeMap?.preview_scenario || activeMap?.region),
    [activeMap?.preview_scenario, activeMap?.region],
  )

  const effectiveTheme = useMemo(
    () => resolveEffectiveTheme(config.map_theme, hostTheme),
    [config.map_theme, hostTheme],
  )

  const model = useMemo(
    () =>
      buildWeathermapViewModel({
        devices,
        liveEdges,
        replayFrames,
        timelineIndex,
        activeMap,
        syntheticScenario,
        forceSynthetic: forcePreview,
        effectiveTheme,
      }),
    [devices, liveEdges, replayFrames, timelineIndex, activeMap, syntheticScenario, forcePreview, effectiveTheme],
  )

  // Timeline replay playback timer
  useEffect(() => {
    if (!timelinePlaying || model.timeline.count <= 1) return undefined
    const timer = setInterval(() => {
      setTimelineIndex((prev) => {
        const start = prev === null ? model.timeline.index : prev
        return (start + 1) % model.timeline.count
      })
    }, 900)
    return () => clearInterval(timer)
  }, [timelinePlaying, model.timeline.count, model.timeline.index])

  // Native <dialog> open/close synchronization & closedby fallback
  useEffect(() => {
    const dialog = dialogRef.current
    if (!dialog) return undefined

    if (drawerOpen) {
      if (!dialog.open) {
        if (typeof dialog.showModal === "function") dialog.showModal()
        else dialog.setAttribute("open", "")
      }
    } else if (dialog.open) {
      dialog.close()
    }

    const onClose = () => {
      dialog.returnValue = ""
      setDrawerOpen(false)
    }
    dialog.addEventListener("close", onClose)

    // Progressive fallback for browsers lacking closedby="any"
    let pressedOutside = false
    const isOutside = (e) => {
      const r = dialog.getBoundingClientRect()
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom
    }
    const onPointerDown = (e) => {
      pressedOutside = isOutside(e)
    }
    const onPointerUp = (e) => {
      if (pressedOutside && isOutside(e) && !("closedBy" in HTMLDialogElement.prototype)) {
        dialog.close()
      }
      pressedOutside = false
    }
    dialog.addEventListener("pointerdown", onPointerDown)
    dialog.addEventListener("pointerup", onPointerUp)

    return () => {
      dialog.removeEventListener("close", onClose)
      dialog.removeEventListener("pointerdown", onPointerDown)
      dialog.removeEventListener("pointerup", onPointerUp)
    }
  }, [drawerOpen])

  const openConfigDrawer = useCallback(() => {
    setDraftConfig(config)
    setEditingMapId(config.active_map_id)
    setImportText(JSON.stringify(config, null, 2))
    setImportError("")
    setDrawerOpen(true)
  }, [config])

  const saveDraftConfig = useCallback(
    (e) => {
      e.preventDefault()
      const normalized = normalizeWeathermapConfig(settings, draftConfig)
      persistConfig(normalized)
      const nextActive = normalized.maps.find((m) => m.id === normalized.active_map_id) || normalized.maps[0]
      applyMapSrql(nextActive)
      setTourSecondsLeft(normalized.tour_interval_seconds)
      setAnnouncement("Weathermap configuration saved")
      setDrawerOpen(false)
    },
    [draftConfig, settings, persistConfig, applyMapSrql],
  )

  const toggleTour = useCallback(() => {
    const next = {...config, tour_enabled: !config.tour_enabled}
    persistConfig(next)
    setTourSecondsLeft(next.tour_interval_seconds)
    setAnnouncement(next.tour_enabled ? `Tour mode started (${next.tour_interval_seconds}s interval)` : "Tour mode paused")
  }, [config, persistConfig])

  const cycleTheme = useCallback(() => {
    const idx = MAP_THEMES.indexOf(config.map_theme)
    const nextTheme = MAP_THEMES[(idx + 1) % MAP_THEMES.length]
    const next = {...config, map_theme: nextTheme}
    persistConfig(next)
    setAnnouncement(`Map theme switched to ${nextTheme}`)
  }, [config, persistConfig])

  // Map projection, country polygons, split arrows, and labels
  const viewport = useMemo(
    () => computeViewport(model.sites, activeMap?.region || "auto", stageSize.width, stageSize.height, camera),
    [model.sites, activeMap?.region, stageSize.width, stageSize.height, camera],
  )

  const countryPaths = useMemo(() => buildCountryPaths(viewport), [viewport])

  const projectedBySiteId = useMemo(() => {
    const map = new Map()
    for (const site of model.sites) {
      map.set(site.site_id, viewport.project(site.latitude, site.longitude))
    }
    return map
  }, [model.sites, viewport])

  const labelPlacements = useMemo(
    () => computeSiteLabelPositions(model.sites, model.links, projectedBySiteId),
    [model.sites, model.links, projectedBySiteId],
  )

  const renderedLinks = useMemo(() => {
    const out = []
    const pills = []
    for (const link of model.links) {
      const p1 = projectedBySiteId.get(link.source_site_id)
      const p2 = projectedBySiteId.get(link.target_site_id)
      if (!p1 || !p2) continue
      const geom = computeSplitArrowGeometry(p1, p2, link.forward_half_w, link.reverse_half_w)
      if (!geom) continue
      const fwdPillW = pillWidthForLabel(link.forward_label)
      const revPillW = pillWidthForLabel(link.reverse_label)
      pills.push({key: `${link.id}:fwd`, x: geom.forward.labelX, y: geom.forward.labelY, w: fwdPillW, h: 20})
      pills.push({key: `${link.id}:rev`, x: geom.reverse.labelX, y: geom.reverse.labelY, w: revPillW, h: 20})
      out.push({link, geom, fwdPillW, revPillW})
    }
    const resolved = resolveRatePillCollisions(pills)
    return out.map((item) => ({
      ...item,
      fwdPos: resolved.get(`${item.link.id}:fwd`) || {x: item.geom.forward.labelX, y: item.geom.forward.labelY},
      revPos: resolved.get(`${item.link.id}:rev`) || {x: item.geom.reverse.labelX, y: item.geom.reverse.labelY},
    }))
  }, [model.links, projectedBySiteId])

  const sparkline = useMemo(
    () => buildSparklineGeometry(model.timeline.series, 184, 28),
    [model.timeline.series],
  )

  const playheadPct =
    model.timeline.count > 1 ? (model.timeline.index / (model.timeline.count - 1)) * 100 : 100

  // Pan & zoom handlers
  const handleWheel = useCallback((e) => {
    e.preventDefault()
    const factor = e.deltaY < 0 ? 1.15 : 0.87
    setCamera((prev) => ({
      ...prev,
      zoom: Math.max(0.65, Math.min(6, Math.round(prev.zoom * factor * 100) / 100)),
    }))
  }, [])

  const handleStagePointerDown = useCallback((e) => {
    if (e.button !== 0) return
    if (e.target.closest("button, input, select, a, .sr-wm-arrow, .sr-wm-node")) return
    dragStateRef.current = {startX: e.clientX, startY: e.clientY, origPanX: camera.panX, origPanY: camera.panY}
    setDragging(true)
  }, [camera.panX, camera.panY])

  const handleStagePointerMove = useCallback((e) => {
    const d = dragStateRef.current
    if (!d) return
    setCamera((prev) => ({
      ...prev,
      panX: d.origPanX + (e.clientX - d.startX),
      panY: d.origPanY + (e.clientY - d.startY),
    }))
  }, [])

  const handleStagePointerUp = useCallback(() => {
    dragStateRef.current = null
    setDragging(false)
  }, [])

  const openDeviceDrilldown = useCallback(
    (uid) => {
      if (!uid || !canNavigate) return
      try {
        navigation.toDevice(uid)
      } catch (_err) {}
    },
    [canNavigate, navigation],
  )

  // Draft map editing helpers
  const editingMap = draftConfig.maps.find((m) => m.id === editingMapId) || draftConfig.maps[0]

  const updateEditingMap = (patch) => {
    if (!editingMap) return
    setDraftConfig((prev) => ({
      ...prev,
      maps: prev.maps.map((m) => (m.id === editingMap.id ? {...m, ...patch} : m)),
    }))
  }

  const addNewMap = () => {
    const nextNum = draftConfig.maps.length + 1
    const base = createDefaultMaps(settings)[0]
    const created = {
      ...base,
      id: `weathermap-${Date.now().toString(36)}`,
      name: `Custom Weathermap ${nextNum}`,
      caption: `Custom Weathermap ${nextNum}`,
      region: "auto",
    }
    setDraftConfig((prev) => ({...prev, maps: [...prev.maps, created]}))
    setEditingMapId(created.id)
  }

  const duplicateMap = (sourceMap) => {
    const copy = {
      ...sourceMap,
      id: `${sourceMap.id}-copy-${Date.now().toString(36)}`,
      name: `${sourceMap.name} (Copy)`,
      caption: `${sourceMap.caption} (Copy)`,
    }
    setDraftConfig((prev) => ({...prev, maps: [...prev.maps, copy]}))
    setEditingMapId(copy.id)
  }

  const moveMap = (index, delta) => {
    const target = index + delta
    if (target < 0 || target >= draftConfig.maps.length) return
    setDraftConfig((prev) => {
      const nextMaps = [...prev.maps]
      const [item] = nextMaps.splice(index, 1)
      nextMaps.splice(target, 0, item)
      return {...prev, maps: nextMaps}
    })
  }

  const removeMap = (id) => {
    if (draftConfig.maps.length <= 1) return
    setDraftConfig((prev) => {
      const remaining = prev.maps.filter((m) => m.id !== id)
      const nextActive = prev.active_map_id === id ? remaining[0].id : prev.active_map_id
      if (editingMapId === id) setEditingMapId(remaining[0].id)
      return {...prev, maps: remaining, active_map_id: nextActive}
    })
  }

  const applyImportedJson = () => {
    try {
      const parsed = parseImportedConfig(importText, settings)
      setDraftConfig(parsed)
      setEditingMapId(parsed.active_map_id)
      setImportError("")
    } catch (err) {
      setImportError(err?.message || "Invalid JSON configuration")
    }
  }

  const activeInspector = selectedItem || hoveredItem
  const tourProgressPct =
    config.tour_enabled && config.tour_interval_seconds > 0
      ? Math.max(0, Math.min(100, ((config.tour_interval_seconds - tourSecondsLeft) / config.tour_interval_seconds) * 100))
      : 0

  return (
    <div
      className="sr-wm-root"
      data-theme={effectiveTheme}
      onMouseEnter={() => setStageHover(true)}
      onMouseLeave={() => setStageHover(false)}
    >
      <style>{CSS}</style>

      {/* Polite live region for Tour & config announcements */}
      <div className="sr-wm-sr-only" aria-live="polite" aria-atomic="true">
        {announcement}
      </div>

      {/* Main geographic SVG stage */}
      <div
        ref={stageRef}
        className="sr-wm-stage"
        data-dragging={dragging ? "true" : "false"}
        onWheel={handleWheel}
        onPointerDown={handleStagePointerDown}
        onPointerMove={handleStagePointerMove}
        onPointerUp={handleStagePointerUp}
        onPointerCancel={handleStagePointerUp}
      >
        <svg
          className="sr-wm-svg"
          viewBox={`0 0 ${stageSize.width} ${stageSize.height}`}
          role="img"
          aria-label={`Network weathermap: ${activeMap?.caption || activeMap?.name || "Network Weathermap"} showing ${model.summary.siteCount} sites and ${model.summary.linkCount} bidirectional links`}
        >
          <title>{activeMap?.caption || activeMap?.name || "Network Weathermap"}</title>

          {/* Optional Natural Earth vector country outlines */}
          {config.show_basemap ? (
            <g aria-hidden="true">
              {countryPaths.map((d, idx) => (
                <path key={idx} d={d} className="sr-wm-country" />
              ))}
            </g>
          ) : null}

          {/* Bidirectional tapered half-arrows and throughput badges */}
          <g>
            {renderedLinks.map(({link, geom, fwdPillW, revPillW, fwdPos, revPos}) => {
              const isSelected = selectedItem?.kind === "link" && selectedItem.data.id === link.id

              return (
                <g
                  key={link.id}
                  className="sr-wm-arrow"
                  opacity={isSelected ? 1 : 0.94}
                  onMouseEnter={() => setHoveredItem({kind: "link", data: link})}
                  onMouseLeave={() => setHoveredItem((curr) => (curr?.kind === "link" && curr.data.id === link.id ? null : curr))}
                  onClick={() => setSelectedItem({kind: "link", data: link})}
                >
                  <path
                    d={geom.forward.path}
                    fill={link.forward_tone.fill}
                    stroke={isSelected ? (effectiveTheme === "light" ? "#0f172a" : "#ffffff") : "var(--wm-arrow-stroke)"}
                    strokeWidth={isSelected ? 1.5 : 0.7}
                    strokeDasharray={link.forward_tone.dashed ? "5 3" : undefined}
                  >
                    <title>{`${link.source_name} -> ${link.target_name}: ${link.forward_label} (${link.forward_pct}% ${link.forward_tone.label})`}</title>
                  </path>
                  <path
                    d={geom.reverse.path}
                    fill={link.reverse_tone.fill}
                    stroke={isSelected ? (effectiveTheme === "light" ? "#0f172a" : "#ffffff") : "var(--wm-arrow-stroke)"}
                    strokeWidth={isSelected ? 1.5 : 0.7}
                    strokeDasharray={link.reverse_tone.dashed ? "5 3" : undefined}
                  >
                    <title>{`${link.target_name} -> ${link.source_name}: ${link.reverse_label} (${link.reverse_pct}% ${link.reverse_tone.label})`}</title>
                  </path>

                  {/* Forward rate pill */}
                  <rect
                    x={fwdPos.x - fwdPillW / 2}
                    y={fwdPos.y - 10}
                    width={fwdPillW}
                    height={20}
                    rx={2}
                    className="sr-wm-rate-box"
                  />
                  <text
                    x={fwdPos.x}
                    y={fwdPos.y + 3.8}
                    textAnchor="middle"
                    className="sr-wm-rate-text"
                  >
                    {link.forward_label}
                  </text>

                  {/* Reverse rate pill */}
                  <rect
                    x={revPos.x - revPillW / 2}
                    y={revPos.y - 10}
                    width={revPillW}
                    height={20}
                    rx={2}
                    className="sr-wm-rate-box"
                  />
                  <text
                    x={revPos.x}
                    y={revPos.y + 3.8}
                    textAnchor="middle"
                    className="sr-wm-rate-text"
                  >
                    {link.reverse_label}
                  </text>
                </g>
              )
            })}
          </g>

          {/* Site / PoP markers and collision-avoiding labels */}
          <g>
            {model.sites.map((site) => {
              const pt = projectedBySiteId.get(site.site_id)
              if (!pt) return null
              const placement = labelPlacements.get(site.site_id) || {dx: 12, dy: 4, anchor: "start"}
              const ringColor = !site.is_available
                ? "#dc2626"
                : site.alert_count > 0
                  ? "#ca8a04"
                  : effectiveTheme === "light"
                    ? "#1f7a3d"
                    : "#52c46d"

              return (
                <g
                  key={site.site_id}
                  className="sr-wm-node"
                  transform={`translate(${pt.x.toFixed(1)}, ${pt.y.toFixed(1)})`}
                  style={{cursor: "pointer"}}
                  onMouseEnter={() => setHoveredItem({kind: "site", data: site})}
                  onMouseLeave={() => setHoveredItem((curr) => (curr?.kind === "site" && curr.data.site_id === site.site_id ? null : curr))}
                  onClick={() => setSelectedItem({kind: "site", data: site})}
                >
                  <circle r={7.2} fill="var(--wm-node-halo)" opacity={0.85} />
                  <circle r={5.1} fill="var(--wm-node-core)" stroke={ringColor} strokeWidth={2.3} />
                  <text
                    x={placement.dx}
                    y={placement.dy}
                    textAnchor={placement.anchor}
                    className="sr-wm-node-label"
                  >
                    {site.site_name}
                  </text>
                </g>
              )
            })}
          </g>
        </svg>
      </div>

      {/* Top-left hover/selection detail inspector */}
      {activeInspector ? (
        <aside className="sr-wm-inspector" aria-label="Selected network element details">
          <div className="sr-wm-inspector-head">
            <h2 className="sr-wm-inspector-title">
              {activeInspector.kind === "link"
                ? `${activeInspector.data.source_name} <-> ${activeInspector.data.target_name}`
                : activeInspector.data.site_name}
            </h2>
            {selectedItem ? (
              <button
                type="button"
                className="sr-wm-btn sr-wm-btn-ghost"
                aria-label="Close inspector"
                onClick={() => setSelectedItem(null)}
              >
                x
              </button>
            ) : null}
          </div>

          {activeInspector.kind === "link" ? (
            <>
              <div className="sr-wm-hint">
                Capacity: {formatBitrate(activeInspector.data.capacity_bps)}bps
                {activeInspector.data.source_if ? ` | ${activeInspector.data.source_if}` : ""}
              </div>
              <div className="sr-wm-inspector-grid">
                <div className="sr-wm-metric-pill">
                  <span className="sr-wm-metric-label">{`${activeInspector.data.source_name} -> ${activeInspector.data.target_name}`}</span>
                  <span className="sr-wm-metric-val">
                    {activeInspector.data.forward_label} ({activeInspector.data.forward_pct}% {activeInspector.data.forward_tone.label})
                  </span>
                </div>
                <div className="sr-wm-metric-pill">
                  <span className="sr-wm-metric-label">{`${activeInspector.data.target_name} -> ${activeInspector.data.source_name}`}</span>
                  <span className="sr-wm-metric-val">
                    {activeInspector.data.reverse_label} ({activeInspector.data.reverse_pct}% {activeInspector.data.reverse_tone.label})
                  </span>
                </div>
              </div>
              {canNavigate && activeInspector.data.source_uid ? (
                <div style={{marginTop: "8px", display: "flex", gap: "6px"}}>
                  <button
                    type="button"
                    className="sr-wm-btn"
                    onClick={() => openDeviceDrilldown(activeInspector.data.source_uid)}
                  >
                    Open {activeInspector.data.source_name}
                  </button>
                  {activeInspector.data.target_uid ? (
                    <button
                      type="button"
                      className="sr-wm-btn"
                      onClick={() => openDeviceDrilldown(activeInspector.data.target_uid)}
                    >
                      Open {activeInspector.data.target_name}
                    </button>
                  ) : null}
                </div>
              ) : null}
            </>
          ) : (
            <>
              <div className="sr-wm-hint">
                {activeInspector.data.device_count} device(s) |{" "}
                {activeInspector.data.is_available ? "Available" : "Unavailable"} |{" "}
                {activeInspector.data.alert_count} active alerts
              </div>
              {canNavigate && activeInspector.data.devices?.[0]?.uid ? (
                <div style={{marginTop: "8px"}}>
                  <button
                    type="button"
                    className="sr-wm-btn"
                    onClick={() => openDeviceDrilldown(activeInspector.data.devices[0].uid)}
                  >
                    Inspect {activeInspector.data.devices[0].hostname}
                  </button>
                </div>
              ) : null}
            </>
          )}
        </aside>
      ) : null}

      {/* Top-right floating HUD: Map Switcher, Tour Toggle, Source Mode, Configure */}
      <nav className="sr-wm-hud-top" aria-label="Weathermap controls">
        {config.maps.length > 1 ? (
          <div className="sr-wm-hud-group">
            <button
              type="button"
              className="sr-wm-btn sr-wm-btn-ghost"
              aria-label="Previous weathermap"
              onClick={() => switchToMapByIndex(nextTourIndex(activeMapIndex, config.maps.length, -1), {announce: true})}
            >
              &lt;
            </button>
            <select
              className="sr-wm-select"
              aria-label="Active weathermap"
              value={activeMap?.id || ""}
              onChange={(e) => {
                const idx = config.maps.findIndex((m) => m.id === e.target.value)
                if (idx >= 0) switchToMapByIndex(idx, {announce: true})
              }}
            >
              {config.maps.map((m, idx) => (
                <option key={m.id} value={m.id}>
                  {`${idx + 1}/${config.maps.length} ${m.name}`}
                </option>
              ))}
            </select>
            <button
              type="button"
              className="sr-wm-btn sr-wm-btn-ghost"
              aria-label="Next weathermap"
              onClick={() => switchToMapByIndex(nextTourIndex(activeMapIndex, config.maps.length, 1), {announce: true})}
            >
              &gt;
            </button>
          </div>
        ) : null}

        <div className="sr-wm-hud-group">
          <button
            type="button"
            className="sr-wm-btn"
            aria-pressed={config.tour_enabled ? "true" : "false"}
            onClick={toggleTour}
          >
            {config.tour_enabled ? <span className="sr-wm-tour-dot" aria-hidden="true" /> : null}
            {config.tour_enabled ? `Tour ON (${tourSecondsLeft}s)` : "Tour"}
          </button>

          <button
            type="button"
            className="sr-wm-btn"
            onClick={cycleTheme}
            aria-label={`Switch map theme (current: ${config.map_theme})`}
          >
            {`Theme: ${config.map_theme[0].toUpperCase()}${config.map_theme.slice(1)}`}
          </button>

          <button
            type="button"
            className="sr-wm-btn"
            aria-pressed={model.source === "preview" ? "true" : "false"}
            onClick={() => setForcePreview((prev) => !prev)}
            title="Switch between Live SRQL topology and Synthetic Demo preview"
          >
            {model.source === "preview" ? "Demo" : "Live"}
          </button>

          <button
            type="button"
            className="sr-wm-btn"
            onClick={openConfigDrawer}
          >
            Configure
          </button>
        </div>
      </nav>

      {/* Subtle zoom controls */}
      <div className="sr-wm-zoom-group" role="group" aria-label="Map zoom controls">
        <button
          type="button"
          className="sr-wm-btn sr-wm-btn-ghost"
          aria-label="Zoom in"
          onClick={() => setCamera((p) => ({...p, zoom: Math.min(6, Math.round(p.zoom * 1.25 * 100) / 100)}))}
        >
          +
        </button>
        <button
          type="button"
          className="sr-wm-btn sr-wm-btn-ghost"
          aria-label="Zoom out"
          onClick={() => setCamera((p) => ({...p, zoom: Math.max(0.65, Math.round(p.zoom * 0.8 * 100) / 100)}))}
        >
          -
        </button>
        <button
          type="button"
          className="sr-wm-btn sr-wm-btn-ghost"
          aria-label="Reset map view"
          onClick={() => setCamera({zoom: 1, panX: 0, panY: 0})}
        >
          Fit
        </button>
      </div>

      {/* Floating bottom playback bar (exact NetMap layout) */}
      <footer className="sr-wm-bottom-wrap">
        <div className="sr-wm-bottom-bar">
          <button
            type="button"
            className="sr-wm-pause-btn"
            aria-pressed={timelinePlaying ? "true" : "false"}
            onClick={() => setTimelinePlaying((p) => !p)}
          >
            {timelinePlaying ? "Pause" : "Play"}
          </button>

          <div className="sr-wm-scrubber-box">
            <svg
              className="sr-wm-sparkline-svg"
              viewBox="0 0 184 28"
              preserveAspectRatio="none"
              aria-hidden="true"
            >
              {sparkline.areaPath ? (
                <path d={sparkline.areaPath} fill="var(--wm-spark-fill)" fillOpacity="0.82" />
              ) : null}
              {sparkline.linePath ? (
                <path d={sparkline.linePath} fill="none" stroke="var(--wm-spark-stroke)" strokeWidth="1.2" />
              ) : null}
              <line
                x1={(playheadPct / 100) * 184}
                y1={0}
                x2={(playheadPct / 100) * 184}
                y2={28}
                stroke="var(--wm-playhead)"
                strokeWidth="2"
              />
            </svg>
            <input
              type="range"
              className="sr-wm-range"
              aria-label="Traffic timeline scrubber"
              aria-valuetext={model.timeline.clock}
              min={0}
              max={Math.max(0, model.timeline.count - 1)}
              step={1}
              value={model.timeline.index}
              onChange={(e) => {
                setTimelinePlaying(false)
                setTimelineIndex(Number(e.target.value))
              }}
            />
          </div>

          <span className="sr-wm-clock">{model.timeline.clock}</span>
          <span className="sr-wm-caption">{activeMap?.caption || activeMap?.name || "Network Weathermap"}</span>

          {config.tour_enabled && config.maps.length > 1 ? (
            <span className="sr-wm-tour-chip">
              {`Tour ${activeMapIndex + 1}/${config.maps.length} | ${tourSecondsLeft}s`}
            </span>
          ) : null}

          {config.tour_enabled && config.maps.length > 1 ? (
            <div className="sr-wm-tour-progress" aria-hidden="true">
              <div className="sr-wm-tour-progress-fill" style={{width: `${tourProgressPct}%`}} />
            </div>
          ) : null}
        </div>
      </footer>

      {/* Native <dialog> slide-over drawer for SRQL Weathermaps & Tour Configuration */}
      <dialog
        ref={dialogRef}
        className="sr-wm-dialog"
        closedby="any"
        aria-labelledby="wm-config-title"
      >
        <div className="sr-wm-dialog-header">
          <h1 id="wm-config-title" className="sr-wm-dialog-title">
            Configure Weathermaps &amp; Tour
          </h1>
          <button
            type="button"
            className="sr-wm-btn sr-wm-btn-ghost"
            aria-label="Close configuration drawer"
            onClick={() => setDrawerOpen(false)}
          >
            Close
          </button>
        </div>

        <form onSubmit={saveDraftConfig} style={{display: "flex", flexDirection: "column", flex: 1, minHeight: 0}}>
          <div className="sr-wm-dialog-body">
            {/* Tour Settings */}
            <section className="sr-wm-section">
              <h2 className="sr-wm-section-title">Tour Mode &amp; Dwell Timer</h2>

              <label className="sr-wm-check-row" htmlFor="wm-tour-enabled">
                <input
                  id="wm-tour-enabled"
                  type="checkbox"
                  checked={draftConfig.tour_enabled}
                  onChange={(e) => setDraftConfig((prev) => ({...prev, tour_enabled: e.target.checked}))}
                />
                <span>Cycle automatically through configured weathermaps</span>
              </label>

              <div className="sr-wm-field">
                <label htmlFor="wm-tour-interval">Display duration per map (seconds, 5-300)</label>
                <span id="wm-tour-interval-hint" className="sr-wm-hint">
                  Delay before advancing to the next weathermap during an active Tour.
                </span>
                <input
                  id="wm-tour-interval"
                  type="number"
                  min={5}
                  max={300}
                  step={1}
                  aria-describedby="wm-tour-interval-hint"
                  className="sr-wm-input"
                  value={draftConfig.tour_interval_seconds}
                  onChange={(e) =>
                    setDraftConfig((prev) => ({
                      ...prev,
                      tour_interval_seconds: clampTourInterval(e.target.value),
                    }))
                  }
                />
              </div>

              <div className="sr-wm-preset-row" role="group" aria-label="Tour delay presets">
                {TOUR_INTERVAL_PRESETS.map((sec) => (
                  <button
                    key={sec}
                    type="button"
                    className="sr-wm-btn"
                    aria-pressed={draftConfig.tour_interval_seconds === sec ? "true" : "false"}
                    onClick={() => setDraftConfig((prev) => ({...prev, tour_interval_seconds: sec}))}
                  >
                    {sec}s
                  </button>
                ))}
              </div>

              <label className="sr-wm-check-row" htmlFor="wm-tour-hover">
                <input
                  id="wm-tour-hover"
                  type="checkbox"
                  checked={draftConfig.pause_tour_on_hover}
                  onChange={(e) => setDraftConfig((prev) => ({...prev, pause_tour_on_hover: e.target.checked}))}
                />
                <span>Pause Tour countdown while hovering over the map</span>
              </label>
            </section>

            {/* Appearance & Basemap */}
            <section className="sr-wm-section">
              <h2 className="sr-wm-section-title">Appearance &amp; Basemap</h2>

              <div className="sr-wm-field">
                <label htmlFor="wm-map-theme">Map Theme</label>
                <select
                  id="wm-map-theme"
                  className="sr-wm-select"
                  value={draftConfig.map_theme}
                  onChange={(e) =>
                    setDraftConfig((prev) => ({
                      ...prev,
                      map_theme: normalizeThemeMode(e.target.value, "dark"),
                    }))
                  }
                >
                  <option value="dark">Dark (Midnight Navy)</option>
                  <option value="light">Light (Daylight Slate)</option>
                  <option value="auto">Auto (Match ServiceRadar UI)</option>
                </select>
              </div>

              <label className="sr-wm-check-row" htmlFor="wm-show-basemap">
                <input
                  id="wm-show-basemap"
                  type="checkbox"
                  checked={draftConfig.show_basemap}
                  onChange={(e) => setDraftConfig((prev) => ({...prev, show_basemap: e.target.checked}))}
                />
                <span>Show geographic vector country outlines</span>
              </label>
            </section>

            {/* Configured Weathermaps List */}
            <section className="sr-wm-section">
              <div style={{display: "flex", alignItems: "center", justifyContent: "space-between", gap: "8px"}}>
                <h2 className="sr-wm-section-title">Weathermap Views ({draftConfig.maps.length})</h2>
                <button type="button" className="sr-wm-btn" onClick={addNewMap}>
                  + Add Map
                </button>
              </div>

              <ul className="sr-wm-map-list" role="list">
                {draftConfig.maps.map((m, idx) => (
                  <li key={m.id} className="sr-wm-map-item" data-selected={m.id === editingMap?.id ? "true" : "false"}>
                    <button
                      type="button"
                      className="sr-wm-map-item-btn"
                      onClick={() => setEditingMapId(m.id)}
                    >
                      {`${idx + 1}. ${m.name}`}
                    </button>
                    <button
                      type="button"
                      className="sr-wm-btn sr-wm-btn-ghost"
                      aria-label={`Move ${m.name} up`}
                      disabled={idx === 0}
                      onClick={() => moveMap(idx, -1)}
                    >
                      Up
                    </button>
                    <button
                      type="button"
                      className="sr-wm-btn sr-wm-btn-ghost"
                      aria-label={`Move ${m.name} down`}
                      disabled={idx === draftConfig.maps.length - 1}
                      onClick={() => moveMap(idx, 1)}
                    >
                      Dn
                    </button>
                    <button
                      type="button"
                      className="sr-wm-btn sr-wm-btn-ghost"
                      aria-label={`Duplicate ${m.name}`}
                      onClick={() => duplicateMap(m)}
                    >
                      Copy
                    </button>
                    <button
                      type="button"
                      className="sr-wm-btn sr-wm-btn-danger"
                      aria-label={`Delete ${m.name}`}
                      disabled={draftConfig.maps.length <= 1}
                      onClick={() => removeMap(m.id)}
                    >
                      Del
                    </button>
                  </li>
                ))}
              </ul>
            </section>

            {/* Active Map SRQL Editor */}
            {editingMap ? (
              <section className="sr-wm-section">
                <h2 className="sr-wm-section-title">Edit Map: {editingMap.name}</h2>

                <div className="sr-wm-row">
                  <div className="sr-wm-field">
                    <label htmlFor="wm-map-name">Map Name</label>
                    <input
                      id="wm-map-name"
                      type="text"
                      className="sr-wm-input"
                      value={editingMap.name}
                      onChange={(e) => updateEditingMap({name: e.target.value})}
                    />
                  </div>
                  <div className="sr-wm-field">
                    <label htmlFor="wm-map-region">Region Framing</label>
                    <select
                      id="wm-map-region"
                      className="sr-wm-select"
                      value={editingMap.region}
                      onChange={(e) => updateEditingMap({region: e.target.value})}
                    >
                      {Object.values(REGION_PRESETS).map((preset) => (
                        <option key={preset.id} value={preset.id}>
                          {preset.label}
                        </option>
                      ))}
                    </select>
                  </div>
                </div>

                <div className="sr-wm-field">
                  <label htmlFor="wm-map-caption">Bottom Bar Caption</label>
                  <input
                    id="wm-map-caption"
                    type="text"
                    className="sr-wm-input"
                    value={editingMap.caption}
                    onChange={(e) => updateEditingMap({caption: e.target.value})}
                  />
                </div>

                <div className="sr-wm-field">
                  <label htmlFor="wm-srql-devices">Devices SRQL Query</label>
                  <textarea
                    id="wm-srql-devices"
                    className="sr-wm-textarea"
                    value={editingMap.devices_query}
                    onChange={(e) => updateEditingMap({devices_query: e.target.value})}
                  />
                </div>

                <div className="sr-wm-field">
                  <label htmlFor="wm-srql-interfaces">Interfaces SRQL Query</label>
                  <textarea
                    id="wm-srql-interfaces"
                    className="sr-wm-textarea"
                    value={editingMap.interfaces_query}
                    onChange={(e) => updateEditingMap({interfaces_query: e.target.value})}
                  />
                </div>

                <div className="sr-wm-field">
                  <label htmlFor="wm-srql-metrics">Traffic Metrics SRQL Query</label>
                  <textarea
                    id="wm-srql-metrics"
                    className="sr-wm-textarea"
                    value={editingMap.metrics_query}
                    onChange={(e) => updateEditingMap({metrics_query: e.target.value})}
                  />
                </div>

                <div className="sr-wm-row">
                  <div className="sr-wm-field">
                    <label htmlFor="wm-warn-pct">Warning Threshold (%)</label>
                    <input
                      id="wm-warn-pct"
                      type="number"
                      min={5}
                      max={95}
                      className="sr-wm-input"
                      value={editingMap.warn_pct}
                      onChange={(e) => updateEditingMap({warn_pct: clampThreshold(e.target.value, 50, 5, 95)})}
                    />
                  </div>
                  <div className="sr-wm-field">
                    <label htmlFor="wm-crit-pct">Critical Threshold (%)</label>
                    <input
                      id="wm-crit-pct"
                      type="number"
                      min={10}
                      max={100}
                      className="sr-wm-input"
                      value={editingMap.crit_pct}
                      onChange={(e) => updateEditingMap({crit_pct: clampThreshold(e.target.value, 80, 10, 100)})}
                    />
                  </div>
                </div>
              </section>
            ) : null}

            {/* Accessible Link Summary Table */}
            <section className="sr-wm-section">
              <h2 className="sr-wm-section-title">Active Link Summary ({model.links.length})</h2>
              <table className="sr-wm-table">
                <caption className="sr-wm-sr-only">Current weathermap directional link rates and utilization</caption>
                <thead>
                  <tr>
                    <th scope="col">Link</th>
                    <th scope="col">Forward</th>
                    <th scope="col">Reverse</th>
                  </tr>
                </thead>
                <tbody>
                  {model.links.map((link) => (
                    <tr key={link.id}>
                      <td>{`${link.source_name} <-> ${link.target_name}`}</td>
                      <td>{`${link.forward_label} (${link.forward_pct}% ${link.forward_tone.label})`}</td>
                      <td>{`${link.reverse_label} (${link.reverse_pct}% ${link.reverse_tone.label})`}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </section>

            {/* Export / Import JSON */}
            <section className="sr-wm-section">
              <h2 className="sr-wm-section-title">Export / Import JSON</h2>
              <div className="sr-wm-field">
                <label htmlFor="wm-json-io">Multi-map &amp; Tour JSON</label>
                <textarea
                  id="wm-json-io"
                  className="sr-wm-textarea"
                  style={{minHeight: "88px"}}
                  value={importText}
                  onChange={(e) => setImportText(e.target.value)}
                />
              </div>
              {importError ? <div style={{color: "#fca5a5", fontSize: "12px"}}>{importError}</div> : null}
              <div style={{display: "flex", gap: "8px"}}>
                <button
                  type="button"
                  className="sr-wm-btn"
                  onClick={() => {
                    setImportText(JSON.stringify(draftConfig, null, 2))
                    setImportError("")
                  }}
                >
                  Refresh JSON
                </button>
                <button type="button" className="sr-wm-btn" onClick={applyImportedJson}>
                  Load JSON
                </button>
              </div>
            </section>
          </div>

          <div className="sr-wm-dialog-footer">
            <button
              type="button"
              className="sr-wm-btn"
              onClick={() => {
                const reset = normalizeWeathermapConfig(settings, null)
                setDraftConfig(reset)
                setEditingMapId(reset.active_map_id)
              }}
            >
              Reset Defaults
            </button>
            <div style={{display: "flex", gap: "8px"}}>
              <button type="button" className="sr-wm-btn" onClick={() => setDrawerOpen(false)}>
                Cancel
              </button>
              <button type="submit" className="sr-wm-btn sr-wm-btn-primary">
                Save &amp; Apply
              </button>
            </div>
          </div>
        </form>
      </dialog>
    </div>
  )
}

export const mountDashboard = mountReactDashboard(NetworkWeathermapDashboard)
export default mountDashboard
