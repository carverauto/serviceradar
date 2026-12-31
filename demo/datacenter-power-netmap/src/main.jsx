import React from "react"
import { createRoot } from "react-dom/client"
import { DashboardProvider, useDashboardHost } from "@carverauto/serviceradar-dashboard-sdk/react"
import { buildPowerNetMap } from "../model.js"

const STATE_STROKE = {
  ok: "#10b981",
  warning: "#f59e0b",
  critical: "#ef4444",
  unknown: "#64748b",
}

function PowerNetMap() {
  const frames = useDashboardHost().package.frames
  const topology = frames.find((frame) => frame.id === "power_topology")?.results || []
  const metrics = frames.find((frame) => frame.id === "power_metrics")?.results || []
  const graph = buildPowerNetMap(topology, metrics)

  const maxX = Math.max(640, ...graph.nodes.map((n) => n.x + 190))
  const maxY = Math.max(260, ...graph.nodes.map((n) => n.y + 96))

  return React.createElement(
    "div",
    { className: "min-h-screen bg-slate-950 p-6 text-slate-100 space-y-4" },
    React.createElement(
      "div",
      { className: "flex flex-wrap items-center justify-between gap-2 border-b border-slate-800 pb-3" },
      React.createElement("h1", { className: "text-xl font-semibold" }, "Datacentre Power NetMap"),
      React.createElement(
        "div",
        { className: "flex items-center gap-3 text-xs text-slate-400" },
        React.createElement("span", null, `Nodes: ${graph.nodes.length}`),
        React.createElement("span", null, `Paths: ${graph.edges.length}`),
      ),
    ),
    React.createElement(
      "div",
      { className: "overflow-x-auto rounded-lg border border-slate-800 bg-slate-900 p-4" },
      React.createElement(
        "svg",
        {
          viewBox: `0 0 ${maxX} ${maxY}`,
          className: "w-full min-h-[260px]",
          role: "img",
          "aria-label": "Utility to rack outlet power distribution flow diagram",
        },
        graph.edges.map((e) => {
          const midX = (e.x1 + e.x2) / 2
          const stroke = STATE_STROKE[e.state] || STATE_STROKE.unknown
          return React.createElement(
            "g",
            { key: `${e.source_uid}-${e.target_uid}-${e.phase || "3P"}` },
            React.createElement("path", {
              d: `M ${e.x1} ${e.y1} C ${midX} ${e.y1}, ${midX} ${e.y2}, ${e.x2} ${e.y2}`,
              fill: "none",
              stroke,
              strokeWidth: e.state === "critical" ? 3 : 2,
              strokeDasharray: e.state === "unknown" ? "5 4" : undefined,
            }),
            React.createElement(
              "text",
              {
                x: midX,
                y: (e.y1 + e.y2) / 2 - 6,
                textAnchor: "middle",
                fontSize: 10,
                fill: stroke,
              },
              e.hasTelemetry
                ? `${e.utilizationPct !== null ? `${e.utilizationPct}%` : `${e.loadKw} kW`}`
                : "no telemetry",
            ),
          )
        }),
        graph.nodes.map((node) => {
          const border = STATE_STROKE[node.state] || STATE_STROKE.unknown
          return React.createElement(
            "g",
            { key: node.uid, transform: `translate(${node.x}, ${node.y})` },
            React.createElement("rect", {
              width: 150,
              height: 56,
              rx: 6,
              fill: "#0f172a",
              stroke: border,
              strokeWidth: 1.5,
            }),
            React.createElement(
              "text",
              { x: 10, y: 18, fontSize: 9, fill: "#94a3b8" },
              String(node.kind || "").toUpperCase(),
            ),
            React.createElement(
              "text",
              { x: 10, y: 34, fontSize: 11, fontWeight: 600, fill: "#f8fafc" },
              String(node.label).slice(0, 18),
            ),
            React.createElement(
              "text",
              { x: 10, y: 48, fontSize: 10, fill: border },
              node.fault
                ? "FAULT"
                : node.hasTelemetry
                  ? `${node.loadKw} kW`
                  : "telemetry unavailable",
            ),
          )
        }),
      ),
    ),
  )
}

export function mountDashboard(container, host, api) {
  const root = createRoot(container)
  root.render(React.createElement(DashboardProvider, { host, api }, React.createElement(PowerNetMap)))
  return () => root.unmount()
}
