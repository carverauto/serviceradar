# Tasks

## 1. Package sets

- [ ] 1.1 Add the package ordinal, `endpoint_package_sets` and the reference on the scan
- [ ] 1.2 Store full lists and change reports as sets; a known set writes no package
- [ ] 1.3 Derive package events and counts from the added and removed ordinals
- [ ] 1.4 Build the sets of existing scans in a background job
- [ ] 1.5 Move device merge, retention and the CDC table list to sets

## 2. Package verdicts

- [ ] 2.1 Add `endpoint_package_verdicts` and compute it per catalog package with the present rules
- [ ] 2.2 Recompute for new packages, changed advisory data and changed feed state
- [ ] 2.3 Mark verdicts that depend on NVD conditions and evaluate them with the host's facts
- [ ] 2.4 Compare verdicts with the present assessments and report differences

## 3. Rows per host

- [ ] 3.1 Create, update and resolve assessments from verdict changes and from set changes
- [ ] 3.2 Apply the host rules: OS evidence, deciding kernel, several versions
- [ ] 3.3 Store assessments without evidence and read it from the verdict
- [ ] 3.4 Repair differences in a daily run
- [ ] 3.5 Close published exposure facts of possible matches, then remove their rows

## 4. Readers

- [ ] 4.1 SRQL: `endpoint_packages`, `endpoint_vulnerability_assessments` and the CVE pivots
- [ ] 4.2 Software tab, findings view and dashboard packages
- [ ] 4.3 Drop `endpoint_inventory_packages` and `endpoint_vulnerability_matches` one release later

## 5. Proof

- [ ] 5.1 Load test: 10,000 hosts, 2,000 packages each, 200,000 distinct packages; record the results in the design
- [ ] 5.2 Check on demo that confirmed vulnerabilities are the same before and after
- [ ] 5.3 Store library paths once per distinct content, then turn on the application library readers by default
