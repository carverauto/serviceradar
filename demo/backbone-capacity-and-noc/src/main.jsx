import React from "react"
import { mountReactDashboard, useFrameRows } from "@carverauto/serviceradar-dashboard-sdk/react"
import { buildWallboardViewModel, formatBps, formatBytes } from "../model.js"

const STACK_COLORS = ["#3b82f6", "#10b981", "#8b5cf6", "#f59e0b", "#06b6d4", "#ec4899"]

function ArcGauge({ label, subtitle, gauge, color }) {
  return React.createElement(
    "div",
    { className: "rounded-lg border border-slate-800 bg-slate-900 p-4 flex items-center justify-between" },
    React.createElement(
      "div",
      null,
      React.createElement("div", { className: "text-xs uppercase text-slate-400" }, label),
      React.createElement("div", { className: "mt-1 text-xl font-semibold text-slate-100" }, `${gauge.percent.toFixed(1)}%`),
      React.createElement("div", { className: "mt-1 text-xs text-slate-400" }, subtitle),
    ),
    React.createElement(
      "svg",
      { viewBox: "0 0 100 60", className: "h-14 w-24", role: "img", "aria-label": label },
      React.createElement("path", {
        d: "M 10 50 A 40 40 0 0 1 90 50",
        fill: "none",
        stroke: "#1e293b",
        strokeWidth: 8,
        strokeLinecap: "round",
      }),
      React.createElement("path", {
        d: gauge.path,
        fill: "none",
        stroke: color,
        strokeWidth: 8,
        strokeLinecap: "round",
      }),
    ),
  )
}

function BackboneStackedChart({ backbone }) {
  const buckets = backbone.series.map((p) => p.bucket_start)
  const maxBps = Math.max(
    1,
    ...backbone.series.map((p) => Math.max(p.in_bps || 0, p.out_bps || 0)),
  )
  const width = 640
  const height = 170
  const padX = 24
  const padY = 16
  const plotW = width - padX * 2
  const plotH = height - padY * 2
  const count = Math.max(buckets.length - 1, 1)

  const linkMaps = backbone.links.map((link) => {
    const byBucket = new Map(link.series.map((p) => [p.bucket_start, p]))
    return { portKey: link.portKey, byBucket }
  })

  const cumulativeBase = new Array(buckets.length).fill(0)
  const polygons = linkMaps.map((link, idx) => {
    const topVals = buckets.map((b, i) => cumulativeBase[i] + (link.byBucket.get(b)?.in_bps || 0))
    const upperPts = topVals.map((val, i) => {
      const x = padX + (plotW * i) / count
      const y = padY + plotH - (val / maxBps) * plotH
      return `${x.toFixed(1)},${y.toFixed(1)}`
    })
    const lowerPts = [...cumulativeBase]
      .map((val, i) => {
        const x = padX + (plotW * i) / count
        const y = padY + plotH - (val / maxBps) * plotH
        return `${x.toFixed(1)},${y.toFixed(1)}`
      })
      .reverse()
    for (let i = 0; i < buckets.length; i += 1) {
      cumulativeBase[i] = topVals[i]
    }
    return {
      portKey: link.portKey,
      color: STACK_COLORS[idx % STACK_COLORS.length],
      points: [...upperPts, ...lowerPts].join(" "),
    }
  })

  const outLine = backbone.series
    .map((p, i) => {
      const x = padX + (plotW * i) / count
      const y = padY + plotH - ((p.out_bps || 0) / maxBps) * plotH
      return `${x.toFixed(1)},${y.toFixed(1)}`
    })
    .join(" ")

  return React.createElement(
    "div",
    { className: "rounded-lg border border-slate-800 bg-slate-900 p-4 space-y-4" },
    React.createElement("h2", { className: "text-xs font-semibold uppercase tracking-wide text-slate-400" }, "Aggregated Backbone Capacity (Stacked Inbound & Combined Outbound)"),
    buckets.length === 0
      ? React.createElement("p", { className: "text-sm text-slate-400" }, "No backbone link series in current window.")
      : React.createElement(
          "svg",
          { viewBox: `0 0 ${width} ${height}`, className: "h-44 w-full", role: "img", "aria-label": "Aggregated backbone stacked chart" },
          polygons.map((poly) =>
            React.createElement("polygon", {
              key: poly.portKey,
              points: poly.points,
              fill: poly.color,
              fillOpacity: 0.45,
              stroke: poly.color,
              strokeWidth: 1.2,
            }),
          ),
          React.createElement("polyline", {
            points: outLine,
            fill: "none",
            stroke: "#f8fafc",
            strokeWidth: 1.8,
            strokeDasharray: "4 3",
          }),
        ),
    backbone.links.length > 0 &&
      React.createElement(
        "div",
        { className: "overflow-x-auto" },
        React.createElement(
          "table",
          { className: "w-full text-left text-xs font-mono text-slate-300" },
          React.createElement(
            "thead",
            { className: "border-b border-slate-800 text-slate-400" },
            React.createElement(
              "tr",
              null,
              React.createElement("th", { className: "py-1.5 pr-3" }, "Link"),
              React.createElement("th", { className: "py-1.5 pr-3" }, "Now (In / Out)"),
              React.createElement("th", { className: "py-1.5 pr-3" }, "Avg (In / Out)"),
              React.createElement("th", { className: "py-1.5 pr-3" }, "Max (In / Out)"),
              React.createElement("th", { className: "py-1.5 pr-3" }, "95th"),
              React.createElement("th", { className: "py-1.5" }, "Total"),
            ),
          ),
          React.createElement(
            "tbody",
            null,
            backbone.links.map((link) =>
              React.createElement(
                "tr",
                { key: link.portKey, className: "border-b border-slate-800/60" },
                React.createElement("td", { className: "py-1.5 pr-3 text-slate-100" }, link.portKey),
                React.createElement("td", { className: "py-1.5 pr-3" }, `${formatBps(link.nowInBps)} / ${formatBps(link.nowOutBps)}`),
                React.createElement("td", { className: "py-1.5 pr-3" }, `${formatBps(link.avgInBps)} / ${formatBps(link.avgOutBps)}`),
                React.createElement("td", { className: "py-1.5 pr-3" }, `${formatBps(link.maxInBps)} / ${formatBps(link.maxOutBps)}`),
                React.createElement("td", { className: "py-1.5 pr-3 text-blue-300" }, formatBps(link.p95BillableBps)),
                React.createElement("td", { className: "py-1.5" }, formatBytes(link.totalInBytes + link.totalOutBytes)),
              ),
            ),
            React.createElement(
              "tr",
              { className: "font-semibold text-slate-100 bg-slate-800/40" },
              React.createElement("td", { className: "py-1.5 pr-3" }, "Combined"),
              React.createElement("td", { className: "py-1.5 pr-3" }, `${formatBps(backbone.combined.nowInBps)} / ${formatBps(backbone.combined.nowOutBps)}`),
              React.createElement("td", { className: "py-1.5 pr-3" }, `${formatBps(backbone.combined.avgInBps)} / ${formatBps(backbone.combined.avgOutBps)}`),
              React.createElement("td", { className: "py-1.5 pr-3" }, `${formatBps(backbone.combined.maxInBps)} / ${formatBps(backbone.combined.maxOutBps)}`),
              React.createElement("td", { className: "py-1.5 pr-3 text-emerald-300" }, formatBps(backbone.combined.p95BillableBps)),
              React.createElement("td", { className: "py-1.5" }, formatBytes(backbone.combined.totalInBytes + backbone.combined.totalOutBytes)),
            ),
          ),
        ),
      ),
  )
}

function DualAxisTrafficErrorsChart({ points }) {
  const width = 640
  const height = 150
  const padX = 24
  const padY = 16
  const plotW = width - padX * 2
  const plotH = height - padY * 2
  const count = Math.max(points.length - 1, 1)
  const maxTraffic = Math.max(1, ...points.map((p) => Math.max(p.inBps, p.outBps)))
  const maxErr = Math.max(1, ...points.map((p) => p.errorsPerSec + p.discardsPerSec))

  const lineFor = (vals, scaleMax) =>
    vals
      .map((v, i) => {
        const x = padX + (plotW * i) / count
        const y = padY + plotH - (v / scaleMax) * plotH
        return `${x.toFixed(1)},${y.toFixed(1)}`
      })
      .join(" ")

  return React.createElement(
    "div",
    { className: "rounded-lg border border-slate-800 bg-slate-900 p-4" },
    React.createElement("h2", { className: "text-xs font-semibold uppercase tracking-wide text-slate-400" }, "Dual-Axis Traffic (bps) & Packet Errors / Discards (err/s)"),
    points.length === 0
      ? React.createElement("p", { className: "mt-3 text-sm text-slate-400" }, "No dual-axis traffic/error samples in window.")
      : React.createElement(
          "svg",
          { viewBox: `0 0 ${width} ${height}`, className: "mt-3 h-36 w-full", role: "img", "aria-label": "Dual axis traffic and errors chart" },
          React.createElement("polyline", {
            points: lineFor(points.map((p) => p.inBps), maxTraffic),
            fill: "none",
            stroke: "#3b82f6",
            strokeWidth: 2,
          }),
          React.createElement("polyline", {
            points: lineFor(points.map((p) => p.outBps), maxTraffic),
            fill: "none",
            stroke: "#10b981",
            strokeWidth: 1.8,
          }),
          React.createElement("polyline", {
            points: lineFor(points.map((p) => p.errorsPerSec + p.discardsPerSec), maxErr),
            fill: "none",
            stroke: "#ef4444",
            strokeWidth: 1.6,
            strokeDasharray: "3 2",
          }),
        ),
  )
}

function CdrBarChart({ bars, title, emptyLabel }) {
  const maxVal = Math.max(1, ...bars.map((b) => Math.max(b.p95BillableBps, b.commitmentBps)))
  const width = 640
  const height = 160
  const slotW = bars.length > 0 ? 580 / bars.length : 580
  const barW = Math.max(18, slotW * 0.42)

  return React.createElement(
    "div",
    { className: "rounded-lg border border-slate-800 bg-slate-900 p-4" },
    React.createElement("h2", { className: "text-xs font-semibold uppercase tracking-wide text-slate-400" }, title),
    bars.length === 0
      ? React.createElement("p", { className: "mt-3 text-sm text-slate-400" }, emptyLabel)
      : React.createElement(
          "svg",
          { viewBox: `0 0 ${width} ${height}`, className: "mt-3 h-40 w-full", role: "img", "aria-label": title },
          bars.map((bar, idx) => {
            const x = 30 + idx * slotW + (slotW - barW * 2 - 4) / 2
            const commitH = Math.max(3, (bar.commitmentBps / maxVal) * 115)
            const p95H = Math.max(3, (bar.p95BillableBps / maxVal) * 115)
            return React.createElement(
              "g",
              { key: `${bar.accountName}-${idx}` },
              React.createElement("rect", {
                x,
                y: 132 - commitH,
                width: barW,
                height: commitH,
                rx: 2,
                fill: "#334155",
              }),
              React.createElement("rect", {
                x: x + barW + 4,
                y: 132 - p95H,
                width: barW,
                height: p95H,
                rx: 2,
                fill: bar.overageBps > 0 ? "#ef4444" : "#3b82f6",
              }),
              React.createElement(
                "text",
                { x: x + barW + 2, y: 150, textAnchor: "middle", fontSize: 10, fill: "#94a3b8" },
                bar.accountName.slice(0, 18),
              ),
            )
          }),
        ),
  )
}

function SensorTilesPanel({ tiles }) {
  const badgeClass = (status) => {
    if (status === "critical") return "border-red-500/50 bg-red-950/50 text-red-300"
    if (status === "warning") return "border-amber-500/50 bg-amber-950/50 text-amber-300"
    return "border-emerald-500/40 bg-emerald-950/30 text-emerald-300"
  }

  return React.createElement(
    "div",
    { className: "rounded-lg border border-slate-800 bg-slate-900 p-4" },
    React.createElement("h2", { className: "text-xs font-semibold uppercase tracking-wide text-slate-400" }, "NOC Sensor Tiles"),
    tiles.length === 0
      ? React.createElement("p", { className: "mt-3 text-sm text-slate-400" }, "No sensor readings in current window.")
      : React.createElement(
          "div",
          { className: "mt-3 grid grid-cols-1 gap-3 sm:grid-cols-2 md:grid-cols-4" },
          tiles.map((tile) =>
            React.createElement(
              "div",
              { key: tile.id, className: `rounded-md border p-3 ${badgeClass(tile.status)}` },
              React.createElement("div", { className: "text-[11px] font-mono opacity-80 truncate" }, tile.deviceId),
              React.createElement("div", { className: "mt-1 text-xs font-medium text-slate-100 truncate" }, tile.label),
              React.createElement("div", { className: "mt-1 text-lg font-semibold font-mono" }, `${tile.value} ${tile.unit}`.trim()),
            ),
          ),
        ),
  )
}

function Wallboard() {
  const accounts = useFrameRows("billing_accounts", { decode: "auto" })
  const periods = useFrameRows("billing_periods", { decode: "auto" })
  const interfaces = useFrameRows("interfaces", { decode: "auto" })
  const backboneSeries = useFrameRows("backbone_series", { decode: "auto" })
  const sensorMetrics = useFrameRows("sensor_metrics", { decode: "auto" })
  const vm = buildWallboardViewModel(accounts, periods, interfaces, backboneSeries, sensorMetrics)

  return React.createElement(
    "div",
    { className: "noc-wallboard min-h-screen bg-slate-950 p-6 text-slate-100 space-y-6" },
    React.createElement("style", null, `
      .noc-wallboard { min-height: 100vh; background: #020617; color: #f1f5f9; padding: 20px; font-size: 13px; }
      .noc-wallboard > * + * { margin-top: 14px; }
      .noc-wallboard .flex { display: flex; gap: 12px; align-items: center; justify-content: space-between; }
      .noc-wallboard .rounded-lg { padding: 14px; background: #0f172a; border: 1px solid #1e293b; border-radius: 8px; }
      .noc-wallboard h1 { margin: 0; font-size: 21px; }
      .noc-wallboard h2 { margin: 0 0 8px; font-size: 13px; color: #cbd5e1; }
      .noc-wallboard .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(235px, 1fr)); gap: 12px; }
      .noc-wallboard .grid svg { width: 96px; height: 56px; }
      .noc-wallboard .grid .font-semibold { font-weight: 600; font-size: 18px; }
      .noc-wallboard .grid .rounded-md { padding: 10px; border: 1px solid currentColor; border-radius: 6px; }
      .noc-wallboard .text-emerald-300 { color: #6ee7b7; }
      .noc-wallboard .text-amber-300 { color: #fcd34d; }
      .noc-wallboard .text-red-300 { color: #fca5a5; }
      .noc-wallboard svg.w-full { width: 100%; height: 150px; }
      .noc-wallboard table { width: 100%; text-align: left; font-size: 12px; }
      .noc-wallboard td, .noc-wallboard th { padding: 5px; }
      .noc-wallboard .overflow-x-auto { overflow-x: auto; }
    `),
    React.createElement(
      "div",
      { className: "flex items-center justify-between border-b border-slate-800 pb-4" },
      React.createElement("h1", { className: "text-xl font-semibold" }, "Backbone Capacity & NOC Wallboard"),
      React.createElement("span", { className: "text-xs font-mono text-slate-400" }, `Interfaces Up: ${vm.upInterfaces}/${vm.interfaceCount}`),
    ),
    React.createElement(
      "div",
      { className: "grid grid-cols-1 gap-4 md:grid-cols-4" },
      React.createElement(
        "div",
        { className: "rounded-lg border border-slate-800 bg-slate-900 p-4" },
        React.createElement("div", { className: "text-xs uppercase text-slate-400" }, "Active Accounts"),
        React.createElement("div", { className: "mt-1 text-2xl font-semibold" }, String(vm.activeAccounts)),
        React.createElement("div", { className: "mt-1 text-xs text-slate-400" }, `CDR Total: ${formatBps(vm.totalCommitmentBps)}`),
      ),
      React.createElement(
        "div",
        { className: "rounded-lg border border-slate-800 bg-slate-900 p-4" },
        React.createElement("div", { className: "text-xs uppercase text-slate-400" }, "Historical Overages"),
        React.createElement("div", { className: "mt-1 text-2xl font-semibold text-red-400" }, String(vm.overageCount)),
        React.createElement("div", { className: "mt-1 text-xs text-slate-400" }, `Current over CDR: +${formatBps(vm.totalOverageBps)}`),
      ),
      React.createElement(ArcGauge, {
        label: "Current CDR Utilization",
        subtitle: `${formatBps(vm.totalBillableP95Bps)} / ${formatBps(vm.totalCommitmentBps)}`,
        gauge: vm.cdrGauge,
        color: vm.totalOverageBps > 0 ? "#ef4444" : "#3b82f6",
      }),
      React.createElement(ArcGauge, {
        label: "Displayed Backbone Capacity",
        subtitle: `${formatBps(vm.totalInterfaceCapacityBps)} scoped · ${formatBytes(vm.totalTransferBytes)}`,
        gauge: vm.capacityGauge,
        color: "#10b981",
      }),
    ),
    React.createElement(BackboneStackedChart, { backbone: vm.backbone }),
    React.createElement(DualAxisTrafficErrorsChart, { points: vm.backbone.dualAxisPoints }),
    React.createElement(CdrBarChart, {
      bars: vm.currentCdrBars,
      title: "Current Period 95th-Percentile vs CDR Commitment",
      emptyLabel: "No active billing periods in current window.",
    }),
    React.createElement(SensorTilesPanel, { tiles: vm.sensorTiles }),
  )
}

export const mountDashboard = mountReactDashboard(Wallboard)
