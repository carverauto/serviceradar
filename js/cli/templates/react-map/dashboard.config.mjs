import {defineDashboardConfig} from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "__PACKAGE_ID__",
    name: "__DASHBOARD_TITLE__",
    version: "0.1.0",
    vendor: "__DASHBOARD_TITLE__",
    description: "Map dashboard powered by useDeckMap + useDeckLayers + useScreenLod.",
    capabilities: ["srql.execute", "map.basemap.read"],
    data_frames: [
      {
        id: "sites",
        query: "in:wifi_sites limit:2000",
        encoding: "json_rows",
        limit: 2000,
        required: true,
        coordinates: {longitude: "longitude", latitude: "latitude"},
        fields: ["site_code", "name", "region", "longitude", "latitude", "ap_count"],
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
  // What the phone apps draw. `npm run dev` shows it at /mobile.
  mobile: "src/mobile-view.json",
  samples: {
    frames: "fixtures/sample-frames.json",
    settings: "fixtures/sample-settings.json",
  },
  fixtures: {
    "all-regions": "fixtures/sample-frames.json",
    "americas-only": "fixtures/americas-only.json",
    "dense-synthetic": "fixtures/dense-synthetic.json",
  },
})
