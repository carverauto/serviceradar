## 1. Storage, matching and Debian

- [x] 1.1 Add `distro_security_packages` and its loader: validate first, apply in one transaction, write only changed records
- [x] 1.2 Add the table of sources and decide packages from records; NVD never confirms a package that has its own source (design D3)
- [x] 1.3 Build the lookup key from the record's normalized identity for every package a source decides for, and queue the devices with changed records in the load's transaction
- [x] 1.4 Add the Debian feed and the rules in design D4
- [x] 1.5 Turn the feeds on by default without changing a row an operator edited; add their hosts to the chart's egress allowlist
- [x] 1.6 Test that a second run over the same export writes nothing
- [x] 1.7 Keep releases that are missing from an export, and reject an empty export or a release that shrank too much unless the operator uses the override

## 2. RPM distributions

- [x] 2.1 Add rpm version ordering, tested with rpm's own published cases
- [x] 2.2 Derive the rpm identity: namespace, major release (CentOS Linux 6 to 8 as Red Hat), epoch, and whether it comes from a module
- [x] 2.3 Add the OSV archive reader, which leaves out withdrawn advisories, and the AlmaLinux, Rocky Linux, RHEL and Azure Linux feeds
- [x] 2.4 Store rpm ranges, with and without a fix, and choose among them by module, stream and minor release (design D5)
- [x] 2.5 Add SUSE and openSUSE

## 3. Alpine

- [x] 3.1 Add apk version ordering and report the origin package in the scan
- [x] 3.2 Add the Alpine feed

## 4. Windows

- [x] 4.1 Report Windows as a package with its product and full build (design D3)
- [x] 4.2 Add the Microsoft Security Update Guide feed and build matching

## 5. macOS

- [x] 5.1 Report macOS as a package with its version (design D3), and Homebrew packages and applications
- [x] 5.2 Add the SOFA feed and decide the macOS version with it
- [ ] 5.3 Match Homebrew packages and applications with NVD through the scanner's product mapping; a product guessed from the name gives a candidate at most
- [ ] 5.4 Test on a real Mac that is behind on updates and on one that is current

## 6. Linux kernel

- [x] 6.1 Report the Ubuntu base version of Proxmox kernels from the agent, and the running kernel release with every scan report, also an unchanged one; keep it on the current scan and match the host again when it changes
- [x] 6.2 Include the version in the inventory delta key in the agent and in core, so that several versions of one package are kept
- [x] 6.3 Report kernel findings for the running kernel only, treat several installed versions as no conflict, and say when a restart is needed
- [x] 6.4 Add the table of kernel series and Ubuntu releases, and decide Proxmox VE kernels and build their lookup key with it
- [x] 6.5 Report kernel files that no package owns, add the OSV `Linux` feed, and decide kernels that no installed package provides

## 7. Software tab and feeds page

- [x] 7.1 Add the viewer-safe function in core that returns each system's name and state (design D10)
- [x] 7.2 Replace the empty-state text when a system has no usable data
- [x] 7.3 Mark overdue feeds and record the overdue and recovered events
- [x] 7.4 List each CVE once, in separate lists for those with a fix, without one, unverified and resolved, with paging and search
- [x] 7.5 Alert only on confirmed findings that are exploited, or critical with a fix

## 8. Application libraries

- [ ] 8.1 Accept any scanner reader by name in `scalibr_plugins`
- [ ] 8.2 Run the `os-duplicate` annotators and leave marked libraries out
- [ ] 8.3 Report the paths of each library and version, store them on the device's inventory row, and replace user folder names unless `collect_paths` is on
- [ ] 8.4 Report a scan that reaches the package limit as partial; today it is reported as failed
- [ ] 8.5 Add the OSV feeds, version orderings and name normalization of the application ecosystems, keep advisories without a CVE under their own id, and merge advisories that are linked by an id or alias
- [ ] 8.6 Decide each installed version of a library, without a version conflict, and name the vulnerable versions and paths in the finding
- [ ] 8.7 Measure scan time, CPU and memory on a host with many Node.js and Java files
- [ ] 8.8 After 8.7, turn on the readers of design D12 by default

## 9. Other distributions

- [ ] 9.1 Add Oracle Linux, Amazon Linux and Fedora from their own formats

## 10. Validation

- [ ] 10.1 Load every full export into a scratch database; record duration, memory and size
- [ ] 10.2 On demo, confirm that Debian hosts get confirmed, fixed and not-affected results, and compare a sample with the tracker's web pages
- [ ] 10.3 Update `docs/docs/endpoint-software-security.md`, including attribution for each source
