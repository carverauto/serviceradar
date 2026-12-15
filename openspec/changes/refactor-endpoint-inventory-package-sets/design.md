# Design: Package sets and package verdicts

## Context

Whether a package version is vulnerable almost never depends on the host. The
distribution and its release are part of the package identity, and so is the
ecosystem of a library. The present matcher decides per host anyway: it loads
every package row of a device, looks up advisories, and writes evidence rows for
that device.

## Goals

- The work for a new advisory depends on the number of distinct package versions
  it names, not on the number of hosts.
- 10,000 hosts with 2,000 packages each are handled by the database size that a
  normal installation has.
- The package list of an offline host stays searchable.

## Decisions

### D1. Package catalog

`endpoint_packages` already has one row per distinct package version. It gets a
32-bit `ordinal`, assigned once and never reused. Everything below refers to a
package by this number.

It also gets the descriptive fields that only the inventory rows have today: raw
purl, supplier, license, source, evidence and component metadata. Where hosts
report different values for the same package version, the last reported value is
kept. A list whose set is already known writes no package (D3) and so changes no
value. Library paths are not part of the catalog.

### D2. Package sets

`endpoint_package_sets` has one row per distinct set: its hash and a sorted
`int4[]` of ordinals with a GIN index. Rows are immutable. A scan points to its
set. Hosts built from the same image share one row, and the history of a host is
a list of references.

Two questions use the two directions:

- Which of this host's packages are vulnerable: expand one set, join verdicts.
- Which hosts have one of these packages: `packages && ARRAY[...]` with the index.

Measured on PostgreSQL in the test cluster, with 10,000 hosts that all have a
different set, 60,000 distinct packages and 1,845 packages per host:

| | Result |
| --- | ---: |
| 18.4 million host and package pairs, with index | 120 MB |
| Hosts that have a given package | 19 to 166 ms |
| Hosts that have any of 40 package versions | 28 ms |
| One host against 3,000 vulnerable packages | 20 ms |
| The whole fleet against 3,000 vulnerable packages | 2.9 s |
| Replace the sets of 100 hosts | 80 ms |

The same pairs take about 17 GB as rows of the present table.

**Why not Roaring bitmaps.** A Roaring bitmap of such a host needs about 3.7 KB,
the array 7.4 KB. In PostgreSQL bitmaps need the `pg_roaringbitmap` extension,
which the database image does not have and which would have to be added to every
existing installation. That extension also has no index that finds the hosts of a
package. The GIN index of the array is compressed and is read as a bitmap, so it
gives the same comparison without a new dependency.

### D3. Ingest

1. An unchanged scan updates its timestamp, as today.
2. A full list whose hash is already known only points the scan to that set. No
   package is written.
3. Otherwise the packages are looked up in the catalog, new ones are added, and
   the set is stored. A change report is applied to the previous set first. Core
   computes the hash of the result itself and compares it with the agent's.

The ordinals that were added and removed drive everything that follows: the
current package and CPE counts, updated in the same transaction, the history of
package changes (D10) and the check of the host (D5). The history of the counts is
taken from the current counts once per hour, not from the scans.

The paths of application libraries belong to a host and not to a package. They
are stored once per distinct content, `{ordinal, paths}`, and the scan points to
them. They are read only to show where a library is.

### D4. Package verdicts

`endpoint_package_verdicts` has one row per package and CVE, or per advisory id
when the advisory names no CVE. It is the result after all sources were weighed:
outcome, authority, fixed version, severity, source references and the evidence
that `endpoint_vulnerability_matches` holds today, for every source that matched.

Outcomes "affected", "possible" and "under investigation" are always stored.
"Fixed" and "not affected" are stored only when they override a match of another
source, for example a generic CPE hit, with their authority, comparison evidence,
justification and product scope. Where no other source matched they are not
stored, because most advisories of a package are of that kind.

Computing a verdict again keeps its id and its creation time.

Verdicts are computed for a package when

- the package is new in the catalog,
- advisory data about it changed, found with the lookup keys that exist today,
- its feed was turned on or off, became overdue or recovered, or
- the daily complete run comes to it. This run goes through the catalog, not
  through the hosts.

The rules that decide are those of the present adjudicator and of
`add-distribution-security-data`. With `add-vulnerability-data-download` the
verdicts come from its downloaded catalog, matched once per distinct package
version in its NIF.

Note on D2: the sets stay in CNPG with GIN as the source of truth. The in-memory
roaring index of `add-endpoint-sbom-inventory` section 8 is built on top of them by
`add-vulnerability-data-download`; it is not a database table.

### D5. What still depends on the host

Four things cannot be decided from the package alone. Core applies them when it
evaluates a host, and only to the packages they concern:

- **NVD conditions** such as "only when running on Windows". They matter only for
  packages that no distribution, OS or library source decides. The verdict is
  then marked as conditional and is evaluated with the facts of the host.
- **Contradicting OS evidence.** Packages of another distribution than the host
  reports are possible matches and not confirmed ones.
- **Kernels.** Only the kernel that decides for the host counts, not every
  installed one.
- **Several installed versions.** A library has one assessment per host and CVE.
  It is affected while any installed version is affected, and it names every
  vulnerable version with its fixed version and paths. `installed_version` and the
  package reference are those of the lowest vulnerable version. For any other
  package except kernels, several versions are a conflict, as today.

These rules exist only in core. Core stores their outcome with the current scan as
a small host result:

- the ordinals that do not count: kernels that do not decide,
- the ordinals whose verdicts are only possible, with the reason: contradicting OS
  evidence or several versions,
- the ids of the conditional verdicts that hold on this host.

A verdict of an ordinal that is only possible gives a candidate with the reason of
the host result, whatever its outcome. This includes "fixed" and "not affected":
they are stored only when another source matched (D4), and on such a host they do
not override that match.

A host is evaluated when its set or its facts change, and when a conditional
verdict of one of its packages is newer than its host result.
`endpoint_vulnerability_device_evaluations` stays. It is updated when a host is
evaluated and by the daily run.

### D6. Rows per host

`endpoint_vulnerability_assessments` keeps its identity and its lifecycle: first
seen, status, resolved, findings, exposure publication. It changes in three ways:

- A row is created when the vulnerability is first confirmed on the host. Rows
  that were only ever possible matches are removed; they are the join of set and
  verdicts. On demo all 5,143 active rows are of this kind.
- First seen is the time the vulnerability was first confirmed on the host. A
  stored row keeps its id and first seen when it becomes possible, is resolved or
  is confirmed again.
- Evidence and advisory facts are read from the verdict. The row keeps what is
  needed after the verdict is gone: package, vulnerable versions with their fixed
  versions, severity and the reason of the last change. The target is below 500
  bytes; today it is 2.8 KB without indexes.

Rows change in two cases, each with set-based statements in bounded batches:

- A verdict changed: the index gives the hosts, and their host results apply.
- The host was evaluated (D5) after its set or its facts changed. Core compares the
  set and the host result with those of the last evaluation, whose scan is kept
  until the new evaluation has committed. It updates the
  assessments of the added and removed packages, of other versions of them, and of
  every package or conditional verdict whose place in the host result differs. So
  a kernel that no longer decides is resolved at once, although its package did
  not change. The first evaluation of a host looks at its whole set.

A daily run compares all sets with all verdicts and repairs differences. A
verdict that is missing because a feed run failed never resolves anything: the
failed run changes no data, so the verdict stays.

### D7. Queries

`in:endpoint_packages` keeps its fields. For one host it expands one set. For the
fleet, name, version and CVE filters are applied to the catalog first, and the
index finds the hosts. The row id is derived from scan and package, and the row's
times are those of the scan. The descriptive fields, evidence and component
metadata come from the catalog, and library paths from the paths record of the
scan.

Possible matches come from one database view that joins set, verdicts and host
result. SRQL and the UI both read it, and neither repeats a host rule:

- It leaves out ordinals that do not count and conditional verdicts that are not
  in the host result. A scan without a host result yields nothing yet; its
  evaluation is already queued.
- Every row it derives is a candidate. Only a stored row can be confirmed.
- "Fixed" and "not affected" verdicts yield no row, except for ordinals that the
  host result marks as only possible. There they yield a candidate with the reason
  of the host result (D5).
- It has one row per device, package identity and CVE, with an id derived from
  these three. Several versions of a library give one row.
- A stored assessment with the same device, package identity and CVE wins, also a
  resolved one. Core updates the stored row when the match becomes possible again.
- First seen is the creation time of the verdict. Last seen is the last evaluation
  of the host.

`in:endpoint_vulnerability_assessments` returns stored and derived rows. Its
filters `advisory_ref`, `coordinate_type`, `coordinate_value`, `cpe` and
`confidence` read the evidence of the verdict. `inventory_package_ref` is removed
with the table it points to; `endpoint_package_ref` stays.

Current package and CPE counts per fleet keep their maintained tables in
PostgreSQL. The hourly counts are history (D10).

### D8. Retention

Every table has a rule, and the daily retention job applies it in bounded
batches. "Scan retention" is the present setting "Historical scan retention"
(default 30 days).

| Data | Kept |
| --- | --- |
| Current scan of a host, its set, its paths and its host result | as long as the host exists |
| Older scans | scan retention |
| Sets | until no scan and no unconfirmed outbox or queue row refers to them |
| Library paths | until no scan refers to them |
| Catalog packages | until no set, no assessment and no unconfirmed outbox or queue row refers to them, then scan retention |
| Package lookup keys | as long as the catalog package |
| Package verdicts | as long as the catalog package |
| Resolved assessments | scan retention after they were resolved |
| Assessments of a deleted host | resolved when the host is deleted, then as above |
| Device evaluations | as long as the host exists |
| Current package and CPE counts | scan retention after they reached zero and the zero was recorded (D10) |
| SBOM artifacts and their contents | until the last scan that refers to them is removed, as today |
| Queue and outbox rows | until they are confirmed |
| History of scans, package changes and counts | 395 days by default, configurable (D10) |

An unconfirmed row can be older than the scan retention. It therefore also keeps
the scans it names, so that the history records can still be derived and the host
can be compared with its last evaluation.

The job reports the deleted rows per table. A table of this capability without a
rule fails a test, so a new table cannot be forgotten again.

Two rules are missing today: resolved matches and resolved assessments are never
deleted, and assessments of deleted hosts stay active. A separate fix adds them to
the present tables and does not wait for this change.

The two large tables are dropped at the end, so their disk space is returned at
once. The reference from an assessment to `endpoint_inventory_packages` is dropped
before that table.

### D9. Durable path

Every step keeps its work in a durable store until the next step has confirmed
it. A restart of the agent, the gateway, NATS or core repeats work and loses
none.

| Step | Where the work is kept | Confirmed when |
| --- | --- | --- |
| Scan waits on the host | the agent's edge record spool | NATS has stored the record |
| Scan waits for core | JetStream edge record stream | the database transaction of D3 has committed |
| Scan record and package changes (D10) | outbox row, written in that transaction | JetStream has stored the records |
| Hourly package and CPE counts (D10) | the count row, updated in that transaction | JetStream has stored the record |
| Check of new packages and of the host | work queue row, written in that transaction | its verdicts and assessments have committed |
| Changed advisory data | work queue row, written with the data | the affected verdicts and assessments have committed |
| Verdict that changes many hosts | Oban job with a cursor | the last batch has committed |
| Vulnerability findings | marker on the assessment, set in its transaction | JetStream has stored the finding |

Agents send inventories only as signed edge records. There is no second path, and
core accepts no other.

Each step can run twice with the same result. A scan is identified by agent and
scan id, a set by its hash, a verdict by package and CVE, an assessment by its
identity, a scan record by its scan, a package change by its scan and package, and
a count record by its hour and its package or CPE.

Two things do not meet this today and change:

- **Package change events** are published after the scan has committed. If core
  stops in between, the repeated record is recognized as already stored, and the
  events are lost. The transaction now writes one outbox row that names the
  scan, the previous and the new set. A job derives the events from the two sets,
  so a first scan of 5,000 packages needs one row and not 5,000.
- **`EndpointInventoryIngestorQueue`** is an in-memory queue from the time before
  edge records. Only its direct call is still used. It is removed.

### D10. What belongs in StarRocks

StarRocks has a bitmap type, and the platform already uses it: confirmed
vulnerabilities are published as exposure facts, and materialized views keep one
bitmap of hosts per CVE. That stays, and it gets smaller input from this change.

The current sets and verdicts stay in PostgreSQL:

- The inventory, the work queue and the outbox must commit together (D9). A
  StarRocks transaction cannot include PostgreSQL, has no read of its own
  changes, and does not detect conflicting writers.
- Finding the hosts of a package needs an index into the sets. StarRocks
  documents no index on the elements of a bitmap or array column, so each lookup
  would read every host, or need a second table with one row per host and package.
- Scans arrive one host at a time. The StarRocks documentation advises against
  frequent small inserts.
- Installations without StarRocks need vulnerability results too.
- The data is small: 120 MB for 10,000 hosts.

The history of scans, package changes and counts only grows and is read over time,
so it fits StarRocks. Today the ingest transaction writes it to four hypertables.
It moves to the path of all other telemetry:

1. The ingest transaction writes no history, only the outbox row of D9.
2. A job derives the scan record and the package changes from the two sets and
   publishes them on JetStream.
3. An hourly Oban job reads the current package and CPE counts and publishes one
   record for each count that changed since it was last recorded.
4. EventWriter is the only writer. It stores them in StarRocks when it is enabled
   and in the present hypertables otherwise. Never both.

Two sets show only what changed on one host, not how many hosts of the fleet have a
package. The counts are therefore snapshots and no longer recorded per scan:

- A job belongs to one hour, and a retry keeps that hour. A record for the same hour
  and the same package or CPE replaces the earlier one.
- When JetStream has stored a record, the count row remembers its hour, its count
  and the change time of that count.
- The run for an hour publishes only counts that changed since then and whose last
  recorded hour is earlier than its own or unset. A retry therefore leaves out what
  is already recorded for its hour; later changes wait for the next hour.
- After a missed hour the next run records the count of its own time. Only the
  resolution is lost.
- A count that reached zero is recorded before retention may remove its row.

Every reader uses the store that is written. In SRQL these are the rollups
`package_counts_hourly` and `cpe_counts_hourly` of `in:endpoint_packages`. They
keep their fields. With one record per hour, the highest and the lowest count are
the same value, the sample count is 1, and the net change is the difference to the
count recorded before.

The StarRocks tables are one new retention dataset, `endpoint_inventory`, with a
default of 395 days. It is set like the other warehouse datasets. The hypertables
keep their present setting, `endpointInventoryHistoryDays`.

## Alternatives

- **Compare on the agent.** Core would publish the vulnerable packages and each
  agent would answer with its hits. The comparison costs milliseconds in core, so
  this saves nothing that matters. It would send data to every agent on every feed
  change, show old results for offline agents, and need a second path for package
  versions that core has never seen, because advisories name ranges ("before
  1.2.3") and a list can only name versions that are known.
- **Let the agent evaluate the advisories itself.** Every agent would need the
  data of its distribution and languages, up to 220 MB for npm alone, every few
  hours, often in networks without internet access.
- **Send only package numbers.** A full list of 4,865 packages is 167 KB
  compressed and is sent when a host is new, about once a week, or after a lost
  change. Asking for unknown packages would add a round trip to save little.
- **Keep the tables and delete old rows faster.** This removes the resolved
  matches, but not the repeated checks and not the rows per host and package.

## Migration

1. One release adds the tables and writes both, the old rows and the new sets. A
   background job builds the sets of hosts that do not report, such as offline
   ones, from their present rows.
2. When every current scan has a set, verdicts and host results are computed and
   compared with the present assessments. Differences are reported before readers
   switch.
3. Readers switch. Possible matches that exposure intelligence has published are
   closed there before their rows are removed.
4. The next release drops the assessment's reference to the inventory row, then the
   two tables.

Confirmed rows keep their id and first-seen time.

## Risks

- **A wrong verdict is wrong everywhere.** Today it is too, because every host
  applies the same rules. The daily run repairs stored verdicts.
- **A problem on every host.** A new advisory for `openssl` touches 10,000 rows.
  They are written in batches, and findings use the present queue.
- **Large catalog.** Distinct versions grow with the variety of hosts. The
  catalog, not the fleet, then bounds the daily run; the load test covers 200,000
  distinct packages.
