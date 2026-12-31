## ADDED Requirements

### Requirement: Persisted L2 Switching Inventory and LAG Membership
The mapper and ingestion pipeline SHALL persist discovered VLANs (`platform.device_vlans`), Spanning Tree port states (`platform.device_stp_ports`), ARP/NDP entries (`platform.device_arp_entries`), FDB/MAC forwarding entries (`platform.device_fdb_entries`), and LAG/Port-Channel member links (`platform.interface_lag_members`) with bounded per-device caps and TTL pruning, and SHALL surface VLAN name-variation flags across switches plus inline LAG member ports on the Device Ports view.

#### Scenario: Fleet VLAN matrix detects name variation across switches
- **GIVEN** VLAN `100` named `CORP_DATA` on `sr:sw-1` and `CORP-DATA` on `sr:sw-2` with 42 unique learned MACs in `platform.device_fdb_entries`
- **WHEN** an operator opens the Fleet VLAN Inventory or queries `GET /api/v1/l2/vlans?vlan_id=100`
- **THEN** VLAN `100` shows both switches, tagged/untagged port membership, 42 unique MACs, and a `name_variation: true` flag

#### Scenario: Port-Channel row lists member interfaces inline
- **GIVEN** `Port-Channel2000` on `sr:leaf-1` with LAG members `Ethernet55/1` and `Ethernet56/1` from `ifStackTable` / `IEEE8023-LAG-MIB`
- **WHEN** an operator views the Device Ports tab
- **THEN** the `Port-Channel2000` row renders linked member badges for `Ethernet55/1` and `Ethernet56/1`

### Requirement: Subnet Explorer Observed Address-Space Tracking
The system SHALL provide a Subnet Explorer API (`GET /api/v1/ipam/subnets`) and UI that correlates configured interface subnets, parsed config prefixes, ARP/NDP-only hosts, and routing entries into observed IPv4/IPv6 CIDR tracks with utilization summaries and an interactive binary CIDR calculator.

#### Scenario: Subnet Explorer identifies ARP-only hosts within an observed /24
- **GIVEN** interface subnet `192.0.2.0/24` on `sr:gw-1` and 14 observed ARP entries in `platform.device_arp_entries` including 3 hosts without interface records
- **WHEN** an operator opens Subnet Explorer for `192.0.2.0/24`
- **THEN** the address-space track shows configured prefix boundaries, allocated interfaces, and the 3 ARP-only host addresses
