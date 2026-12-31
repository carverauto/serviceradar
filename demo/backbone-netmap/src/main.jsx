import React, {useEffect, useMemo, useState} from "react"
import {
  mountReactDashboard,
  useDashboardTheme,
  useFrameRows,
} from "@carverauto/serviceradar-dashboard-sdk/react"
import {scatter, useDeckLayers, useDeckMap} from "@carverauto/serviceradar-dashboard-sdk/map"

import {
  LENSES,
  UTILIZATION_BANDS,
  buildNetmapViewModel,
  computeGeoBounds,
  projectGeoPoint,
  selectReplayFrame,
  stepReplayFrame,
  toggleReplayPlayback,
} from "./netmap.js"

const CSS = `
.sr-netmap{display:grid;grid-template-rows:auto 1fr auto;height:100%;font-family:ui-sans-serif,system-ui,sans-serif;background:#0f172a;color:#e2e8f0}
.sr-netmap-light{background:#f8fafc;color:#0f172a}
.sr-netmap-header{display:flex;flex-wrap:wrap;align-items:center;gap:.75rem;padding:.65rem 1rem;border-bottom:1px solid rgba(148,163,184,.25)}
.sr-netmap-title{font-size:1rem;font-weight:600;margin:0}
.sr-netmap-lenses{display:flex;gap:.35rem;margin-left:auto}
.sr-netmap-btn{border:1px solid rgba(148,163,184,.4);border-radius:.375rem;padding:.25rem .6rem;font-size:.75rem;background:transparent;color:inherit;cursor:pointer;text-transform:capitalize}
.sr-netmap-btn[aria-pressed="true"]{background:#2563eb;border-color:#2563eb;color:#fff;font-weight:600}
.sr-netmap-body{display:grid;grid-template-columns:1fr 310px;min-height:0}
@media (max-width:960px){.sr-netmap-body{grid-template-columns:1fr}}
.sr-netmap-stage{position:relative;min-height:360px;overflow:hidden}
.sr-netmap-sidebar{border-left:1px solid rgba(148,163,184,.25);padding:.75rem;overflow:auto;display:flex;flex-direction:column;gap:.65rem}
.sr-netmap-card{border:1px solid rgba(148,163,184,.25);border-radius:.5rem;padding:.55rem .65rem;font-size:.78rem}
.sr-netmap-card a{color:#60a5fa;text-decoration:none;font-weight:600}
.sr-netmap-card-metrics{display:grid;grid-template-columns:repeat(3,1fr);gap:.35rem;margin-top:.35rem;font-variant-numeric:tabular-nums}
.sr-netmap-legend{display:flex;flex-wrap:wrap;gap:.5rem;font-size:.72rem;align-items:center}
.sr-netmap-swatch{display:inline-block;width:.75rem;height:.3rem;border-radius:2px;margin-right:.25rem;vertical-align:middle}
.sr-netmap-footer{display:flex;flex-wrap:wrap;align-items:center;gap:.75rem;padding:.55rem 1rem;border-top:1px solid rgba(148,163,184,.25);font-size:.78rem}
.sr-netmap-scrubber{flex:1;min-width:180px}
`

function FallbackSvgMap({sites, links, dark, onSelectSite}) {
  const bounds = useMemo(() => computeGeoBounds(sites), [sites])
  const width = 880
  const height = 460
  const sitePoint = (site) => projectGeoPoint(site.latitude, site.longitude, bounds, width, height)

  return (
    <svg
      viewBox={`0 0 ${width} ${height}`}
      style={{width: "100%", height: "100%", display: "block", background: dark ? "#0b1220" : "#e2e8f0"}}
      role="img"
      aria-label="Backbone NetMap geographic fallback basemap"
    >
      {links.map((link) => {
        const start = projectGeoPoint(link.source_position[1], link.source_position[0], bounds, width, height)
        const end = projectGeoPoint(link.target_position[1], link.target_position[0], bounds, width, height)
        return (
          <g key={link.id}>
            {link.style.hasErrors ? (
              <line
                x1={start.x}
                y1={start.y}
                x2={end.x}
                y2={end.y}
                stroke={link.style.outlineHex}
                strokeWidth={link.style.outlineWidth}
                strokeLinecap="round"
                opacity="0.9"
              />
            ) : null}
            <line
              x1={start.x}
              y1={start.y}
              x2={end.x}
              y2={end.y}
              stroke={link.style.hex}
              strokeWidth={link.style.strokeWidth}
              strokeLinecap="round"
            >
              <title>{`${link.source_uid} -> ${link.target_uid}: ${link.style.label}`}</title>
            </line>
          </g>
        )
      })}
      {sites.map((site) => {
        const pt = sitePoint(site)
        return (
          <g
            key={site.site_id}
            transform={`translate(${pt.x}, ${pt.y})`}
            style={{cursor: "pointer"}}
            onClick={() => onSelectSite?.(site)}
          >
            <circle
              r={site.alert_count > 0 ? 11 : 8}
              fill={site.is_available ? (dark ? "#0f172a" : "#ffffff") : "#dc2626"}
              stroke={site.alert_count > 0 ? "#facc15" : "#38bdf8"}
              strokeWidth={2.5}
            />
            <text
              x={12}
              y={4}
              fill={dark ? "#e2e8f0" : "#0f172a"}
              fontSize="11"
              fontWeight="600"
            >
              {site.site_name}
            </text>
          </g>
        )
      })}
    </svg>
  )
}

export function BackboneNetmapDashboard({replayFrames: initialReplayFrames = []} = {}) {
  const devices = useFrameRows("devices", {decode: "auto"})
  const interfaces = useFrameRows("interfaces", {decode: "auto"})
  const deviceMetrics = useFrameRows("device_metrics", {decode: "auto"})
  const snmpMetrics = useFrameRows("snmp_metrics", {decode: "auto"})
  const gnmiMetrics = useFrameRows("gnmi_metrics", {decode: "auto"})
  const dark = useDashboardTheme() === "dark"

  const [lens, setLens] = useState("utilization")
  const [replayFrames, setReplayFrames] = useState(initialReplayFrames)
  const [replayState, setReplayState] = useState({
    frames: initialReplayFrames,
    index: Math.max(0, initialReplayFrames.length - 1),
    playing: false,
  })
  const [selectedSiteId, setSelectedSiteId] = useState(null)

  useEffect(() => {
    if (initialReplayFrames.length > 0 || typeof fetch !== "function") return undefined
    let active = true
    fetch("/api/v1/topology/replay", {credentials: "same-origin"})
      .then((res) => (res.ok ? res.json() : null))
      .then((payload) => {
        if (!active || !Array.isArray(payload?.frames)) return
        setReplayFrames(payload.frames)
        setReplayState({
          frames: payload.frames,
          index: Math.max(0, payload.frames.length - 1),
          playing: false,
        })
      })
      .catch(() => {})
    return () => {
      active = false
    }
  }, [initialReplayFrames])

  useEffect(() => {
    if (!replayState.playing || replayState.frames.length <= 1) return undefined
    const timer = setInterval(() => {
      setReplayState((prev) => stepReplayFrame(prev, 1))
    }, 1500)
    return () => clearInterval(timer)
  }, [replayState.playing, replayState.frames.length])

  const metrics = useMemo(
    () => [...deviceMetrics, ...snmpMetrics, ...gnmiMetrics],
    [deviceMetrics, snmpMetrics, gnmiMetrics],
  )

  const model = useMemo(
    () =>
      buildNetmapViewModel({
        devices,
        interfaces,
        metrics,
        replayFrames,
        replayIndex: replayState.index,
        lens,
      }),
    [devices, interfaces, metrics, replayFrames, replayState.index, lens],
  )

  const handle = useDeckMap({
    initialViewState: {center: [-96.5, 38.5], zoom: 3.6, bearing: 0, pitch: 0},
    viewportThrottleMs: 120,
  })

  useDeckLayers(handle, {
    sites: scatter("backbone-sites", {
      data: model.sites,
      accessors: {
        getPosition: (site) => [site.longitude, site.latitude],
        getRadius: (site) => (site.alert_count > 0 ? 12 : 9),
      },
      visualProps: {
        pickable: true,
        radiusUnits: "pixels",
        stroked: true,
        filled: true,
        getFillColor: (site) => (site.is_available ? [15, 23, 42, 235] : [220, 38, 38, 240]),
        getLineColor: (site) => (site.alert_count > 0 ? [250, 204, 21, 255] : [56, 189, 248, 255]),
        lineWidthUnits: "pixels",
        getLineWidth: 2.5,
      },
      events: {
        onClick: (info) => {
          if (info?.object?.site_id) setSelectedSiteId(info.object.site_id)
        },
      },
    }),
  })

  const currentFrame = model.replay.currentFrame
  const hasMapbox = Boolean(handle?.map)

  return (
    <div className={dark ? "sr-netmap" : "sr-netmap sr-netmap-light"}>
      <style>{CSS}</style>
      <header className="sr-netmap-header">
        <h1 className="sr-netmap-title">Backbone NetMap</h1>
        <span style={{fontSize: ".75rem", opacity: 0.75}}>
          {model.summary.siteCount} sites | {model.summary.linkCount} links | {model.summary.erroredLinks} error alerts | avg {model.summary.avgUtilization}%
        </span>
        <nav className="sr-netmap-lenses" aria-label="Map lens selector">
          {LENSES.map((candidate) => (
            <button
              key={candidate}
              type="button"
              className="sr-netmap-btn"
              aria-pressed={lens === candidate ? "true" : "false"}
              onClick={() => setLens(candidate)}
            >
              {candidate}
            </button>
          ))}
        </nav>
      </header>

      <div className="sr-netmap-body">
        <section className="sr-netmap-stage">
          {hasMapbox ? (
            <div ref={handle.containerRef} style={{width: "100%", height: "100%"}} />
          ) : (
            <FallbackSvgMap
              sites={model.sites}
              links={model.links}
              dark={dark}
              onSelectSite={(site) => setSelectedSiteId(site.site_id)}
            />
          )}
        </section>

        <aside className="sr-netmap-sidebar">
          <div className="sr-netmap-legend" aria-label="Utilization band legend">
            {UTILIZATION_BANDS.map((band) => (
              <span key={band.id}>
                <span className="sr-netmap-swatch" style={{background: band.hex}} />
                {band.label}
              </span>
            ))}
            <span>
              <span className="sr-netmap-swatch" style={{background: "#facc15"}} />
              Error/discard outline
            </span>
          </div>

          {model.sites.map((site) => (
            <article
              key={site.site_id}
              className="sr-netmap-card"
              style={{borderColor: selectedSiteId === site.site_id ? "#38bdf8" : undefined}}
            >
              <div style={{display: "flex", justifyContent: "space-between", alignItems: "center"}}>
                {site.drilldown_url ? (
                  <a href={site.drilldown_url}>{site.site_name}</a>
                ) : (
                  <strong>{site.site_name}</strong>
                )}
                <span style={{opacity: 0.75}}>
                  {site.alert_count > 0 ? `${site.alert_count} alerts` : site.is_available ? "healthy" : "degraded"}
                </span>
              </div>
              <div className="sr-netmap-card-metrics">
                <div>CPU: {site.cpu_pct === null ? "n/a" : `${site.cpu_pct}%`}</div>
                <div>Mem: {site.memory_pct === null ? "n/a" : `${site.memory_pct}%`}</div>
                <div>Up: {site.uptime_label}</div>
              </div>
            </article>
          ))}
        </aside>
      </div>

      <footer className="sr-netmap-footer">
        <button
          type="button"
          className="sr-netmap-btn"
          disabled={replayState.frames.length <= 1}
          onClick={() => setReplayState((prev) => toggleReplayPlayback(prev))}
        >
          {replayState.playing ? "Pause" : "Play"}
        </button>
        <input
          className="sr-netmap-scrubber"
          type="range"
          min={0}
          max={Math.max(0, replayState.frames.length - 1)}
          value={replayState.index}
          disabled={replayState.frames.length === 0}
          onChange={(event) => setReplayState((prev) => selectReplayFrame(prev, Number(event.target.value)))}
          aria-label="Historical topology replay scrubber"
        />
        <span style={{fontVariantNumeric: "tabular-nums"}}>
          {currentFrame?.captured_at || "Live view"}
        </span>
      </footer>
    </div>
  )
}

export const mountDashboard = mountReactDashboard(BackboneNetmapDashboard, {waitForReady: true})
export default mountDashboard
