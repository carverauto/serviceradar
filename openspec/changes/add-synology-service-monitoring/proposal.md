# Change: Monitor Synology NAS health and selected DSM services

## Why

An operator who installs ServiceRadar or already runs it elsewhere should be
able to select a NAS, see what DSM reports, choose services, and get
independent failure and recovery alerts. An installed package can be stopped
intentionally. A running package can have an unreachable web interface.
Neither is equivalent to an idle file service.

[Issue #8111](https://github.com/carverauto/serviceradar/issues/8111) tracks
this integration independently of the [SPK](https://github.com/carverauto/serviceradar/issues/590).

## What changes

- Offer optional SNMPv3 health polling and operator-selected endpoint checks
  independently of DSM Web API access. Neither requires ServiceRadar on the NAS.
- Gate a signed Go/TinyGo WASM plugin on reading package identity and useful
  runtime state as a non-administrator. It should explain an app failure
  that a standalone endpoint check cannot explain. See the
  [evidence and acceptance criteria](evidence.md).
- Connect a small, reusable inventory of service candidates to the existing
  declarative checks. Show what will be monitored, where it runs and what
  access it needs before activation. Keep new discoveries unmonitored until
  selected. Retain choices across refreshes.
- Distinguish package state, observation freshness, NAS health and the outcome
  of a real service check. Show these separately on the device and link to
  the existing service and alert views.
- Prove independent results for two services. Document supported roles and
  API versions.
- Add optional container discovery as an explicit, separately gated
  milestone that reuses the same service inventory, selection, alert, API
  and credential boundaries. Require an approved read-only source and an
  explicit operator opt-in while keeping DSM package monitoring, SNMPv3
  health and independent endpoint checks usable on their own. Evaluate
  both restricted DSM container/project APIs (where a restricted user may
  be denied despite advertised APIs) and the feasibility of a separately
  assessed, explicitly authorized host-side minimal sanitized one-way
  status snapshot, without granting the agent or WASM a Docker socket,
  silently adding privileges, opening a new listener or deploying a second
  agent. This milestone covers design and feasibility evaluation only, not
  authorization to deploy a host helper or change package privileges.

## Impact

Affects the plugin host and SDK integration, inventory ingestion, declarative
check target resolution, API, SRQL, web UI and monitoring content. Reuse the
existing alert and credential systems. See [the implementation map](implementation-map.md)
and [design](design.md) before adding any platform components.

The first delivery keeps the DSM package API contract narrow and excludes
general-purpose descriptor SDKs, arbitrary selector expansion, bulk CSV
import, NAS administration, automatic restarts, backup jobs, camera
configuration and flow storage. They are not prerequisites for monitoring
DSM packages. Optional container discovery is scoped as a separately gated
milestone that does not block package or SNMP delivery and requires no
changes to the SPK, Docker socket access, SSH access, package privileges,
new inbound listeners or a second agent.
