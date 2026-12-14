## 1. Storage, matching and Debian

- [ ] 1.1 Add `distro_security_packages` and its loader: validate first, apply in one transaction, write only changed records
- [ ] 1.2 Add the table of sources and decide packages from records (design D3)
- [ ] 1.3 Select devices to check again from changed records
- [ ] 1.4 Add the Debian feed and the rules in design D4
- [ ] 1.5 Turn the feeds on by default without changing a row an operator edited; add their hosts to the chart's egress allowlist
- [ ] 1.6 Test that a second run over the same export writes nothing

## 2. RPM distributions

- [ ] 2.1 Add rpm version ordering, tested with rpm's own published cases
- [ ] 2.2 Derive the rpm identity: namespace, major release, epoch and stream
- [ ] 2.3 Add the OSV archive reader and the AlmaLinux, Rocky Linux, RHEL and Azure Linux feeds
- [ ] 2.4 Add the extended support and module rules (design D5)
- [ ] 2.5 Add SUSE and openSUSE

## 3. Alpine

- [ ] 3.1 Add apk version ordering and report the origin package in the scan
- [ ] 3.2 Add the Alpine feed

## 4. Windows

- [ ] 4.1 Report the Windows product, edition and build from the agent
- [ ] 4.2 Add the Microsoft Security Update Guide feed and build matching

## 5. Software tab and feeds page

- [ ] 5.1 Replace the empty-state text when a system has no usable data (design D8)
- [ ] 5.2 Mark overdue feeds and record the overdue and recovered events
- [ ] 5.3 Replace reason codes such as `missing_fresh_distro_assertion` with plain sentences
- [ ] 5.4 Report how many packages each scanner source found; the page shows 0 for all of them today

## 6. Other distributions

- [ ] 6.1 Add Oracle Linux, Amazon Linux and Fedora from their own formats

## 7. Validation

- [ ] 7.1 Load every full export into a scratch database; record duration, memory and size
- [ ] 7.2 On demo, confirm that Debian hosts get confirmed, fixed and not-affected results, and compare a sample with the tracker's web pages
- [ ] 7.3 Update `docs/docs/endpoint-software-security.md`, including attribution for each source
