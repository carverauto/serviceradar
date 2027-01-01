import React, { useMemo } from "react"
import { mountReactDashboard, useFrameRows } from "@carverauto/serviceradar-dashboard-sdk/react"
import { scatter, useDeckLayers, useDeckMap } from "@carverauto/serviceradar-dashboard-sdk/map"
import { buildOpticalDistrictFeatures, computeInitialViewState, rxStatusColor } from "../model.js"

function OpticalAccessMap() {
  const devices = useFrameRows("access_devices", { decode: "auto" })
  const optical = useFrameRows("optical_metrics", { decode: "auto" })

  const features = useMemo(() => buildOpticalDistrictFeatures(devices, optical), [devices, optical])
  const initialViewState = useMemo(() => computeInitialViewState(features), [features])
  const map = useDeckMap({ initialViewState })

  const counts = useMemo(() => {
    const out = { ok: 0, warning: 0, critical: 0, unknown: 0 }
    for (const f of features) {
      out[f.properties.status] = (out[f.properties.status] || 0) + 1
    }
    return out
  }, [features])

  useDeckLayers(map, {
    optical_districts: scatter("optical-districts", {
      data: features,
      accessors: {
        getPosition: (f) => f.geometry.coordinates,
        getRadius: (f) => (f.properties.status === "critical" ? 14 : 10),
      },
      visualProps: {
        pickable: true,
        radiusUnits: "pixels",
        filled: true,
        stroked: true,
        getFillColor: (f) => rxStatusColor(f.properties.status),
        getLineColor: [15, 23, 42, 255],
        lineWidthUnits: "pixels",
        getLineWidth: 2,
      },
    }),
  })

  return React.createElement(
    "div",
    { style: { position: "relative", height: "100vh", background: "#0f172a" }, className: "relative h-screen w-full bg-slate-950 text-slate-100" },
    React.createElement("div", { ref: map.containerRef, style: { position: "absolute", inset: 0 }, className: "h-full w-full" }),
    React.createElement(
      "div",
      { style: { position: "absolute", top: 16, left: 16, padding: 16, color: "#f1f5f9", background: "#0f172af2", borderRadius: 8 }, className: "absolute left-4 top-4 w-72 rounded-lg border border-slate-700 bg-slate-900/95 p-4 text-xs space-y-2 shadow-xl" },
      React.createElement("div", { className: "text-sm font-semibold text-slate-100" }, "Fibre Access Optical RX Map"),
      React.createElement(
        "div",
        { className: "grid grid-cols-2 gap-2 pt-1" },
        React.createElement("div", { className: "rounded border border-emerald-500/30 bg-emerald-500/10 px-2 py-1 text-emerald-300" }, `OK: ${counts.ok}`),
        React.createElement("div", { className: "rounded border border-amber-500/30 bg-amber-500/10 px-2 py-1 text-amber-300" }, `Warn: ${counts.warning}`),
        React.createElement("div", { className: "rounded border border-red-500/30 bg-red-500/10 px-2 py-1 text-red-300" }, `Critical: ${counts.critical}`),
        React.createElement("div", { className: "rounded border border-slate-600/40 bg-slate-800 px-2 py-1 text-slate-300" }, `No Signal: ${counts.unknown}`),
      ),
      React.createElement("div", { className: "text-[11px] text-slate-400" }, "Thresholds: OK >= -22 dBm · Warn < -22 · Crit < -27"),
    ),
  )
}

export const mountDashboard = mountReactDashboard(OpticalAccessMap)
