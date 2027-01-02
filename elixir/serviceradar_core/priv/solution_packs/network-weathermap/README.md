# Network Weathermap Solution Pack

Installs the interactive **Network Weathermap** SDK dashboard alongside backbone
link-health checks, stateful alert rules, and a portable authored overview
fallback.

## What Is Included

- **Bundled SDK Dashboard (`io.serviceradar.network-weathermap-dashboard`)**:
  - Operator-selectable **Dark**, **Light**, or **Auto** (match UI) map theme
    with an optional embedded simplified world country vector basemap (zero
    external tile server or map token required).
  - Split bidirectional tapered utilization arrows with dark bordered tabular
    rate badges and dark-core green-ringed site markers.
  - Floating bottom timeline playback bar (`Pause`/`Play`, aggregate traffic
    area sparkline scrubber, `HH:MM` timestamp, and active map caption).
  - Multi-weathermap SRQL configuration drawer allowing operators to create,
    edit, reorder, and persist multiple SRQL-backed weathermaps.
  - Unattended **Tour** mode that cycles automatically across configured
    weathermaps with an operator-configurable dwell timer (5 to 300 seconds).
- **Declarative Check (`weathermap-link-health`)**: Evaluates georeferenced
  devices and operational link availability via SRQL.
- **Stateful Alert Rules**:
  - `weathermap_link_down` (enabled by default)
  - `weathermap_link_utilization_high` (installed paused, opt-in)
- **Authored Overview Dashboard (`network-weathermap-overview`)**: Portable
  fallback dashboard displaying georeferenced sites, monitored interfaces, and
  check verdicts.

## Guided Installation & Approval

1. Open **Catalog -> Solution Packs -> Network Weathermap** and start Guided
   Install.
2. In Step 2, click **Stage Bundled Dashboards**, review the verified bundle at
   `/settings/dashboards/packages`, and enable it with
   `dashboards.packages.enable`.
3. Return to the install wizard, click **Recheck Dependencies**, customize the
   default SRQL queries, Tour toggle, and Tour dwell delay if desired, and
   complete installation to bind `/dashboards/network-weathermap`.
