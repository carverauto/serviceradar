# Dedicated interface bindings

## Decision

During reconciliation, stream bounded pages of current inventory from the
control plane. Resolve a wired target by device and normalized hardware
address. Resolve a running Proxmox guest by its scoped guest and host IDs
and its sole configured NIC slot. Require a fresh, active kernel interface
on that host. A host-side TAP or veth receives traffic sent by the guest.
An external edge uses only the router's matching WAN interface. Verify both
the configured name and interface index when both are present. A supplied
invalid index prevents attribution while the name remains a claim.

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
unindexed cable binds both ends only through a chassis-corroborated or
reciprocal match, never through a chassis address alone. When a single direct
physical cable omits the switch label, carries the peer's hardware address, and
a single-sided non-conflicting switch forwarding report corroborates that exact
hardware address while the peer owns a unique active physical NIC for it
(excluding bridges), bind only that peer NIC and leave the switch port unbound
so multi-occupant trunks are never attributed to one peer. Any label on the far
end must agree with the matched port. Physical cable duplicates sharing a
positive anchor index coalesce a legacy 6-byte colon-hex remote port label onto
an active, non-stale plain-text six-character ASCII label when every claimed
remote index agrees across inventory and anchor-compatible reports and inventory
has no conflicting or ambiguous MAC or name claim for either label.
Before matching, collect every port that other current cables identify by
index, hardware address or name. A second peer on either port prevents the
match. Every cable on that port stays unmeasured, including one that named
the port only to lose it to a learned neighbor. Learned stations without a
cable of their own do not compete. A cable that still lacks an index also
stays unmeasured when learned reports place its peer on several ports or on
a port other than the one it names. An index that disagrees with the labelled
port withholds the whole cable, even when the graph already marked it
eligible. Coalescing keeps that result, so an agreeing duplicate cannot
restore the measurement.

A single report also places its switch on the peer's port when no other
evidence identifies the cable there. These placements are collected before any
cable is bound. Two switches placed on one port leave both cables unmeasured,
as does another cable that already identifies the port. Only a pair with a
single cable is placed this way, because a report cannot say which of several
parallel cables it describes.

A cable that cannot be bound still claims the ports learned for it, and a port
with two neighbors stays claimed after both cables are rejected. No attachment,
tunnel or WAN link is measured on such a port, and the learned report is never
measured itself. Only a cable end stored without an index accepts a learned port.
That is decided per device before binding, so an address that later supplies
another index does not release the learned port. When every cable of the pair
already has an index on the reporting device, the report is transit and claims
nothing there. It can still leave a cable unmeasured whose other end lacks an index.

The graph writer includes the port index in the key of an indexed learned
report, beside any name, because names can repeat across ports. Reports of one
peer on two ports then remain separate and conflict. An edge stored under the
earlier name-only key ages out as stale; until then it repeats or conflicts
with the indexed report and never grants a second port.
A report whose label belongs to another port of the reporting device
supplies neither port and rules out a match from either direction. It still
places its peer on both ports. A label that inventory does not list is
ignored.
Keys of unindexed reports and of all other edges do not change.
Forwarding entries never create cables.

Direct WireGuard
peers require matching names and indices at both ends. Count competing
peer bindings even when a far endpoint cannot be measured, including a peer
that names the local tunnel without a usable index. The same rule applies to
WAN peers on a router port. A truncated external read cannot prove that a
WAN port is exclusive, so it publishes geometry without WAN measurements.
The topology view pages through every current egress claim, including prefixes
and vantages that Atlas does not draw, in the same read-only transaction as its
devices and links. It reads only endpoint identities and the port, and a failed
page fails the whole view. The drawable external read is separate and capped.
When it is slow, missing or truncated, internal links are still judged against
the complete claims. The same claim from both reads counts once. Any second
claim on the same port withholds its measurement before publication. An
unresolved name can claim several indices, while an inventory-confirmed index
keeps the claim on that interface even when another port has the same name.
An undrawn claim also withholds an internal link on the same port, because the
published degree cannot show it. The same applies to a drawn WAN link whose name and index
point at different ports, and to a WAN link on a port that an internal link
identifies only by name. Both links keep their geometry and evidence.
Preserve logical evidence through publication and restart.

An interface index with several owners cannot be bound. It still competes
for its hardware address, name and guest port, so dropping it cannot make
another interface look unique. An active interface without an index, or with one
outside the valid range, competes for its name and hardware address the same way.
It never supplies a port, and each way of matching a port stays independent.
Inventory reports every such index. A link that identifies a port it would
be measured on by a contested index is withheld whole, whatever its other
end resolves to and even when the graph already marked it eligible. An index
that inventory does not list, or that belongs to one unnamed port, is not
contested.

Internal links compete with each other on the same terms. After coalescing,
the published degree counts every current claim that has an index, granted or
not. A link that identifies its port only by name has no index to count, so
any other link measured on that port is withheld instead. A report whose
label and index point at different ports claims both, and keeps the labelled
port claimed after it coalesces with an agreeing report. Tunnel names resolve
against tunnel interfaces at either end. An incomplete tunnel that names a
port can still claim its resolved index against a physical link. A second
report of the same link between the same ports is one claim. A name never grants a
measurement, and the unverified switch side of an attachment claims nothing.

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
claims matches a client. Every MAC in a device column is a claim, not only
the first. Resolve a unique primary address and MAC pair
within the observation partition. Compare parsed addresses, so equivalent
spellings are one address. Preserve explicit identifiers and MAC
owners registered in that partition. When the registration or column lookup
fails, accept only an explicit ID or a registration that did load, and leave
other controller clients unresolved until ownership is known. Never promote ambiguous pairs or use an observed
address on its own to merge identities. Persist the evidence so later
reconciliation can receive a better observation.
