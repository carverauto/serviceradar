---
id: endpoint-software-security
title: Endpoint Software Security
sidebar_label: Endpoint Software Security
---

# Endpoint Software Security

ServiceRadar separates the collection of endpoint software from the question
which of it is vulnerable. Agents and add-ons collect package and SBOM evidence.
Core downloads signed vulnerability data from the ServiceRadar vulnerability service (or
imports it as a bundle), checks the packages itself, stores the results per host,
and derives findings, device risk and alerts from them. No inventory leaves the
installation.

Without vulnerability data, installed software is still collected and shown, but
it is not checked. The pages say so.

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
7. Core checks every distinct set of packages once against the held
   vulnerability data, stores the result, and writes one stable decision per
   device, package and CVE to `platform.endpoint_vulnerability_assessments`.

After a device merge, new scans, packages, and SBOM references belong to the
surviving device even if the agent still reports the old device ID. If the
agent's current scan belongs to another device after an unmerge, an unchanged
report without packages triggers a request for a full upload.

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

## Linux packages and kernels

The scanner add-on reads the package databases of dpkg, rpm and apk. For Alpine
packages it also reports the source package they were built from.

Hosts keep earlier kernels installed. The scanner marks every package that
contains a kernel image with the release of that kernel, as `uname -r` prints it,
and reports a kernel in `/boot` that no package installed as a package named
`Kernel`. For a Proxmox VE kernel it also reports the version of the Ubuntu
kernel that the package's changelog names as its base, in the qualifier
`ubuntu_kernel` of the package URL.

Every report of a host carries the release of the kernel that is running, so a
restart is visible without a full scan. A container reports an empty release,
because it runs the kernel of its host.

When the file lists of the package databases cannot be read, the packages are
reported without this mark, and the scan metadata field `kernel_error` says why.

The scanner also collects origin evidence for dpkg, rpm and apk packages:

- dpkg: the `Maintainer` and `Origin` fields from the dpkg status files, and
  for every apt archive in `/var/lib/apt/lists` (uncompressed, `.gz`, `.lz4` or
  `.xz`) whose package list contains the installed version, the archive address
  and the `Origin` and `Label` of its `InRelease` or `Release` file.
- rpm: the `Vendor` and `Packager` header tags, the signing key long ID, and
  the full signing key fingerprint when the signature carries it.
- apk: for packages pinned with `name@tag` in `/etc/apk/world`, the last path
  segment of the repository URL(s) defined for `@tag` in `/etc/apk/repositories`
  and `/etc/apk/repositories.d/*.list`. Untagged packages and unresolved tags
  report no repository.

When a package manager's origin evidence cannot be read (including an apt
package list with an unsupported compression), its packages are reported without
origin evidence, and the scan metadata field `origin_error` says why.

## Application libraries on Linux

The scanner add-on can also find the libraries of installed applications. This is
off by default. Turn on **Application libraries** (`application_packages`) in the
configuration of the add-on.

| Language | What is read |
| --- | --- |
| Python | wheel and egg metadata |
| Node.js | `package.json` in `node_modules`, Electron archives, VS Code extensions |
| Java | archives, including nested ones |
| Go, Rust | binaries; for Rust those with embedded dependency data |
| Ruby | installed gems |
| .NET | `*.deps.json` |
| PHP, Erlang, Elixir | `composer.lock`, `rebar.lock`, `mix.lock` |
| Haskell, Julia, R | installed packages |

Every library is reported with its version and the paths where it was found. The
name of a user's folder is replaced, so `/home/user01/app` is reported as
`/home/*/app`, unless `collect_paths` is on. The scan states which was done.

Not reported are:

- libraries that a package of the distribution installed, because that package is
  reported already;
- what the lock files and manifests of source checkouts ask for. To add one, name
  its reader from the table below in `scalibr_plugins`;
- files of containers, snaps and snapshots, temporary files, and files on network
  file systems. To search a network file system, name its folder in `scan_roots`.

These readers run only when `scalibr_plugins` names them:

| Language | Readers |
| --- | --- |
| Python | `python/requirements`, `python/pipfilelock`, `python/poetrylock`, `python/pdmlock`, `python/uvlock` |
| Node.js | `javascript/packagelockjson`, `javascript/pnpmlock`, `javascript/yarnlock`, `javascript/bunlock` |
| Java | `java/pomxml`, `java/gradlelockfile` |
| Go, Rust | `go/gomod`, `rust/cargolock` |
| Ruby | `ruby/gemfilelock` |
| .NET | `dotnet/packagesconfig`, `dotnet/packageslockjson` |
| Haskell, R, Dart | `haskell/stacklock`, `r/renvlock`, `dart/pubspec` |

The search visits every other file of the host. It runs in a process of its own
with the lowest processor and disk priority, and has these limits:

| Setting | Default | Limit |
| --- | --- | --- |
| `application_scan_timeout` | `30m` | duration |
| `application_max_memory` | 512 MiB | memory |
| `max_inodes` | none | files and folders visited |
| `max_packages` | 100000 | packages and libraries together |

When the search reaches a limit or fails, the packages of the distribution are
still reported, the libraries that were already known are kept, and the source
diagnostic `application_packages` says what happened. When the known libraries no
longer fit next to the packages of the distribution, they lose their paths first
and are then left out. The diagnostics also say how many files and folders could
not be read.

A scan is sent as one record of at most 512 KiB, compressed. When the libraries do
not fit with their paths, they are reported without paths and the diagnostic says
`application_paths_omitted`.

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

An application, Homebrew formula or folder that the agent cannot read is left
out. The scan's source diagnostics say how many there were.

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
5. Open a device and use the **Software** tab to see its packages and which of
   them need an update. See [The Software tab](#the-software-tab).

Operators should not have to manually assign the endpoint inventory add-on to
each agent after defining a profile. Manual assignment is useful for break-glass
or one-off testing, but SRQL-backed profiles are the fleet workflow.

If the Software tab says that a scan found more packages than are stored, treat
that as an ingest or retention problem. **Technical details** at the end of the
tab shows what the scan read, its hashes and its stored files.

## The Software tab

The tab starts with one sentence about the host, such as "3 packages need an
update" or "Not checked: no vulnerability service is configured". Everything that
limits the answer follows as a short note. Below it:

| Section | Content |
| --- | --- |
| Packages to update | One row per package that has a fixed version, with the installed and the fixed version, the worst severity and the number of vulnerabilities the update fixes. Packages whose update fixes an actively exploited vulnerability come first. |
| Vulnerabilities | Each vulnerability of the host once, with the installed packages it affects and, for each, the fixed version or "No fix yet". Vulnerabilities with a fix come first, then actively exploited and more severe ones. "Not certain" marks a vulnerability for which the data does not say for certain that the installed version is affected. |
| Installed packages | All packages. Search by name, filter by source, or show only packages with known vulnerabilities. |
| Technical details | The last scan, where the packages come from, stored files, and questions to the agents of this and other hosts. |

Vulnerability IDs appear as plain text unless the reference is a valid URL
with a host and a lowercase prefix of `https://` or `http://`.

In the package list, "Not checked" marks a package that has not been checked yet
or could not be judged. An empty cell means that the package was checked
and nothing is known. The column and its filter are left out while there are no
results for the host.

For dpkg and rpm packages the version to update to is the highest fixed version,
compared as dpkg and rpm compare versions. For other package managers, or when
the fixed versions cannot be compared or none is higher than every other, every
fixed version is named. Open a package row to see its vulnerabilities. An
actively exploited vulnerability that no update fixes is not counted for a
package to update; a note below the first sentence counts these. Lists show 20
rows a page.

**Scan now** needs the permission `endpoint_inventory.force_fresh_scan`. Asking
agents needs `endpoint_inventory.query`.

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
```

`in:cve_matches` is a compatibility alias for
the assessment-grain deployment view, including candidates and resolved
history. Its unqualified `stats:count()` counts persisted audit/state rows, not
exposure; exposure counts require the exact active + confirmed + affected
filters shown above. `in:endpoint_packages cpe:` is installed CPE overlap, not
NVD version matching. There is no `in:devices cpe:` and no `in:cpes` entity.

## Vulnerability Service

Core downloads from the ServiceRadar vulnerability service at
`https://waterline.serviceradar.cloud`. The address is built in and cannot be
changed. Where outbound traffic is restricted, allow `waterline.serviceradar.cloud`.

Switch on downloading and choose the key under **Settings -> Security ->
Vulnerability Service** (`/settings/security/vulnerability-service`). The
subscription key comes from `https://control.serviceradar.cloud` (the **Sign up**
link on the page) and is stored as an encrypted credential; see
[Credentials](./credentials.md#vulnerability-service). Nothing is downloaded
while downloading is switched off, or while it is switched on and no key is
chosen; the page then asks for a key. An installation without internet access
leaves downloading switched off and imports the data instead; see
[Manual import](#manual-import).

The page needs the `settings.integrations.manage` permission. Switching
downloading on or off or changing the key also needs
`settings.credentials.manage`, because both decide whether a stored key is sent. Starting a download or importing a bundle needs
`settings.integrations.manage`. The page shows the held data (index sequence,
when it was generated, until when it is valid, next to this installation's
clock), the last download or import and its error, and the release sections in
use.

### What is sent

Core only downloads. Every request carries the key (`Authorization: Bearer`),
the installation id shown on the settings page (`X-Installation-Id`) and the
user agent `ServiceRadar`. The index request also carries the hash of
the index core holds, so an unchanged index is not sent again. Core never sends
package lists, host names, addresses, device or agent ids, users or file paths.

### When data is downloaded and packages are checked

- Core asks for a new index every 30 minutes, and at once when **Download now**
  is pressed. Only files whose content changed are fetched, as a small delta
  against the held content where the service offers one.
- When the packages of a host change, they are checked within about five
  minutes.
- When new data arrives, only the checks that used a changed release section or
  changed vulnerability details are checked again.

### The data

The service publishes a signed index and the files it lists:

- `GET /v1/data/index` returns a JSON envelope: a base64url payload and its
  Ed25519 signatures. Core accepts an index only when a trusted key signed it,
  its schema is known, and it is newer than the held one (a higher sequence, the
  same sequence signed again later, or the same signing time with a later end of
  validity). An index that is already past its
  validity is kept, but its data counts as expired. The payload names every file by the SHA-256 of its
  content, with the size, the object to download and the deltas offered.
- `GET /v1/data/files/<sha256>` returns one object: a zstd frame of a file, or a
  delta against an earlier content of the same file. Core checks the hash of the
  object and of the decoded content, and refuses frames larger than the index
  declares.
- Each file is a binary container (`SRVC`, format 2) of named sections: one pack
  per publisher with one section per release or ecosystem, `products` for
  packages built outside their distribution, the details of every
  vulnerability id (`vulns`), the actively exploited ids (`exploited`) and the
  EPSS scores (`epss`).

Core keeps the index in use and every verified content in CNPG. A new index is
applied only once every file it lists is stored, so a failed or interrupted
download leaves the held data in use.

### Manual import

On a machine that can reach the service, download a bundle with the command the
settings page shows, for example:

```text
curl -fH 'Authorization: Bearer <key>' -H 'X-Installation-Id: <installation id>' \
  -o bundle.tar https://waterline.serviceradar.cloud/v1/data/bundle
```

A bundle is a tar file with `index.json` (the signed envelope) and
`objects/<sha256>`, the full object of every file. It is at most 512 MiB. Import
it under **Import a bundle** on the settings page. Core verifies it exactly like
a download and refuses any other member, a missing object or an index that is
not newer. The installation id identifies the subscription the bundle belongs
to; the bundle carries no data of the installation.

Import a newer bundle about once a month. The page and the Software tab warn
when the imported data is within 7 days of its end of validity.

### What the states mean

| State | Meaning |
| --- | --- |
| No data | Downloading is switched off or has no key, and no bundle was imported. Nothing is checked. |
| Not downloaded yet | Downloading is switched on with a key, but no data has been downloaded yet. |
| Available | The held data is valid. Downloaded data is marked old after 2 days without a new index and outdated after 7. |
| Not reachable | The service has not answered since the shown time, the first failed attempt after its last answer. The held data stays in use until it expires. |
| Key not accepted | The service refused the key. The held data stays in use until it expires. |
| Subscription ended | No new data is published for this installation. The held data stays in use until it expires. |
| Expired | The held data is past its validity. Nothing is checked again, new results are withheld, and the findings of the last check are kept and shown with their age. |

The **Software** tab of a device shows these states. It also says when its
packages have not been checked yet, how many packages could not be judged and
why, and for which kinds of packages the data is incomplete. A green "No known
vulnerabilities" without a note means that every current package of the host,
from all its scans, was checked against complete data. If a publisher leaves
something out of complete data, such as vulnerabilities without a fix, a note
below says so.

A deb, rpm or apk package is judged by the data of its distribution only when
its origin evidence says that the distribution built it. A package built
elsewhere is judged by upstream product ranges, or reported as not covered. A
package from an older scanner, which collects no origin evidence, is judged as a
distribution package and marked **Origin unknown**.

Exploited vulnerabilities name the catalogs that list them, such as CISA KEV and
VulnCheck KEV. A CVSS score that the data takes from VulnCheck NVD++ is
attributed to it. Data from VulnCheck sources is shown with VulnCheck's logo and a
link to vulncheck.com; the logo is part of web-ng, so pages do not contact
VulnCheck.

A finding is resolved when the data no longer reports it or when the package
was removed. A finding whose package could not be judged this time is kept and
marked as unconfirmed.

While no data is held or the data has expired, a finding is also resolved when
another version of its package is installed. The new version was not checked,
and the pages say so.

### Plugins that publish advisories

Core no longer keeps its own advisory database. Advisory batches that plugins
and add-ons submit are dropped, and core logs the reason.

## Assessments

Each assessment that becomes actionable, stops being actionable, or changes an
actionable attribute (installed version, severity, CVSS, KEV, exploit or fixed
version) is published as an exposure transition on the JetStream subject
`vulnerability.assessment.transitions.<bucket>` (stream `EXPOSURE_TRANSITIONS`),
from an outbox written in the same database transaction.

Only an active, confirmed, affected assessment is actionable. The Software tab
lists those under "Packages to update" and "Vulnerabilities", and candidates under
"Vulnerabilities" marked "Not certain". Resolved assessments are not on the tab; query them
with `in:cve_matches status:resolved`. Event rows remain audit context, not the
primary remediation workflow.

Resolved assessments are kept for the number of days set under
**Settings -> Endpoint Inventory** (30 by default), the same time as old scans,
and are then deleted. When a device is deleted or merged into another one, its assessments are
resolved.

## Security Views

Endpoint inventory, Trivy, Falco, Bumblebee, and PowerDNS all feed the Security
experience through OCSF-derived contracts.

- `/security` is the triage entry point. It links to the canonical security
  dashboard, common SRQL drill-downs, vulnerability service settings, and selected finding or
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
- Open the device **Software** tab. It says when a scan failed, did not read
  everything, is old, or found more packages than are stored.
- Open **Technical details** there for the result of each package source, and for
  the package list hash and file hash, which change when a scan found something
  new.
- Check `/dashboards/security-findings` for scan activity and source coverage.
- Use `/security` when starting triage or opening a bookmarked finding or
  detection detail panel.
- Use Observability drill-downs for raw OCSF events when a display contract or
  normalized child row is missing.
- If normalized Trivy child rows are empty while aggregate Trivy events exist,
  verify the Trivy child-finding migration is applied and backfill or replay the
  report events.
