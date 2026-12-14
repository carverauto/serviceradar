# Change: Make the Software tab of a device answer what to do

## Why

The Software tab showed inventory diagnostics first, one entry per vulnerability,
long lists without pages and internal terms. An administrator could not see
whether the host is fine and which packages to update.

## What Changes

- The tab starts with one sentence about the state of the host.
- Vulnerable packages are listed once each, as packages to update, packages
  without a fix, or possibly vulnerable packages.
- Lists are read from the database in pages of 20 rows. The package list is
  searched by name and filtered by source and by known vulnerabilities.
- Scan facts, package sources, stored files and questions to agents move to a
  closed section at the end.
- Resolved assessments and internal terms are no longer on the tab. Resolved
  assessments stay available in SRQL.

## Impact

- Affected specs: device-inventory
- Affected code: `ServiceRadar.Inventory.DeviceSoftware`, the `software_*`
  modules under `device_live`
