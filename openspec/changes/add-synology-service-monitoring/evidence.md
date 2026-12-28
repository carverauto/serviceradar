# Which Synology signals justify a plugin?

The useful question is whether an app that DSM expects to run is serving
requests. A disk fault, a failed package start and an unreachable application
need different responses. Keep the evidence for each visible on the same NAS.

## What can be monitored independently

| Operator question | Source | Limit |
| --- | --- | --- |
| Are disks, RAID and fans healthy? | Synology system, disk and RAID MIBs over SNMPv3 | Decode vendor state codes per object. Distinguish a rebuild from failure. |
| Is file service getting slow? | Synology SMB MIB, if present, reports SMBv2 operation counts and latency | The services MIB counts clients. An idle service can still be healthy. Missing samples are unknown. |
| Can a client reach the app? | Existing declarative HTTP, TLS or TCP check from the chosen agent | Check a known application response where available. A TCP connection to SMB proves listener reachability only. |
| What happened around the failure? | Optional DSM Log Center forwarding to an existing syslog receiver | Events provide context. Silence cannot prove recovery. |

Sources include the [Synology MIB guide](https://global.download.synology.com/download/Document/Software/DeveloperGuide/Firmware/DSM/All/enu/Synology_DiskStation_MIB_Guide.pdf)
and [Log Center documentation](https://kb.synology.com/en-my/DSM/help/LogCenter/logcenter_client?version=7).
These paths work independently of DSM Web API credentials. No new listener
or change to the NAS installation is implied.

## What to verify before shipping WASM

Synology documents API name and version lookup, login, permission errors
and logout in its [DSM Login Web API guide](https://global.download.synology.com/download/Document/Software/DeveloperGuide/Os/DSM/All/enu/DSM_Login_Web_API_Guide_enu.pdf).
Ask `SYNO.API.Info` for the selected names only. A listed API says nothing
about which fields an account can read. An HTTP success can carry a DSM
error. Check the application result for each operation.

The following are **compatibility candidates** drawn from
[community implementation notes](https://github.com/r03eRt/synology-mcp/blob/main/docs/en/api-synology.md).
The login guide does not guarantee these methods or their response formats.

| Read operation | Potential value beyond existing checks | Decision |
| --- | --- | --- |
| `SYNO.Core.System.SystemHealth` / `get` | DSM's own summary rule can explain a storage warning | Optional context only. An unknown rule never implies health. |
| `SYNO.Core.Package` v2 / `list` with `additional=["status"]` | Associate a package ID and version with an explicit runtime state, including failed startup | Primary feasibility test. Require a stable ID and useful state from a non-administrator. |
| `SYNO.Docker.Container` / `list` | Distinguish lifecycle state, exit code and optional Docker health for an app | Excluded from package discovery. |
| `SYNO.Docker.Project` / `list` | Group services managed by Container Manager | Excluded from package discovery. |

[runZero](https://github.com/runZeroInc/runzero-custom-integrations/blob/main/synology-dsm/README.md)
reports an administrator requirement for package inventory.
[Container Manager integration notes](https://github.com/r03eRt/synology-mcp/blob/main/docs/en/herramientas.md)
report the same for Docker. [Home Assistant](https://www.home-assistant.io/integrations/synology_dsm/)
requires administrator privileges for its broader integration. Verify the
exact version and method with a restricted account. Version-specific
permissions may differ from the overall API. Do not downgrade to v1 or
require an administrator credential. Test v2 alone before adding any
other DSM operation.

The [community package client](https://n4s4.github.io/synology-api/docs/apis/classes/core_package)
describes the installed package list. Check for unique nonempty IDs, versions
and explicit state in the requested additional fields. A successful response
can still be filtered by role, and an empty list is inconclusive. Verify the
operator's selected packages are visible. Treat observations as upserts only
until completeness and visibility for that scope are established.

### Application visibility

The [package comparison](https://github.com/carverauto/serviceradar/issues/8111#issuecomment-8163983929)
isolated the effect of desktop registration for a restricted user. A
package without a desktop entry and one with an administrator-only entry
were both omitted. The same package with a user-visible entry reported
its version and tracked stop and restart. Removing the entry hid it again.
Changing the list's hidden-package filter did not expand that user's view.
This does not establish that every DSM release or package behaves identically.

Synology documents [desktop application visibility](https://help.synology.com/developer-guide/integrate_dsm/config.html)
separately from [package registration](https://help.synology.com/developer-guide/synology_package/INFO_optional_fields.html).
Keep the product distinction explicit. A desktop shortcut is a user-facing
feature. Do not broaden application visibility just for discovery, fabricate a
missing package, or create a fallback check when ServiceRadar or another
app is absent.

### Container source permissions

A restricted account with package access can receive permission errors for
both advertised Docker list operations. Neither operation is required for
[monitoring an application endpoint](design.md#container-services).

## Acceptance decision

1. Check a trusted HTTPS connection and a non-administrator DSM account.
   Record per-operation support, permission denial, missing fields or
   failure. Do not collect response bodies, identifiers or credentials in
   test reports. Create synthetic fixtures independently.
2. Require a stable package identifier, a usable runtime state and a way to
   separate actual failure from an intentional stop. Compare with Package
   Center and an independent check against a designated test service.
3. Prove an independent failure and recovery for one selected app while a
   second service stays healthy. A collector outage must only affect freshness.
4. If package state cannot be read safely, stop the WASM work. Offer independent SNMPv3
   monitoring and explicit service checks. A second NAS ping,
   inventory of API names or duplicate hardware polling would add no value.
