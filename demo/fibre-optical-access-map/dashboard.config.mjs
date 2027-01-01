import { defineDashboardConfig } from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "com.serviceradar.fibre-optical-access-map",
    name: "Fibre Access Optical Power Map",
    version: "0.1.0",
    vendor: "ServiceRadar",
    description:
      "Geographic OLT and access district optical RX receive-power threshold map built on @carverauto/serviceradar-dashboard-sdk/map.",
    capabilities: ["srql.execute"],
    data_frames: [
      {
        id: "access_devices",
        query: "in:devices time:last_1h",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "optical_metrics",
        query: "in:snmp_metrics time:last_1h",
        encoding: "json_rows",
        required: true,
      },
    ],
    renderer: {
      kind: "browser_module",
      interface_version: "dashboard-browser-module-v1",
      entrypoint: "mountDashboard",
      trust: "trusted",
    },
  },
  renderer: {
    entry: "src/main.jsx",
  },
  samples: {
    frames: "fixtures/synthetic.json",
  },
})
