# Change: Check each package once and store each host as a set of packages

## Why

Core stores and checks the same package again for every host that has it. On the
demo installation (measured 2026-12-13) 19 hosts with 12,800 installed packages
share only 3,045 distinct ones, and the database keeps:

| Table | Rows | Size | What it grows with |
| --- | ---: | ---: | --- |
| `endpoint_vulnerability_matches` | 178,892 | 850 MB | hosts x packages x advisories |
| `endpoint_inventory_packages` | 54,922 | 50 MB | hosts x packages x scans |
| `endpoint_vulnerability_assessments` | 7,096 | 32 MB | hosts x packages x CVEs |

91 percent of the match rows are resolved and nothing ever deletes them. Without
them, 10,000 similar hosts would still need about 50 GB, and every check would
read about 7 million package rows to repeat decisions that are the same on every
host. Reading application libraries (Python, Node.js, Java, Go) multiplies the
packages per host by up to ten.

## What Changes

- A host's packages are stored as one sorted set of package numbers. Hosts with
  the same packages share the set.
- Each distinct package version is checked against the advisories once. The
  result, called a verdict, is stored once with its evidence.
- The vulnerable packages of a host are the intersection of its set with the
  verdicts. The few rules that depend on the host stay in core, which stores their
  outcome with the scan. A new advisory is matched with the fleet in one statement.
- Only a vulnerability that was confirmed on a host keeps a row for that host.
  Possible matches are read from the verdicts when somebody looks at them.
- Every step from the scan to the finding is durable: edge records on JetStream,
  then outbox and queue rows written in the transaction that creates the work.
  This closes one gap: package change events are lost today when core stops right
  after a scan was stored.
- Every table gets a retention rule, and a test fails for a table without one.
- The history of scans, package changes and counts goes through JetStream to
  EventWriter, which stores it in StarRocks when it is enabled and in the present
  hypertables otherwise. Its readers follow. Current sets and verdicts stay in
  PostgreSQL; design D10 explains why.
- **BREAKING** (database): `endpoint_inventory_packages` and
  `endpoint_vulnerability_matches` are removed after their readers have moved.
  The SRQL entities, the Software tab and the findings stay, with three
  differences: supplier, license and similar fields are kept per package version
  and no longer per host, assessments lose the field `inventory_package_ref`, and
  the hourly package and CPE counts hold one value per hour, so their highest and
  lowest count are the same.
- The application library readers are turned on by default only after a load test
  with 10,000 hosts has passed.

Nothing changes for agents. They already scan without internet access, send only
changes, and never download advisory data.

## Impact

- Affected specs: `endpoint-software-inventory`, `srql`, `warehouse-retention`
- Affected code: `serviceradar_core` inventory ingest, matcher, retention, device
  merge, EventWriter and StarRocks schema; `rust/srql` endpoint entities; the
  device Software tab; exposure publication, which reads assessments
- Related: `add-distribution-security-data` (superseded by
  `use-vulnerability-service` and `add-vulnerability-data-download`). Its
  advisory feeds were retired; library path storage and multi-version handling
  remain built on this change.
- Related: `add-endpoint-sbom-inventory` left a bitmap index of package to hosts
  for later. Design D2 keeps the sets in CNPG; the in-memory index of
  `add-endpoint-sbom-inventory` section 8 is built on top of them by
  `add-vulnerability-data-download`.
- Related: `add-vulnerability-data-download`. Verdicts per package version (D4)
  are computed from its downloaded vulnerability catalog, once per distinct
  package version, and package identity includes the recorded package origin.
