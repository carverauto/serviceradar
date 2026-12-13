## ADDED Requirements

### Requirement: Dedicated interface attribution

The publisher SHALL support an exclusive dedicated interface in addition
to ordinary direct physical evidence. The publisher SHALL verify ownership
from fresh inventory before making that endpoint eligible. The overlay SHALL
use only that side of a dedicated binding in the shared interface rate query.
Stale, inferred and shared interfaces SHALL NOT supply measurements. Metric
changes SHALL NOT require a new layout.

#### Scenario: A wired host has an exact NIC match
- **GIVEN** a direct attachment reports a target MAC matching one active physical NIC on that target
- **WHEN** the link is selected
- **THEN** the overlay SHALL request the target index and exclude switch-side counters
- **AND** a second active match or competing relationship SHALL suppress attribution

#### Scenario: One running guest has a dedicated host port
- **GIVEN** a running guest and host have current inventory and one configured guest NIC
- **WHEN** exactly one active virtual interface on the owning host matches that NIC
- **THEN** the overlay SHALL use receives on that port for the guest-to-host direction
- **AND** stopping or moving the guest, losing the port or adding a second NIC SHALL remove the binding on reconciliation

#### Scenario: An egress link has an exclusive router interface
- **GIVEN** a current egress names an active physical interface on its router
- **WHEN** the name and supplied index agree with current inventory
- **THEN** the overlay SHALL use only that router interface
- **AND** a supplied index that is zero, negative or out of range SHALL NOT match by name alone, while the link SHALL still claim the named interface
- **AND** multiple upstream links sharing the interface SHALL remain unmeasured
- **AND** no external link SHALL be measured when the external read was truncated
- **AND** a current egress to a target that is not drawn SHALL count as sharing the interface
- **AND** an egress name that inventory cannot place on one interface SHALL withhold internal links on every interface with that name
- **AND** links whose indices inventory confirms on different interfaces SHALL stay distinct when those interfaces share a name

#### Scenario: A restart reloads the published world
- **WHEN** the accepted world is reloaded without a topology read
- **THEN** selected interface identities, relationship kinds and global exclusivity SHALL match the published world

#### Scenario: Learned evidence corroborates a physical uplink
- **GIVEN** exactly one current direct cable lacks interface indices but identifies the switch chassis
- **AND** the learned evidence is a current inferred-segment SNMP-L2 report represented as ATTACHED_TO or INFERRED_TO
- **WHEN** one learned switch port has a unique peer with a verified active NIC on that device
- **THEN** the publisher SHALL bind the existing cable in its original direction
- **AND** a conflicting peer, label, competing port or missing cable SHALL NOT grant a measurement

#### Scenario: Learned evidence corroborates a peer NIC on an unlabelled switch uplink
- **GIVEN** exactly one current direct cable lacks interface indices, omits the switch label, and carries the peer hardware address
- **AND** a single-sided current inferred-segment SNMP-L2 report from the switch corroborates that exact peer hardware address without conflicting switch ports or peer reports
- **WHEN** the peer has one active physical NIC matching that hardware address (excluding duplicate bridges) and no competing neighbor claims that port
- **THEN** the publisher SHALL bind only that peer physical NIC on the existing cable and SHALL leave the switch port unbound
- **AND** multiple stations learned on the switch port SHALL NOT cause the switch port to be bound or suppress the peer's own dedicated NIC
- **AND** conflicting MACs, labels, competing cables, shared chassis addresses, stale reports or learned-only edges SHALL NOT grant a measurement

#### Scenario: Physical LLDP duplicate carries a colon-hex alias of a printable port label
- **GIVEN** two active direct physical cable reports between the same devices share the same positive anchor interface index
- **AND** one report carries a 6-byte colon-hex encoding of six printable ASCII characters on the remote end while an active, non-stale report carries that exact plain-text label
- **WHEN** inventory has no conflicting or ambiguous MAC or name claim for either label and no remote index conflict exists
- **THEN** the publisher SHALL coalesce the reports onto the plain-text label so the anchor port keeps degree 1 in both incremental and cold-reload paths
- **AND** stale plain labels, unindexed observations, parallel links on distinct anchor indices, conflicting indices and ambiguous inventory claims SHALL NOT coalesce

#### Scenario: Switches reuse a chassis address across ports
- **GIVEN** one current direct cable identifies one switch by chassis address and lacks both port indices
- **WHEN** each switch reports the other address in current inferred-segment SNMP-L2 evidence on one local index and both active physical ports match their own device inventory
- **THEN** the publisher SHALL bind both ports to the existing cable in its original direction even with other stations learned through the trunk
- **AND** the publisher SHALL leave the learned relations unmeasured
- **AND** conflicting reports, a competing physical neighbor, a second candidate cable or missing port inventory SHALL prevent this match
- **AND** a stale report SHALL NOT supply a port or break a tie
- **AND** a report whose label identifies a different local port SHALL prevent this match in either direction

#### Scenario: A cable carries contradictory port evidence
- **GIVEN** a direct cable supplies an index on either end
- **WHEN** its label uniquely identifies a different port of that device
- **THEN** the publisher SHALL NOT measure the cable from either end
- **AND** existing upstream eligibility SHALL NOT override the conflict
- **AND** coalescing with an agreeing report of the same cable SHALL NOT restore the measurement

#### Scenario: Two neighbors claim one switch port
- **GIVEN** a current cable identifies a port by index, hardware address or name
- **WHEN** another cable or a learned report places a different cabled neighbor on that port
- **THEN** the publisher SHALL NOT measure either cable
- **AND** one-sided reports from two cabled switches that resolve to one peer port SHALL leave both cables unmeasured
- **AND** an attachment, tunnel or WAN link on a port claimed by learned evidence of an unbound cable SHALL NOT be measured
- **AND** that claim SHALL remain when a hardware address supplies a different index to the rejected cable
- **AND** a learned report SHALL NOT claim a port on a device where every cable to that peer already has an index
- **AND** a one-sided report SHALL NOT place a switch on a peer port when several cables join the pair
- **AND** indexed learned reports SHALL remain distinct when port names repeat
- **AND** learned stations without a direct cable SHALL NOT count as neighbors
- **AND** a cable missing an index SHALL NOT be measured while learned reports place its peer on several ports

#### Scenario: Several inventory interfaces own one index
- **GIVEN** current inventory lists several interfaces for one index of a device
- **WHEN** a link identifies a port it would be measured on by that index
- **THEN** the publisher SHALL NOT measure the link from either end
- **AND** a unique match on the other end or existing upstream eligibility SHALL NOT override this
- **AND** an index missing from inventory or owned by one unnamed port SHALL NOT count as contested

#### Scenario: A competing interface has no usable index
- **GIVEN** an indexed interface matches a link by hardware address, name or guest port
- **WHEN** another current, active interface of the same kind matches the same key with a missing or invalid index
- **THEN** that match SHALL NOT supply a port or a measurement
- **AND** matches through other keys SHALL remain available

#### Scenario: Two internal links identify one port differently
- **GIVEN** a verified attachment or a cable identifies an interface by index or hardware address
- **WHEN** another current attachment or cable identifies the same interface only by name
- **THEN** the publisher SHALL NOT measure that interface for either link
- **AND** the name alone SHALL NOT make the other link eligible
- **AND** a link whose label and index identify different interfaces SHALL claim both
- **AND** repeated reports of one link between the same ports SHALL count once
- **AND** geometry and evidence SHALL remain unchanged

#### Scenario: An undrawn egress shares an internal port
- **WHEN** a current egress to an undrawn target names the index or name of an internal link's port
- **THEN** the publisher SHALL NOT measure the internal link
- **AND** its geometry SHALL remain unchanged
- **AND** this SHALL hold when the external read returned nothing to draw, was truncated, failed or did not run
- **AND** a missing or truncated external read SHALL NOT withhold an internal link whose port no current egress claims
- **AND** the publisher SHALL NOT publish from an incomplete set of egress claims

#### Scenario: A drawn egress and an internal link identify one port differently
- **GIVEN** current inventory maps a router interface name to an index
- **WHEN** one link identifies the port by that name and the other by that index
- **THEN** the publisher SHALL NOT measure the router port for either link

#### Scenario: A WireGuard peer owns both tunnel interfaces
- **GIVEN** a direct logical WireGuard relationship names two current tunnel interfaces
- **WHEN** each name matches its device and index and each interface belongs to just this relationship
- **THEN** the relationship SHALL remain logical and MAY use measured interface traffic
- **AND** an additional peer sharing an interface SHALL prevent attribution even when its remote inventory is incomplete
- **AND** a report naming another current tunnel interface SHALL keep that interface claimed after coalescing and reload
- **AND** a link naming a current tunnel interface without its index SHALL keep a cable on that interface unmeasured

#### Scenario: An old address is stored as the device name
- **GIVEN** a device has no human-readable name or hostname
- **WHEN** an IP literal in the name or hostname competes with its primary IP
- **THEN** the published label SHALL prefer the strongest usable address under inventory policy with the current primary winning ties
- **AND** a local IPv6 address SHALL remain available in the absence of a better address
