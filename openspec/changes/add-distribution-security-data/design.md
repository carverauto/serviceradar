# Design: Distribution security data

## Context

Scans already carry what a decision needs: the distribution, its release, the
package or source package, and the exact version. `PackageVersions.Debian`
implements dpkg ordering. What is missing is the data, the other version
orderings, and a matcher that accepts more than Ubuntu.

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
| macOS | NVD (present feed) | no | yes |
| Ubuntu | Canonical OSV and VEX (present feed) | yes | yes |

The OSV files come from the public OSV export, one archive per distribution.
Debian does not use it: OSV drops Debian's "not affected" entries, so it cannot
rule a candidate out, and the tracker can.

A source that lists only fixes still decides the common case. Below the fixed
version is affected, at or above it is fixed. A CVE the source does not list
stays a candidate.

### D2. One record per package and release

`distro_security_packages` holds one row per feed, namespace, release and
package name. Its `entries` column lists `{cve, status, fixed version, rating,
advisory}` for that package.

One row per CVE, the shape of the present assertion table, does not scale to
these sources. Measured on 2026-12-14:

| Source | Package and CVE pairs | Records | Compressed |
| --- | ---: | ---: | ---: |
| RHEL, all products and releases | 3,716,113 | 181,848 | 33 MB |
| SUSE | - | 45,397 | 10 MB |
| AlmaLinux | 464,045 | 9,202 | 3 MB |
| Rocky Linux | 299,298 | 6,734 | 1 MB |
| Alpine | 121,338 | 10,262 | 1 MB |

A load writes only records whose content hash changed, and deletes records that
the new export no longer contains. There is no history table: the row says what
the source says now, and the assessment keeps its own history.

A run builds and validates its records before it changes any row, and applies
them in one transaction. A run that is cut off changes nothing.

### D3. Matching

The matcher reads the records for the installed packages of a device chunk by
exact `(package type, namespace, release, name)`. It does not start from a CVE,
so a vulnerable package is found even when NVD has no match for it. Changed
records select the devices to check again through the existing `source_scope`
lookup key.

One table of sources says, for each feed, the package type, namespace, version
ordering and whether names are source or binary package names. A record can only
decide for a package that agrees with its feed's row.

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
- **Extended support.** Red Hat fixes the same problem at a lower version on an
  extended support release, such as `el9_4`. An installed version at or above a
  fix with the same `elX_Y` tag is fixed, even if it is below the general fix.
- **Modules.** A module has several version streams in one release, such as
  PostgreSQL 15 and 16. A fix decides only for an installed version of the same
  stream. When the stream cannot be told from the version, the finding stays a
  candidate.
- SUSE records name the source package and list its binaries. They are stored
  under the binary names.

### D6. Alpine

Names are source (origin) package names and the release is `vX.Y`.

### D7. Windows

The agent reports the Windows product, edition and full build number, for
example `10.0.20348.5870`, from the registry. Microsoft's updates name the
fixed build per product. A build below it is affected.

Updates without a fixed build, and products other than Windows itself, are not
decided here. Third-party Windows programs keep their NVD result, which is
confirmed directly because no distribution changes their version.

### D8. macOS

Apple does not backport fixes under an old version number, so a version range
in NVD decides macOS directly. NVD lists a separate range for each supported
major version, for example `26.0` up to `26.7.2`. No new feed is needed.

The agent reports three things:

- the macOS version and build, as the operating system product `apple:macos`;
- Homebrew packages with their upstream version, without the `_N` revision that
  Homebrew adds;
- applications in `/Applications` and the users' application folders, with
  bundle identifier and version.

Applications and Homebrew packages are matched only when their NVD product is
known from the scanner's own product mapping. A name alone is not enough
evidence to confirm a finding.

### D9. Linux kernel

New privilege escalation problems in the kernel appear constantly, so the
kernel gets rules of its own.

**Which data decides.** A distribution kernel is decided by the distribution's
own list, like any other package. The kernel.org ranges that OSV publishes
under `Linux / Kernel` cannot decide it: distributions backport fixes without
changing the upstream version. Compared with those ranges, a 6.8 kernel matches
about 11,000 CVEs. They are used only for a kernel that has no distribution
version, such as one built from kernel.org source.

| Kernel | Decided by |
| --- | --- |
| Ubuntu, Debian | the distribution's data for source `linux` or `linux-<variant>` |
| RHEL family, SUSE, Alpine, Azure Linux | the distribution's data for its kernel package |
| Proxmox VE | Ubuntu's data for the Ubuntu kernel it is built from |
| Built from kernel.org source | OSV `Linux / Kernel` ranges |

Proxmox publishes no security list. Its kernel is built from an Ubuntu kernel
whose version is written in the changelog that the package installs. The agent
reports that version. Without it, the finding stays a candidate.

**Which kernel counts.** The agent reports the running kernel release. A host
that installed a fixed kernel but has not restarted is still vulnerable, so
findings belong to the running kernel. Another installed image that is
vulnerable is reported as installed but not running, and does not raise the
host's risk. When the fixed kernel is already installed, the finding says that
a restart is needed.

**Packages.** Only the image package carries kernel findings. Headers, modules,
tools and `linux-libc-dev` come from the same source and would repeat each of
them. Signed images name a separate signing source, which is mapped to the
kernel source.

**Scanner.** `os/kernel/vmlinuz` is enabled to find kernels that no package
manager owns. It reports name and version only; it does not look anything up.
`os/kernel/module` is not enabled by default: a host has thousands of modules,
and kernel CVEs are published for the kernel, not per module.

### D10. Missing security data

| Situation | Text in the confirmed section |
| --- | --- |
| The feed is complete and fresh | No confirmed vulnerabilities. |
| The feed is on but not complete, or is out of date | Security data for Debian has not finished loading. |
| The feed is turned off | Security data for Debian is turned off. |
| No feed exists | ServiceRadar has no security data for Fedora. |

The text is computed from the host's packages and the feed definitions. There
is no new status field.

### D11. Overdue feeds

A feed that is on is overdue when it has not completed for three refresh
intervals, counted from when it was turned on if it has never completed. The
feeds page shows it, and the platform records one event when a feed becomes
overdue and one when it recovers.

## Alternatives

- **The existing assertion table.** It needs about 4 million rows for RHEL
  alone and keeps history per row.
- **Load only distributions found in the inventory.** With D2 the saving is
  small, and the first host of a new distribution would wait for a load.
- **Ask a public service per package.** No bulk load, but every check would
  depend on an outside service and reveal which packages a deployment runs.

## Risks

- **Format change upstream.** A run with an unknown status, a missing required
  field, or 10% fewer records than the last complete one is rejected, and the
  last complete data stays in use.
- **Containers.** An agent in a container sees the host's running kernel but the
  container's packages. The running kernel is then decided only when its image
  package is in the scan.
