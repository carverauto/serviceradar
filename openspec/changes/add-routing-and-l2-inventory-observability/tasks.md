## 1. CNPG Schema & Ash Resources
- [ ] 1.1 Create migrations and Ash resources for `platform.routing_bgp_peers`, `platform.routing_igp_adjacencies` (IS-IS/OSPF/OSPFv3), `platform.routing_bfd_sessions`, and `platform.routing_l2vpn_services` (VPLS/VPWS/SPBM/VRF).
- [ ] 1.2 Create migrations and Ash resources for `platform.device_vlans`, `platform.device_stp_ports`, `platform.device_arp_entries`, `platform.device_fdb_entries`, and `platform.interface_lag_members` with completed-snapshot freshness tracking (`observed_at` / `last_seen_generation`) and safe TTL pruning for absent entries.
- [ ] 1.3 Wire JetStream routing telemetry & state-transition processors in `event_writer` (BGP update/prefix counters, BFD session-state graphs & flap counters, IGP adjacency down OCSF events).

## 2. Collectors (SNMP Mapper + gNMI + BMP Unification)
- [ ] 2.1 Persist the VLAN (`Q-BRIDGE-MIB`), STP (`BRIDGE-MIB`), ARP/NDP (`IP-MIB`), and FDB (`dot1dTpFdb`/`dot1qTpFdb`) snapshots `go/pkg/mapper` already walks, add `IF-MIB::ifStackTable` / `IEEE8023-LAG-MIB` LAG membership walking, and advance freshness (`observed_at` / `last_seen_generation`) for unchanged re-observed entries across all five L2 tables on every completed poll so stable entries never expire under TTL pruning.
- [ ] 2.2 Implement SNMP walkers for `BGP4-MIB` (plus Cisco/Juniper/Arista BGP v2), `ISIS-MIB`, `OSPF-MIB`/`OSPFV3-MIB`, `BFD-STD-MIB`, and L2VPN/VRF MIBs.
- [ ] 2.3 Extend `rust/gnmi-collector` with `openconfig-network-instance` BGP, IS-IS, OSPF, and BFD state/counter subscriptions, and unify BMP (`bmp_peer_sessions`), gNMI, and SNMP BGP peers with `bmp > gnmi > snmp` precedence.

## 3. Subnet Explorer, HTTP API & SRQL
- [ ] 3.1 Implement `ServiceRadar.IPAM.SubnetExplorer` correlating configured interface CIDRs, `network_config_interface_facts`, observed ARP/NDP-only hosts, and routing prefixes into observed address-space tracks with CIDR calculation helpers.
- [ ] 3.2 Expose RBAC-protected HTTP/JSON APIs for BGP peers, IGP adjacencies, BFD sessions, L2VPN services, VLAN inventory (with cross-switch name-variation flags), STP, ARP/NDP, FDB, LAG members, and Subnet Explorer (registered in `NarrowScopes`).
- [ ] 3.3 Add SRQL entities (`in:bgp_peers`, `in:igp_adjacencies`, `in:bfd_sessions`, `in:l2vpn_services`, `in:vlans`, `in:stp_ports`, `in:arp_entries`, `in:fdb_entries`, `in:subnets`) in `rust/srql` and `srql/catalog.ex`.

## 4. Operator UI Surfaces
- [ ] 4.1 Build Fleet & Device Routing views: BGP Peering Monitor (ASNs, state, uptime, address families, update sparklines), IS-IS/OSPF Routing Adjacencies, BFD Session Monitor (device/OS health breakdown, flapping alerts, multi-period session-state graphs), and L2VPN Overview (VPLS/VPWS/SPBM status, PE counts, attachment circuits, MAC FDB limits).
- [ ] 4.2 Build Fleet VLAN Inventory (device matrix, name-variation flags, tagged/untagged membership, unique MAC counts), Device Ports sub-tabs (`VLANs`, `STP`, `ARP/NDP`, `FDB`, `Neighbours`), and inline LAG/Port-Channel member links on Device Ports.
- [ ] 4.3 Build the Subnet Explorer LiveView (observed IPv4/IPv6 address-space tracks, binary CIDR calculator, configured prefixes, interfaces, ARP-only hosts, and routing breakdown).
- [ ] 4.4 Add unit and integration tests using RFC 5737 IPs and RFC 5398 ASNs across Go, Rust, Elixir, and LiveView.
