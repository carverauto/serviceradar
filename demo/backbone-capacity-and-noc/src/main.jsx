import React from "react"
import { createRoot } from "react-dom/client"
import { DashboardProvider, useDashboardHost } from "@carverauto/serviceradar-dashboard-sdk/react"
import { buildWallboardViewModel, formatBps, formatBytes } from "../model.js"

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

function OverageBarChart({ bars }) {
  const maxVal = Math.max(1, ...bars.map((b) => Math.max(b.p95BillableBps, b.commitmentBps)))
  const width = 640
  const height = 160
  const slotW = bars.length > 0 ? 580 / bars.length : 580
  const barW = Math.max(18, slotW * 0.42)

  return React.createElement(
    "div",
    { className: "rounded-lg border border-slate-800 bg-slate-900 p-4" },
    React.createElement("h2", { className: "text-xs font-semibold uppercase tracking-wide text-slate-400" }, "95th-Percentile Billable vs CDR Commitment"),
    bars.length === 0
      ? React.createElement("p", { className: "mt-3 text-sm text-slate-400" }, "No billing period overages in current window.")
      : React.createElement(
          "svg",
          { viewBox: `0 0 ${width} ${height}`, className: "mt-3 h-40 w-full", role: "img", "aria-label": "95th percentile vs commitment chart" },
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

function Wallboard() {
  const frames = useDashboardHost().package.frames
  const accounts = frames.find((frame) => frame.id === "billing_accounts")?.results || []
  const overages = frames.find((frame) => frame.id === "billing_overages")?.results || []
  const interfaces = frames.find((frame) => frame.id === "interfaces")?.results || []
  const vm = buildWallboardViewModel(accounts, overages, interfaces)

  return React.createElement(
    "div",
    { className: "min-h-screen bg-slate-950 p-6 text-slate-100 space-y-6" },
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
        React.createElement("div", { className: "text-xs uppercase text-slate-400" }, "Billing Overages"),
        React.createElement("div", { className: "mt-1 text-2xl font-semibold text-red-400" }, String(vm.overageCount)),
        React.createElement("div", { className: "mt-1 text-xs text-slate-400" }, `+${formatBps(vm.totalOverageBps)} over CDR`),
      ),
      React.createElement(ArcGauge, {
        label: "CDR Utilization",
        subtitle: `${formatBps(vm.totalBillableP95Bps)} / ${formatBps(vm.totalCommitmentBps)}`,
        gauge: vm.cdrGauge,
        color: vm.totalOverageBps > 0 ? "#ef4444" : "#3b82f6",
      }),
      React.createElement(ArcGauge, {
        label: "Backbone Port Capacity",
        subtitle: `${formatBps(vm.totalInterfaceCapacityBps)} total · ${formatBytes(vm.totalTransferBytes)}`,
        gauge: vm.capacityGauge,
        color: "#10b981",
      }),
    ),
    React.createElement(OverageBarChart, { bars: vm.overageBars }),
  )
}

export function mountDashboard(container, host, api) {
  const root = createRoot(container)
  root.render(React.createElement(DashboardProvider, { host, api }, React.createElement(Wallboard)))
  return () => root.unmount()
}
