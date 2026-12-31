# Design: Fleet-Wide Passive Visibility and Protocol Inventory

## Context

ServiceRadar has the ingestion and per-device foundation for passive network visibility across three layers:

1. **Edge capture & DPI (`rust/netprobe/`, `go/pkg/agent/netprobe/`)**: `netprobe` runs as a supervised native add-on with eBPF kprobes and userspace dissectors. Current `rust/netprobe/src/dpi.rs` covers `http1`, `http2`, `tls`, `dns`, `dhcp`/`dhcpv6`, `ssh`, `ftp`, `quic`, `mqtt`, and `bittorrent`. The passive fingerprint stack emits license-clean `p0f`, `JA4` (base TLS ClientHello, BSD-3-Clause), `HASSH` (SSH KEXINIT, BSD-3-Clause), and `Recog` banner matches (`http`, `ssh`, `smb`, `ftp`, `telnet`, `smtp`, `rdp`, `dns`, `ntp`). `openspec/changes/add-passive-device-census` adds `h_source` MAC extraction, `ETH_P_ARP`, and DHCP Option 12/60 string retention.
2. **Core normalization & ingestion (`elixir/serviceradar_core/`)**: `ServiceRadar.Edge.Projectors.NetprobeDiscovery` feeds passive records into the sync ingestion pipeline. `Discovery.Decoders.Dpi` and `Discovery.Decoders.Fingerprint` decode batches into `metadata.dpi.*`, `metadata.passive_fingerprint.*`, `metadata.active_fingerprint.*`, and `os.passive_fingerprint`. `Inventory.DpiPayload` and `Inventory.PassiveFingerprintPayload` normalize nested and flat metadata keys. `Inventory.Sync.Enrichment` already emits `classification_source`, `classification_rule_id`, `classification_confidence`, and `classification_reason`.
3. **Web UI & SRQL (`rust/srql/`, `elixir/web-ng/`)**:
   - `rust/srql/src/query/devices/filters.rs` supports `metadata.<key>` text filters and `discovery_sources`, but has no first-class predicates for `dpi_protocol`, `ja4`, `hassh`, `passive_os`, `classification_source`, or `unclassified`.
   - `elixir/web-ng/lib/serviceradar_web_ng_web/live/device_live/visibility_components.ex` renders a 3-column `Network Visibility` card with a hardcoded 9-protocol DPI list (`@dpi_protocols`) and does not display the classification decision chain, Recog passive matches, or DHCP Option 12/60 fields.
   - `elixir/web-ng/lib/serviceradar_web_ng_web/live/settings/visibility_profiles_live/components.ex` exposes `capture_interfaces` as a free-form `<textarea>` with placeholder `eth0`, giving operators no discovery of host bridges (`vmbr0`) or physical interfaces (`ens18`) and no SPAN deployment guidance.
   - The primary navigation in `elixir/web-ng/lib/serviceradar_web_ng_web/components/layouts.ex` contains `Dashboard`, `Dashboards`, `Devices`, `Services`, `Websites`, `Topology`, `Observability`, `Solution Packs`, `Security`, `Vantage`, `FieldSurvey`, and `Settings`. There is no `/network/*` top-level section; `/security` already hosts `SecurityLive.Index` and `/security/threat-intel`.

### Constraints

- **API-first**: Every read and action on the new surface MUST be backed by a shared domain service in `elixir/serviceradar_core` (or `elixir/web-ng` service layer) and exposed via RBAC-protected `/api/v1/visibility/*` JSON endpoints before or alongside LiveView consumption.
- **No direct-to-DB telemetry/event writes**: Change and new-protocol detection events MUST publish to NATS JetStream (`events.>`) as OCSF payloads so `EventWriter`, Alerts, Causal, and Security pipelines consume the same stream.
- **CNPG vs StarRocks**: Current-state asset inventory, passive metadata, classification provenance, and fingerprint pivots are served from CNPG (`ocsf_devices` and supporting read models). Historical packet/flow volume analytics remain in StarRocks when enabled; this proposal does not reintroduce CNPG flow storage or bypass StarRocks requirements for `in:flows`.
- **License hygiene**: Per `openspec/changes/add-host-network-visibility-sidecar` (D14/D15), shipped encoders use only license-clean sources (`p0f`, `JA4` base BSD-3, `HASSH` BSD-3, `Recog` BSD-2-Clause-Views, `Satori` data corpus). Encumbered FoxIO License 1.1 variants (`JA4S`, `JA4T`, `JA4H`, `JA4SSH`, `JA4X`) are NOT added.
- **Privacy by default**: DPI protocol inventory records protocol IDs, counts, confidence, timestamps, and metadata-only fingerprints. Payloads, URIs, full HTTP headers, and raw DNS query names are never stored in passive visibility inventory views.
- **Synthetic test data only**: All fixtures, docs, and screenshots MUST use synthetic RFC 5737/1918 addresses, synthetic interface names (`vmbr0`, `ens18`, `br-lan`), synthetic agent names (`agent-pve-01`), and invented fingerprints.

## Goals / Non-Goals

- **Goals**:
  - Give operators a single Armis/Dragos-grade fleet-wide view of observed L7 protocols, asset classification coverage, evidence-family authority, sensor vantage coverage, and `JA4`/`HASSH`/passive OS pivots.
  - Make every aggregate row one click away from the exact matching device population in `/devices` via first-class SRQL predicates.
  - Explain *why* a device was classified by exposing the full `ClassificationRulePack` decision chain on Device Details.
  - Alert operators on passive posture drift (new protocol, changed `JA4`/`HASSH`/OS fingerprint, unexpected OT or management protocol on a non-management segment) through existing JetStream/OCSF pipelines.
  - Make hypervisor-bridge (`vmbr0`) passive capture and optional switch SPAN/mirror deployments guided and error-resistant in Visibility Profiles and `netprobe` assignments.
- **Non-Goals**:
  - Implementing new wire-level eBPF/DPI dissectors for every future OT/IoT protocol in this proposal (the inventory, SRQL, API, and UI MUST be extensible so `gnmi.candidate`, `dhcpv4_asset`, `ssdp_upnp`, `rtsp_onvif`, `ipp_jetdirect`, `sip_sdp`, `modbus_tcp`, `bacnet_ip`, and future dissectors appear automatically without UI code changes).
  - Adding FoxIO License 1.1 encoders (`JA4S`, `JA4T`, `JA4H`, `JA4SSH`, `JA4X`).
  - Allowing passive observations or randomized MACs to override strong identity reconciliation (`openspec/changes/add-passive-device-census` and `device-identity-reconciliation` remain authoritative).
  - Adding a new top-level `/network` sidebar section.

## Decisions

### Decision 1: Information Architecture -- `/security/visibility` and `/api/v1/visibility/*`

**Choice**: Place the new LiveView workbench at **`/security/visibility`** under the existing **Security** top-level sidebar section (parallel to `/security/threat-intel`), and expose the shared HTTP/JSON API under **`/api/v1/visibility/*`**.

**Why**:
- `layouts.ex` has no `/network/*` route or sidebar group today; introducing one for a single page fractures navigation between `Security`, `Devices`, and `Observability`.
- Security analysts and OT/IoT asset teams already start threat-hunting and exposure workflows at `/security`, which hosts `SecurityLive.Index` and links to `/security/threat-intel` and security dashboards.
- Cross-links from `/security` (workflow card + shortcut), `/devices` (header action button "Passive Visibility"), and `/settings/networks/visibility-profiles` ("View Fleet Coverage") make the page discoverable from all three operator personas (security, inventory, and network admin).
- API endpoints under `scope "/api/v1"` follow the existing `router.ex` convention.

**HTTP/JSON API Surface**:
All endpoints require authenticated access and enforce `devices.view` (with `visibility_profiles:read` required for sensor vantage profile metadata and `visibility_profiles:write` for any future profile binding helper).

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/api/v1/visibility/summary` | KPI rollup: total active devices, observed-by-netprobe count, classified vs unclassified counts, confidence-tier counts, unique protocol count, active sensor count, and recent passive change count |
| `GET` | `/api/v1/visibility/protocols` | Observed L7 protocol inventory with `protocol`, `category` (`it`, `management`, `iot_media`, `ot_ics`, `discovery`, `other`), `device_count`, `observation_count`, `avg_confidence`, `last_observed_at`, `drilldown_query`, optional `filter[category]`, `filter[search]`, `filter[partition]`, pagination |
| `GET` | `/api/v1/visibility/classification` | Classification coverage matrix: classified vs unclassified totals, confidence tiers (`high`, `medium`, `low`, `none`), evidence-family counts (`ot_identity`, `rtsp_onvif`, `dhcp`, `mdns`, `ssdp`, `tls_ja4`, `ssh_hassh`, `tcp_p0f`, `oui`), rule-pack version, and `drilldown_query` per bucket |
| `GET` | `/api/v1/visibility/fingerprints` | Paginated pivot table across `kind` (`ja4`, `hassh`, `passive_os`, and optional `ja4s` when present) returning `value`, `label`/`os_family`, `device_count`, `first_observed_at`, `last_observed_at`, `sensor_count`, and `drilldown_query` |
| `GET` | `/api/v1/visibility/sensors` | Sensor vantage coverage: agents running `netprobe`, assigned `VisibilityProfile` names, allowlisted `capture_interfaces` with inferred kind (`bridge`, `physical`, `vlan`, `bond`, `other`), capture mode (`hypervisor_bridge`, `span_mirror`, `host_local`), last report time, and observed device/protocol counts |
| `GET` | `/api/v1/visibility/changes` | Recent passive posture change events (new protocol, fingerprint change, unexpected OT/management protocol) backed by OCSF event storage with cursor pagination |
| `GET` | `/api/v1/devices/:uid/visibility` | Per-device visibility detail payload (decision chain, normalized DPI protocol list, passive OS & Recog matches, DHCP Option 12/60 attributes, sensor vantage provenance) backing both API clients and `DeviceLive.Show` |

All list endpoints support `partition`, `agent_id`, `time` (window over `last_observed_at`), and cursor/offset pagination with bounded `limit` (default `50`, max `200`).

**Alternatives considered**:
- `/network/visibility`: Rejected because no `/network` IA section exists in `layouts.ex`.
- LiveView-only `handle_event` queries: Rejected by the repository's API-first rule; CLI, mobile, MCP, and external integrations must share the exact same domain service and RBAC boundary.

### Decision 2: `ClassificationRulePack` Contract and Evidence-Family Decision Chain

**Choice**: Define a versioned, declarative `ClassificationRulePack` contract stored/loaded in `elixir/serviceradar_core` that scores passive signals across ordered evidence families and records the winning decision plus runner-up evidence in `ocsf_devices.metadata.classification_chain`.

**Evidence Families & Default Authority Order** (highest to lowest default authority; configurable by rule-pack version):
1. `ot_identity` (industrial/OT protocol identity such as `modbus_tcp`, `bacnet_ip`, S7/ENIP-class identity signals)
2. `rtsp_onvif` (camera/NVR/media signaling)
3. `dhcp` (Option 12 hostname, Option 60 vendor class, Option 55 PRL fingerprint)
4. `mdns` (service types, model/TXT attributes)
5. `ssdp` (`ssdp_upnp` device type, server/manufacturer strings)
6. `tls_ja4` (`JA4` client fingerprint match)
7. `ssh_hassh` (`HASSH` client/server fingerprint match)
8. `tcp_p0f` (`p0f` canonical SYN signature and OS ensemble)
9. `oui` (IEEE MAC vendor prefix; never overrides locally administered/randomized MACs)

**Decision-Chain Payload** (additive alongside existing flat `classification_*` keys):
```json
{
  "classification_source": "passive",
  "classification_rule_id": "rulepack-ot-modbus-001",
  "classification_confidence": 0.94,
  "classification_reason": "Matched ot_identity signal modbus_tcp with tcp_p0f corroboration",
  "metadata": {
    "classification_chain": {
      "rule_pack_id": "serviceradar-passive-default",
      "rule_pack_version": "2026.1",
      "confidence_tier": "high",
      "winning_family": "ot_identity",
      "winning_rule_id": "rulepack-ot-modbus-001",
      "decided_at": "2026-12-31T00:00:00Z",
      "signals": [
        {
          "family": "ot_identity",
          "signal": "dpi.modbus_tcp",
          "value": "present",
          "authority_weight": 0.95,
          "confidence": 0.94,
          "selected": true,
          "source_agent_id": "agent-pve-01",
          "interface": "vmbr0",
          "observed_at": "2026-12-31T00:00:00Z"
        },
        {
          "family": "tcp_p0f",
          "signal": "passive_fingerprint.tcp.os_family",
          "value": "Linux",
          "authority_weight": 0.45,
          "confidence": 0.80,
          "selected": false,
          "source_agent_id": "agent-pve-01",
          "interface": "vmbr0",
          "observed_at": "2026-12-31T00:00:00Z"
        }
      ]
    }
  }
}
```
Existing flat `classification_source`, `classification_rule_id`, `classification_confidence`, and `classification_reason` keys stay populated so existing consumers continue to work unchanged. When an authoritative active/controller source (e.g., SNMP, Proxmox, Armis) owns the device type, the passive chain is still recorded as corroborating/secondary evidence without overwriting higher-authority fields.

**Confidence Tiers**:
- `high`: `>= 0.85`
- `medium`: `0.60 - 0.849`
- `low`: `0.01 - 0.599`
- `none`: unclassified (no winning rule or `type_id = 0` / empty device type)

**Bounded payload rule**: `classification_chain.signals` is capped (e.g., max 20 highest-weight/most-recent signals per device) so JSONB growth on `ocsf_devices` remains strictly bounded.

### Decision 3: Extensible Multi-Protocol DPI Catalog

**Choice**: Replace the hardcoded 9-protocol lists in `Inventory.DpiPayload` and `DeviceLive.VisibilityComponents` with dynamic discovery over `metadata.dpi` keys, enriched by a static metadata registry (`ServiceRadar.Inventory.DpiProtocolCatalog`) mapping known protocol identifiers to display label, category, risk/segment class (`management`, `ot_ics`, `iot_media`, `it`, `discovery`), and description.

Known identifiers include both currently dissected protocols and planned/rule-pack protocols so UI/API grouping works seamlessly as dissectors land:
- **Implemented today**: `http1`, `http2`, `tls`, `dns`, `ssh`, `ftp`, `quic`, `mqtt`, `bittorrent`, `dhcp`, `dhcpv6`
- **Catalog-ready for upcoming/external dissectors**: `gnmi.candidate`, `dhcpv4_asset`, `ssdp_upnp`, `rtsp_onvif`, `ipp_jetdirect`, `sip_sdp`, `modbus_tcp`, `bacnet_ip`
- **Unknown future protocol key**: Rendered dynamically using a sanitized title-cased label, category `other`, and full drilldown support (`dpi_protocol:<key>`).

Note on dotted protocol keys (like `gnmi.candidate`):
- `DpiPayload.enrich_metadata/1` currently splits flat keys with `String.split(key, ".", parts: 3)`. For a key such as `dpi.gnmi.candidate.count`, naive 3-part splitting yields protocol `gnmi` instead of `gnmi.candidate`.
- Decision: Parse flat keys by recognizing known trailing field suffixes (`.count`, `.confidence`, `.last_observed_at`, `.first_observed_at`, `.source`, `.interface`, `.profile_id`, `.category`) from the right, and store protocol entries cleanly under nested `metadata.dpi["<protocol>"]` (where the JSONB key itself may contain a dot, accessed safely with `->'dpi' ? $1` rather than dotted path splitting).

### Decision 4: First-Class SRQL Predicates on `in:devices`

**Choice**: Implement six first-class predicates in `rust/srql/src/query/devices/` (both `filters.rs` and `filters/params.rs`, keeping Diesel bind counts exact) and register them in `ServiceRadarWebNGWeb.SRQL.Catalog`:

| Predicate | Operators | SQL Semantics (CNPG `ocsf_devices`) |
| --- | --- | --- |
| `dpi_protocol:` | `=`, `!=`, `in`, `not in` | Checks existence of normalized lowercase protocol key(s) in `metadata->'dpi'` (i.e., `jsonb_exists_any(COALESCE(metadata->'dpi', '{}'::jsonb), $1::text[])`, matching both simple keys like `tls` and dotted keys like `gnmi.candidate`). Empty/scalar normalized to lowercase. |
| `ja4:` | `=`, `!=`, `like`, `in`, `not in` | Matches `metadata->'passive_fingerprint'->'tls'->>'ja4'` (case-insensitive exact/LIKE or `= ANY($1)`). |
| `ja4s:` *(optional read-only)* | `=`, `!=`, `like`, `in`, `not in` | Matches `metadata->'passive_fingerprint'->'tls'->>'ja4s'` if present from legacy/external evidence. Does not introduce a JA4S encoder. |
| `hassh:` | `=`, `!=`, `like`, `in`, `not in` | Matches `metadata->'passive_fingerprint'->'ssh'->>'hassh'` (and falls back to `metadata->'passive_fingerprint'->'license_clean'->>'hassh'` or `hassh_server` when queried via explicit `hassh_server:`). |
| `passive_os:` | `=`, `!=`, `like` | Matches `COALESCE(os->'passive_fingerprint'->>'family', metadata->'passive_fingerprint'->'tcp'->>'os_family', metadata->'passive_fingerprint'->'os'->>'family')` OR the corresponding `version`/`name` fields using bound parameterized `ILIKE` / `=`. |
| `classification_source:` | `=`, `!=`, `in`, `not in` | Matches `metadata->>'classification_source'` (curated known values include `passive`, `snmp`, `snmp_fallback`, `armis`, `proxmox`, `netbox`, `manual`, `rule`). |
| `unclassified:` | `=`, `!=` (bool) | `true` matches `(COALESCE(type_id, 0) = 0 OR type IS NULL OR trim(type) = '' OR lower(trim(type)) = 'unknown')`; `false` is its exact NULL-safe complement. Zero SQL binds. |

**Stats grouping support**:
- Extend `rust/srql/src/query/devices/stats/fields.rs` to allow grouping by `classification_source`, `passive_os_family`, `ja4`, `hassh`, and `confidence_tier` (derived from `metadata->'classification_chain'->>'confidence_tier'`).
- Protocol counts require exploding keys of `metadata->'dpi'` (`jsonb_object_keys`), which is served by `/api/v1/visibility/protocols` (using a parameterized, partition-scoped aggregate query with a GIN index on `metadata->'dpi'`) so the SRQL `devices` table builder stays clean and row-shaped.

**Indexing**:
- Add targeted partial GIN / B-tree expression indexes in a single forward Ash/Ecto migration (only for live non-deleted rows `WHERE deleted_at IS NULL`):
  - `GIN ((metadata -> 'dpi'))` for fast `dpi_protocol:` existence checks and protocol rollups.
  - B-tree expression indexes on `(metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4')`, `(metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh')`, `(metadata ->> 'classification_source')`, and `(metadata -> 'classification_chain' ->> 'confidence_tier')` where non-null.

**`/devices` Quick-Filter Chips & SRQL Catalog Hints**:
- Add a compact row of quick-filter chips above the `/devices` table (respecting existing SRQL query composition -- clicking a chip toggles or appends the predicate in the SRQL bar and navigates via URL query param):
  - `Passive-only` (`discovery_sources:(passive-netprobe)`)
  - `Passive Classified` (`classification_source:passive`)
  - `Unclassified` (`unclassified:true`)
  - `Has JA4` (`ja4:%`)
  - `Has HASSH` (`hassh:%`)
  - `OT / ICS Protocols` (`dpi_protocol:(modbus_tcp,bacnet_ip)`)
- Add `known_values` and editor completion hints in `ServiceRadarWebNGWeb.SRQL.Catalog` for `dpi_protocol`, `classification_source`, `unclassified`, `ja4`, `hassh`, and `passive_os`.

### Decision 5: Passive Fingerprint Storage Alignment

Look at `Inventory.PassiveFingerprintPayload`: today it normalizes `tcp`, `tls`, and `http` sub-maps. With `license_clean` (`p0f`, `JA4`, `HASSH`, `Recog`), we extend `PassiveFingerprintPayload` to also normalize:
- `ssh`: `hassh`, `hassh_server`, `hassh_match` (`name`, `version_range`)
- `os`: `family`, `name`, `version_range`, `confidence`, `agreement_count`, `disagreement`
- `recog`: per-protocol banner matches (`http`, `ssh`, `smb`, `ftp`, `telnet`, `smtp`, `rdp`, `dns`, `ntp`) with `product`, `version`, `os_family`, `observed_at`
- `dhcp`: `hostname` (Option 12), `vendor_class` (Option 60), `option_order`, `parameter_request_list`, `message_type` (consuming fields preserved by `add-passive-device-census`)

All existing `metadata.passive_fingerprint.{tcp,tls,http}` keys remain intact.

### Decision 6: Device Details Evidence Chain Upgrade

Upgrade `ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents` (rendered on `/devices/:uid`) with four structured sections fed by `/api/v1/devices/:uid/visibility`:
1. **Passive Classification Decision Chain**: Displays rule-pack ID/version, confidence tier badge, winning evidence family, winning rule ID, and an ordered signal table showing family, signal key, observed value, authority weight, confidence, selected marker, sensor agent, interface, and timestamp.
2. **Observed L7 Protocols (Full DPI Table)**: Dynamic sortable table covering every key in `metadata.dpi` with protocol label, category badge, observation count, confidence, source agent/interface, last observed timestamp, and a one-click "Find peers" link to `/devices?q=in:devices dpi_protocol:<protocol>`.
3. **Passive OS & Recog Banner Matches**: Shows the p0f/ensemble OS match (family, name, version range, confidence, agreement count, and disagreement indicator if p0f/JA4/HASSH disagree), TLS `JA4` (plus optional `JA4S` only if present), SSH `HASSH`/`HASSH-Server`, HTTP header hints, and a table of passive `Recog` banner matches (distinct from active banner grabs, while keeping the existing Active Fingerprint tab). Each fingerprint links to `/devices?q=...` to pivot to matching peers.
4. **DHCP Identity Attributes**: Displays Option 12 (hostname), Option 60 (vendor class), message type, parameter request list fingerprint, and observed-at timestamp whenever present. Shows randomized-MAC warning badge when the census marked the MAC locally administered.

### Decision 7: Passive Change & New-Protocol Detection via JetStream / OCSF

**Choice**: Add a stateful diff evaluator `ServiceRadar.Inventory.PassiveChangeDetector` invoked asynchronously after passive metadata merges into `ocsf_devices` (never inside a hot DB write transaction, and never dropping the inventory write if event publishing fails).

**Baseline State**: Stored in a dedicated, bounded table/Ash resource `platform.device_passive_baselines` keyed by `(partition_id, device_uid)` containing:
- `observed_protocols` (set/array of normalized protocol keys, capped at 128 per device)
- `last_ja4`, `last_hassh`, `last_passive_os_family`, `last_passive_os_name`
- `last_seen_at`, `updated_at`

Using a dedicated baseline table avoids re-reading history or polluting `ocsf_devices` with large prior-state blobs.

**Emitted Change Kinds** (published to NATS JetStream subject `events.security.passive_visibility` -- matched by the existing `EVENTS` stream on `events.>`):
1. `passive.new_protocol`: A known device (with an existing baseline older than a configurable warmup window, default 15 minutes, so initial discovery does not storm alerts) emits a protocol not in `observed_protocols`.
2. `passive.fingerprint_changed`: A known device's `JA4`, `HASSH`, or `passive_os_family` changes from its baseline value (rate-limited per device/kind with a cooldown, default 6 hours, to prevent oscillation noise on dual-boot or multi-client hosts).
3. `passive.unexpected_protocol`: A device in a segment/partition/tag not flagged as `management` or `ot` (configurable allowlist policy) emits a protocol classified as `ot_ics` (e.g., `modbus_tcp`, `bacnet_ip`) or sensitive `management` (e.g., `ssh`, `gnmi.candidate`, `telnet`, `snmp`, `rdp`) -- elevated severity (`High` for unexpected OT on non-OT segment, `Medium` for unexpected management).

**OCSF Mapping**:
- Published as OCSF Security Finding (`class_uid: 2001`) or Detection Finding (`class_uid: 2004`) compatible JSON matching `ServiceRadar.EventWriter.Ocsf` conventions, carrying `device.uid`, `device.ip`, `device.hostname`, `metadata.product.name = "ServiceRadar"`, `metadata.event_code = <change_kind>`, `unmapped.passive_change` (previous value, new value, protocol, category, sensor agent ID, interface, rule-pack version).
- `EventWriter` ingests from `events.>` into existing OCSF storage so Alerts rules, the Causal engine, and `/security` automatically see the events.

**Initial-Baseline Suppression**: The very first observation for a device populates `device_passive_baselines` silently (emitting zero change events), eliminating onboarding alert storms.

### Decision 8: Hypervisor Bridge & SPAN Deployment Guidance

**Choice**: Upgrade `VisibilityProfilesLive` and the `netprobe` add-on assignment form to support reported-interface discovery and explicit capture-mode guidance:
- Surface interfaces reported by assigned agents (grouped by interface type derived from kernel/agent metadata or naming hints: Linux/Proxmox/KVM bridges such as `vmbr0`, `br-*`, `virbr*`; physical NICs such as `ens18`, `eth0`; VLAN sub-interfaces; bonds). Keep manual entry available as a fallback when an agent has not reported yet, while keeping the existing validation that rejects `any` and wildcard `*` entries.
- Add an optional `capture_mode` hint per profile or assignment (`hypervisor_bridge`, `span_mirror`, `host_local`) purely as operator documentation/guidance and vantage classification (does not relax allowlist rules).
- Embed concise inline deployment guidance inside the form and `/security/visibility` Sensor Vantage tab:
  - **Hypervisor Bridge (recommended for Proxmox/KVM)**: Attach `netprobe` to the host bridge (for example `vmbr0`) to passively inspect VM/LXC east-west and LAN broadcast traffic (ARP, DHCP, mDNS, SSDP, TLS/SSH/OT) without requiring physical switch SPAN ports.
  - **Switch SPAN / Mirror (optional for physical segments)**: Configure a dedicated read-only mirror port on access/distribution switches facing a host NIC (for example `ens18`), note that TX/offloads should stay disabled on the monitor interface, and select only that interface in `capture_interfaces`.
  - **Per-broadcast-domain reminder**: L2 discovery (ARP/DHCP/mDNS/SSDP) is limited to the broadcast domain attached to each sensor interface; show uncovered partitions/subnets in the Sensor Vantage panel when no `netprobe` sensor reports for them.

### Decision 9: Performance, Scale, and Bounded Work

- **No unbounded full-table scans on keystroke**: SRQL autocomplete uses static `known_values` in `Catalog`; never executes `SELECT DISTINCT` per keystroke.
- **Aggregate caching**: `/api/v1/visibility/summary`, `/protocols`, `/classification`, and `/sensors` use short-lived ETS/bounded cache (e.g., 15-30s per `{partition_id, time_window}`) or fast indexed CNPG queries, always scoped to `partition_id` and `deleted_at IS NULL`, with explicit hard `limit` ceilings.
- **Bounded baseline & signal arrays**: `classification_chain.signals` capped at 20 entries; `device_passive_baselines.observed_protocols` capped at 128 entries.
- **Async change detection**: Runs outside the hot device-upsert transaction so a slow NATS publish never blocks inventory sync.
- **Graceful degradation**: When no `netprobe` sensors are active in a partition, `/security/visibility` renders an informative empty state with direct links to Visibility Profiles and hypervisor bridge setup guidance instead of errors.

### Decision 10: Security & RBAC

- Reuse existing permissions in `ServiceRadar.Identity.RBAC.Catalog`:
  - `devices.view` gates all read endpoints under `/api/v1/visibility/*`, `/api/v1/devices/:uid/visibility`, and `/security/visibility`.
  - `visibility_profiles:read` gates visibility-profile binding details on `/api/v1/visibility/sensors`.
  - `visibility_profiles:write` gates links/actions that edit capture interfaces or profiles.
- If narrow-scoped tokens (CLI/mobile) are granted access to `/api/v1/visibility/*`, register those exact routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive and negative scope tests.
- All endpoints enforce partition scoping from `current_scope`.
- Never expose raw packet payloads, full HTTP URIs, full DNS query names, or unredacted command lines through visibility endpoints.

## Risks / Trade-offs

- **JSONB key explosion in `metadata.dpi`**: Unbounded protocol keys could degrade rollups.
  - *Mitigation*: `DpiPayload` accepts only validated lowercase protocol keys matching `[a-z0-9_.-]{1,48}`, caps per-device protocol entries, and uses a partial GIN index on `metadata -> 'dpi'`.
- **Alert fatigue from passive change detection**: Busy environments with DHCP churn, multi-user browsers, or rotating TLS stacks could trigger noisy `ja4` or `new_protocol` events.
  - *Mitigation*: Silent baseline seeding on first observation, configurable warmup window (default 15m), per-device/change-kind cooldown (default 6h), and explicit segment allowlists for `unexpected_protocol` rules.
- **FoxIO JA4+ licensing confusion**: Operators seeing `JA4S` in legacy structs might expect ServiceRadar to compute `JA4S` for all TLS flows.
  - *Mitigation*: Explicitly document that only BSD-3 `JA4` (base) and `HASSH` are emitted by ServiceRadar's license-clean stack; `ja4s` is strictly read-if-present and never claims encoder support.
- **Overlapping pending specs**: `add-host-network-visibility-sidecar` and `add-passive-device-census` are both active changes.
  - *Mitigation*: All deltas in this proposal use `## ADDED Requirements` with distinct requirement names and reference the existing specs without modifying their blocks.
- **Large fleet cardinality for `JA4` / `HASSH` pivot queries**: Unique `JA4` strings across tens of thousands of devices could make offset pagination slow.
  - *Mitigation*: Expression B-tree indexes on `ja4` and `hassh`, mandatory `limit` cap (max 200), default sort by `device_count DESC` with minimum-count filtering and time-window scoping.

## Migration Plan

1. **Additive schema migration**: Add `platform.device_passive_baselines` (via Ash resource + `mix ash.codegen`) and partial/expression indexes on `platform.ocsf_devices` (`metadata->'dpi'`, `ja4`, `hassh`, `classification_source`, `confidence_tier`). Zero destructive changes.
2. **SRQL & Core rollouts**: Land `rust/srql` predicates and `serviceradar_core` payload normalization + `ClassificationRulePack` decision chain + `PassiveVisibility` query service.
3. **API & UI rollouts**: Land `/api/v1/visibility/*`, `/api/v1/devices/:uid/visibility`, `/security/visibility`, `/devices` quick-filter chips, Device Details upgrade, and Visibility Profiles bridge/SPAN picker.
4. **Change detection (feature-flagged default-on with warmup/cooldown)**: Roll out `PassiveChangeDetector` with silent baseline initialization first (`emit_events: false` canary option if desired), verify baseline counts, then enable JetStream emission.
5. **Rollback**: All changes are additive. Disabling the `PassiveChangeDetector` feature flag halts event emission immediately without affecting ingestion, inventory, or UI reads.

## Open Questions

1. Should `passive.unexpected_protocol` segment policy live on `VisibilityProfile` (as an optional `allowed_protocol_categories` / `segment_role` field) or as a dedicated `PassiveSegmentPolicy` Ash resource keyed by CIDR/tag/partition? (Default plan: start with a lightweight partition/CIDR/tag rule map reuse of existing prefix tags, and promote to a dedicated resource if operators need multi-rule priority ordering.)
2. Should `security.visibility.view` be introduced as a separate RBAC key from `devices.view`, or is reusing `devices.view` sufficient for v1? (Default plan: reuse `devices.view` for v1 to avoid breaking existing roles; revisit if customers request separate SOC vs inventory read roles.)
3. Should `PassiveChangeDetector` emit OCSF `class_uid: 2001` (Security Finding) or `class_uid: 2004` (Detection Finding)? Confirm alignment with `ServiceRadar.EventWriter.Ocsf` and existing `SecurityLive` filters during Slice 5.
