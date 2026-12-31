## ADDED Requirements

### Requirement: Unified BGP Peering Monitor Across BMP, gNMI, and SNMP
The system SHALL unify BGP peer state from BMP (`bmp_peer_sessions`), gNMI (`openconfig-network-instance`), and SNMP (`BGP4-MIB` and vendor v2 MIBs) into canonical `platform.routing_bgp_peers` keyed by `(device_uid, vrf, peer_ip)` using `bmp > gnmi > snmp` precedence, and SHALL expose peer ASN, state, uptime, address families, prefix counts, and JetStream-backed update activity via HTTP/JSON API, SRQL, and UI.

#### Scenario: BMP and SNMP report the same BGP session without duplication
- **GIVEN** router `sr:edge-1` (`192.0.2.1`) peering with `198.51.100.2` (ASN `64500`) observed via both BMP and SNMP
- **WHEN** both sources report peer state
- **THEN** `platform.routing_bgp_peers` maintains a single row with `source: "bmp"`, `remote_asn: 64500`, `state: "established"`, address family counts, and uptime

### Requirement: IS-IS and OSPF Routing Adjacencies
The system SHALL collect and persist multi-vendor IS-IS (`ISIS-MIB` / gNMI) and OSPF/OSPFv3 (`OSPF-MIB` / `OSPFV3-MIB` / gNMI) neighbor adjacencies in `platform.routing_igp_adjacencies` with protocol, level/area, interface, neighbor ID/address, state, and uptime, and SHALL emit OCSF routing state-change events on adjacency loss.

#### Scenario: IS-IS Level-2 adjacency loss emits event and updates Routing UI
- **GIVEN** an established IS-IS L2 adjacency on `sr:core-1` interface `Ethernet1/1` to neighbor `192.0.2.2`
- **WHEN** the adjacency transitions from `up` to `down`
- **THEN** `platform.routing_igp_adjacencies` updates the state, an OCSF routing event is emitted over JetStream, and the IS-IS & Routing Adjacencies view highlights the down neighbor

### Requirement: BFD Session Monitoring and Flapping Detection
The system SHALL collect BFD session state (`BFD-STD-MIB` / vendor MIBs / gNMI) into `platform.routing_bfd_sessions`, publish session-state metrics and transitions over NATS JetStream, detect flapping sessions over configurable windows (`flaps_1h`, `flaps_24h`), and expose a BFD Session Monitor UI with device/OS health breakdowns and multi-period session-state graphs.

#### Scenario: Flapping BFD session flagged in BFD monitor
- **GIVEN** a BFD session between `192.0.2.1` and `192.0.2.2` transitioning `up -> down -> up` five times within 10 minutes
- **WHEN** an operator views the BFD Session Monitor or queries `GET /api/v1/routing/bfd?flapping=true`
- **THEN** the session is flagged `is_flapping: true` with its flap count and multi-period session-state timeline

### Requirement: VRF and L2VPN Transport Service Inventory
The system SHALL collect and expose VPLS, VPWS, SPBM, and VRF service state (`platform.routing_l2vpn_services`) including operational status, PE counts, attachment circuits, and MAC FDB limits/utilization via HTTP/JSON API, SRQL, and the L2VPN Overview UI.

#### Scenario: VPLS service approaching MAC FDB limit surfaced in L2VPN overview
- **GIVEN** a VPLS service `VPLS-1001` reporting 950 learned MACs against a 1000 MAC FDB limit across 4 PEs
- **WHEN** an operator queries `GET /api/v1/routing/l2vpn` or opens the L2VPN Overview tab
- **THEN** `VPLS-1001` displays operational state, 4 PE attachment circuits, and 95% MAC FDB utilization
