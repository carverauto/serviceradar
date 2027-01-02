import React, {useMemo} from "react"
import {
  mountReactDashboard,
  useDashboardFrame,
  useDashboardSettings,
  useDashboardSrql,
  useDashboardTheme,
  useFrameRowsFromFrame,
} from "@carverauto/serviceradar-dashboard-sdk/react"

import {
  TIME_RANGES,
  buildSparklineGeometry,
  buildSrqlQuery,
  formatMs,
  formatTimestamp,
  parseEffectiveFilters,
  summarizeAsteriskTelemetry,
  summarizeFrameHealth,
  toNumber,
} from "./asterisk.js"

function palette(dark) {
  if (dark) {
    return {
      bg: "#0b1220",
      card: "#111827",
      cardAlt: "#0f172a",
      border: "#1f2937",
      text: "#e5e7eb",
      muted: "#94a3b8",
      ok: "#10b981",
      warn: "#f59e0b",
      crit: "#ef4444",
      accent: "#38bdf8",
      accentSoft: "rgba(56, 189, 248, 0.14)",
      warnBg: "rgba(245, 158, 11, 0.12)",
      critBg: "rgba(239, 68, 68, 0.12)",
      tableHover: "rgba(148, 163, 184, 0.06)",
    }
  }
  return {
    bg: "#f8fafc",
    card: "#ffffff",
    cardAlt: "#f1f5f9",
    border: "#e2e8f0",
    text: "#0f172a",
    muted: "#475569",
    ok: "#059669",
    warn: "#d97706",
    crit: "#dc2626",
    accent: "#0284c7",
    accentSoft: "rgba(2, 132, 199, 0.12)",
    warnBg: "rgba(217, 119, 6, 0.10)",
    critBg: "rgba(220, 38, 38, 0.08)",
    tableHover: "rgba(15, 23, 42, 0.03)",
  }
}

function statusColor(colors, state) {
  if (state === "up" || state === "normal") return colors.ok
  if (state === "degraded" || state === "warning") return colors.warn
  if (state === "down" || state === "critical") return colors.crit
  return colors.muted
}

function SipRttChart({points, warnMs, critMs, colors, frameError, isLoading}) {
  const width = 760
  const height = 210
  const geom = useMemo(
    () => buildSparklineGeometry(points, width, height, warnMs, critMs),
    [points, warnMs, critMs],
  )

  if (geom.empty) {
    return (
      <div
        role={frameError ? "alert" : isLoading ? "status" : undefined}
        style={{
          height: 180,
          display: "flex",
          alignItems: "center",
          justifyContent: "center",
          textAlign: "center",
          padding: "0 16px",
          color: frameError ? colors.crit : colors.muted,
          background: frameError ? colors.critBg : "transparent",
          fontSize: 13,
          border: `1px dashed ${frameError ? colors.crit : colors.border}`,
          borderRadius: 8,
        }}
      >
        {frameError
          ? `SIP RTT telemetry unavailable (frame ${frameError.id}: ${frameError.reason}).`
          : isLoading
            ? "Loading SIP RTT telemetry..."
            : "No SIP RTT samples match the active filter and time range."}
      </div>
    )
  }

  return (
    <svg
      viewBox={`0 0 ${width} ${height}`}
      style={{width: "100%", height: "auto", display: "block"}}
      role="img"
      aria-label="Asterisk SIP RTT latency trend chart"
    >
      <line
        x1={geom.padLeft}
        y1={geom.padTop}
        x2={geom.padLeft}
        y2={geom.padTop + geom.innerH}
        stroke={colors.border}
        strokeWidth="1"
      />
      <line
        x1={geom.padLeft}
        y1={geom.padTop + geom.innerH}
        x2={geom.padLeft + geom.innerW}
        y2={geom.padTop + geom.innerH}
        stroke={colors.border}
        strokeWidth="1"
      />
      <text x={geom.padLeft - 6} y={geom.padTop + 8} textAnchor="end" fontSize="10" fill={colors.muted}>
        {Math.round(geom.maxY)}
      </text>
      <text x={geom.padLeft - 6} y={geom.padTop + geom.innerH} textAnchor="end" fontSize="10" fill={colors.muted}>
        0
      </text>
      <g>
        <line
          x1={geom.padLeft}
          y1={geom.warnY}
          x2={geom.padLeft + geom.innerW}
          y2={geom.warnY}
          stroke={colors.warn}
          strokeDasharray="4 4"
          strokeWidth="1.2"
        />
        <text
          x={geom.padLeft + geom.innerW}
          y={Math.max(12, geom.warnY - 4)}
          textAnchor="end"
          fontSize="10"
          fill={colors.warn}
        >
          warn {warnMs} ms
        </text>
      </g>
      <g>
        <line
          x1={geom.padLeft}
          y1={geom.critY}
          x2={geom.padLeft + geom.innerW}
          y2={geom.critY}
          stroke={colors.crit}
          strokeDasharray="4 4"
          strokeWidth="1.2"
        />
        <text
          x={geom.padLeft + geom.innerW}
          y={Math.max(12, geom.critY - 4)}
          textAnchor="end"
          fontSize="10"
          fill={colors.crit}
        >
          crit {critMs} ms
        </text>
      </g>
      <path d={geom.areaPath} fill={colors.accentSoft} />
      <path d={geom.linePath} fill="none" stroke={colors.accent} strokeWidth="2" strokeLinejoin="round" />
      {geom.coords.map((pt, idx) => (
        <circle key={idx} cx={pt.x} cy={pt.y} r="3" fill={pt.value >= critMs ? colors.crit : pt.value >= warnMs ? colors.warn : colors.accent}>
          <title>{pt.label}</title>
        </circle>
      ))}
      <text x={geom.padLeft} y={height - 6} fontSize="10" fill={colors.muted}>
        {formatTimestamp(points[0].timestamp)}
      </text>
      <text x={geom.padLeft + geom.innerW} y={height - 6} textAnchor="end" fontSize="10" fill={colors.muted}>
        {formatTimestamp(points[points.length - 1].timestamp)}
      </text>
    </svg>
  )
}

export function Dashboard() {
  const dark = useDashboardTheme() === "dark"
  const colors = useMemo(() => palette(dark), [dark])
  const settings = useDashboardSettings() || {}
  const srql = useDashboardSrql()

  const probeFrame = useDashboardFrame("probe_health")
  const rttFrame = useDashboardFrame("sip_rtt")
  const onlineFrame = useDashboardFrame("ari_endpoints")
  const totalFrame = useDashboardFrame("ari_endpoints_total")
  const probeRows = useFrameRowsFromFrame(probeFrame, {decode: "auto"}) || []
  const rttRows = useFrameRowsFromFrame(rttFrame, {decode: "auto"}) || []
  const onlineRows = useFrameRowsFromFrame(onlineFrame, {decode: "auto"}) || []
  const totalRows = useFrameRowsFromFrame(totalFrame, {decode: "auto"}) || []

  const frameHealth = useMemo(
    () =>
      summarizeFrameHealth({
        probe_health: probeFrame,
        sip_rtt: rttFrame,
        ari_endpoints: onlineFrame,
        ari_endpoints_total: totalFrame,
      }),
    [probeFrame, rttFrame, onlineFrame, totalFrame],
  )

  const probeFrameError = frameHealth.errorFrames.find((f) => f.id === "probe_health") || null
  const rttFrameError = frameHealth.errorFrames.find((f) => f.id === "sip_rtt") || null
  const probeFrameLoading = frameHealth.loadingFrames.some((f) => f.id === "probe_health")
  const rttFrameLoading = frameHealth.loadingFrames.some((f) => f.id === "sip_rtt")
  const ariFrameLoading =
    frameHealth.loadingFrames.some((f) => f.id === "ari_endpoints" || f.id === "ari_endpoints_total") ||
    (!onlineFrame && !totalFrame && frameHealth.hasLoading)

  const {timeRange, hostFilter, checkFilter} = useMemo(
    () => parseEffectiveFilters(probeFrame?.query || rttFrame?.query || ""),
    [probeFrame?.query, rttFrame?.query],
  )

  const warnMs = toNumber(settings.sip_rtt_warn_ms, 150) ?? 150
  const critMs = toNumber(settings.sip_rtt_crit_ms, 500) ?? 500

  const summary = useMemo(
    () =>
      summarizeAsteriskTelemetry({
        probeRows,
        rttRows,
        onlineRows,
        totalRows,
        hostFilter,
        checkFilter,
        warnMs,
        critMs,
      }),
    [probeRows, rttRows, onlineRows, totalRows, hostFilter, checkFilter, warnMs, critMs],
  )

  function pushFrameQueries(nextRange, nextHost, nextCheck) {
    if (!srql || typeof srql.update !== "function") return
    const probeQuery = buildSrqlQuery("asterisk.probe.up", nextRange, nextHost, nextCheck)
    srql.update(probeQuery, {
      probe_health: probeQuery,
      sip_rtt: buildSrqlQuery("asterisk.sip.rtt_ms", nextRange, nextHost, nextCheck),
      ari_endpoints: buildSrqlQuery("asterisk.ari.endpoints_online", nextRange, nextHost, "all"),
      ari_endpoints_total: buildSrqlQuery("asterisk.ari.endpoints_total", nextRange, nextHost, "all"),
    })
  }

  function applyTimeRange(nextRange) {
    pushFrameQueries(nextRange, hostFilter, checkFilter)
  }

  function applyHostFilter(nextHost) {
    pushFrameQueries(timeRange, nextHost, checkFilter)
  }

  function applyCheckFilter(nextCheck) {
    pushFrameQueries(timeRange, hostFilter, nextCheck)
  }

  const cardStyle = {
    background: colors.card,
    border: `1px solid ${colors.border}`,
    borderRadius: 10,
    padding: "14px 16px",
  }

  const controlStyle = {
    background: colors.card,
    color: colors.text,
    border: `1px solid ${colors.border}`,
    borderRadius: 6,
    padding: "5px 10px",
    fontSize: 12,
  }

  const probeCountColor =
    summary.probesTotal === 0
      ? colors.muted
      : summary.probesUp === summary.probesTotal
        ? colors.ok
        : summary.probesUp === 0
          ? colors.crit
          : colors.warn

  return (
    <div
      style={{
        minHeight: "100%",
        background: colors.bg,
        color: colors.text,
        fontFamily: "ui-sans-serif, system-ui, -apple-system, sans-serif",
        padding: 18,
        boxSizing: "border-box",
        display: "flex",
        flexDirection: "column",
        gap: 14,
      }}
    >
      <header
        style={{
          display: "flex",
          flexWrap: "wrap",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 12,
        }}
      >
        <div>
          <h1 style={{margin: 0, fontSize: 18, fontWeight: 600}}>Asterisk PBX Monitoring</h1>
          <p style={{margin: "3px 0 0", fontSize: 12, color: colors.muted}}>
            SIP signaling probes, RTT latency thresholds, and ARI endpoint availability (source: plugin:asterisk)
          </p>
        </div>

        <div style={{display: "flex", flexWrap: "wrap", alignItems: "center", gap: 8}}>
          <select
            aria-label="Filter by PBX host"
            style={controlStyle}
            value={hostFilter}
            onChange={(e) => applyHostFilter(e.target.value)}
          >
            <option value="all">All PBX hosts</option>
            {summary.hostOptions.map((host) => (
              <option key={host} value={host}>{host}</option>
            ))}
          </select>

          <select
            aria-label="Filter by check mode"
            style={controlStyle}
            value={checkFilter}
            onChange={(e) => applyCheckFilter(e.target.value)}
          >
            <option value="all">All check modes</option>
            {summary.checkOptions.map((check) => (
              <option key={check} value={check}>{check}</option>
            ))}
          </select>

          <div
            role="group"
            aria-label="Time range selector"
            style={{display: "inline-flex", border: `1px solid ${colors.border}`, borderRadius: 6, overflow: "hidden"}}
          >
            {TIME_RANGES.map((tr) => {
              const active = tr.id === timeRange
              return (
                <button
                  key={tr.id}
                  type="button"
                  aria-pressed={active}
                  onClick={() => applyTimeRange(tr.id)}
                  style={{
                    border: 0,
                    padding: "5px 10px",
                    fontSize: 12,
                    cursor: "pointer",
                    background: active ? colors.accent : colors.card,
                    color: active ? "#ffffff" : colors.text,
                    fontWeight: active ? 600 : 400,
                  }}
                >
                  {tr.label}
                </button>
              )
            })}
          </div>
        </div>
      </header>

      {frameHealth.hasStale && (
        <div
          role="alert"
          style={{
            background: colors.warnBg,
            border: `1px solid ${colors.warn}`,
            borderRadius: 8,
            padding: "10px 14px",
            fontSize: 12,
            color: colors.text,
          }}
        >
          <strong style={{color: colors.warn}}>Stale telemetry:</strong>{" "}
          Refresh failed for{" "}
          {frameHealth.staleFrames
            .map((f) => {
              const asOf = f.refreshedAt ? ` (last refreshed ${formatTimestamp(f.refreshedAt)})` : ""
              return `${f.id}: ${f.reason}${asOf}`
            })
            .join("; ")}
          . Displaying retained rows from the previous successful query.
        </div>
      )}

      {frameHealth.hasErrors && (
        <div
          role="alert"
          style={{
            background: colors.critBg,
            border: `1px solid ${colors.crit}`,
            borderRadius: 8,
            padding: "10px 14px",
            fontSize: 12,
            color: colors.text,
          }}
        >
          <strong style={{color: colors.crit}}>Telemetry query failed:</strong>{" "}
          {frameHealth.errorFrames.map((f) => `${f.id}: ${f.reason}`).join("; ")}.
        </div>
      )}

      <section
        style={{
          display: "grid",
          gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))",
          gap: 12,
        }}
      >
        <div style={cardStyle}>
          <div style={{fontSize: 11, color: colors.muted, textTransform: "uppercase", letterSpacing: 0.5}}>
            PBX Probes Up
          </div>
          <div style={{display: "flex", alignItems: "baseline", gap: 8, marginTop: 8}}>
            <span style={{fontSize: 26, fontWeight: 700, color: probeCountColor, fontVariantNumeric: "tabular-nums"}}>
              {summary.probesTotal > 0 ? `${summary.probesUp}/${summary.probesTotal}` : "--"}
            </span>
            <span style={{fontSize: 12, color: colors.muted}}>
              {summary.probesTotal > 0
                ? "up"
                : probeFrameError
                  ? "unavailable"
                  : probeFrameLoading
                    ? "loading..."
                    : "no probes"}
            </span>
          </div>
        </div>

        <div style={cardStyle}>
          <div style={{fontSize: 11, color: colors.muted, textTransform: "uppercase", letterSpacing: 0.5}}>
            SIP RTT (Latest / Avg)
          </div>
          <div style={{display: "flex", alignItems: "baseline", gap: 8, marginTop: 8}}>
            <span
              style={{
                fontSize: 26,
                fontWeight: 700,
                fontVariantNumeric: "tabular-nums",
                color:
                  summary.latestRtt !== null && summary.latestRtt >= critMs
                    ? colors.crit
                    : summary.latestRtt !== null && summary.latestRtt >= warnMs
                      ? colors.warn
                      : colors.text,
              }}
            >
              {formatMs(summary.latestRtt)}
            </span>
            <span style={{fontSize: 12, color: colors.muted}}>
              {summary.latestRtt !== null
                ? `avg ${formatMs(summary.avgRtt)}`
                : rttFrameError
                  ? "unavailable"
                  : rttFrameLoading
                    ? "loading..."
                    : `avg ${formatMs(summary.avgRtt)}`}
            </span>
          </div>
        </div>

        <div style={cardStyle}>
          <div style={{fontSize: 11, color: colors.muted, textTransform: "uppercase", letterSpacing: 0.5}}>
            ARI Endpoints Online / Total
          </div>
          <div style={{display: "flex", alignItems: "baseline", gap: 8, marginTop: 8}}>
            <span style={{fontSize: 26, fontWeight: 700, fontVariantNumeric: "tabular-nums"}}>
              {summary.endpointsOnline !== null ? summary.endpointsOnline : "--"}
              {" / "}
              {summary.endpointsTotal !== null ? summary.endpointsTotal : "--"}
            </span>
            <span style={{fontSize: 12, color: colors.muted}}>
              {summary.endpointsOnline !== null || summary.endpointsTotal !== null
                ? "registered"
                : ariFrameLoading
                  ? "loading..."
                  : "registered"}
            </span>
          </div>
        </div>
      </section>

      <section style={cardStyle}>
        <div style={{display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10}}>
          <h2 style={{margin: 0, fontSize: 14, fontWeight: 600}}>SIP RTT Latency Trend</h2>
          <span style={{fontSize: 11, color: colors.muted}}>
            warn {warnMs} ms | crit {critMs} ms | window {timeRange}
          </span>
        </div>
        <SipRttChart
          points={summary.rttPoints}
          warnMs={warnMs}
          critMs={critMs}
          colors={colors}
          frameError={rttFrameError}
          isLoading={rttFrameLoading}
        />
      </section>

      <section style={cardStyle}>
        <div style={{display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10}}>
          <h2 style={{margin: 0, fontSize: 14, fontWeight: 600}}>Probe Status</h2>
          <span style={{fontSize: 11, color: colors.muted}}>
            {summary.tableRows.length === 0 && probeFrameLoading ? "Loading..." : `${summary.tableRows.length} rows`}
          </span>
        </div>

        {summary.tableRows.length === 0 ? (
          <div
            role={probeFrameError ? "alert" : probeFrameLoading ? "status" : undefined}
            style={{
              padding: "28px 12px",
              textAlign: "center",
              color: probeFrameError ? colors.crit : colors.muted,
              background: probeFrameError ? colors.critBg : "transparent",
              fontSize: 13,
              border: `1px dashed ${probeFrameError ? colors.crit : colors.border}`,
              borderRadius: 8,
            }}
          >
            {probeFrameError
              ? `Asterisk PBX probe telemetry unavailable (frame ${probeFrameError.id}: ${probeFrameError.reason}).`
              : probeFrameLoading
                ? "Loading Asterisk PBX probe telemetry..."
                : "No Asterisk PBX probe telemetry received yet. Ensure the asterisk Wasm plugin (0.1.0+) is assigned and publishing metrics."}
          </div>
        ) : (
          <div style={{overflowX: "auto"}}>
            <table style={{width: "100%", borderCollapse: "collapse", fontSize: 12}}>
              <thead>
                <tr style={{textAlign: "left", borderBottom: `1px solid ${colors.border}`, color: colors.muted}}>
                  <th style={{padding: "8px 10px"}}>Host / Device</th>
                  <th style={{padding: "8px 10px"}}>Check</th>
                  <th style={{padding: "8px 10px"}}>Transport</th>
                  <th style={{padding: "8px 10px"}}>Status Code</th>
                  <th style={{padding: "8px 10px"}}>RTT (ms)</th>
                  <th style={{padding: "8px 10px"}}>Status</th>
                  <th style={{padding: "8px 10px"}}>Last Observed</th>
                </tr>
              </thead>
              <tbody>
                {summary.tableRows.map((row) => (
                  <tr key={row.key} style={{borderBottom: `1px solid ${colors.border}`}}>
                    <td style={{padding: "8px 10px", fontWeight: 500}}>{row.deviceLabel}</td>
                    <td style={{padding: "8px 10px"}}>
                      <code style={{fontSize: 11}}>{row.check}</code>
                    </td>
                    <td style={{padding: "8px 10px"}}>{row.transport}</td>
                    <td style={{padding: "8px 10px", fontVariantNumeric: "tabular-nums"}}>{row.statusCode}</td>
                    <td
                      style={{
                        padding: "8px 10px",
                        fontVariantNumeric: "tabular-nums",
                        color: statusColor(colors, row.rttState),
                        fontWeight: row.rttState === "normal" ? 400 : 600,
                      }}
                    >
                      {formatMs(row.rttMs)}
                    </td>
                    <td style={{padding: "8px 10px"}}>
                      <span
                        style={{
                          display: "inline-flex",
                          alignItems: "center",
                          gap: 5,
                          color: row.up ? colors.ok : colors.crit,
                          fontWeight: 600,
                        }}
                      >
                        <span
                          style={{
                            width: 7,
                            height: 7,
                            borderRadius: "50%",
                            background: row.up ? colors.ok : colors.crit,
                          }}
                        />
                        {row.up ? "UP" : "DOWN"}
                      </span>
                    </td>
                    <td style={{padding: "8px 10px", color: colors.muted, fontVariantNumeric: "tabular-nums"}}>
                      {formatTimestamp(row.timestamp)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </div>
  )
}

export const mountDashboard = mountReactDashboard(Dashboard)
export default mountDashboard
