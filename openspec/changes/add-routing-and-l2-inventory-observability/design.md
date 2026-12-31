## Context
ServiceRadar already has strong building blocks in two places:
1. `rust/bmp-collector` + `platform.bmp_peer_sessions` + `in:bmp_events` + `in:horizon_bgp` provide real-time BGP visibility for routers that speak BMP, while `builtin_templates.ex` already lists Cisco/Juniper BGP OIDs.
2. `go/pkg/mapper` (`snmp_fingerprint.go`, `snmp_l2_bridge.go`, `snmp_l2_query.go`) already walks `Q-BRIDGE-MIB` VLANs, `BRIDGE-MIB` STP port states, `dot1dTpFdb`/`dot1qTpFdb` MAC forwarding tables, and `IP-MIB` ARP/NDP caches, but currently uses them only transiently for topology link inference.

## Goals / Non-Goals
- Goals:
  - Give operators a single Routing Control Plane view covering BGP, IS-IS, OSPF, BFD, and L2VPN/VRF regardless of whether telemetry originates from BMP, gNMI, or SNMP.
  - Materialize the L2 inventory mapper already walks into bounded, queryable CNPG tables + SRQL + UI (including fleet VLAN name-variation detection and inline LAG member links on Device Ports).
  - Keep all session-state/update/flapping time-series counters strictly on the NATS JetStream -> `event_writer` -> StarRocks/CNPG telemetry path.
- Non-Goals:
  - Ingesting full internet DFZ BGP RIBs into CNPG (BMP raw routing events and Horizon remain on their existing StarRocks/dual-path pipeline; CNPG holds bounded peer session state, adjacencies, and summary prefix counts).
  - Replacing external IPAM systems; Subnet Explorer correlates observed prefixes, interfaces, ARP hosts, and routes alongside IPAM metadata.

## Decisions
- Decision: Unify BGP peer visibility by treating BMP (`source: "bmp"`), gNMI (`source: "gnmi"`), and SNMP (`source: "snmp"`) as precedence-ordered evidence sources (`bmp > gnmi > snmp`) projecting into canonical `platform.routing_bgp_peers` keyed by `(device_uid, vrf, peer_ip)`.
  - Rationale: Avoids duplicate peer rows when a router has both BMP and SNMP enabled, while giving SNMP-only routers full BGP peering parity out of the box.
- Decision: Persist L2 tables (`device_vlans`, `device_stp_ports`, `device_arp_entries`, `device_fdb_entries`, `interface_lag_members`) as current-state tables with `observed_at` TTL pruning and bounded per-device row caps (e.g., configurable max FDB/ARP entries per poll with truncation telemetry).
  - Rationale: Prevents giant core switches with 100k MACs from causing unbounded CNPG writes while keeping normal L2/MAC search fast.
- Decision: Compute BFD flapping state (`flaps_1h`, `flaps_24h`, `is_flapping`) in `event_writer` from JetStream BFD session state transitions and emit OCSF routing state-change events on down/flap transitions.
  - Rationale: Enables immediate alerting and 7-day state timeline correlation without expensive query-time scans.

## Risks / Trade-offs
- Large FDB/ARP tables on campus distribution switches -> Enforce bounded per-device batching, upsert-diff writes (only write changed/new rows + mark stale), and configurable TTL eviction.
- Vendor MIB differences for IS-IS, BFD, and L2VPN (Cisco, Juniper, Arista, Nokia) -> Implement RFC standard MIBs first (`BGP4-MIB`, `ISIS-MIB`, `OSPF-MIB`, `BFD-STD-MIB`, `MPLS-L3VPN-STD-MIB`, `L2VPN-MIB`) with clean vendor extension hooks and gNMI OpenConfig support.

## Migration Plan
1. Add CNPG migrations and Ash resources for routing (`routing_bgp_peers`, `routing_igp_adjacencies`, `routing_bfd_sessions`, `routing_l2vpn_services`) and L2 inventory (`device_vlans`, `device_stp_ports`, `device_arp_entries`, `device_fdb_entries`, `interface_lag_members`).
2. Persist existing mapper L2 walks + add LAG and routing SNMP/gNMI collectors publishing state changes/metrics via JetStream.
3. Add Subnet Explorer domain service, HTTP/JSON APIs, and SRQL entities.
4. Ship LiveView Routing (BGP/IS-IS/OSPF/BFD/L2VPN), L2 (VLAN matrix, STP, ARP/NDP, FDB, LAG inline on Ports), and Subnet Explorer UIs.
