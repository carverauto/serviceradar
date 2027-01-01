## Context

The three targets can share a Compose project. Separate copies would need to
track each bootstrap, image and volume change independently.

## Decisions

1. Generate a single archive from tracked release inputs using an explicit
   allowlist. Preserve relative paths and executable modes. Include the small
   NATS profile, referenced config, rules and empty writable directories.
   Exclude local overrides, populated seed directories, logs and credentials.
   Remove build contexts from the packaged model. Supply explicit release
   image tags, retaining independent pins such as CNPG. Verify image availability
   for each supported architecture before advertising it.
2. Use Compose on the NAS or in the guest. On Proxmox, allocate persistent
   guest storage and a reachable guest address. Install Docker only inside
   that guest. Use the DSM Docker Project worker for Synology. Package Center owns
   installation and lifecycle. Keep CLI instructions for the other targets.
3. For standalone Compose installations, keep operator settings separate
   from shipped files. Check published ports, including TCP and UDP syslog,
   before startup. Offer
   alternate web ports without changing container ports. Verify the public
   URL, certificate hostname and login through Caddy on a nonstandard port.
4. Keep project identity and mutable paths stable across archive versions.
   Preserve named volumes for standalone Compose. For DSM storage, see
   [Synology Package Center](#synology-package-center). Preserve generated keys,
   admin credentials and operator rules. Back up state before upgrades.
   Restore matching data and package together if migrations prevent a
   simple rollback.

## Risks and verification

Compose implementations vary. Test the extracted artifact outside the checkout
with a clean environment, then exercise each advertised platform. Record
minimum tested resources and versions. A rendered model alone cannot prove
storage permissions, image compatibility or successful login. Never include
live configuration or credentials in test artifacts.

## Synology Package Center

Build one evaluation SPK from the same Compose archive and version used by the
stable release. Use the default bundled agent, revision 0001 and a DSM-managed
HTTPS portal. Check the package and its checksum before finalizing the draft.
The signed checksum list authenticates the download. It does not grant a DSM
package signature or imply Synology certification. Keep prerelease publication
unchanged because DSM package versions require numeric components.

Package the released Compose files under a single DSM project with an explicit
Container Manager dependency and an unprivileged package account. Use the
worker for project creation, start and stop. The initial trial targets fresh
installs only. Exclude the legacy database migration helper that needs the
Docker socket. Keep internal services on the project network and publish
HTTP only on loopback in both builds. Retain data under
`SYNOPKG_PKGVAR/data` using service-specific bind mounts.
Verify DSM package state, project state and web reachability independently.

The install wizard supplies the initial administrator password through DSM's
install hooks. Stage it in private package storage until config-updater seeds
the administrator directory. Do not pass the value in Compose settings or log
the upstream bootstrap output. Remove the staging file once seeded. Existing
installations keep their credentials through restarts and upgrades.

To enforce [data retention](specs/docker-compose-stack/spec.md#scenario-uninstall-and-preserve-data),
stage data for removal only when DSM reports `UNINSTALL` with
`wizard_sr_delete=true` and `wizard_sr_keep=false`.

Use the DSM package account and keep the Docker socket inaccessible. Preserve
the container UIDs and private database modes. On confirmed removal only,
rename the single private data directory into the same package's temporary
storage in preuninst. DSM removes temporary storage before postuninst. Fail
if paths are ambiguous or span filesystems. Do not enumerate Docker volumes,
touch unrelated folders or silently migrate earlier named-volume trials.

### Browser access from DSM

For a fresh default install, register an HTTPS-only Web Station server
portal on TCP 18443 and a Package Center launch link. Use the NAS address
and its DSM-managed certificate. Keep the project web listener private to
the NAS. Pass the browser host, HTTPS scheme and WebSocket upgrades through
to the app. Check sign-in and a live session, since a successful health
probe alone does not prove that proxying works. The operator controls
certificate trust and firewall access. Do not open router ports, disable
certificate checks, write DSM server configuration directly or request
administrative credentials. Make the extra dependency and network reach
clear before installation. Preserve a loopback-only option for custom
installs and existing private deployments. Keep previous release instructions
distinct from the new portal flow.

Use the DSM resource lifecycle for registration and removal. Check behavior
with a conflicting port and on stop, restart and uninstall. Verify the
packaged project offline and exercise the portal on an authorized DSM host
without running two stacks.

### Remote agents

For an opt-in remote-agent build, take a specific
NAS LAN address and one DNS name. Bind only the mTLS agent gateway to that
address on TCP 50052. DSM terminates trusted HTTPS on 443 and proxies to
loopback. Use the public hostname for enrollment and the gateway address,
and verify the gateway with its existing certificate identity. Do not expose
database, NATS, cluster, or health ports. Flow ingestion requires a separately
validated StarRocks deployment and is excluded from this trial.
