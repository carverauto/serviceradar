# Add SRQL seeds to discovery jobs

## Why

A scheduled interface refresh currently needs a list of addresses. A host can
join inventory, move, or retire while that list stays the same. Operators
should be able to describe the devices once and keep a few explicit seeds
for routers or other systems outside inventory.

## What changes

- Keep the manual IP, network and hostname field. Add an optional SRQL field
  to the same job. Accept a list alone, a query alone, or their union.
- Accept device and agent queries. An agent selects its linked host device.
  The job's collector and partition still determine where discovery runs.
- Preview the distinct starting targets and exclusions before saving. Refresh
  the selection on every scheduled execution and on Run now.
- Leave manually seeded jobs, recursive discovery, controller settings,
  credential selection and targeted sweep promotions intact.

## Impact

The change affects network discovery, agent configuration, the discovery
editor and operator documentation. Core can use the existing mapper seed
override command. The collector gains an in-place refresh for per-target
credentials, which takes effect with the next agent release. No new credentials
or migration are planned.
A query-driven schedule needs a connection to core to obtain fresh targets.
Operators can clear the query and retain their manual seeds to restore the
existing scheduling behavior.
