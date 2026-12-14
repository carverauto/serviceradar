## 1. Matcher

- [ ] 1.1 Move the adjudicator's Ubuntu conditions into a table of trusted authorities, with no change to Ubuntu results
- [ ] 1.2 Add the Debian authority and the dispositions in design D3
- [ ] 1.3 Discover affected packages from scalar assertions of any trusted authority, not only Ubuntu
- [ ] 1.4 Apply the kernel rules in design D5
- [ ] 1.5 Carry the vendor rating to the assessment; leave `unimportant` out of the count, the risk score and alerts

## 2. Feed

- [ ] 2.1 Register `debian-security-tracker` and turn it on by default without changing a row an operator edited
- [ ] 2.2 Download through `ServiceRadar.HTTP.EgressClient` with size limits; add the host to the chart's default egress allowlist
- [ ] 2.3 Read one source package object at a time, with bounded memory
- [ ] 2.4 Normalize entries to scalar assertions and reject unknown shapes
- [ ] 2.5 Test that a second run over the same export writes no advisory, assertion or history row

## 3. Coverage

- [ ] 3.1 Compute the coverage state per distribution and release on a host
- [ ] 3.2 Show coverage on the Software tab and replace the empty-state text and the "Unknown" risk level
- [ ] 3.3 Add the section for findings the vendor rates unimportant
- [ ] 3.4 Mark overdue feeds on the feeds page and record the overdue and recovered events
- [ ] 3.5 Replace reason codes such as `missing_fresh_distro_assertion` with plain sentences
- [ ] 3.6 Report how many packages each scanner source found; the page shows 0 for all of them today

## 4. Validation

- [ ] 4.1 Load the full export into a scratch database; record duration, memory and size
- [ ] 4.2 On demo, confirm that Debian hosts get confirmed, fixed and not-affected results, and compare a sample with the tracker's web pages
- [ ] 4.3 Update `docs/docs/endpoint-software-security.md`, including attribution for the Debian data
