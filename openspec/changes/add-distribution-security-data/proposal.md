# Change: Confirm vulnerable packages and application libraries on every major distribution, Windows and macOS

> **Superseded:** Advisory-feed producers (including the implemented Debian and
> RPM distribution security feeds) were retired when core moved to the
> vulnerability service (`use-vulnerability-service`, PR #7434) and superseded
> by `add-vulnerability-data-download`. Its `MODIFIED` delta against the removed
> `Ubuntu OSV Advisories Retain Distro-Native Package Semantics` requirement has
> been dropped.

## Why

The rule an operator expects is simple: a package that is installed and
vulnerable appears under confirmed vulnerabilities.

NVD, VulnCheck and CISA KEV cannot decide that for a distribution package. They
list upstream versions, and distributions add fixes without changing the
upstream version. Only the distribution's own list says which of its versions
is fixed. Ubuntu is the only distribution whose list is loaded, so a Debian,
RHEL, AlmaLinux, Rocky, SUSE or Alpine host always shows 0 confirmed
vulnerabilities and a long list of unverified candidates. Windows and macOS
hosts get no check at all.

Application libraries are not even listed. The scan reads only the package
databases of the operating system, so a vulnerable Log4j inside a Java
application is neither in the inventory nor reported.

A feed that never finishes a run is also silent today, and the empty result
reads as good news.

On 2026-12-14 the demo deployment had 2,743 active Debian candidates on 11
hosts and 0 decisions. Comparing the same packages with that day's Debian
Security Tracker export gives a definite answer for 94%: 1,511 are fixed or not
affected, and 1,056 are real.

## What Changes

- Load the security data that distributions publish, with feeds that need no
  credential and are on by default: Debian, RHEL, AlmaLinux, Rocky Linux, SUSE,
  openSUSE, Azure Linux and Alpine. Ubuntu keeps its present feed.
- Load Microsoft's monthly security updates, and have the Windows agent report
  the installed Windows build.
- Load the list of CVEs that each macOS version fixed, and have the macOS agent
  report the macOS version, Homebrew packages and installed applications.
  Homebrew packages, applications and third-party Windows programs are checked
  only when the operator has configured the NVD feed.
- Have the agent report installed application libraries (Python, Node.js, Java,
  Go, Rust, Ruby, .NET, PHP, Erlang, Elixir, Haskell, Julia and R), and load the
  OSV data of their ecosystems. Their paths are reported without user names.
- Store one compact record per package and release that holds all its CVEs,
  instead of one row per CVE.
- Decide each installed package with the data of its own distribution or
  ecosystem, and with that source's version ordering.
- Show every vulnerable package as confirmed. A distribution's low rating
  changes only the severity.
- Check the running Linux kernel with the distribution's data, and say when a
  fixed kernel is installed but the host has not restarted. Load the OSV `Linux`
  ecosystem for kernels that no package provides.
- Say on the Software tab, in one sentence, when no usable security data exists
  for something on the host, instead of "No confirmed vulnerabilities."
- Report a feed that has not completed a run in time as overdue.

Oracle Linux, Amazon Linux and Fedora publish their data in other formats and
come last. Until then their hosts say that no security data exists.

## Impact

- Affected specs: `advisory-feed-producers`, `endpoint-software-inventory`
- Affected code: `inventory/advisory_feeds/*`,
  `inventory/endpoint_vulnerability_adjudicator.ex`,
  `inventory/endpoint_vulnerability_matcher.ex`,
  `inventory/endpoint_package_identity.ex`,
  `inventory/endpoint_inventory_package_set.ex`, `inventory/package_versions/*`,
  `go/pkg/scalibrinventory`, `go/pkg/endpointinventory`, the Software tab and
  feeds page in web-ng, the chart's default egress allowlist
- Depends on: the dpkg source identity fix, which treats an omitted `Source`
  version as the installed version
- Storage: under 100 MB for all Linux distribution feeds together (design D2);
  the application ecosystems are measured in task 10.1
