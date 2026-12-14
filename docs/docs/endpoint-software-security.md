---
id: endpoint-software-security
title: Endpoint Software Security
sidebar_label: Endpoint Software Security
---

# Endpoint Software Security

ServiceRadar separates endpoint software collection from vulnerability matching.
Agents and add-ons collect package and SBOM evidence. Vulnerability intelligence
add-ons or Wasm plugins own feed downloads, provider-specific validation, and
advisory normalization. The control plane owns the generic advisory contract,
source/snapshot metadata, matching, risk scoring, and finding display.

The runtime boundary is intentionally neutral. Native add-ons are not required
just because a producer needs durable artifacts, credentials, or large feed
snapshots. Wasm plugins and native add-ons both use logical ServiceRadar APIs
brokered by agent-gateway. Neither runtime receives direct NATS JetStream Object
Store credentials.

## Data Path

Endpoint software inventory follows this path:

1. The endpoint inventory scanner add-on runs on an eligible Linux agent. On
   macOS and Windows the agent itself reads the software (see
   [macOS and Windows](#macos-and-windows)).
2. The agent submits a bounded inventory payload through agent-gateway. Agents do
   not talk to web-ng or NATS JetStream directly.
3. `ServiceRadar.Inventory.EndpointInventoryIngestor` validates the payload,
   normalizes packages, preserves scanner diagnostics, and records an OCSF Scan
   Activity event.
4. If the payload includes a CycloneDX SBOM, `EndpointInventoryArtifactStore`
   uploads the raw SBOM through datasvc object storage.
5. `EndpointInventoryArtifactPersistence` stores artifact metadata in
   `platform.endpoint_inventory_artifacts` and de-duplicates raw content in
   `platform.endpoint_inventory_artifact_contents`.
6. Current package rows are stored in `platform.endpoint_inventory_packages`,
   normalized package catalog entries (with stable ordinals and descriptive
   metadata) are stored in `platform.endpoint_packages`, and each scan's shared
   package list is stored in `platform.endpoint_package_sets` and referenced
   from `platform.endpoint_inventory_scans`.
7. The central matcher retains coordinate-level evidence in
   `platform.endpoint_vulnerability_matches` and writes one stable applicability
   decision per device/package/CVE to
   `platform.endpoint_vulnerability_assessments`.

The raw SBOM object key is a content-addressed path:

```text
endpoint-inventory/by-hash/<sha256>.cdx.json
```

The object store is durable evidence storage. The CNPG rows are the query and UI
surface.

## Scanner Contracts

Scanner add-ons should emit generic ServiceRadar contracts:

- scan activity metadata
- package rows and SBOM artifacts
- scanner plugin/source diagnostics
- OCSF-derived findings
- display contracts for event and security views

The shared agent, gateway, ingest, database, and UI paths should not special-case
scanner implementations. Scanner-specific details such as OSV ScaLibr plugin
names, output translation, native config, and version metadata belong inside the
scanner add-on package and the contracts it submits.

The existing package-manager collectors are compatibility fallback code during
the migration to scanner add-ons. New extraction work should target scanner
add-ons rather than adding more bespoke parser code to the agent. macOS and
Windows are the exception, because add-ons do not run there.

## macOS and Windows

The agent on a Mac or a Windows host reports its software without an add-on or a
profile. This is on by default and starts a few minutes after the agent receives
its first configuration. A full scan runs every 12 hours. It only reads files and
the registry, and installs and changes nothing.

What is collected:

| System | Item | Read from | Reported |
| --- | --- | --- | --- |
| Windows | Windows itself | registry key `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion` | product, such as `windows-11-24h2` or `windows-server-2022`, and the full build, such as `10.0.26100.1234` |
| macOS | macOS itself | the system's version file | version, such as `26.4` |
| macOS | Homebrew formulas | folder names in `/opt/homebrew/Cellar` and `/usr/local/Cellar` | name and version, without the `_1` that Homebrew adds when it builds a version again |
| macOS | Applications | the `Info.plist` file of each application in `/Applications` and in each user's `Applications` folder | bundle identifier, such as `com.example.app`, and version |

Windows programs other than Windows itself, the applications that are part of
macOS, Homebrew in another folder, and software outside the folders above are not
reported. Homebrew casks appear as applications.

The scan does not report where an application was found, so the names of the
users' folders never leave the host. When the agent's inventory configuration
turns `collect_paths` on, the paths are reported, and they contain these names.
The scan states which was done.

An application or folder that the agent cannot read is left out. The scan's
source diagnostics say how many there were.

## Endpoint Inventory Profiles

Use **Settings > System > Platform > Endpoint Inventory** to control where endpoint
software inventory runs. Profiles target agents with SRQL, so the normal path is
to define the desired device cohort once and let reconciliation create the
add-on assignments.

Recommended workflow:

1. Create or edit an endpoint inventory profile.
2. Set the target SRQL query, for example `in:devices` for every eligible agent
   or a narrower query such as `in:devices hostname:%pve%`.
3. Enable the profile.
4. Reconcile the profile. Reconciliation evaluates the SRQL query, filters for
   eligible connected agents, and creates or updates the endpoint inventory
   add-on assignments.
5. Open a device and use the **Software** tab to confirm the latest scan,
   package rows, source diagnostics, SBOM artifact hashes, and vulnerability
   matches.

Operators should not have to manually assign the endpoint inventory add-on to
each agent after defining a profile. Manual assignment is useful for break-glass
or one-off testing, but SRQL-backed profiles are the fleet workflow.

If the Software tab says a scan reported many packages but only a few current
rows loaded, treat that as an ingest or retention problem. The scan summary,
source diagnostics, package-set hash, artifact hash, and upload reason are shown
so the operator can distinguish "scanner found nothing" from "scanner found
packages but persistence did not keep them."

## Fleet queries (SRQL)

The Software tab is per-device. For fleet questions use SRQL. Walkthrough:
[Threat Investigation](./threat-investigation.md).

```srql
in:devices kev:true
in:devices cve:CVE-2024-1234
in:endpoint_packages cve:CVE-2024-1234 current:true
in:endpoint_packages cpe:cpe:2.3:a:nginx:nginx:% current:true
in:cve_matches status:active assessment:confirmed disposition:affected kev:true sort:cvss_score:desc
in:cve_matches stats:count() as audit_rows
in:cve_matches status:active assessment:confirmed disposition:affected stats:count() as exposed
in:cves cve:CVE-2024-1234
in:advisory_cpes cve:CVE-2024-1234 coordinate_type:cpe
```

`in:cves` is the global catalog. `in:cve_matches` is a compatibility alias for
the assessment-grain deployment view, including candidates and resolved
history. Its unqualified `stats:count()` counts persisted audit/state rows, not
exposure; exposure counts require the exact active + confirmed + affected
filters shown above. `in:endpoint_packages cpe:` is installed CPE overlap, not
NVD version matching. There is no `in:devices cpe:` and no `in:cpes` entity.

## Vulnerability Intelligence Sources

Vulnerability feeds are normally source-owned. A native add-on or Wasm plugin
fetches, validates, and normalizes provider data, then submits a
`serviceradar.advisory_feed.contract.v1` batch. The data a distribution
publishes about its own packages is the deliberate built-in exception, because
only the distribution knows which of its versions contain a fix:

- Ubuntu: core acquires Canonical's paired OSV/OpenVEX archives atomically and
  consumes a bounded normalized projection so distro version and not-affected
  evidence retain their authority.
- Debian: core downloads the Debian Security Tracker export every six hours. It
  states for every release whether a source package is affected, fixed and in
  which version, or was never affected.
- Red Hat Enterprise Linux, AlmaLinux, Rocky Linux, SUSE Linux Enterprise,
  openSUSE and Azure Linux: core downloads the distribution's archive from
  osv.dev every six hours. It lists the first fixed version of every updated
  package. CentOS Linux 6 to 8 hosts use Red Hat's data. CentOS Stream has its
  own builds and no published security data.
- Alpine Linux: core downloads Alpine's archive from osv.dev every six hours. It
  lists the first fixed version of every source package per release, such as
  `v3.20`.
- Windows: core downloads the Microsoft Security Update Guide once a day. It
  names the build that fixes a problem, for each Windows product. The guide is
  one document per month, about two hundred in all, and every run reads them all.
- macOS: core downloads the SOFA feed of the Mac Admins community
  (<https://sofa.macadmins.io>) every six hours. It lists the problems that each
  macOS release fixed, from Apple's security notes.
- Linux kernels that no distribution built: core downloads the archive of
  kernel.org's CVE data from osv.dev every six hours.

### Built-in feed enablement

At boot, core seeds the distribution feeds listed above enabled by default.
CISA KEV, VulnCheck KEV, and NVD start disabled until an operator enables them.
On upgrade, core also enables an existing disabled distribution row only if it
has no attempt, success, or failure timestamps and its creation and update
timestamps are equal. Previously edited or attempted rows retain their settings,
including an operator's disablement.

If one of them was previously edited or attempted while disabled, enable it in
**Settings -> Security -> Vulnerability Feeds** when its matching is wanted.
Enablement alone does not confirm vulnerable packages: the feed must complete
a run and the matcher must run against that evidence.

A feed that is turned on is **overdue** when it has not completed a run for three
refresh intervals, counted from when it was turned on if it has not completed
since. The feeds page marks it, and core's health check for the feed
(`advisory_feed:<feed key>`) raises an alert that clears when a run completes or
the feed is turned off.

Where outbound traffic is restricted, allow `security-metadata.canonical.com`
(Ubuntu), `security-tracker.debian.org` (Debian), `api.msrc.microsoft.com`
(Windows), `sofafeed.macadmins.io` (macOS) and `storage.googleapis.com` (the
other distributions and the Linux kernel).

### Sources and licenses

ServiceRadar downloads this data from its publishers and does not ship a copy of
it. The licenses are those the publisher or osv.dev
(<https://google.github.io/osv.dev/data/>) names.

| Data | Publisher | License |
| --- | --- | --- |
| Ubuntu OSV and OpenVEX | Canonical | CC BY-SA 4.0 |
| Debian Security Tracker | Debian | none stated |
| Red Hat Enterprise Linux | Red Hat, through osv.dev | CC BY 4.0 |
| AlmaLinux | AlmaLinux OS Foundation, through osv.dev | MIT |
| Rocky Linux | Rocky Enterprise Software Foundation, through osv.dev | BSD |
| SUSE Linux Enterprise and openSUSE | SUSE, through osv.dev | CC BY 4.0 |
| Alpine Linux | Alpine Linux, converted by osv.dev | CC BY-SA 4.0 |
| Azure Linux | Microsoft, through osv.dev | MIT |
| Linux kernel | kernel.org, through osv.dev | none stated |
| Windows | Microsoft Security Update Guide | none stated |
| macOS | SOFA, Mac Admins Open Source | Apache 2.0 for the project, none stated for the feed |

### Distribution security data

A vulnerable distribution package is listed as confirmed even when no other feed
connects the CVE to it. Severity, CVSS score and the KEV mark then come from the
enabled feeds that describe the CVE.

A problem Debian rates `unimportant` is not listed. Debian uses that rating for
entries that are not a security problem in its packages, for example because the
affected part is not built or the report is disputed.

The Software tab lists each CVE once, with the packages it affects, in four
lists. Each shows how many CVEs it has, and how many of them are known to be
exploited:

- **Fix available**: confirmed, and an update fixes it for at least one package.
- **No fix yet**: confirmed, but the distribution has not published a fixed
  version, so the newest packages are still affected.
- **Unverified**: possible, with what is missing to confirm it.
- **History**: resolved.

The tab opens on the first list that has entries. The most urgent CVEs come
first, 20 on a page, and the search box finds a CVE or a package in the list that
is shown.

A device without confirmed vulnerabilities is called clean only when there is
complete and recent security data for what is installed on it. Otherwise the tab
says what is missing, for example that the security data for Debian is turned off
or has not finished loading, or that ServiceRadar has none for the distribution.
Everyone who can see the device's software sees this; the feed's settings stay
with the operators.

The built-in alert rule for endpoint vulnerabilities covers confirmed findings
that need action now: those known to be exploited (listed by CISA KEV or VulnCheck
KEV), and critical ones that have a fix. When a finding starts or stops meeting
this, for example because it was added to a KEV list, its alert opens or clears.
Other confirmed vulnerabilities are listed without an alert.

When a distribution's security data decides a finding, only that distribution
names the fixed version; if it has no fix yet, no fixed version is shown even
when NVD names an upstream release (the matched NVD range stays in the raw match
evidence).

Problems that the installed version already fixes are not listed. They resolve a
finding that exists.

rpm distributions publish more than one fix for the same problem, for example one
per minor release (`el9_4`, `el9_6`) or per module stream (nodejs 18 and 20). The
installed version is compared with the fix for its own minor release and stream.
The stream is read from the version number, because neither the host's package
list nor the security data names it.

The Red Hat archive lists problems that have a fix. A problem that Red Hat has
not fixed yet stays an unverified candidate.

### Linux kernel

Hosts keep earlier kernels installed, and an update of the kernel takes effect
when the host is restarted. Kernel problems are therefore decided for the kernel
that is running, and listed once, on the package with its image. A finding whose
fix is installed but not running says that a restart is needed. The agent reports
the running kernel with every scan report, so the finding is cleared after the
restart without a full scan. A container reports no kernel of its own: its
kernel problems belong to the host.

When an older agent does not report the running kernel, or its package was
removed, the newest installed kernel is decided instead.

| Kernel | Security data |
| --- | --- |
| Built by the host's distribution | That distribution's data |
| Proxmox VE | Canonical's data for the Ubuntu kernel it is built from. The agent reads that version from the changelog in the package |
| Not installed by a package | kernel.org's data, by release number |

Canonical stops updating its data for an Ubuntu release when support ends. A
Proxmox VE kernel built from such a release shows the problems known until then.

Alpine packages are decided by the source package they were built from (the
origin), which the scan reports for every package. A package that an old agent
reported without its origin stays an unverified candidate until the agent is
updated and scans again. Alpine edge has no data, and Alpine does not list
problems without a fix.

When a distribution stops listing a release, usually because support ended, the
last data for it stays in use, so hosts that still run the release keep their
findings.

### Windows and macOS security data

Windows and macOS are packages of the host, so their problems are listed and
resolved like those of any other package. NVD alone never confirms one.

A Windows host is affected when its build is below the build that Microsoft names
for its product. Builds are compared only within one Windows release. Some
problems have two fixed builds, one for the monthly update and a lower one for
hosts on hotpatches. The lower one counts, because hosts on hotpatches never
reach the other. Problems for which Microsoft names no fixed build, and products
other than Windows itself, are not decided. When Microsoft ends support for a
Windows release, it names no more fixes for it, so newer problems of that release
are not found.

A Mac is affected when its version is below the macOS release that fixed the
problem in the same major version. If several releases of a major version name the
problem, the last one counts. An older major version is compared with its own last
releases; problems that Apple fixed only in newer major versions are not found.
A background security update, which adds a letter to the version, cannot be told
apart from the release it belongs to.

Homebrew formulas and applications have no security data of their own. NVD can
name one, but only by guessing the product from the name, so such a finding stays
an unverified candidate.

Each source definition tracks:

- provider and feed key
- enablement
- contract type
- retention period
- last submit status and error
- add-on/plugin provenance in metadata

Operators can disable matching for a registered source from the control plane.
Changing provider URLs, credentials, schema rules, and download cadence is owned
by the producer package rather than core.

Common first-party sources include CISA KEV, NVD/NIST feeds, VulnCheck KEV, and
VulnCheck NVD mirrors. Third-party producers can add more sources without core
code changes when they emit the same advisory batch contract.

Credential and artifact handling is always gateway-mediated:

- Producers ask the host SDK for named credentials instead of reading platform
  secrets directly.
- Producers stage raw or normalized snapshots through artifact APIs such as
  open, write, commit, abort, metadata, and digest validation.
- The agent forwards those calls to agent-gateway, and agent-gateway writes to
  the internal object path.
- Producers submit advisory batches with the committed object identity and
  validation metadata.

Do not build a producer that writes directly to NATS JetStream Object Store or
calls web-ng from an agent. That bypasses ServiceRadar's edge trust boundary.

## Scheduled Feed Producers

Feed producers that need recurring downloads declare `producer_schedules` in
their package manifest. The schedule contract is owned by the plugin or add-on
package and includes the action id, cadence bounds, optional cron support,
jitter, required settings, credential requirements, payload template, and target
scope. Core persists that contract when the package is imported or approved.

Operators configure cadence, enablement, credentials, and target scope from
**Settings -> Security -> Vulnerability Feeds**. The UI is generated from the
package contract and stores operator choices separately from the package
manifest, so upgrading a producer does not silently overwrite local schedule
state.

Due runs are dispatched by the core AshOban scheduler through the existing agent
commandbus. Wasm producers use `plugin.run_action`; native add-on producers use
`addon.run_command`. Both receive a `serviceradar.producer_schedule_run.v1`
payload through agent-gateway and the selected agent. Credential selections are
converted into scoped broker grants before the command reaches the agent; raw
credential refs remain platform state. Producers never receive direct access to
web-ng, core-elx, or NATS JetStream object storage.

## Snapshot Validation

Accepted raw or normalized feed snapshots are stored by the producer through
gateway-mediated artifact storage under a producer-owned object key such as:

```text
vulnerability-feeds/<provider>/<feed-key>/<sha256>.<format>
```

The control plane records producer-supplied snapshot metadata in
`platform.vulnerability_feed_snapshots`, including source URL when provided,
object key, content hash, validation result, size, and accepted timestamp.

Provider-specific validation happens in the producer. For example, a CISA KEV
producer should validate the published JSON Schema, and a VulnCheck producer
should verify backup pointer SHA-256 values before submitting a batch. Core
records that validation result but does not implement those provider parsers.

Large pointer JSON feeds and zip archives can be processed by a Wasm plugin when
the Wasm host exposes the needed gateway-backed APIs for credentials, bounded
download, chunked artifact writes, digest validation, and scheduling. Use a
native add-on only when the producer needs runtime capabilities outside the Wasm
sandbox, not because it needs the object store.

## Advisory Normalization

Accepted producer records are stored in `platform.vulnerability_advisories`.
An advisory preserves:

- provider and feed key
- source object identity
- CVE or advisory id
- severity and CVSS fields when available
- publication and modified timestamps
- KEV or exploit metadata
- references
- affected coordinates and match semantics

Affected coordinates keep their type. CPE, PURL, package, ecosystem, vendor, and
version range data should not be collapsed into an opaque string because the
matcher must be able to explain why a package matched.

## Matching

Matching runs in the control plane. Agents do not download vulnerability feeds and
do not run feed matching jobs.

The matcher reads current endpoint package rows, advisory coordinates, and
distro assertions. It retains raw coordinate matches as supporting evidence and
writes one stable device/package/CVE assessment with:

- device UID and agent id
- endpoint package and scan references
- CVE/advisory identity and authoritative provider
- installed, introduced, and fixed-version evidence
- confirmed or candidate assessment and affected/fixed/not-affected disposition
- authority, applicability reason, and freshness
- supporting raw-match and normalized-assertion IDs
- KEV and exploit flags
- first seen, last changed, and resolved timestamps (SRQL and the Software tab
  report an active assessment as last seen at the device's latest matcher
  evaluation; see the SRQL `last_seen_at` field for the full rule)

Matching is incremental. A run every five minutes evaluates only the devices
whose current packages changed and the devices that changed advisories can
reach (by package URL, name, CPE vendor and product, or distro package,
or because the device already has a finding for the CVE). A full pass over
every device runs daily and whenever the feed configuration or a feed's
freshness changes. A device's latest matcher evaluation, and so the `last_seen_at`
of its active assessments, therefore advances when its inputs change and at
least once a day.

Each assessment that becomes actionable, stops being actionable, or changes an
actionable attribute (installed version, severity, CVSS, KEV, exploit or fixed
version) is published as an exposure transition on the JetStream subject
`vulnerability.assessment.transitions.<bucket>` (stream `EXPOSURE_TRANSITIONS`),
from an outbox written in the same database transaction.

Only an active, confirmed, affected assessment is actionable. The Software tab
shows those decisions beside the inventory that produced them while retaining
candidates and resolved history for investigation. Raw match and event rows
remain evidence and audit context, not the primary remediation workflow.

Resolved assessments and their match evidence are kept for the number of days
set under **Settings -> Endpoint Inventory** (30 by default), the same time as
old scans, and are then deleted. Evidence that an active assessment still uses
is kept. When a device is deleted or merged into another one, the next full
matcher pass resolves the assessments it left behind.

## Security Views

Endpoint inventory, Trivy, Falco, Bumblebee, and PowerDNS all feed the Security
experience through OCSF-derived contracts.

- `/security` is the triage entry point. It links to the canonical security
  dashboard, common SRQL drill-downs, feed settings, and selected finding or
  detection detail panels.
- `/dashboards/security-findings` is the canonical data surface for current
  security posture. It owns source coverage, security finding severity, scan
  activity, DNS security activity, normalized vulnerability rows, and editable
  SRQL-backed widgets.
- Device **Software** tabs are the remediation view for host packages and
  endpoint vulnerability assessments.
- Raw event pages are audit and troubleshooting context. Integrations should
  ship display contracts so event details expose useful fields before the raw
  JSON.

Trivy report events are aggregate lifecycle records. The actionable rows are the
child vulnerability findings: CVE, title, severity, affected package or image,
installed version, fixed version, resource, namespace, references, and observed
time. Falco detection details should expose rule, priority, process/container,
Kubernetes node/pod, device correlation, and source evidence.

## Diagnostics

Use these checks when endpoint inventory or scanner data looks incomplete:

- Confirm the agent is connected and advertises the endpoint inventory
  capability.
- Reconcile the endpoint inventory profile and verify the add-on assignment
  state.
- Open the device **Software** tab and compare reported package count with
  loaded current rows.
- Review source diagnostics for failed package managers, truncated output, or
  disabled sources.
- Check package-set hash and artifact hash changes to verify whether a new scan
  produced new evidence.
- Check `/dashboards/security-findings` for scan activity and source coverage.
- Use `/security` when starting triage or opening a bookmarked finding or
  detection detail panel.
- Use Observability drill-downs for raw OCSF events when a display contract or
  normalized child row is missing.
- If normalized Trivy child rows are empty while aggregate Trivy events exist,
  verify the Trivy child-finding migration is applied and backfill or replay the
  report events.
