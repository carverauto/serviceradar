# Change: Confirm vulnerable Debian packages with Debian's own security data

## Why

Package vulnerability results on Debian hosts are never confirmed or ruled out.
The matcher treats a generic NVD hit on a distribution package as a candidate
until the distribution's own data decides it, and Ubuntu is the only
distribution with such data. A Debian host therefore always shows 0 confirmed
vulnerabilities and a long list of unverified candidates, all with the reason
`missing_fresh_distro_assertion`. Proxmox VE hosts are Debian hosts.

The archived change `add-distro-aware-vulnerability-matching` left Debian, Red
Hat and Alpine out of its first slice and kept the assertion schema
provider-neutral so they could follow.

The rule an operator expects is simple: a package that is installed and
vulnerable appears under confirmed vulnerabilities. NVD, VulnCheck and CISA KEV
cannot decide that for a distribution package, because they list upstream
versions and distributions add fixes without changing the upstream version.
Only the distribution's own list says which of its versions is fixed.

A feed that never finishes a run is also silent today, and the empty result
reads as good news.

On 2026-12-14 the demo deployment had 2,743 active Debian candidates on 11
hosts and 0 decisions. Comparing the same packages with that day's Debian
Security Tracker export gives:

| Result | Findings |
| --- | ---: |
| Already fixed in the installed version | 1,372 |
| Debian says the release is not affected | 139 |
| Affected, fix available | 418 |
| Affected, no fix yet | 418 |
| Affected, Debian rates it unimportant | 220 |
| Debian does not list the CVE | 176 |

94% get a definite answer, and more than half of the list is noise.

## What Changes

- Add a built-in feed, `debian-security-tracker`, that loads the public Debian
  Security Tracker export. It needs no credential and is on by default, like
  the Ubuntu feed.
- Store one scalar package assertion per source package, CVE and Debian
  release, in the existing assertion table.
- Let the matcher accept assertions from more than one distribution. Each
  source decides only for its own namespace and release.
- Match kernel CVEs only to installed kernel images, not to header packages.
- Show every vulnerable package as confirmed. Findings that Debian rates
  unimportant are confirmed with severity low.
- Say on the Software tab, in one sentence, when no usable security data exists
  for the host's distribution, instead of "No confirmed vulnerabilities."
- Report a feed that has not completed a run in time as overdue, on the feeds
  page and as an event.

Not in this change: Red Hat family and Alpine data. Both need their own version
comparison. The Software tab of such a host will say that no security data
exists for its distribution.

## Impact

- Affected specs: `advisory-feed-producers`, `endpoint-software-inventory`
- Affected code: `inventory/advisory_feeds/*`,
  `inventory/endpoint_vulnerability_adjudicator.ex`,
  `inventory/endpoint_vulnerability_matcher.ex`,
  `inventory/endpoint_package_identity.ex`, the Software tab and feeds page in
  web-ng, the chart's default egress allowlist
- Depends on: `update-advisory-feed-batched-load` (a feed load must be able to
  continue after an interrupted run) and the dpkg source identity fix, which
  treats an omitted `Source` version as the installed version
- Storage: about 88,000 advisories and 309,000 assertions, estimated at 0.8 GB
  including indexes. Later runs write only changed entries.
