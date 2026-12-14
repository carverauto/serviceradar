# Design: Security data for packages and application libraries

## Context

Scans already carry what a decision needs: the distribution, its release, the
package or source package, and the exact version. `PackageVersions.Debian`
implements dpkg ordering. What is missing is the data, the other version
orderings, and a matcher that accepts more than Ubuntu. Application libraries
are also missing from the scan itself (design D12).

## Decisions

### D1. Sources

| System | Source | Can say "not affected" | Lists problems without a fix |
| --- | --- | --- | --- |
| Debian | Security Tracker export | yes | yes |
| RHEL | Red Hat's OSV files | no | no |
| AlmaLinux, Rocky Linux | their OSV files | no | no |
| SUSE, openSUSE | SUSE's OSV files | no | no |
| Azure Linux | Microsoft's OSV files | no | yes |
| Alpine | Alpine's OSV files | no | no |
| Windows | Microsoft Security Update Guide | no | no |
| macOS | SOFA feed of the Mac Admins community | no | no |
| Kernel without a package | OSV `Linux` ecosystem | no | yes |
| Application libraries | OSV, one archive per ecosystem (design D12) | no | yes |
| Ubuntu | Canonical OSV and VEX (present feed) | yes | yes |

None of these feeds needs a credential, and all are on by default. The OSV files
come from the public OSV export, one archive per distribution or ecosystem.
Debian does not use it: OSV drops Debian's "not affected" entries, so it cannot
rule a candidate out, and the tracker can.

A source that lists only fixes still decides the common case. Below the fixed
version is affected, at or above it is fixed. A CVE the source does not list
stays a candidate.

### D2. One record per package and release

`distro_security_packages` holds one row per feed, namespace, release and
package name. Its `entries` column lists one entry per CVE:
`{cve, status, rating, note}` plus the version information of the package
format.

| Format | Version information |
| --- | --- |
| deb, apk, Windows, macOS | one fixed version |
| rpm | a list of ranges `{introduced, fixed or last_affected or neither, minors}` |
| OSV `Linux`, application libraries | a list of ranges without `minors`, and optionally a list of affected versions |

Several rpm ranges of one CVE, such as a general fix and an extended support
fix, are one entry. `minors` holds the minor releases that an extended support
fix was published for, when the version itself does not say it.

One row per CVE, the shape of the present assertion table, does not scale to
these sources. Measured on 2026-12-14:

| Source | Package and CVE pairs | Records | Compressed |
| --- | ---: | ---: | ---: |
| RHEL, all products and releases | 3,716,113 | 181,848 | 33 MB |
| SUSE | - | 45,397 | 10 MB |
| AlmaLinux | 464,045 | 9,202 | 3 MB |
| Rocky Linux | 299,298 | 6,734 | 1 MB |
| Alpine | 121,338 | 10,262 | 1 MB |

A load writes only records whose content hash changed. Within a release that the
export lists, it deletes the records that the export no longer contains. A
release that is missing from the export keeps its last data, and that data stays
in use while the feed completes: hosts that still run the release did not become
safe. There is no history table: the row says what the source says now, and the
assessment keeps its own history.

A run builds and validates its records before it changes any row, and applies
them in one transaction. A run that is cut off changes nothing.

### D3. Matching

The matcher reads the records for the installed packages of a device chunk by
exact `(package type, namespace, release, name)`. It does not start from a CVE,
so a vulnerable package is found even when NVD has no match for it.

The same normalized `(package type, namespace, release, name)` is the lookup key
that finds the devices to check again. It is built for every package that a
source decides for, also when the package does not name a source package or when
the source uses binary names. A load queues the devices with changed records in
the same transaction.

One table of sources says, for each feed, the package type, namespace, version
ordering, how release and name are normalized, and whether names are source or
binary package names. A record can only decide for a package that agrees with
its feed's row. Two rows accept a package of another distribution: Red Hat's for
CentOS Linux (design D5) and Ubuntu's for the Proxmox VE kernel (design D9).

### D4. Debian

| Export entry | Result for an installed package |
| --- | --- |
| `resolved`, fixed version `0` | not affected |
| `resolved`, fixed version V | affected below V, fixed from V |
| `open` | affected, no fix yet |
| `open`, urgency `end-of-life` | affected; Debian no longer supports the package |
| `undetermined` | candidate |
| no entry | candidate |

Versions are source versions. Findings that Debian rates `unimportant` are
confirmed with severity low.

Kernel packages follow design D9.

### D5. RPM distributions

- A missing epoch is epoch 0. Versions are compared with rpm's algorithm.
- The release is the major version for RHEL, AlmaLinux and Rocky Linux, and the
  full version for SUSE. RHEL repositories of one major version are merged.
- CentOS Linux 6 to 8 uses Red Hat's data. CentOS Stream 9 and later has none.
- **Choosing a range.** A CVE can have several ranges. They are narrowed in this
  order:
  1. the ranges with the highest start that is not above the installed version;
  2. the ranges of the same module stream. The stream is read from the first two
     parts of the version. A package from a module is compared only with module
     fixes, and any other package only with other fixes;
  3. the ranges of the same minor release, such as `el9_4`, if there are any.

  The installed version must have the newest fix among the ranges that are left.
  When no range has a matching stream, the source makes no statement.
- Azure Linux uses the major version as release and source package names. Its
  fixed versions are listed without the distribution tag (such as `.azl3`), so
  the tag is left out of the comparison.
- SUSE records name the source package and list its binaries. They are stored
  under the binary names.

### D6. Alpine

Names are source (origin) package names and the release is `vX.Y`.

### D7. Windows

The agent reports the Windows product, edition and full build number, for
example `10.0.20348.5870`, from the registry. Microsoft's updates name the
fixed build per product. A build below it is affected.

Updates without a fixed build, and products other than Windows itself, are not
decided here. Third-party Windows programs are decided by NVD, which is confirmed
directly because no distribution changes their version. That feed needs a
credential, so they are checked only when the operator has configured it.

### D8. macOS

macOS itself is decided by the SOFA feed
(`https://sofafeed.macadmins.io/v2/macos_data_feed.json`). It lists for every
macOS version the CVEs that this version fixed, from Apple's security notes. It
needs no credential.

A record has the namespace `apple`, the major version as release, and the
package `macos`. A host below the version that fixed a CVE in its major version
is affected. A major version that no longer gets updates is compared with its
own last releases.

The agent reports three things:

- the macOS version and build;
- Homebrew packages with their upstream version, without the `_N` revision that
  Homebrew adds;
- applications in `/Applications` and the users' application folders, with
  bundle identifier and version.

Homebrew packages and applications are decided by NVD, and only when the
scanner's own product mapping knows their NVD product. A name alone is not
enough evidence to confirm a finding. The NVD feed needs a credential, so they
are checked only when the operator has configured it.

### D9. Linux kernel

New privilege escalation problems in the kernel appear constantly, so the
kernel gets rules of its own.

**Which data decides.** A distribution kernel is decided by the distribution's
own list, like any other package. The kernel.org ranges that OSV publishes in
its `Linux` ecosystem cannot decide it: distributions backport fixes without
changing the upstream version. Compared with those ranges, a 6.8 kernel matches
about 11,000 CVEs. They are used only for a kernel release that no installed
package provides, such as one built from kernel.org source.

| Kernel | Decided by |
| --- | --- |
| Ubuntu, Debian | the distribution's data for source `linux` or `linux-<variant>` |
| RHEL family, SUSE, Alpine, Azure Linux | the distribution's data for its kernel package |
| Proxmox VE | Ubuntu's data for the Ubuntu kernel it is built from |
| No installed package provides it | OSV `Linux` ranges |

Proxmox VE is an explicit exception to the rule that one distribution's data does
not decide for another. Proxmox publishes no security list. Its kernel is built
from an Ubuntu kernel whose version is written in the changelog that the package
installs. The agent reports that version. Without it, the finding stays a
candidate.

**Which kernel counts.** The agent reports the running kernel release. A host
that installed a fixed kernel but has not restarted is still vulnerable, so
kernel findings are reported for the running kernel only. Other installed
kernels are not reported. When the running kernel is not known, the newest
installed one counts. When a fixed kernel is installed but not running, the
finding says that a restart is needed.

**Packages.** Only the image package carries kernel findings. Headers, modules,
tools and `linux-libc-dev` come from the same source and would repeat each of
them. Signed images name a separate signing source, which is mapped to the
kernel source.

**Scanner.** `os/kernel/vmlinuz` is enabled to find kernels that no package
manager owns. It also finds the `/boot/vmlinuz-*` files of distribution
packages. A file whose kernel release an installed package provides is not
matched with the OSV `Linux` ranges.

`os/kernel/module` is not enabled by default: a host has thousands of modules,
and kernel CVEs are published for the kernel, not per module.

### D10. Missing security data

| Situation | Text in the confirmed section |
| --- | --- |
| The feed is complete and fresh | No confirmed vulnerabilities. |
| The feed is on but not complete, or is out of date | Security data for Debian has not finished loading. |
| The feed is turned off | Security data for Debian is turned off. |
| No feed exists | ServiceRadar has no security data for Fedora. |

A system is anything on the host that has its own source: the distribution,
Windows, macOS, or an application ecosystem such as PyPI. When a host without
confirmed findings has several systems without usable data, there is one sentence
for each, and "No confirmed vulnerabilities." is not shown.

Homebrew packages, Mac applications and third-party Windows programs are named
together with the NVD feed, for example "Security data for Homebrew packages
(NVD feed) is turned off." An operator then sees which feed to configure.

A function in core computes the state from the host's packages and the feed
definitions. It is safe for viewers: it returns only the system's name and one
of the four states above. The feed definitions also hold the credential
reference, address and last error, so their read policy does not change. There
is no new status field.

### D11. Overdue feeds

A feed that is on is overdue when it has not completed for three refresh
intervals, counted from when it was turned on if it has never completed. The
feeds page shows it, and the platform records one event when a feed becomes
overdue and one when it recovers.

### D12. Application libraries

**Scanner.** The agent enables the scanner's readers for software that is
installed or deployed:

| Language | What is read |
| --- | --- |
| Python | wheel and egg metadata |
| Node.js | `package.json` in `node_modules`, Electron archives, VS Code extensions |
| Java | archives, including nested ones |
| Go, Rust | binaries; for Rust those with embedded dependency data |
| Ruby | installed gems |
| .NET | assemblies and `*.deps.json` |
| PHP, Erlang, Elixir | `composer.lock`, `rebar.lock`, `mix.lock` |
| Haskell, Julia, R | installed packages |

Lock files and manifests of source checkouts, such as `package-lock.json`,
`go.mod`, `requirements.txt` and `pom.xml`, describe what a project asks for, not
what is installed. They are off by default. `composer.lock`, `rebar.lock` and
`mix.lock` are on because a deployment has no other record. An operator can add
any scanner reader by name in the existing `scalibr_plugins` setting, which
accepts only the three package databases today.

**Data.** OSV publishes one archive for each of PyPI, npm, Maven, Go, crates.io,
RubyGems, Packagist, NuGet, Hex, Pub, SwiftURL, Hackage, CRAN, Julia and VSCode.
They use the same record table. The namespace is the ecosystem and there is no
release. Each ecosystem has its own version ordering and name normalization.

**Advisories without a CVE.** Many of these have none. They are kept under their
own id (GHSA, PYSEC, GO, RUSTSEC, MAL), which takes the place of the CVE in the
entry and in the finding. A MAL advisory names a malicious package: an installed
one is confirmed with severity critical. Distribution advisories without a CVE
are still skipped, because they are bug fix updates.

**Libraries from the distribution.** A library that the distribution installed,
such as `python3-requests` on Debian, is decided only by the distribution, which
backports fixes without changing the library's version. The scanner's
`os-duplicate` annotators mark these files, and the agent leaves marked
libraries out.

**Several copies.** One host can have the same library several times in
different versions. The agent reports the paths with the package. There is one
finding per library and advisory, and it names the vulnerable versions and their
paths. A fixed copy elsewhere does not hide a vulnerable one.

**Limits.** The existing skip list (container storage, caches, `/proc` and so
on), package limit, scan timeout and daily cadence apply. A scan that reaches a
limit is reported as partial, and nothing is marked resolved.

## Alternatives

- **The existing assertion table.** It needs about 4 million rows for RHEL
  alone and keeps history per row.
- **Load only distributions found in the inventory.** With D2 the saving is
  small, and the first host of a new distribution would wait for a load.
- **Ask a public service per package.** No bulk load, but every check would
  depend on an outside service and reveal which packages a deployment runs.

## Risks

- **Format change upstream.** A run with an unknown status or a missing required
  field is rejected, and the last complete data stays in use. So is a run in
  which a release lists more than max(100 packages, 10%) fewer packages than
  stored. An operator who has checked the export can accept the smaller release
  with the existing override for a contracted snapshot.
- **Containers.** An agent in a container sees the host's running kernel but the
  container's packages. The running kernel is then decided only when its image
  package is in the scan.
- **Scan cost.** The application readers look at many more files. An incomplete
  scan does not refresh the operating system packages either, so the cost is
  measured before the readers are turned on by default.
