## ADDED Requirements

### Requirement: Persisted L2 Switching Inventory and LAG Membership
The mapper and ingestion pipeline SHALL persist VLANs, STP ports, ARP/NDP, FDB and LAG membership in the platform tables `device_vlans`, `device_stp_ports`, `device_arp_entries`, `device_fdb_entries` and `interface_lag_members` with per-device caps.
Each completed poll MUST advance `observed_at` or `last_seen_generation` for all present entries, even unchanged ones, and prune absent entries past TTL.

#### Scenario: Stable L2 entries remain retained across polls while absent entries expire
- **GIVEN** a stable FDB MAC entry, VLAN, STP port, ARP entry, and LAG member observed unchanged on every completed poll for `sr:sw-1` beyond the configured TTL window, alongside a MAC entry that disappears after poll `#1`
- **WHEN** completed snapshots are ingested and TTL pruning executes
- **THEN** all unchanged entries still observed on subsequent completed polls retain updated freshness (`observed_at` / `last_seen_generation`) and are not evicted
- **AND** the vanished MAC entry absent past the TTL window is pruned

### Requirement: Switching Inventory Presentation
Fleet inventory SHALL flag VLAN name variations across switches. Device Ports SHALL show LAG members inline.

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
