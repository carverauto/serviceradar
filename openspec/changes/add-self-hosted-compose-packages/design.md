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
   Preserve named volumes, generated keys, admin credentials and operator
   rules. Back up state before upgrades. Restore matching data and package
   together if migrations prevent a simple rollback.

## Risks and verification

Compose implementations vary. Test the extracted artifact outside the checkout
with a clean environment, then exercise each advertised platform. Record
minimum tested resources and versions. A rendered model alone cannot prove
storage permissions, image compatibility or successful login. Never include
live configuration or credentials in test artifacts.

## Synology Package Center

Package the released Compose files under a single DSM project with an explicit
Container Manager dependency and an unprivileged package account. Use the
worker for project creation, start and stop. The initial trial targets fresh
installs only. Exclude the legacy database migration helper that needs the
Docker socket. Keep internal services on the project network and publish web
access only on loopback for the trial. Retain data on named volumes.
Verify DSM package state, project state and web reachability independently.

The install wizard supplies the initial administrator password through DSM's
install hooks. Stage it in private package storage until config-updater seeds
the administrator volume. Do not pass the value in Compose settings or log
the upstream bootstrap output. Remove the staging file once seeded. Existing
installations keep their credentials through restarts and upgrades.
