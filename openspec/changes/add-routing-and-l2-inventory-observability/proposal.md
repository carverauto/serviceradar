# Change: Add Routing Protocol Adjacencies (BGP, IS-IS, OSPF, BFD, L2VPN) and Persisted L2 / Subnet Explorer Inventory

## Why
Network operators replacing Observium require unified visibility into control-plane routing health (BGP peering monitor with ASNs, address families, uptimes, and update rates; IS-IS and OSPF neighbor adjacencies; BFD session monitoring and flapping detection; VRF and L2VPN/VPLS/VPWS/SPBM transport services) and L2/L3 switching state (VLAN matrix with cross-switch name-variation flags, STP states, LAG/Port-Channel members, ARP/NDP caches, FDB/MAC tables, and a Subnet Explorer). ServiceRadar already ships BMP peer tracking (`platform.bmp_peer_sessions`) and walks VLAN, STP, ARP/NDP, and FDB OIDs inside `go/pkg/mapper`, yet those L2 tables are discarded after topology correlation, BGP peer sessions lack a dedicated SNMP/gNMI+BMP unified UI, and IS-IS, OSPF, BFD, L2VPN, LAG, and Subnet Explorer are not yet implemented.

## What Changes
- Unify BGP peering observability across BMP (`bmp_peer_sessions`), SNMP (`BGP4-MIB`, Cisco/Juniper/Arista BGP v2 MIBs), and gNMI (`openconfig-network-instance` BGP) in a canonical `platform.routing_bgp_peers` projection with ASNs, peer state, uptime, address families, prefix counts, and update activity metrics via JetStream.
- Add IS-IS (`ISIS-MIB` + gNMI), OSPF/OSPFv3 (`OSPF-MIB`, `OSPFV3-MIB` + gNMI), BFD (`BFD-STD-MIB` + vendor BFD + gNMI with flapping detection and session-state telemetry), and VRF/L2VPN (`platform.routing_igp_adjacencies`, `platform.routing_bfd_sessions`, `platform.routing_l2vpn_services`) collectors, storage, and OCSF routing-state change events.
- Persist the L2 switching tables `go/pkg/mapper` already collects (`platform.device_vlans`, `platform.device_stp_ports`, `platform.device_arp_entries`, `platform.device_fdb_entries`) and add LAG/Port-Channel membership collection (`IF-MIB::ifStackTable` / `IEEE8023-LAG-MIB` into `platform.interface_lag_members`) so Port-Channel rows show member interfaces inline.
- Add a Subnet Explorer service and API correlating configured interface prefixes, observed ARP/NDP-only hosts, and routing/config prefixes with CIDR utilization tracks and an interactive binary CIDR calculator.
- Expose authenticated HTTP/JSON APIs, SRQL entities (`in:bgp_peers`, `in:igp_adjacencies`, `in:bfd_sessions`, `in:l2vpn_services`, `in:vlans`, `in:stp_ports`, `in:arp_entries`, `in:fdb_entries`, `in:subnets`), and LiveView UI pages/device tabs (`Routing`, `VLANs`, `STP`, `ARP/NDP`, `FDB`, `BFD`, `L2VPN`, `Subnet Explorer`).

## Impact
- Affected specs: `routing-protocol-observability` (new), `network-discovery`, `srql`
- Affected code:
  - `go/pkg/mapper/` (persist VLAN/STP/ARP/FDB snapshots + add LAG, `BGP4-MIB`, `ISIS-MIB`, `OSPF-MIB`, `BFD-STD-MIB`, L2VPN walkers)
  - `rust/gnmi-collector/src/` (`openconfig-network-instance` BGP/IS-IS/OSPF/BFD projections)
  - `elixir/serviceradar_core/lib/serviceradar/` (`routing/`, `network_discovery/l2_inventory/`, `ipam/subnet_explorer.ex`, `event_writer` processors)
  - `rust/srql/src/query/` (routing, L2, and subnet entities)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/` and `live/routing_live/`, `live/vlan_live/`, `live/subnet_explorer_live/`, `live/device_live/`
