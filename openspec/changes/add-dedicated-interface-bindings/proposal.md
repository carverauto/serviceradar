# Change: Bind topology links to dedicated interfaces

## Why

The topology already knows which host owns a guest and which switch sees
a host NIC. A host can report traffic for both connections while neither
relationship carries an interface index. A shared switch, radio or bridge
counter cannot stand in for every device behind it.

## What Changes

- Resolve dedicated endpoint NICs, guest ports and WAN interfaces when
  publishing a world. Retain the direction and identity of each relationship.
- Read only the existing interface rates for verified, exclusive endpoints.
  Keep historical, inferred and ambiguous relationships unmeasured.
- Verify unindexed uplinks and dedicated WireGuard pairs against inventory.
- Use reciprocal forwarding observations to identify existing switch cables
  even when several ports share a chassis address.
- Prefer the current primary address over weaker IP-shaped display names.
- Resolve competing client MAC claims using exact controller address pairs.
- Preserve the current overlay size, query limits and geometry contract.

## Impact

- Affected specs: topology-god-view and network-discovery.
- Affected code: the world publisher, native metadata index and flow selection.
- Collection remains independent. Missing inventory or counters produce no
  animation. No new telemetry source, table or credentials are required.
