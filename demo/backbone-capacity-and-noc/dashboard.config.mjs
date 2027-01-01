import { defineDashboardConfig } from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "com.serviceradar.backbone-capacity-and-noc",
    name: "Backbone Capacity & NOC Wallboard",
    version: "0.1.0",
    vendor: "ServiceRadar",
    description:
      "Aggregated multi-port backbone capacity, dual-axis interface traffic and errors/discards, 95th-percentile billing commitments and overage history, utilization arc gauges, and NOC sensor tiles.",
    capabilities: ["srql.execute"],
    data_frames: [
      {
        id: "billing_accounts",
        query: "in:billing_accounts status:active",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "billing_periods",
        query: "in:billing_periods sort:period_start:desc",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "interfaces",
        query: "in:interfaces time:last_1h",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "backbone_series",
        query: "in:snmp_metrics time:last_1h sort:timestamp:asc",
        encoding: "json_rows",
        required: false,
      },
      {
        id: "sensor_metrics",
        query: "in:power_metrics time:last_1h sort:timestamp:desc",
        encoding: "json_rows",
        required: false,
      },
    ],
    renderer: {
      kind: "browser_module",
      interface_version: "dashboard-browser-module-v1",
      entrypoint: "mountDashboard",
      trust: "trusted",
    },
    metadata: {
      backbone_groups_endpoint: "/api/v1/accounting/backbone-groups",
      dual_axis_endpoint: "/api/v1/accounting/interfaces/:uid/dual-axis",
    },
  },
  renderer: {
    entry: "src/main.jsx",
  },
  samples: {
    frames: "fixtures/synthetic.json",
  },
})
