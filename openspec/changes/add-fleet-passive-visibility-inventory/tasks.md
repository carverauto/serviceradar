## 1. Schema, Indexing, and Core Data Contracts
- [ ] 1.1 Create `ServiceRadar.Inventory.DpiProtocolCatalog` mapping known protocols (`http1`, `http2`, `tls`, `dns`, `ssh`, `ftp`, `quic`, `mqtt`, `bittorrent`, `dhcp`, `dhcpv6`, `gnmi.candidate`, `dhcpv4_asset`, `ssdp_upnp`, `rtsp_onvif`, `ipp_jetdirect`, `sip_sdp`, `modbus_tcp`, `bacnet_ip`) to display label, category, and segment sensitivity class, with safe dynamic fallback for unknown protocol keys.
- [ ] 1.2 Upgrade `ServiceRadar.Inventory.DpiPayload` to normalize arbitrary validated protocol keys (including dotted identifiers like `gnmi.candidate` by matching trailing field suffixes from the right) without hardcoded atom lists.
- [ ] 1.3 Upgrade `ServiceRadar.Inventory.PassiveFingerprintPayload` to normalize `ssh` (`hassh`, `hassh_server`, `hassh_match`), ensemble `os` (`family`, `name`, `version_range`, `confidence`, `agreement_count`, `disagreement`), `recog` banner matches, and `dhcp` identity attributes (Option 12 hostname, Option 60 vendor class, message type, PRL fingerprint), while keeping `ja4s` strictly read-if-present.
- [ ] 1.4 Define the versioned `ClassificationRulePack` evaluation contract and evidence-family authority ordering (`ot_identity`, `rtsp_onvif`, `dhcp`, `mdns`, `ssdp`, `tls_ja4`, `ssh_hassh`, `tcp_p0f`, `oui`), writing bounded `metadata.classification_chain` (max 20 signals) alongside existing flat `classification_*` keys.
- [ ] 1.5 Add Ash resource and migration for `platform.device_passive_baselines` keyed by `(partition_id, device_uid)` plus additive `ocsf_devices` partial/expression indexes (`GIN` on `metadata->'dpi'`, B-tree on `ja4`, `hassh`, `classification_source`, and `confidence_tier` for `deleted_at IS NULL`).
- [ ] 1.6 Add optional `capture_mode` guidance field (`hypervisor_bridge`, `span_mirror`, `host_local`) on `VisibilityProfile` (keeping deny-by-default `capture_interfaces` allowlist validation unchanged).

## 2. SRQL Predicates and Catalog
- [ ] 2.1 Implement `dpi_protocol:`, `ja4:`, `ja4s:` (read-if-present), `hassh:`, `passive_os:`, `classification_source:`, and `unclassified:` filters in `rust/srql/src/query/devices/filters.rs` and lockstep bind handling in `filters/params.rs`.
- [ ] 2.2 Extend `rust/srql/src/query/devices/stats/fields.rs` to support grouping by `classification_source`, `passive_os_family`, `ja4`, `hassh`, and `confidence_tier`.
- [ ] 2.3 Add synthetic Rust unit tests in `rust/srql` covering translation, bind counts, negation, list membership, dotted protocol names (`gnmi.candidate`), and `unclassified` NULL-safety.
- [ ] 2.4 Update `ServiceRadarWebNGWeb.SRQL.Catalog` with the new `in:devices` fields, boolean flags, `known_values`, and `stats_fields` hints without adding per-keystroke DB lookups.

## 3. Shared Domain Service and HTTP/JSON API
- [ ] 3.1 Implement the shared `ServiceRadar.Inventory.PassiveVisibility` domain service backing summary rollups, protocol inventory, classification coverage, fingerprint pivots, sensor vantage coverage, recent passive changes, and per-device visibility detail (partition-scoped, bounded pagination, short-lived cache).
- [ ] 3.2 Add `/api/v1/visibility/summary`, `/protocols`, `/classification`, `/fingerprints`, `/sensors`, `/changes`, and `/api/v1/devices/:uid/visibility` JSON endpoints in `ServiceRadarWebNGWeb.Api.PassiveVisibilityController` under `scope "/api/v1"` enforcing `devices.view` (and `visibility_profiles:read` for profile bindings).
- [ ] 3.3 Register any narrow-scoped client routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive and negative authorization tests.
- [ ] 3.4 Add controller and RBAC tests verifying partition isolation, pagination bounds, privacy redaction (no payloads/URIs/DNS names), and `403` enforcement for unauthorized actors.

## 4. Fleet-Wide UI Workbench, `/devices`, and Device Details
- [ ] 4.1 Build `ServiceRadarWebNGWeb.Security.VisibilityLive.Index` at `/security/visibility` with tabs/sections for Observed L7 Protocols, Classification Coverage & Evidence Families, JA4/HASSH/OS Fingerprint Pivot, Sensor Vantage Coverage, and Recent Passive Changes, backed by the shared domain service.
- [ ] 4.2 Wire navigation in `layouts.ex`, `SecurityLive.Index` (workflow card + shortcut), `DeviceLive.IndexView.Header` ("Passive Visibility" link), and `VisibilityProfilesLive` ("View Fleet Coverage" link).
- [ ] 4.3 Add quick-filter chips to `/devices` (`Passive-only`, `Passive Classified`, `Unclassified`, `Has JA4`, `Has HASSH`, `OT / ICS Protocols`) that compose cleanly with the SRQL bar and URL query params.
- [ ] 4.4 Upgrade `DeviceLive.VisibilityComponents` on `/devices/:uid` to render: (a) the `ClassificationRulePack` decision chain table with weights and winning signal, (b) the full dynamic multi-protocol DPI table with "Find peers" pivots, (c) passive OS ensemble + disagreement indicator + `JA4`/`HASSH` + passive `Recog` banner table, and (d) DHCP Option 12/60 attributes with randomized-MAC warning when flagged.
- [ ] 4.5 Upgrade `VisibilityProfilesLive` (and `netprobe` assignment UI) to display reported agent interfaces grouped by kind (`bridge`, `physical`, `vlan`, `bond`), highlight Linux/Proxmox/KVM bridges such as `vmbr0`, reject `any`/wildcards, and show inline Hypervisor Bridge vs Switch SPAN/Mirror deployment guidance.
- [ ] 4.6 Add LiveView tests with synthetic fixtures covering `/security/visibility` pivots, empty states (no active sensors), `/devices` quick-filter chips, Device Details evidence chain rendering, and interface picker bridge/wildcard validation.

## 5. Passive Change and New-Protocol Detection
- [ ] 5.1 Implement `ServiceRadar.Inventory.PassiveChangeDetector` running asynchronously outside device-upsert transactions, comparing normalized observations against `platform.device_passive_baselines`.
- [ ] 5.2 Implement silent initial baseline seeding, configurable warmup window (default 15m), and per-device/change-kind cooldown (default 6h) to prevent onboarding and flapping alert storms.
- [ ] 5.3 Implement segment-aware unexpected protocol detection (`ot_ics` and sensitive `management` categories on non-OT/non-management segments) using partition/CIDR/tag policy configuration.
- [ ] 5.4 Publish OCSF change/finding events (`passive.new_protocol`, `passive.fingerprint_changed`, `passive.unexpected_protocol`) to NATS JetStream subject `events.security.passive_visibility` so existing `EventWriter`, Alerts, Causal, and Security views consume them.
- [ ] 5.5 Add synthetic unit and integration tests verifying silent baseline creation, warmup suppression, cooldown deduplication, JetStream payload shape, and non-blocking behavior when publishing fails.

## 6. Verification and Documentation
- [ ] 6.1 Run focused Bazel/Rust/Elixir test suites for `rust/srql`, `serviceradar_core` passive visibility modules, and `web-ng` API/LiveView surfaces.
- [ ] 6.2 Update operator docs covering `/security/visibility`, new `in:devices` SRQL predicates, and Proxmox/KVM `vmbr0` vs switch SPAN deployment guidance.
- [ ] 6.3 Confirm all code/fixtures are synthetic and ASCII-safe; run `openspec validate add-fleet-passive-visibility-inventory --strict` and close out related spec tasks upon landing.
