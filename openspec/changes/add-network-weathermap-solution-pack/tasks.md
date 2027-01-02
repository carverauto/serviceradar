## 1. OpenSpec & Design
- [x] 1.1 Create proposal, design, tasks, and `solution-packs-catalog` delta spec under `openspec/changes/add-network-weathermap-solution-pack/`
- [x] 1.2 Validate proposal with `openspec validate add-network-weathermap-solution-pack --strict`

## 2. Network Weathermap SDK Dashboard (`demo/network-weathermap-dashboard/`)
- [x] 2.1 Scaffold `package.json`, `dashboard.config.mjs`, `BUILD.bazel`, `bazel_test.sh`, and synthetic multi-map fixtures (RFC 5737)
- [x] 2.2 Embed simplified world country vector outlines (`src/world-map.js`) and Mercator auto-fit projection utilities
- [x] 2.3 Implement core view-model, SRQL multi-map config normalization, link utilization/rate formatting, bidirectional arrow geometry, Dark/Light/Auto theme resolution, and Tour timer helpers (`src/weathermap.js`)
- [x] 2.4 Implement NetMap React UI (`src/main.jsx`) with operator-selectable Dark/Light/Auto themes, optional vector country basemap, split bidirectional tapered arrows, rate badges, site markers, bottom timeline area sparkline scrubber, Tour HUD, and `<dialog>` SRQL/Tour configuration drawer
- [x] 2.5 Write unit tests (`weathermap.test.mjs`), build minified browser module with `serviceradar-cli dashboard build`, and visually verify Dark and Light modes with Playwright

## 3. Built-in Solution Pack (`elixir/serviceradar_core/priv/solution_packs/network-weathermap/`)
- [x] 3.1 Copy verified `manifest.json` and `renderer.js` into `dashboard_packages/network-weathermap/` with matching SHA-256 digests
- [x] 3.2 Author pack `manifest.json` (typed `config` parameters including SRQL, Tour, theme, and basemap options, `resources.dashboard_packages`, authored overview dashboard, declarative check, stateful alert rules, and full `files` SHA-256 table), `README.md`, and sanitized `assets/architecture.svg`
- [x] 3.3 Update `docs/docs/solution-packs.md` and extend `builtin_packs_test.exs`

## 4. Verification
- [x] 4.1 Run Node unit tests (`node --test weathermap.test.mjs`) and Playwright visual capture (Dark + Light + Tour + Configure drawer)
- [x] 4.2 Run Bazel Elixir quality, demo fence, and catalog tests
- [x] 4.3 Verify `openspec validate add-network-weathermap-solution-pack --strict` and clean `git diff --check`
