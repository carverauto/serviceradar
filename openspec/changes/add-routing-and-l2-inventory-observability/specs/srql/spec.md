## ADDED Requirements

### Requirement: Routing Protocol, L2 Inventory, and Subnet SRQL Entities
SRQL SHALL expose `in:bgp_peers`, `in:igp_adjacencies`, `in:bfd_sessions`, `in:l2vpn_services`, `in:vlans`, `in:stp_ports`, `in:arp_entries`, `in:fdb_entries`, and `in:subnets` entities with full filtering, pagination, and catalog metadata for operator search and Dashboard SDK consumption.

#### Scenario: Search FDB table by MAC address across all switches
- **GIVEN** learned MAC entries persisted in `platform.device_fdb_entries`
- **WHEN** an operator executes `in:fdb_entries mac:02:00:5e:cd:20:f3`
- **THEN** SRQL returns the switch `device_uid`, `if_name`, `vlan_id`, and `observed_at` for every port where that MAC is currently learned
