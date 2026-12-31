import React from "react"
import { createRoot } from "react-dom/client"
import { useDashboardFrames } from "@carverauto/serviceradar-dashboard-sdk/react"
import { useDeckMap } from "@carverauto/serviceradar-dashboard-sdk/map"
import { buildOpticalDistrictFeatures } from "../model.js"

function OpticalAccessMap({ host }) {
  const { frames } = useDashboardFrames(host)
  const districts = frames?.optical_metrics?.rows || frames?.optical_metrics?.results || []
  const features = buildOpticalDistrictFeatures(districts)
  const map = useDeckMap({ initialViewState: { center: [0, 0], zoom: 2, bearing: 0, pitch: 0 } })

  return React.createElement(
    "div",
    { className: "relative h-screen w-full bg-slate-950 text-slate-100" },
    React.createElement("div", { ref: map.containerRef, className: "h-full w-full" }),
    React.createElement(
      "div",
      { className: "absolute left-4 top-4 rounded border border-slate-700 bg-slate-900/90 p-3 text-xs" },
      `OLT Districts: ${features.length}`,
    ),
  )
}

export function mountDashboard(container, host) {
  const root = createRoot(container)
  root.render(React.createElement(OpticalAccessMap, { host }))
  return () => root.unmount()
}
