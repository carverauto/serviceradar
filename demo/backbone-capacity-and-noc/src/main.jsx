import React from "react"
import { createRoot } from "react-dom/client"
import { useDashboardFrames } from "@carverauto/serviceradar-dashboard-sdk/react"
import { formatBps, gaugeArcPath, summarizeBackboneSeries } from "../model.js"

function Wallboard({ host }) {
  const { frames } = useDashboardFrames(host)
  const overages = frames?.billing_overages?.rows || frames?.billing_overages?.results || []
  const accounts = frames?.billing_accounts?.rows || frames?.billing_accounts?.results || []
  const summary = summarizeBackboneSeries(frames?.backbone_series?.rows || [])
  const arc = gaugeArcPath(Math.min(100, (summary.p95InBps / 10_000_000_000) * 100))

  return React.createElement(
    "div",
    { className: "min-h-screen bg-slate-950 p-6 text-slate-100" },
    React.createElement("h1", { className: "text-xl font-semibold" }, "Backbone Capacity & NOC Wallboard"),
    React.createElement(
      "div",
      { className: "mt-4 grid grid-cols-1 gap-4 md:grid-cols-3" },
      React.createElement("div", { className: "rounded border border-slate-800 bg-slate-900 p-4" }, `Active Accounts: ${accounts.length}`),
      React.createElement("div", { className: "rounded border border-slate-800 bg-slate-900 p-4" }, `Overages: ${overages.length}`),
      React.createElement("div", { className: "rounded border border-slate-800 bg-slate-900 p-4" }, `95th In: ${formatBps(summary.p95InBps)} (${arc.percent.toFixed(1)}%)`),
    ),
  )
}

export function mountDashboard(container, host) {
  const root = createRoot(container)
  root.render(React.createElement(Wallboard, { host }))
  return () => root.unmount()
}
