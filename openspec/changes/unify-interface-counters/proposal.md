# Change: Use one interface rate query for host and network counters

## Why

Host agents already send byte and packet counters through JetStream. Missing
interface indexes and a source filter hide them from consumers of interface
rates. Polling the same host twice should not multiply its traffic.

## What Changes

- Preserve the kernel interface index in the existing metric envelope.
- Refresh control-plane inventory from explicit Sysmon observations, including
  dedicated guest ports that otherwise disappear into the internal host filter.
- For older agents, resolve a missing index only from an exact, current and
  unambiguous name on the linked host during EventWriter attribution.
- Select one rate for each directional octet counter and expose directional
  packet totals separately from individual packet classes.
- Preserve the original metric names, producer provenance, single storage
  backend and one bounded query for all consumers.

## Impact

- Affected specs: sysmon-library, srql.
- Affected code: Sysmon, metric publication, EventWriter, SRQL and the packet
  coverage calculation. No agent wire schema or database migration.
