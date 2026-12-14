# Design: Debian package advisories

## Context

Scans already carry what a decision needs: the Debian release (`distro=bookworm`),
the source package and its version. `PackageVersions.Debian` implements dpkg
version ordering. `advisory_package_assertions` has a scalar shape keyed by
package type, namespace, release and source package. What is missing is the data
and a matcher that accepts a second distribution.

## Decisions

### D1. The source is the Debian Security Tracker export

`https://security-tracker.debian.org/tracker/data/json` holds, per source
package and CVE, the status, fixed version and urgency for each release. On
2026-12-14 it was 99.7 MB (16.8 MB compressed): 4,291 source packages, 73,361
CVEs, 308,987 release entries.

OSV's Debian records are converted from the same export but drop entries that
say a release is not affected. A missing OSV record can mean "not affected" or
"unknown", so OSV cannot rule a candidate out. The export can.

### D2. One advisory per source package and CVE

The export is grouped by source package. The loader reads one source package
object at a time, so the file is never decoded whole in the BEAM. Each
`(source package, CVE)` pair is one advisory, with one scalar assertion per
release. `TEMP-` entries have no CVE and are skipped and counted.

Entries have no modification time, so the skip check uses the content hash. The
hash covers only what is stored. The `repositories` field, which changes with
every upload to Debian, is not stored and cannot cause rewrites. The
publication time belongs to the feed run, not to each row, for the same reason.

### D3. Mapping to dispositions

| Export entry | Assertion | Result for an installed package |
| --- | --- | --- |
| `resolved`, fixed version `0` | not affected | ruled out |
| `resolved`, fixed version V | affected before V | affected below V, fixed from V |
| `open` | affected, no fixed version | affected |
| `open`, urgency `end-of-life` | affected, no fixed version | affected; Debian no longer supports the package |
| `undetermined` | under investigation | candidate |
| no entry for the CVE | none | candidate |

Versions are compared as source versions with the dpkg algorithm. The `nodsa`
reason (`postponed` or `ignored`) is kept as status text, so the page can say
that Debian does not plan a separate update.

A missing entry stays unknown, as the existing freshness requirement demands.

### D4. Debian's "unimportant" rating

Debian uses `unimportant` for problems that do not affect the binary packages
or are not security issues in practice. The finding stays confirmed affected,
because that is what Debian says, and carries the vendor rating. It is left out
of the confirmed headline count, the risk score and alerts, and appears in its
own section. Ruling it out would misstate the source; counting it would bring
the noise back.

### D5. Kernel packages

The tracker lists kernel CVEs under source `linux`.

- `linux-libc-dev` and the `linux-headers-*` packages come from that source but
  contain no kernel code. Matching them would add thousands of findings to
  every host with a compiler. Only `linux-image-*` binaries match source
  `linux`.
- Signed kernel images come from source `linux-signed-<arch>`, whose version is
  written differently. They are matched as source `linux` with the version of
  the installed image.
- Proxmox kernels have their own source packages. Debian does not track them,
  so they stay unknown.

### D6. Authorities are data, not conditions in the code

The adjudicator's Ubuntu checks move into one table of trusted authorities:
source kind, provider, feed, authority name, package type, namespace, version
scheme and projection version. An assertion counts only when it and the package
agree with the same row. The Ubuntu row keeps its present behaviour, and a
Debian assertion can never decide for an Ubuntu package or the reverse.

### D7. Coverage

For each distribution and release found on a host, the coverage state is one
of:

| State | Meaning |
| --- | --- |
| checked | The feed completed within its freshness limit |
| out of date | The last complete run is older than the limit |
| not loaded yet | The feed is on and has never completed |
| turned off | An operator turned the feed off |
| no source | No feed exists for this distribution |

Coverage is computed from the host's packages and the feed definitions, so it
cannot drift from them. "No confirmed vulnerabilities." appears only when every
distribution on the host is checked. Otherwise the page states the gap, and the
risk level reads "Not assessed".

### D8. Overdue feeds

A feed that is on is overdue when it has not completed for three refresh
intervals, counted from when it was turned on if it has never completed. The
feeds page shows it, and the platform records one event when a feed becomes
overdue and one when it recovers.

## Alternatives

- **OSV for all distributions.** One format, but it cannot say "not affected"
  for Debian (D1). It remains an option for the Red Hat family and Alpine.
- **Ask the tracker per CVE.** No bulk load, but every check would depend on an
  outside service and would reveal which packages a deployment runs.

## Risks

- **Format change upstream.** The export has no published schema. A run with an
  unknown status, a missing required field, or a count 10% below the last
  complete one is rejected, and the last complete data stays in use.
- **Write volume.** The first load writes about 309,000 assertions in batches
  with the existing pause between batches. A second run over unchanged data
  must write none. This is an acceptance test.
- **Several installed kernels.** An old kernel image that is installed but not
  running is reported. The finding names the image, and removing it clears the
  finding.

## Open question

D4 is a product choice. The recommendation is a separate section that does not
count. The alternative is to count these findings as low severity.
