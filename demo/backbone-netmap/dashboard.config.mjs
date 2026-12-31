import {defineDashboardConfig} from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "dev.serviceradar.backbone-netmap",
    name: "Backbone NetMap",
    version: "0.1.0",
    vendor: "ServiceRadar",
    description:
      "Geographic backbone network map with site health summaries, speed-scaled utilization links, error/discard outlines, switchable lenses, and historical replay.",
    capabilities: [
      "srql.execute",
      "map.deck.render",
      "map.basemap.read",
      "navigation.open",
    ],
    data_frames: [
      {
        id: "devices",
        query: "in:devices has_location:true limit:500",
        encoding: "json_rows",
        limit: 500,
        required: true,
        coordinates: {longitude: "longitude", latitude: "latitude"},
        fields: [
          "uid",
          "hostname",
          "ip",
          "is_available",
          "site_code",
          "site_name",
          "latitude",
          "longitude",
          "location_source",
          "location_pinned",
        ],
      },
      {
        id: "interfaces",
        query: "in:interfaces limit:2000",
        encoding: "json_rows",
        limit: 2000,
        required: true,
        fields: [
          "uid",
          "interface_uid",
          "if_index",
          "if_name",
          "if_descr",
          "if_speed",
          "speed_bps",
          "if_oper_status",
          "if_admin_status",
          "in_errors",
          "out_errors",
        ],
      },
      {
        id: "device_metrics",
        query:
          "in:timeseries_metrics metric_name:(cpu.usage_percent,memory.used_percent,sysUpTime) time:last_1h sort:timestamp:desc limit:2000",
        encoding: "json_rows",
        limit: 2000,
        required: false,
      },
      {
        id: "snmp_metrics",
        query: "in:snmp_metrics time:last_1h sort:timestamp:desc limit:2000",
        encoding: "json_rows",
        limit: 2000,
        required: false,
      },
      {
        id: "gnmi_metrics",
        query: "in:gnmi_metrics time:last_1h sort:timestamp:desc limit:2000",
        encoding: "json_rows",
        limit: 2000,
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
      replay_endpoint: "/api/v1/topology/replay",
    },
  },
  renderer: {
    entry: "src/main.jsx",
  },
  samples: {
    frames: "fixtures/backbone-steady.json",
  },
  fixtures: {
    steady: "fixtures/backbone-steady.json",
    degraded: "fixtures/backbone-degraded.json",
  },
})
