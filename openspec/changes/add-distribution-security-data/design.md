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

The export keeps withdrawn advisories with their old ranges and aliases. Every
OSV feed leaves out an advisory with a `withdrawn` time before it does anything
else with it.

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
| deb, Windows, macOS | one fixed version |
| rpm | a list of ranges `{introduced, fixed or last_affected or neither, minors}` |
| apk | a list of ranges without `minors` |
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
safe. An export without any package is not a missing release: it fails the run,
also for a source that has no releases.

There is no history table: the row says what the source says now, and the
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

NVD never confirms a finding for a package that a source in this table decides
for, also when the feed is turned off, out of date, or does not list the CVE.
The finding then stays a candidate. Today only distribution packages have this
protection; it now also covers Windows, macOS, kernels without a package and
application libraries.

**Windows and macOS are packages.** The scanner reports the operating system as
one package in the normal package list:

| | Windows | macOS |
| --- | --- | --- |
| Package type and manager | `windows` | `macos` |
| Namespace | `microsoft` | `apple` |
| Release | none (stored as `all`) | major version |
| Name | the product, such as `windows-server-2022` | `macos` |
| Version | full build | macOS version |
| Example | `pkg:windows/microsoft/windows-server-2022@10.0.20348.5870` | `pkg:macos/apple/macos@26.4` |

Such a host always has at least one package, and inventory updates, matching,
lookup keys, findings and the messages of design D10 work as for any other
package. A new build is seen at the next full scan.

**The running Linux kernel is not a package.** It can change without a change in
any package. The agent therefore sends its release with every scan report, also
when the packages are unchanged and the scan was skipped. Core keeps it on the
current scan and checks the host again when it changes. Today a report without
package changes carries no system data, and core then overwrites what it had.

### D4. Debian

| Export entry | Result for an installed package |
| --- | --- |
| `resolved`, fixed version `0` | not affected |
| `resolved`, fixed version V | affected below V, fixed from V |
| `open` | affected, no fix yet |
| `open`, urgency `end-of-life` | affected; Debian no longer supports the package |
| `undetermined` | candidate |
| no entry | candidate |

Versions are source versions.

An entry with urgency `unimportant` is `not affected`, whatever its status.
Debian gives that rating to reports that are no security problem in its
packages: the affected part is not built, the report is disputed, or it
describes intended behavior. Listing them as vulnerabilities made up more than a
third of the confirmed findings of an up-to-date host and hid the real ones.

Kernel packages follow design D9.

### D5. RPM distributions

- A missing epoch is epoch 0. Versions are compared with rpm's algorithm.
- The release is the major version for RHEL, AlmaLinux and Rocky Linux, and the
  full version for SUSE. RHEL repositories of one major version are merged.
- CentOS Linux 6 to 8 uses Red Hat's data. CentOS Stream 9 and later has none.
- **Module or not.** A package from a module, which has `.module` in its release,
  is compared only with module fixes, and any other package only with other
  fixes. This comes before every other step.
- **Ranges without a fix.** A range with `last_affected` affects versions up to
  and including that version. A range with neither bound affects every version
  from its start. One such range that covers the installed version is enough to
  confirm it, without a fixed version.
- **Choosing a fix.** A CVE can have several fixes. They are narrowed in this
  order:
  1. for a module package, the fixes of its stream;
  2. the fixes whose range has the highest start that is not above the installed
     version;
  3. the fixes of the same minor release, such as `el9_4`, if there are any.

  The installed version must have the newest of the fixes that are left. When
  none is left, the source makes no statement.
- **Module streams.** No source and no scanner result names the stream, so the
  version is the only evidence. The stream is the group of fixes whose version
  agrees most with the installed one in its first two parts, and at least in the
  first. For 15.4, the fix 15.6 agrees in one part and 13.9 in none, so 15.6 is
  its stream. For PHP 8.0, a fix for 8.0 is chosen over one for 8.1. If only the
  fix for 8.1 is listed, it decides.
- Azure Linux uses the major version as release and source package names. Its
  fixed versions are listed without the distribution tag (such as `.azl3`), so
  the tag is left out of the comparison.
- SUSE records name the source package and list its binaries. They are stored
  under the binary names.

### D6. Alpine

Names are source (origin) package names and the release is `vX.Y`. The scanner
already reports the origin in the package URL. All packages built from one origin
have its version. A package without an origin, as an old agent reports it, is not
decided.

- Versions are compared with the ordering of apk-tools.
- **Start of a problem.** One entry in six names the version that brought the
  problem in. An older version is not affected.
- **Several fixes.** When Alpine names more than one fix for the same problem, the
  first one was not complete, so the installed version must have the newest.
- **Fixed in version 0** means that the package never had the problem: not
  affected.
- **Typing errors.** A few fixed versions are not versions (`0.8.21.r2`). Such an
  entry is not decided, and the finding stays a candidate.
- The development branch (edge) has no data. Its os-release names the release it
  will become, with `_alpha` in the version, and is not compared with the data of
  that release.
- The kernel source `linux-lts` builds two images, `linux-lts` and `linux-virt`.
  Each installed image carries its findings. apk keeps one version of a package,
  so there is no older kernel to leave out.

### D7. Windows

The agent reads the Windows product and full build number from the registry and
reports them as a package (design D3). The registry calls Windows 11 "Windows 10",
and annual server releases have the name of the last long-term one, so the
product is derived from the build.

Microsoft publishes an index of documents, one per month, and each names the
fixed builds per product and CVE. Windows updates contain all earlier ones, so a
host that is behind can need any of them. Each run, once a day, reads every
document in the index, except the release notes of Azure Linux, which has its own
source. Documents are downloaded and reduced two at a time, so neither the disk
nor the memory holds all of them. A document on another host than the index, an
index with further pages, or a document that cannot be read fails the run.

Architectures and Server Core have the same builds and are one product. The
records have no release; they are stored under the release `all`, because the
lookup key needs a value.

A build below the fixed one is affected. Builds are compared only when they
belong to the same Windows release, that is when all but the last number agree.
One CVE can have several fixed builds for a product:

- the servicing stack update and the monthly update are both needed, so the
  highest build counts;
- a hotpatch has the same fixes as the monthly update and a lower build, and a
  host on hotpatches never reaches the monthly build, so the hotpatch build
  counts. A host between the two builds is then seen as fixed. When a later
  hotpatch fixes the CVE again, the highest hotpatch build counts.

Updates without a fixed build, and products other than Windows itself, are not
decided here; each run logs how many there were. Third-party Windows programs are
decided by NVD, which is confirmed directly because no distribution changes their
version. That feed needs a credential, so they are checked only when the operator
has configured it. The agent does not report them yet.

### D8. macOS

macOS itself is decided by the SOFA feed
(`https://sofafeed.macadmins.io/v2/macos_data_feed.json`). It lists for every
macOS version the CVEs that this version fixed, from Apple's security notes. It
needs no credential.

Records have the same identity as the macOS package (design D3). A host below the
version that fixed a CVE in its major version is affected. When several versions
of a major version list the CVE, the last one counts. A major version that
no longer gets updates is compared with its own last releases.

The agent reports three things:

- the macOS version, as a package;
- Homebrew packages with their upstream version, without the `_N` revision that
  Homebrew adds;
- applications in `/Applications` and the users' application folders, with
  bundle identifier and version. The folder is reported only when
  `collect_paths` is on.

Homebrew packages and applications are decided by NVD, and only when the
scanner's own product mapping knows their NVD product. A name alone is not
enough evidence to confirm a finding. Core guesses an NVD product from a few
package names, such as `curl` and `openssl`; such a guess gives a candidate at
most. The agent has no product mapping yet, so today every such finding is a
candidate. The NVD feed needs a credential, so they
are checked only when the operator has configured it.

**The agent is the scanner on macOS and Windows.** The scanner add-on is a
systemd service and runs on Linux only. The agent already has an inventory runner
with a cadence and a cache, used for a scan on request. On macOS and Windows it
now also runs on its own, once its configuration enables the inventory, which is
the default. The result takes the same way as an add-on's: spool, signed edge
record, core. The platform decides the sources, because the server's
configuration lists Linux package databases for every agent.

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
installs. The agent reports that version.

The kernel is decided with Ubuntu's source package `linux` of the Ubuntu release
that first shipped the kernel series: 5.15 is `jammy`, 6.8 is `noble`, 6.14 is
`plucky`, and so on. This is one small table in the code. The lookup key is built
from the same release and source package. Without the version, or when the series
is not in the table or the release not in the data, the finding stays a
candidate.

**Which kernel counts.** The agent reports the running kernel release with every
scan report (design D3), so a restart is noticed without a package change. A host
that installed a fixed kernel but has not restarted is still vulnerable, so
kernel findings are reported for the running kernel only. Other installed
kernels are not reported. When the running kernel is not known, the newest
installed one counts. When a fixed kernel is installed but not running, the
finding says that a restart is needed: core decides the CVE for the newest
installed kernel with the same data, and adds the note when that one has the fix.

In a container the agent reports an empty release, because the kernel belongs to
the host. Core then decides no kernel for it.

The agent marks every package that contains a kernel image with the release of
that kernel. It reads the release from the package's file list
(`/boot/vmlinuz-<release>` or `/lib/modules/<release>/vmlinuz`), because package
names do not follow one pattern and distributions also give empty packages an
image name. Core compares that mark with the running release. For an agent that
does not mark packages, core goes by the package names.

**Packages.** Only the image package carries kernel findings. Headers, modules,
tools and `linux-libc-dev` come from the same source and would repeat each of
them. Signed images name a separate signing source, which is mapped to the
kernel source.

**Scanner.** The agent lists the `/boot/vmlinuz-<release>` files and compares
them with the file lists of the installed packages. A file that no package owns
is reported as the package `pkg:linux/Kernel@<release>`, which is the name OSV
uses. Files of packages are not reported a second time. When a file list cannot
be read, no kernel is reported as unowned, and the scan says why.

The scanner's `os/kernel/vmlinuz` reader is not used. It reads the release from
the image, which the file name already has, and cannot tell whether a package
owns the file.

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
for each, and "No confirmed vulnerabilities." is not shown. The sentences are
above the list, whichever list is open, because a host with only unverified
findings opens with those.

A feed can have a distribution and not the release of the host. Then the last
sentence names the release too: "ServiceRadar has no security data for Debian
12."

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
RubyGems, Packagist, NuGet, Hex, Hackage, CRAN, Julia and VSCode.
They use the same record table. The namespace is the ecosystem and there is no
release. Each ecosystem has its own version ordering and name normalization.

**Advisories without a CVE.** Many of these have none. They are kept under their
own id (GHSA, PYSEC, GO, RUSTSEC, MAL), which takes the place of the CVE in the
entry and in the finding. A MAL advisory names a malicious package: an installed
one is confirmed with severity critical. Distribution advisories without a CVE
are still skipped, because they are bug fix updates.

**Several advisories for one problem.** Advisories for the same package that are
linked by an id or alias form one group. Withdrawn advisories are already left
out (design D1). It is enough that one of them names the other, or that both name
the same alias, and links are followed from one advisory to the next. The group
is stored once for each CVE that any of them names. When none names a CVE, it is
stored once, under the first GHSA id in alphabetical order, or else the first id.
The ranges and version lists of the group are kept side by side, and a version is
affected when one of them says so. The entry has the highest severity in the
group, so a MAL advisory always makes it critical.

**Libraries from the distribution.** A library that the distribution installed,
such as `python3-requests` on Debian, is decided only by the distribution, which
backports fixes without changing the library's version. The scanner's
`os-duplicate` annotators mark these files, and the agent leaves marked
libraries out.

**Several copies.** One host can have the same library several times in
different versions. There is one finding per library and advisory, and it names
the vulnerable versions and their paths. A fixed copy elsewhere does not hide a
vulnerable one.

Three parts of the present pipeline assume one version per package and change:

- The key that aligns packages in an inventory delta, in the agent and in core,
  includes the version. Today the last version wins and the others are lost.
- The agent joins the paths per package and version. Core stores them on the
  device's inventory row, not on the shared package. The package set hash covers
  them, so a copy that only moved is sent again.
- Several installed versions are no conflict for rpm kernels and application
  libraries. Today they turn every finding into a candidate. For a kernel, the
  version of design D9 is checked; for a library, each version is.

**Paths.** Paths of application libraries are always reported, because without
them nobody can find the vulnerable copy. The user's folder name in
`/home/<name>`, `/Users/<name>` and `C:\Users\<name>` is replaced by `*` in the
agent unless `collect_paths` is on. The scan's redaction property says which of
the two was done. Nothing else changes for `collect_paths`.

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
  stored, and a run whose export has no package at all. A source without releases
  counts as one release that is always listed. An operator who has checked the
  export can accept it with the existing override for a contracted snapshot.
- **Containers.** An agent in a container sees the host's running kernel but the
  container's packages. It reports that it has no kernel of its own, so a kernel
  package in a container image is never decided.
- **Proxmox VE kernels of old Ubuntu releases.** Canonical stops updating its data
  for a release when support ends. Problems found later are not reported for a
  kernel built from it.
- **Scan cost.** The application readers look at many more files. An incomplete
  scan does not refresh the operating system packages either, so the cost is
  measured before the readers are turned on by default.
