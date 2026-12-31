import React from "react"
import { createRoot } from "react-dom/client"
import { useDashboardFrames } from "@carverauto/serviceradar-dashboard-sdk/react"
import { buildPowerNetMap } from "../model.js"

function PowerNetMap({ host }) {
  const { frames } = useDashboardFrames(host)
  const topology = frames?.power_topology?.rows || frames?.power_topology?.results || []
  const metrics = frames?.power_metrics?.rows || frames?.power_metrics?.results || []
  const graph = buildPowerNetMap(topology, metrics)

  return React.createElement(
    "div",
    { className: "min-h-screen bg-slate-950 p-6 text-slate-100" },
    React.createElement("h1", { className: "text-xl font-semibold" }, "Datacentre Power NetMap"),
    React.createElement(
      "div",
      { className: "mt-4 grid grid-cols-1 gap-3 md:grid-cols-2" },
      graph.edges.map((e) =>
        React.createElement(
          "div",
          {
            key: `${e.source_uid}-${e.target_uid}-${e.phase || "3P"}`,
            className: "rounded border border-slate-800 bg-slate-900 p-3 text-xs",
          },
          `${e.source_label || e.source_uid} -> ${e.target_label || e.target_uid} (${e.utilizationPct}% / ${e.state})`,
        ),
      ),
    ),
  )
}

export function mountDashboard(container, host) {
  const root = createRoot(container)
  root.render(React.createElement(PowerNetMap, { host }))
  return () => root.unmount()
}
