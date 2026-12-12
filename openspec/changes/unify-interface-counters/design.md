## Context

A kernel index identifies an interface on one host. A name alone can be reused.
A host packet total already includes the packet classes a switch can report
separately.

## Decisions

- Publish the observed index on the four existing cumulative counters. Preserve
  the original interface tag and metric type. Unknown indexes stay absent.
  Never assign an index from a different host based on IP address.
- Sample bridged, indexed guest TAP and veth ports while retaining their
  exclusion from agent identity. A Linux port with unknown operational
  state needs both the UP and RUNNING flags to count as up.
- Attach kind, state and physical MAC to the receive-byte point once per
  sample. Keep these out of tags and the series key. Only a Sysmon source
  linked to a live device can refresh the existing interface inventory.
  Use the original explicit index. Host lookups cannot refresh themselves.
  The inventory carries no counter values and does not replace mapper facts
  such as link speed, aliases or SNMP metric definitions. A guest TAP or
  veth can report Ethernet framing. Preserve the reported IF-MIB type and MAC
  while excluding the virtual port from physical host identity.
- Bind older, unindexed host readings in one batch lookup on control-plane
  interface inventory. Accept only an exact name and a unique positive index
  observed within the preceding day. Preserve unbound telemetry on a miss.
- Keep JetStream and EventWriter as the only telemetry path. Query the selected
  metrics backend once per bounded request. Rank valid high-capacity SNMP
  octets before host octets and then legacy SNMP octets. Keep equally ranked
  duplicate physical series ambiguous. Compute derivatives only within a
  physical series, never across producers or across interface changes.
- Return total packets as a separate family. A measured total replaces the
  packet class sum for that direction. Do not present a total as unicast or
  infer missing packet classes from it. Consumers need no source knowledge.
- Keep the interface-pair, time and byte budgets. The typed internal response
  gains two directional rows per pair. Deploy the query and its reader together.

## Rollout

Existing unindexed samples remain accessible by their original metric names.
Allow two fresh observations for a newly bound series. Reverting the reader
does not change the metric schema. Reverting the agent leaves the name-based
compatibility path in place.
