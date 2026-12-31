---
sidebar_position: 16.6
title: Passive Visibility Workbench
---

# Passive Visibility Workbench

The **Passive Visibility** workbench (`/security/visibility`) gives operators a
fleet-wide view of L7 protocols, passive asset classification coverage,
license-clean fingerprint pivots, sensor vantage coverage, and passive posture
drift events.

It is backed by the same domain service (`ServiceRadar.Inventory.PassiveVisibility`)
and RBAC boundary as the HTTP/JSON API under `/api/v1/visibility/*` and
`/api/v1/devices/:uid/visibility`.

## Where to find it

- **Sidebar:** Security -> `/security/visibility`
- **Security Overview:** `/security` (Passive Visibility button and workflow card)
- **Devices Inventory:** `/devices` (Passive Visibility header link)
- **Visibility Profiles:** `/settings/networks/visibility-profiles` (View Fleet Coverage link)

Required permissions:

| Permission | Access |
| --- | --- |
| `devices.view` | View `/security/visibility` and all `/api/v1/visibility/*` read endpoints |
| `visibility_profiles:read` | View assigned visibility-profile bindings in the Sensor Vantage tab |
| `visibility_profiles:write` | Configure capture interfaces and capture mode on Visibility Profiles |

## Workbench Tabs

1. **Observed L7 Protocols**: Dynamic inventory of every `metadata.dpi` key
   observed across active devices in the selected partition and time window
   (including dotted keys such as `gnmi.candidate` and OT/ICS keys such as
   `modbus_tcp` and `bacnet_ip`). Unknown future protocol keys appear under
   category `other` without UI changes. Every row links directly to
   `/devices?q=in:devices dpi_protocol:<key>`.
2. **Classification Coverage**: Classified vs unclassified counts, active
   `ClassificationRulePack` version, confidence tiers (`high`, `medium`, `low`,
   `none`), winning evidence-family counts (`ot_identity`, `rtsp_onvif`, `dhcp`,
   `mdns`, `ssdp`, `tls_ja4`, `ssh_hassh`, `tcp_p0f`, `oui`), and
   `classification_source` breakdown with SRQL drill-downs.
3. **Fingerprint Pivot**: Pivot table across license-clean `JA4` (TLS, BSD-3),
   `HASSH` (SSH, BSD-3), and passive OS families (plus read-if-present `JA4S`
   when stored by legacy/external sources; no FoxIO License 1.1 encoder is
   required or shipped). Every value links to `/devices`.
4. **Sensor Vantage**: Active `netprobe` sensors, capture mode
   (`hypervisor_bridge`, `span_mirror`, `host_local`), allowlisted capture
   interfaces classified by kind (`bridge`, `physical`, `vlan`, `bond`),
   assigned profiles, and observed device/protocol counts. When no active
   sensors exist, an empty state guides operators to Visibility Profiles.
5. **Recent Changes**: Recent `passive.new_protocol`,
   `passive.fingerprint_changed`, and `passive.unexpected_protocol` drift events
   ingested through NATS JetStream (`events.security.passive_visibility`).

## SRQL Predicates on `in:devices`

Use these first-class predicates in the SRQL bar, dashboards, or quick-filter
chips on `/devices`:

| Predicate | Example | Notes |
| --- | --- | --- |
| `dpi_protocol:` | `in:devices dpi_protocol:gnmi.candidate` | Matches exact key(s) in `metadata->'dpi'`, including lists such as `dpi_protocol:(modbus_tcp,bacnet_ip)` |
| `ja4:` | `in:devices ja4:%` | Matches `metadata->'passive_fingerprint'->'tls'->>'ja4'` |
| `ja4s:` | `in:devices ja4s:%` | Read-if-present match on `metadata->'passive_fingerprint'->'tls'->>'ja4s'` |
| `hassh:` | `in:devices hassh:%` | Matches `metadata->'passive_fingerprint'->'ssh'->>'hassh'` |
| `passive_os:` | `in:devices passive_os:Linux` | Matches passive OS family/name across `os.passive_fingerprint`, `passive_fingerprint.tcp`, and `passive_fingerprint.os` |
| `classification_source:` | `in:devices classification_source:passive` | Matches `metadata->>'classification_source'` |
| `unclassified:` | `in:devices unclassified:true` | NULL-safe match for missing/`Unknown`/`type_id = 0` devices |

The `/devices` page exposes composable quick-filter chips under **Passive
visibility** (`Passive-only`, `Passive Classified`, `Unclassified`, `Has JA4`,
`Has HASSH`, `OT / ICS Protocols`). Clicking an active chip removes only that
predicate while preserving the rest of the query.

## Device Details Evidence Chain

On `/devices/:uid`, the **Network Visibility** section renders:

- **Classification Decision Chain**: Rule-pack version, confidence tier badge,
  winning family, winning rule ID, and an ordered signal table with authority
  weights, confidence, sensor/interface provenance, and Winning / Conflict /
  Corroborating badges.
- **Observed L7 Protocols**: Full dynamic table covering every `metadata.dpi`
  entry with category badge, sensitivity class, observation count, confidence,
  timestamp, and a **Find peers** SRQL pivot link.
- **Passive OS Ensemble & Fingerprints**: OS ensemble with agreement count and
  disagreement warning indicator, `JA4`/`HASSH` peer pivots, and a passive
  `Recog` banner-match table.
- **DHCP Identity Attributes**: Option 12 hostname, Option 60 vendor class,
  message type, PRL fingerprint, and a randomized-MAC warning when the MAC is
  locally administered (OUI is never treated as authoritative on randomized MACs).

## Proxmox / KVM Bridge vs Switch SPAN Deployment

In **Settings -> Network Services -> Visibility Profiles**
(`/settings/networks/visibility-profiles`), reported agent interfaces are
grouped by type (`bridge`, `physical`, `vlan`, `bond`) and you can record an
optional `capture_mode` guidance hint:

- **Hypervisor Bridge (`hypervisor_bridge`, recommended for Proxmox/KVM)**:
  Attach `netprobe` to a Linux bridge such as `vmbr0` to passively observe
  VM/LXC east-west traffic and LAN broadcast protocols (ARP, DHCP, mDNS, SSDP,
  TLS, SSH, OT) without physical switch SPAN configuration.
- **Switch SPAN / Mirror (`span_mirror`, optional for physical segments)**:
  Configure a dedicated read-only mirror port on access/distribution switches
  facing a monitor NIC such as `ens18`, keep TX/offloads disabled on that port,
  and allowlist only that interface name.
- **Host Local (`host_local`)**: Observe only traffic terminating on the host
  interface itself.

Allowlist validation remains deny-by-default: `any` and wildcard entries such
as `eth*` are always rejected. L2 discovery only sees the broadcast domain
attached to each allowlisted interface.

## Privacy Guardrails

Passive visibility inventory surfaces record protocol identifiers, counts,
confidence scores, timestamps, and metadata-only fingerprints. Raw packet
payloads, full HTTP URIs, raw DNS query names, and unredacted command lines are
never returned by the workbench or API.

## Related Documentation

- [Visibility Profiles](./visibility-profiles.md)
- [Host Network Visibility (`netprobe`)](./netprobe.md)
- [Fingerprint Architecture](./fingerprint-architecture.md)
- [SRQL Language Reference](./srql-language-reference.md)
