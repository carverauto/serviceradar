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

Kernel CVEs are listed under source `linux`. They match only `linux-image-*`
packages: `linux-libc-dev` and `linux-headers-*` come from the same source but
contain no kernel code. Signed images come from `linux-signed-<arch>` and are
matched as `linux`. Proxmox kernels have their own source, which Debian does
not track, so they stay candidates.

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

### D9. Missing security data

| Situation | Text in the confirmed section |
| --- | --- |
| The feed is complete and fresh | No confirmed vulnerabilities. |
| The feed is on but not complete, or is out of date | Security data for Debian has not finished loading. |
| The feed is turned off | Security data for Debian is turned off. |
| No feed exists | ServiceRadar has no security data for Fedora. |

The text is computed from the host's packages and the feed definitions. There
is no new status field.

### D10. Overdue feeds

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
- **Several installed kernels.** An old kernel that is installed but not
  running is reported. The finding names the package, and removing it clears
  the finding.
