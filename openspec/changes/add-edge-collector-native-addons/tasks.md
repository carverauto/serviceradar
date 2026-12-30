## 1. Phase 1: `gnmi-collector` Native Add-on

- [ ] 1.1 Create `rust/gnmi-addon` (`Cargo.toml`, `BUILD.bazel`, `src/main.rs`,
      `src/addon.rs`, `src/config.rs`, `src/tls.rs`) wrapping
      `serviceradar_gnmi_collector::runtime::CollectorDaemon::run_with_shutdown`
      via `rust/addon-sdk` (`app_protocol_version: 1`, logs to stderr only).
- [ ] 1.2 Implement pre-stop config validation, canonical SHA-256 no-op
      reconfigure detection, and bounded graceful `Shutdown()` lease handoff.
- [ ] 1.3 Implement dual NATS mTLS support: host-enrolled file paths
      (`ca_file`, `cert_file`, `key_file`) and optional inline PEMs (`ca_pem`,
      `cert_pem`, `key_pem`) materialized to `0600` private tempfiles deleted
      on drop, with validation rejecting mixed or partial modes.
- [ ] 1.4 Implement live `Health()` reporting covering `running`,
      `unconfigured`, and `failed` states without leaking secrets.
- [ ] 1.5 Add `addons/gnmi-collector/addon.yaml`,
      `addons/gnmi-collector/config.schema.json`, and
      `addons/gnmi-collector/BUILD.bazel`.
- [ ] 1.6 Register `gnmi_collector_addon_bundle`
      (`repository_name: "serviceradar-addon-gnmi-collector"`) in
      `build/native_addons/addon_inventory.bzl` and add `rust/gnmi-addon` to
      the workspace `Cargo.toml`.
- [ ] 1.7 Verify `build/native_addons/inventory_consistency_test.sh` and
      `scripts/check-native-addon-version-bumps.sh` enforce version bumps for
      changes under `rust/gnmi-addon/`, `rust/gnmi-collector/`, and
      `addons/gnmi-collector/`.
- [ ] 1.8 Add shared Elixir/Go/Rust config contract fixtures verifying
      `addons/gnmi-collector/config.schema.json` matches the Rust config
      deserializer (including file-path and inline-PEM mTLS cases).
- [ ] 1.9 Disable the unused in-cluster `gnmiCollector` deployment in
      `helm/serviceradar/values-demo.yaml` and update its Helm unit test.

## 2. Phase 2: Dogfood Verification & Health-Gated Upgrade Test

- [ ] 2.1 Roll out signed `serviceradar-addon-gnmi-collector` to dogfood host
      `edge-collector-01` (`pool-edge-01`) and confirm `Health() == running`.
- [ ] 2.2 Exercise idempotent reconfigure (identical SHA-256) and confirm zero
      daemon restart or lease drop.
- [ ] 2.3 Exercise invalid reconfigure and confirm `Configure()` returns an
      error while the previous daemon continues publishing telemetry.
- [ ] 2.4 Exercise a signed upgrade and confirm clean `Shutdown()` lease
      handoff and resumed JetStream publishing.
- [ ] 2.5 Exercise a deliberately failing bundle and confirm `Health() == failed`
      triggers automatic rollback to the prior signed version.
- [ ] 2.6 Verify inline-PEM mode (when tested) creates `0600` tempfiles and
      removes them on reconfigure and shutdown.

## 3. Phase 3: Follow-on Edge Collector Migrations

- [ ] 3.1 Migrate `flow-collector` onto a thin `rust/flow-collector-addon`
      sidecar using the same manifest, TLS, health, and inventory pattern.
- [ ] 3.2 Migrate `bmp-collector` onto a thin `rust/bmp-collector-addon`
      sidecar.
- [ ] 3.3 Migrate `trapd` onto a thin `rust/trapd-addon` sidecar.
- [ ] 3.4 Migrate `log-collector` onto a thin `rust/log-collector-addon`
      sidecar.
- [ ] 3.5 Evaluate enabling `linux/arm64` bundles in `addon_inventory.bzl`
      once Rust cross-compilation is wired.
