# Tasks

## 1. Package sets

- [x] 1.1 Add the package ordinal and descriptive fields to the catalog, `endpoint_package_sets` and the reference on the scan
- [x] 1.2 Store full lists and change reports as sets; a known set writes no package
- [ ] 1.3 Update the current package and CPE counts from the added and removed ordinals
- [x] 1.4 Build the sets of existing scans in a background job
- [x] 1.5 Move device merge, retention and the CDC table list to sets

## 2. Package verdicts

- [ ] 2.1 Add `endpoint_package_verdicts` and compute it per catalog package and CVE with the present rules; store "fixed" and "not affected" only when they override another match
- [ ] 2.2 Recompute for new packages, changed advisory data and changed feed state
- [ ] 2.3 Mark verdicts that depend on NVD conditions
- [ ] 2.4 Compare verdicts with the present assessments and report differences

## 3. Rows per host

- [ ] 3.1 Create, update and resolve assessments from verdict changes and from host evaluations; compare set and host result with those of the last evaluation
- [ ] 3.2 Apply the host rules in core and store the host result with the current scan: NVD conditions, OS evidence, deciding kernel, several versions
- [ ] 3.3 Evaluate a host again when its set or facts changed or a conditional verdict is newer than its result, and update its device evaluation
- [ ] 3.4 Keep one assessment per library and CVE that names every vulnerable version with its fixed version and paths
- [ ] 3.5 Store assessments without evidence and read it from the verdict
- [ ] 3.6 Repair differences in a daily run
- [ ] 3.7 Close published exposure facts of possible matches, then remove their rows

## 4. Durable path

- [ ] 4.1 Write one outbox row per changed scan and no history in the ingest transaction; a job derives the scan record and package changes and publishes them on JetStream
- [ ] 4.2 Queue new packages and changed hosts in the ingest transaction
- [ ] 4.3 Apply a verdict to many hosts in a resumable job
- [ ] 4.4 Remove the in-memory ingest queue
- [ ] 4.5 Test each step: stop after its commit and before its confirmation, run again, nothing is lost or doubled
- [ ] 4.6 Store the history records with EventWriter only: in StarRocks when it is enabled, otherwise in the hypertables
- [ ] 4.7 Publish changed package and CPE counts once per hour from the count rows, which remember what was recorded last; test a late run, a repeated run and a count that reached zero
- [ ] 4.8 Add the StarRocks history tables as retention dataset `endpoint_inventory`, default 395 days
- [ ] 4.9 Apply the retention rules of design D8 and test that every table of the capability has one

## 5. Readers

- [ ] 5.1 Add the view that joins set, verdicts and host result; a stored assessment wins over a derived row, and a "fixed" or "not affected" verdict that is only possible on the host gives a candidate
- [ ] 5.2 SRQL: `endpoint_packages`, `endpoint_vulnerability_assessments` with its evidence filters, and the CVE pivots
- [ ] 5.3 SRQL: read `package_counts_hourly` and `cpe_counts_hourly`, and move every other history reader, to the store that is written
- [ ] 5.4 Software tab, findings view and dashboard packages
- [ ] 5.5 Remove `inventory_package_ref` from assessments, findings and the SRQL catalog, then drop `endpoint_inventory_packages` and `endpoint_vulnerability_matches` one release later

## 6. Proof

- [ ] 6.1 Load test: 10,000 hosts, 2,000 packages each, 200,000 distinct packages; record the results in the design
- [ ] 6.2 Check on demo that confirmed vulnerabilities are the same before and after
- [ ] 6.3 Store library paths once per distinct content, then turn on the application library readers by default
