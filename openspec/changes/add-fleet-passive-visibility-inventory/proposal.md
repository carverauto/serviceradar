# Change: Add Fleet-Wide Passive Visibility and Protocol Inventory

## Why

ServiceRadar already ships the core passive capture and fingerprinting building blocks -- `netprobe` eBPF/userspace DPI, license-clean passive fingerprinting (`p0f`, `JA4`, `HASSH`, `Recog`), mDNS/DHCP/SSDP observation paths, and `VisibilityProfile` targeting -- yet operators cannot answer basic fleet-wide visibility questions without inspecting devices one by one:

- Which L7 protocols (IT, management, camera/IoT, and OT/ICS) are actually spoken across the fleet, and which devices speak each one?
- What fraction of the fleet is classified versus unclassified, which evidence families (`ot_identity`, `rtsp_onvif`, `dhcp`, `mdns`, `ssdp`, `tls_ja4`, `ssh_hassh`, `tcp_p0f`, `oui`) drove those classifications, and which sensor agents and bridge interfaces provide vantage coverage?
- Which devices share a suspicious or outdated `JA4` TLS fingerprint, `HASSH` SSH fingerprint, or passive OS family?
- When did a known device suddenly start speaking a new protocol, change its `JA4`/`HASSH`/OS fingerprint, or emit an unexpected OT or management protocol on a non-management segment?
- How do operators safely deploy `netprobe` on Proxmox/KVM hypervisor bridges (such as `vmbr0`) or optional switch SPAN/mirror ports without guessing interface names in a raw textarea?

This proposal defines the Armis/Dragos-grade fleet-wide Passive Visibility and Protocol Inventory product surface, built API-first on top of ServiceRadar's existing Ash/CNPG, SRQL, JetStream/OCSF, and Phoenix LiveView architecture.

## What Changes

- **Fleet-Wide Passive Visibility & Protocol Inventory Surface (`/security/visibility` + `/api/v1/visibility/...`)**:
  - New RBAC-protected HTTP/JSON endpoints under `/api/v1/visibility/` backed by a shared domain service for protocol inventory, classification coverage, sensor vantage coverage, and `JA4`/`HASSH`/OS fingerprint pivots.
  - New LiveView workbench at `/security/visibility` (under the existing `Security` top-level sidebar area alongside `/security/threat-intel`), cross-linked from `/security`, `/devices`, and `/settings/networks/visibility-profiles`.
  - Click-through pivots from any observed L7 protocol, evidence family, confidence tier, fingerprint (`JA4`, `HASSH`, optional `JA4S` if present), or passive OS family straight to filtered `/devices` SRQL views.
- **First-Class SRQL Predicates & `/devices` Filtering**:
  - Add `in:devices` SRQL predicates in `rust/srql` and `ServiceRadarWebNGWeb.SRQL.Catalog`: `dpi_protocol:`, `ja4:`, `hassh:`, `passive_os:`, `classification_source:`, and `unclassified:` (plus `ja4s:` only as a pass-through metadata filter when present; no FoxIO-encumbered encoder is introduced).
  - Support `stats:` grouping on passive visibility dimensions and add quick-filter chips on `/devices` for common passive visibility pivots.
- **Device Details Evidence Chain Upgrade**:
  - Upgrade `DeviceLive.VisibilityComponents` to render the full passive classification decision chain produced by `ClassificationRulePack` (contributing signals, evidence family, authority weight, confidence tier, rule ID, and winning reason), a complete dynamic multi-protocol DPI table (not limited to the 9 hardcoded protocols), passive OS and Recog banner matches, and DHCP Option 12 (hostname) / Option 60 (vendor class) attributes.
- **Passive Change & New-Protocol Detection via JetStream/OCSF**:
  - Emit OCSF findings/events to NATS JetStream (`events.>`) when a known device exhibits a newly observed L7 protocol, a changed `JA4`/`HASSH`/passive OS fingerprint, or an unexpected OT or management protocol on a segment not marked for management/OT traffic.
  - Feed existing EventWriter, Alerts, Causal, and Security workbench pipelines without introducing direct-to-DB metric writes.
- **Hypervisor Bridge & SPAN Deployment Guidance**:
  - Upgrade `VisibilityProfile` management and `netprobe` add-on assignment forms to offer reported interface selection (highlighting Linux/Proxmox/KVM bridges like `vmbr0` and physical NICs like `ens18`), bridge-mode passive east-west inspection guidance, and optional switch SPAN/mirror configuration guidance while preserving the deny-by-default allowlist (no `any` or wildcards).

## Impact

- Affected specs:
  - `passive-visibility-inventory` (new capability)
  - `srql` (delta: `ADDED` passive visibility predicates, grouping, and catalog metadata on `in:devices`)
  - `build-web-ui` (delta: `ADDED` `/security/visibility`, `/devices` quick-filter chips, upgraded Device Details evidence chain, and bridge/SPAN interface picker)
  - `device-inventory` (delta: `ADDED` extensible DPI protocol catalog, passive decision-chain metadata contract, and DHCP Option 12/60 surfacing)
- Related pending changes (non-conflicting, complementary):
  - `openspec/changes/add-host-network-visibility-sidecar` (owns `netprobe` sidecar, eBPF kprobes, license-clean fingerprint encoders, and base `VisibilityProfile` CRUD)
  - `openspec/changes/add-passive-device-census` (owns L2 `h_source`, ARP join-time observations, DHCP Option 12/60 retention, and randomized-MAC handling)
  - `openspec/changes/add-netprobe-fleet-attribution` (owns one-touch kernel flow-to-process attribution and manifest-driven add-on seeding)
- Affected code (planned for implementation slices):
  - `rust/srql/src/query/devices/` (`filters.rs`, `filters/params.rs`, `filters/jsonb.rs`, `stats/fields.rs`)
  - `elixir/serviceradar_core/lib/serviceradar/inventory/` (`dpi_payload.ex`, `passive_fingerprint_payload.ex`, `visibility_profile.ex`, new passive visibility query/change-detection services and `ClassificationRulePack` evaluation contract)
  - `elixir/serviceradar_core/lib/serviceradar/edge/projectors/netprobe_discovery.ex` (decision-chain and change-detection hook on passive updates)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/srql/catalog.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/router.ex` and `controllers/api/` (new `/api/v1/visibility/*` controller)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/` (new `security/visibility_live/`, upgrades to `device_live/`, `security_live/index.ex`, and `settings/visibility_profiles_live/`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/components/layouts.ex` (Security sub-navigation link)
  - `elixir/serviceradar_core/lib/serviceradar/identity/rbac/catalog.ex` (reuse `devices.view` and `visibility_profiles:read` / `visibility_profiles:write`; evaluate dedicated permission only if tenant policy requires separating security hunters from inventory viewers)
- Compatibility and licensing note:
  - Preserves the `add-host-network-visibility-sidecar` D14/D15 license-clean boundary: `JA4` (base TLS ClientHello, BSD-3-Clause) and `HASSH` (SSH KEXINIT, BSD-3-Clause) are first-class; encumbered FoxIO License 1.1 variants (including `JA4S`, `JA4T`, `JA4H`, `JA4SSH`, `JA4X`) are NOT added to shipped encoders. If `metadata.passive_fingerprint.tls.ja4s` is already present from legacy or external sources, the UI/API displays it gracefully without claiming ServiceRadar generates it.
- Non-breaking: all new API endpoints, SRQL predicates, UI routes, and metadata sub-keys are additive. Existing `metadata.dpi.*`, `metadata.passive_fingerprint.*`, and `classification_*` fields remain supported.
