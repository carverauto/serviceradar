# Dedicated interface bindings

## Decision

During reconciliation, stream bounded pages of current inventory from the
control plane. Resolve a wired target by device and normalized hardware
address. Resolve a running Proxmox guest by its scoped guest and host IDs
and its sole configured NIC slot. Require a fresh, active kernel interface
on that host. A host-side TAP or veth receives traffic sent by the guest.
An external edge uses only the router's matching WAN interface. Verify both
the configured name and interface index when both are present.

A forwarding entry can fill missing indices on one existing direct cable.
A single report requires an exclusive learned peer on the reporting port,
a matching chassis address and a unique active physical NIC on the peer.
When switches reuse a chassis address across ports, each switch must report
the other address on one local index. Match both indices and addresses
against active physical inventory on their respective devices before
normalizing the relations. Keep the cable orientation. Other stations
learned through the trunk do not compete with a reciprocal match. A second
physical neighbor claiming either port, conflicting reports or missing
inventory prevents attribution. When either switch reports the other, an
unindexed cable binds only through this match, never through a chassis
address alone. Any label on the far end must agree with the matched port.
Forwarding entries never create cables.

Direct WireGuard
peers require matching names and indices at both ends. Count competing
peer bindings even when a far endpoint cannot be measured, including a peer
that names the local tunnel without a usable index. The same rule applies to
WAN peers on a router port. A truncated external read cannot prove that a
WAN port is exclusive, so it publishes geometry without WAN measurements.
Preserve logical evidence through publication and restart.

An interface index with several owners cannot be bound. It still competes
for its hardware address, name and guest port, so dropping it cannot make
another interface look unique.

Select human-readable names before addresses. When a discovery source
put an IP literal in a name field, apply the shared inventory address
preference with the stored primary as tie breaker. Keep stable device IDs.

Persist the verified side and index in the existing relation metadata.
Recompute interface degree over the entire world, including relationships
outside a requested page. Count a binding only on its verified side. Keep
the existing eligible-interface count in the binary overlay and retain
the original relationship category for presentation. No classifier
turns hosted or inferred evidence into a physical cable.

## Boundaries

Selection receives no metric source. It uses the same bounded interface
rate request and freshness checks as other links. The rate path can run
without wall-clock inventory lookups or database access to topology.
A later reconciliation drops a binding whose inventory expired. Normal
counter freshness still applies between reconciliations.

A multi-NIC guest cannot be represented as a single unambiguous tap on a
single-index relationship. Leave it unmeasured until a complete mapping
can be represented. Do not sum a shared uplink or choose an arbitrary NIC.

Controller observations can identify which of several unregistered MAC
claims matches a client. Resolve a unique primary address and MAC pair
within the observation partition. Preserve explicit identifiers and MAC
owners registered in that partition. Never promote ambiguous pairs or use an observed
address on its own to merge identities. Persist the evidence so later
reconciliation can receive a better observation.
