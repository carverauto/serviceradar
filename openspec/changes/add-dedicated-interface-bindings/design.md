# Dedicated interface bindings

## Decision

During reconciliation, stream bounded pages of current inventory from the
control plane. Resolve a wired target by device and normalized hardware
address. Resolve a running Proxmox guest by its scoped guest and host IDs
and its sole configured NIC slot. Require a fresh, active kernel interface
on that host. A host-side TAP or veth receives traffic sent by the guest.
An external edge uses only the router's matching WAN interface. Verify both
the configured name and interface index when both are present.

A learned forwarding entry can complete a missing port pair on a single
existing direct cable only when the switch chassis, exclusive learned
port and peer NIC all agree. It cannot create a cable. Direct WireGuard
peers require matching names and indices at both ends. Count competing
peer bindings even when a far endpoint cannot be measured. Preserve
logical evidence through publication and restart.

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
within the observation partition. Preserve explicit identifiers and
registered MAC owners. Never promote ambiguous pairs or use an observed
address on its own to merge identities. Persist the evidence so later
reconciliation can receive a better observation.
