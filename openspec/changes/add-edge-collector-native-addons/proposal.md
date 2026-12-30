# Change: Deliver Edge Collectors as First-Party Native Add-ons

## Why

Standalone edge collectors (`gnmi-collector`, and over time `flow-collector`,
`bmp-collector`, `trapd`, and `log-collector`) are currently deployed outside
the `serviceradar-agent` lifecycle via ad-hoc `docker run` containers or manual
`.deb`/`.rpm` package updates. That splits operational ownership: operators
cannot use the fleet rollout controller, manifest verification, config schema
validation, or health-gated automatic rollback already built for native add-ons
(`rust/otel-addon`, `rust/anomaly-addon`). Meanwhile, `helm/serviceradar/values-demo.yaml`
still enables an unused in-cluster `gnmiCollector` deployment (`pool-core-01`)
even though gNMI collection runs at the edge close to monitored network gear.

## What Changes

- Establish a reusable **Edge Collector Native Add-on** pattern delivering
  standalone Rust collectors as first-party native add-ons (`kind: native`,
  `delivery: pushed-artifact`, `supervision: agent-sidecar`, `language: rust`)
  supervised by `serviceradar-agent` via `rust/addon-sdk` (go-plugin gRPC,
  `app_protocol_version: 1`).
- **Phase 1 (`gnmi-collector`)**:
  - Add a thin `rust/gnmi-addon` sidecar binary wrapping
    `serviceradar_gnmi_collector::runtime::CollectorDaemon::run_with_shutdown`.
  - Validate incoming configuration before stopping a running daemon (atomic
    reconfigure), detect no-op reconfigures via SHA-256 config digests, and
    perform clean `Shutdown()` leased-block handoff across the 128-block NATS
    KV shard bucket.
  - Support both host-enrolled NATS mTLS certificate files (`ca_file`,
    `cert_file`, `key_file` managed by `srctl collector enroll`/`renew`) and
    optional control-plane-injected inline PEMs (`ca_pem`, `cert_pem`,
    `key_pem`) materialized to `0600` private tempfiles deleted on drop.
  - Surface live `running`, `unconfigured`, and `failed` states from the
    add-on `Health()` RPC to drive health-gated fleet rollouts and automatic
    rollback.
  - Add `addons/gnmi-collector/addon.yaml`, `addons/gnmi-collector/config.schema.json`,
    and register `serviceradar-addon-gnmi-collector` in
    `build/native_addons/addon_inventory.bzl` under CI enforcement by
    `native-addon-version-bumps`.
  - Disable the unused in-cluster `gnmiCollector` deployment in
    `helm/serviceradar/values-demo.yaml` (and update its corresponding Helm
    unit test) once edge delivery is verified.
- **Phase 2 (dogfood verification)**: Validate installation, reconfigure,
  health-gated upgrade, and rollback on a synthetic-equivalent edge collector
  host (`edge-collector-01`, pool `pool-edge-01`).
- **Phase 3 (follow-on migrations)**: Apply the same thin-sidecar pattern to
  `flow-collector`, `bmp-collector`, `trapd`, and `log-collector` in dedicated
  follow-on PRs.

## Impact

- Affected specs:
  - `edge-collector-native-addons` (new capability)
  - `gnmi-collector` (additive delta referencing sidecar delivery)
- Affected code:
  - New: `rust/gnmi-addon/`, `addons/gnmi-collector/`
  - Modified: `Cargo.toml`, `build/native_addons/addon_inventory.bzl`,
    `scripts/check-native-addon-version-bumps.sh` (consistency verified via
    `build/native_addons/inventory_consistency_test.sh`),
    `helm/serviceradar/values-demo.yaml`, and Elixir/Go/Rust config contract
    fixtures.
- Non-breaking for existing deployments: standalone `serviceradar-gnmi-collector`
  CLI binary remains unchanged, and no database migrations or direct-to-DB
  metric writes are introduced. All telemetry continues to flow through NATS
  JetStream first.
