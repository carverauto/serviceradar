# Agent Release Management

ServiceRadar agent release management lets operators publish a signed agent release, roll it out to a selected cohort, and rely on automatic rollback when the updated runtime does not come back healthy in time.

This runbook covers:

- publishing a release into the control plane,
- configuring the agent verification key,
- rollout guardrails for canary and broad fleet updates,
- rollback and diagnostics during a failed rollout.

## Prerequisites

Before using release management in production:

- Install agents with the package-managed launcher and updater layout.
- Give the agent write access to `/var/lib/serviceradar/agent` and its `tmp` and `versions` directories. Package-managed updates ignore `SERVICERADAR_AGENT_RUNTIME_ROOT`.
- Use real directories for the runtime root, `versions`, and the staged version directory. Activation rejects symlinks at those locations. Keep `current` as a symlink to the active version.
- When the updater runs setuid root, every ancestor of the runtime root must also be a real directory. Omit `--runtime-root`, leave its value empty, or pass exactly `/var/lib/serviceradar/agent`. The updater rejects alternate spellings, including trailing slashes and surrounding whitespace.
- For Helm-managed in-cluster agents, keep `agent.runtimeStorage.enabled=true` so `/var/lib/serviceradar/agent` is backed by a PVC instead of pod ephemeral storage.
- Ensure the control plane has the trusted Ed25519 public key configured before operators publish releases.
- Ensure every managed agent package embeds the trusted Ed25519 public key. It is compiled in from the committed `go/pkg/agent/release_signing_key.txt`, so every build carries it; the release workflow asserts that the committed value matches the key derived from the signing secret.
- Publish artifacts over HTTPS.
- Include per-platform artifact metadata in the release manifest, including `os`, `arch`, `url`, `sha256`, and optional `format`, `entrypoint`, `capabilities`, `helper_protocol_version`, `compatible_agent_versions`, `checksums`, `signatures`, `sbom`, `license_review`, and `deployment_requirements`.
- If repository-hosted release assets redirect to object storage or a CDN, keep the redirect chain on HTTPS. The control plane mirrors those artifacts into internal storage at publish time, and agents still reject insecure redirects, digest mismatches, and manifest-signature failures.

## Prepare a reviewed agent test artifact

For an unpublished base-agent build, dispatch `.github/workflows/native-addons.yml`
from the reviewed branch and set `expected_commit` to its full commit SHA. Manual
dispatch is reserved for this test artifact; production add-on catalogs are published
only from release tag pushes. The workflow rejects a mismatch with its own SHA. Operators
must configure the HTTPS `AGENT_TEST_ARTIFACT_BASE_URL` variable in the protected
`release` environment; dispatch inputs cannot choose an arbitrary artifact origin.

This mode builds only the declared Linux amd64 agent runtime archive. It derives
a unique prerelease version without changing `VERSION` or creating a release tag,
executes the packaged binary's `--version`, and signs the canonical manifest at
runtime with the protected release key. The signature is verified against the
committed agent public root; signing material is never a Bazel action input.
The verified archive, manifest, signature, and metadata are uploaded as workflow
artifacts retained for seven days.

The workflow does not host the archive at its manifest URL, publish it into
ServiceRadar, or roll out agents. After validation, place the archive at the
exact signed URL and use the publication and rollout steps below. Building a
Kubernetes agent image alone does not update native agents running plugin runners.

## Publish A Release

Use the authenticated release-management page:

- Open `/settings/agents/releases`.
- For production releases, prefer `Import Repository Release`. The page automatically loads the latest five agent releases for the selected GitHub repo, and lets operators import a ready release with one click when the configured manifest and signature assets are present.
- The published-release list also shows only the latest five releases. Older artifacts can remain protected in object storage when referenced by active or paused rollouts, but they are intentionally not shown as primary operator choices.
- If the desired release is older than the recent list or uses a custom tag workflow, use the specific-tag import field and point it at the repo-hosted release tag plus the signed manifest asset and signature asset names.
- For developer and local validation workflows, keep using `Publish Release Manually` and enter the semantic version, release notes, manifest signature, artifact URL, SHA256 digest, OS, architecture, and artifact format directly.
- Publish the release.

Import and publish mirror every manifest artifact into the control plane, which
can take several minutes. The page runs one import or publish at a time: the
clicked button shows a spinner, the other import and publish buttons stay
disabled until it finishes, and the result appears as a toast. A failure toast
carries the reason, and web-ng logs it as a warning. Leaving the page while an
import or publish is running cancels it.

This page is for base `serviceradar-agent` runtime releases. Native add-on packages
such as `netprobe` and `workload-identity` are reviewed, approved, and assigned from
[Native Add-ons](./native-addons.md) in **Settings > Agents > Add-ons**. Keeping the
catalogs separate prevents add-on package versions from hiding the agent releases
operators expect to roll out from this page.

To read a published release's full notes, select its version or **View notes**
in the published-release list. The modal renders Markdown headings, lists, links,
and code; raw HTML is escaped and unsafe URLs are filtered. Selecting a version
without notes opens an explicit empty state. Opening notes does not change the
version selected for a rollout. Both controls support keyboard activation; Tab
and Shift+Tab keep focus inside the modal. Press Escape or select **Close** to
dismiss it and return focus to the control that opened it.

The control plane stores:

- the desired version,
- the signed manifest,
- rollout eligibility metadata for supported agent platforms,
- internal object-store references for each mirrored rollout artifact.

The current implementation expects the manifest signature field to contain the Ed25519 signature for the canonical manifest JSON. The control plane mirrors the referenced artifacts into internal datasvc-backed object storage, and the agent verifies that same signature before staging any artifact fetched through `agent-gateway`.

Security guardrails:

- Repository import only trusts GitHub-owned release hosts.
- Import and mirroring reject non-HTTPS, loopback, link-local, private-network, and unresolved destinations.
- Provider auth tokens are not forwarded to untrusted asset hosts.

Recommended repository-release asset convention:

- `serviceradar-agent-release-manifest.json`
- `serviceradar-agent-release-manifest.sig`
- `serviceradar-agent_<version>_linux_amd64.tar.gz`
- `serviceradar-agent_<version>_linux_arm64.tar.gz`

The manifest asset should contain the full multi-platform release manifest, including the final artifact URLs, SHA256 digests, and platform metadata. Base agent artifacts should use `capabilities: ["agent"]`. Optional capability helpers are not bundled into alternate managed-agent runtimes; publish them as native add-ons with their own signed artifacts and discovery index entries.

The GitHub release pipeline publishes both Linux runtime archives and their shared
manifest and signature when `SERVICERADAR_AGENT_RELEASE_PRIVATE_KEY` is configured
for the release job. Manual repository releases must attach the manifest,
signature, and every runtime archive referenced by that manifest for one-click
import to work. RDP helper delivery uses the `rdp` native add-on artifact instead
of a `serviceradar-agent-rdp_*` runtime archive.

Linux `.deb`/`.rpm` packages and the signed macOS ARM64 `.pkg` are initial
installation assets, separate from the runtime archives in the managed manifest.
The macOS installer retains its standalone launchd layout and does not support
managed runtime activation. See [agent platform packages](./agent-platform-packages.md)
for platform support, installation, and Apple signing configuration in CI.

## Windows Installer

Each agent-capable release publishes `serviceradar-agent_<version>_windows_amd64.msi` and
`serviceradar-agent_<version>_windows_arm64.msi`, each with a `.provenance.json` that records the
version, source commit, architecture and SHA256 digests. The installers are unsigned until
Authenticode signing is configured (issue #388), so SmartScreen can warn when one is opened.

Install from an elevated PowerShell:

```powershell
msiexec /i serviceradar-agent_<version>_windows_amd64.msi /qn
```

The installer:

- installs `serviceradar-agent.exe` and `srctl.exe` under `C:\Program Files\ServiceRadar\`, and adds
  that folder to the system `PATH`
- writes `C:\ProgramData\ServiceRadar\config\agent.json` only when that file does not exist
- creates the agent runtime directory `C:\ProgramData\ServiceRadar\data\agent`, which upgrades and
  uninstalls leave in place
- limits `C:\ProgramData\ServiceRadar\` and everything in it to SYSTEM and Administrators, on every
  install and upgrade
- registers the `ServiceRadarAgent` service to run as LocalSystem, start automatically, and restart
  10 s after a failure
- does not start the service on a fresh install, because the default configuration names a
  placeholder gateway and certificates

Enroll it: create an agent onboarding package in the UI and run the Windows command it shows in
PowerShell as Administrator. The MSI installs `srctl.exe` beside the agent and adds that folder to
the system `PATH`:

```powershell
& "$env:ProgramFiles\ServiceRadar\srctl.exe" enroll --core-url '<your-serviceradar-url>' --token '<token>'
```

`srctl enroll` writes `agent.json` and the certificates under
`C:\ProgramData\ServiceRadar\config\` and starts the service.

The service writes its log to `C:\ProgramData\ServiceRadar\logs\agent.log`; the file is appended to
and not rotated.

Reading the configuration, certificates or log needs an elevated prompt. To let another account read
one file or folder, such as the log for a log shipper, grant it there with `icacls`. Repeat the grant
after each upgrade, which removes it. Do not change the access on `C:\ProgramData\ServiceRadar`
itself: the agent resets the whole directory at its next start. The agent reads
`addons.local.json` only when Administrators or SYSTEM own it. Create the file from an elevated
prompt; a file moved there from a user's folder keeps its owner and is ignored.

The first install or upgrade that restricts the directory removes every junction and symbolic link
inside it and leaves their targets alone. If you moved part of the directory to another volume with a
link, create the link again from an elevated prompt after that upgrade. Later upgrades keep links that
Administrators or SYSTEM own, unless the access on `C:\ProgramData\ServiceRadar` itself was changed;
the agent then resets the whole directory and removes its links again.

On Windows the agent stages pushed add-ons in `C:\ProgramData\ServiceRadar\data\agent\addons`. Earlier
versions used `C:\var\lib\serviceradar\agent`. Nothing is copied from there: after the upgrade the agent
downloads and verifies its assigned add-ons again, and add-on state such as anomaly checkpoints starts
over. Delete `C:\var\lib\serviceradar` after the upgrade. Add-ons are also staged again whenever the agent
resets the whole directory.

Upgrading means installing a newer MSI. It replaces the binary, keeps `agent.json`, and starts the
service again. Uninstalling (`msiexec /x <msi> /qn`) removes the binary and the service and keeps
everything under `C:\ProgramData\ServiceRadar\`. Managed release rollouts do not update Windows
agents yet; upgrade them with the MSI.

## Signing Key Handling

Keep signing private keys out of the fleet.

Recommended handling:

- Sign release manifests in CI or an offline release workflow.
- Distribute only the public verification key to agents.
- Rotate the public key by shipping a new package-managed agent/updater build before switching signing infrastructure.
- Never reuse the release-management UI as the source of truth for private signing material.

Relevant agent settings:

- Package-managed agents verify release manifests with the public key embedded at build time from the committed `go/pkg/agent/release_signing_key.txt`.
- Package-managed agents use fixed package-owned paths for the updater, seed binary, and mutable runtime root.
- The control plane still reads `SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY` at runtime for release import and validation.
- RDP-capable agent/helper artifacts must declare `remote_access.rdp` in their manifest `capabilities`.
- RDP helper artifacts that carry a placeholder or fail-closed connector must mark `deployment_requirements.release_phase` as `experimental`, set `helper_connector_ready` to `false`, and require the helper readiness probe. EdgeOps may show these only to RDP-enabled deployments, but installed agents must not advertise `remote_access.rdp` until the local helper `--capabilities` probe reports `connector_ready: true`. When readiness is false, preserve the helper's `connector_ready_reason` in operator-facing diagnostics.
- RDP-capable artifacts are hidden from the EdgeOps release catalog and rejected by rollout artifact selection unless `SERVICERADAR_REMOTE_ACCESS_DESKTOP_RDP_ENABLED=true`.
- One-click rollout commands include an RDP helper install plan only for the selected signed artifact that declares `remote_access.rdp`; base-agent rollouts omit helper installation metadata.
- Keep the default base-agent release artifact free of the IronRDP helper so standard deployments do not install desktop remote-access components.

Onboarding propagation:

- Agent onboarding bundles do not distribute the managed release verification key for package-managed agents.
- `srctl enroll --core-url ... --token ...` preserves unrelated `/etc/serviceradar/kv-overrides.env` entries, but protected agent release trust keys are ignored if they appear in a bundle.

Migration guidance:

- Older hosts may still carry `SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY` in `/etc/serviceradar/kv-overrides.env`.
- After upgrading to a hardened package-managed agent build, those stale entries no longer define the managed release trust anchor.

## Rollout Guardrails

Prefer controlled staged rollouts over broad fleet pushes.

Recommended operator workflow:

1. Publish the release.
2. Create a canary rollout from `/settings/agents/releases` with a small explicit cohort.
3. Use `batch_size: 1` or another small batch for the first rollout.
4. Leave a non-zero `batch_delay_seconds` when validating a new train in production.
5. Use the rollout compatibility preview on `/settings/agents/releases` to confirm the selected cohort resolves to known agents and matches the published platform set before starting the rollout. The page disables rollout submission for unresolved agent IDs, empty cohorts, or unsupported platforms, and the control plane also rejects those invalid cohorts at submit time.
6. Monitor fleet and per-agent progress using the [diagnostics](#diagnostics) below.
7. Pause the rollout immediately if agents begin failing verification, restart, or health checks.
8. Resume only after the failure mode is understood.

Operational guidance:

- Keep cohorts explicit and audit-friendly.
- Do not mix unrelated platform variants in the same canary unless you have validated artifact coverage for each one.
- Treat digest mismatch or signature verification failures as release-pipeline problems, not agent-host problems, until proven otherwise.
- Use cancel only to stop undispatched targets; already running targets will continue until they reach a terminal state.

### One-time systemd add-on reinstall after v1.9.1

The first upgrade from v1.9.1 or earlier to a later agent reinstalls and restarts
every assigned systemd add-on on the host once, including netprobe and workload
identity. Earlier agents could leave files from a previous bundle in an add-on's
version directory, so the new agent replaces each one with a verified copy before
it trusts the directory's units. Add-ons that declare no devices are included.

- Expect a short gap in each add-on's data while its service restarts.
- A failed download leaves the running add-on untouched, and the agent retries it.
- A host where installs were already failing can report an add-on error that the
  older agent did not retry.

Upgrade one or two hosts that run systemd add-ons first and confirm their add-ons
are healthy. Then roll out the rest in small batches with a non-zero
`batch_delay_seconds`, which also spreads the artifact downloads.

## Rollback Behavior

Agent activation uses a separate updater and a stable package-managed launcher.

Runtime behavior:

- The agent stages the verified payload under the mutable runtime root.
- The rollout command points the agent at an authenticated HTTPS download path on `agent-gateway`, not at the original GitHub or Harbor host.
- `agent-gateway` resolves the authorized rollout target, fetches the mirrored object from internal storage, and streams it back to the agent.
- The updater switches the `current` symlink atomically to the new versioned payload.
- The service restarts against the new runtime.
- If the updated agent does not report healthy before the reconnect deadline, the updater restores the previous target and restarts again.

After the agent enrolls with the gateway and the activation is confirmed healthy, it removes every other directory under `<runtime root>/versions` (by default `/var/lib/serviceradar/agent/versions`). It keeps the directory `current` points at, the release that activation replaced, and `versions/seed-installed`. When either retained entry is a symlink inside `versions/` and it resolves to another directory there, cleanup also keeps that directory, so a hand-made alias cannot outlive its release. If a retained entry cannot be resolved, pruning stops and reports the error without removing other directories; the activation still completes. Cleanup waits for that healthy confirmation, so the reconnect deadline still has the previous release on disk. A rollback does not remove version directories. Files and symlinks inside `versions/` stay; only real directories are removed. A directory that cannot be removed is logged, the rest are still removed, and the activation still completes. The next successful update removes directories that older agents left behind. Native add-on version trees are separate and are not part of this cleanup.

The control plane records terminal per-agent states such as:

- `healthy`
- `failed`
- `rolled_back`
- `canceled`

## Diagnostics

Use these surfaces first during rollout triage:

- `/settings/agents/releases`: published releases, supported platform badges, rollout compatibility preview, disabled invalid rollout submission, rollout-creation validation, recent rollouts, pause/resume/cancel actions, and per-target diagnostics.
- `/agents`: reported version distribution, rollout-state counts, target-version filtering, per-agent last update error.
- `/agents/:uid`: reported version, desired version, rollout state, last update error, and recent rollout targets.
- `/settings/agents/edge-pipeline` (also `GET /api/admin/agents/edge-pipeline-readiness`): read-only list of agents that would be off the durable edge-record pipeline, with the reason. Rollout-related reasons are `agent_upgrade_blocked` (`rollout_paused`, `no_published_release`, or `no_release_artifact` for the agent's platform) and `agent_upgrade_pending` (the agent runs a build from before the default-on edge-record sender). Agents running from a container image are upgraded with the image and are never reported as upgrade-blocked. Every condition, including the spool conditions, is described in [Durable Edge Records](./durable-edge-records.md#readiness-report). The same conditions appear on `/agents/:uid` and in `GET /api/admin/agents`.

**Reported version** comes from the agent's latest report. If the report has no
version, the fleet list shows a dash and the agent details show **Unknown**.
Rollout status tracks download and staging progress separately.

The agent details show **OS package** separately when authorized host inventory
contains a single current `serviceradar-agent` DEB or RPM record with a version.
The updater can replace the running binary independently, so the package
version can differ. In endpoint inventory, details for a `serviceradar-agent`
DEB or RPM link to the reporting agent when the record identifies one.

Common failure patterns:

- Invalid signature: the agent rejected the manifest before staging.
- Digest mismatch: the downloaded artifact did not match the published SHA256.
- No matching artifact: the control plane could not select an artifact for the agent's `os` and `arch`. The releases page surfaces this as `no matching release artifact for agent platform <os>/<arch>` and highlights the affected target as an unsupported platform.
- Unresolved custom IDs: the rollout cohort includes agent IDs that do not currently resolve to inventory records, so rollout creation is rejected until those entries are corrected.
- Rolled back: the updater switched versions, but the new runtime did not become healthy before the deadline.

On Linux, the launcher refreshes the package seed before starting the selected
runtime. It requires `/var/lib/serviceradar/agent` and its `tmp`, `versions`, and
`versions/seed-installed` directories to be writable, searchable directories,
not symlinks, owned by the service user when running unprivileged. A failure
exits with `77` (`EX_NOPERM`) and a diagnostic naming the affected path; an
invalid package seed exits with `78` (`EX_CONFIG`). The systemd unit and runtime
drop-in suppress automatic restarts for both exit codes.

Package installation and upgrades repair these four directories to mode `0755`
and owner `serviceradar:serviceradar`, rejecting symlinked directories and
removing a stale `versions/seed-installed/serviceradar-agent.new`. This repair
does not recursively change ownership of the shared `/var/lib/serviceradar`
tree. Systemd also manages the four directories through `StateDirectory`, so
ownership is repaired before the launcher starts even without a package upgrade.
If the service remains stopped, inspect `journalctl -u serviceradar-agent` for
the fatal diagnostic, correct the reported path or reinstall the package for an
invalid seed, then explicitly start `serviceradar-agent.service` again. Do not
use a recursive ownership change on the shared state tree as a recovery step.

## Recovery Playbook

When a rollout is unhealthy:

1. Pause the rollout.
2. Inspect `last_update_error` and the per-agent target state.
3. If failures are verification-related, fix the manifest, signature, or artifact publication and publish a corrected version instead of reusing the broken one.
4. If failures are post-restart regressions, let the automatic rollback settle and confirm agents return to the previous version.
5. Start a fresh canary rollout for the corrected release.

Do not manually mutate files under the package-managed launcher paths during incident response. ServiceRadar-managed runtime payloads are the mutable layer; launcher, unit files, and baseline updater assets remain package-owned.
