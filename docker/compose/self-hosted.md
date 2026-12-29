# ServiceRadar on Unraid, Synology DSM and Proxmox VE

Use one Compose project per Docker host. It includes the default ServiceRadar
stack, agent and gateway. The archive pins ServiceRadar image tags to the
release version. Changing `APP_TAG` does not upgrade this project. Images are
pulled separately. Optional profiles stay off. This is a CLI installation for
a trusted private network.

## Choose a host

Live installation, restart, upgrade and restore checks for the targets in
[proposal #8066](https://github.com/carverauto/serviceradar/pull/8066)
remain open in [issue #590](https://github.com/carverauto/serviceradar/issues/590).
No minimum OS or Compose version has been certified. Start with
Linux AMD64. The full stack needs AMD64 images even when an ARM64 agent
package is available. Use Docker Engine and a Compose plugin with support
for volume subpaths. The telemetry writer mounts the writer credential
subdirectory separately. Budget 4 CPUs and 8 GiB
RAM as a starting estimate. Reserve at least 36 GiB for the small NATS profile
alone, plus space for images, databases, logs and backups. Check the Docker
data filesystem as well as the directory holding the project.

- **Unraid** - Enable Docker and verify the Compose plugin is available from
  the host terminal. Keep the project on a persistent appdata share. Check
  Docker image storage capacity separately. Keep the Unraid management ports
  unchanged and use the alternate ports below. Enable Docker autostart and
  ensure the share is mounted before the containers start.
- **Synology DSM** - Use a model with Container Manager and a working
  `docker compose` CLI. From an administrative shell, choose a persistent
  shared folder. Check folder ACLs allow the container users to read the
  configuration and write logs and device rules. Do not publish this folder
  as a public file share.
- **Proxmox VE** - Create a Linux VM with a persistent virtual disk, bridged
  interface, stable guest address and start-at-boot enabled. Install Docker
  Engine and the Compose plugin in the guest. Run every command there.
  Enable Docker at boot. Use the guest address for SSH and verify that
  the VM and Docker start after a planned reboot.

Use a dedicated Docker host or VM if service names or published ports collide.
The database migration helper mounts the local Docker socket and has host-level
Docker access. Only run a trusted release. Allow outbound access to GHCR,
Docker Hub and Alpine package mirrors.

## First installation

Download `serviceradar-compose-<version>.tar.gz` and its matching `.sha256`
from the same [GitHub release](https://github.com/carverauto/serviceradar/releases).
In a fresh persistent parent directory containing only that pair, run:

```sh
docker compose version
docker info --format '{{.OSType}} {{.Architecture}} {{.DockerRootDir}}'
df -h
sha256sum -c serviceradar-compose-*.tar.gz.sha256 && tar -xzf serviceradar-compose-*.tar.gz
cd serviceradar
cp .env.example .env
```

Stop on any error. Edit `.env` before startup. Set `SERVICERADAR_HTTP_PORT`
and `SERVICERADAR_HTTPS_PORT` for web access and `SERVICERADAR_SYSLOG_PORT`
for both TCP and UDP senders. The sample uses alternate host ports. If you
omit these settings, Compose publishes HTTP on 80, HTTPS on 443 and syslog
on 514. Keep the project name and volume prefix at their defaults.
Keep localhost for tunneled access. For a
reverse proxy, set SERVICERADAR_HOST to its DNS name and terminate TLS with a
certificate matching that name. The bundled web certificate covers localhost,
not an arbitrary NAS address.

### Check storage and listeners before startup

The log collector, data service and web server run as UID 10001. Confirm
the bind sources in `docker compose config` before checking permissions.
Keep the output private because it can contain secrets. If a saved
`.env` sets `DEVICE_ENRICHMENT_RULES_DIR_HOST` or `NATS_CREDS_SEED_DIR`,
check the corresponding host paths instead of the defaults below.

On a fresh extraction with standard rootful Docker, verify that logs and
device rules have owner and group `10001:10001` and mode `750`.

```sh
stat -c '%u:%g %a %n' logs docker/compose/rules/device-enrichment docker/compose/creds
```

Non-root extraction can discard numeric ownership. On a standard rootful
Docker host, an administrator can correct the two empty default directories with
`chown 10001:10001 logs docker/compose/rules/device-enrichment` and
`chmod 750 logs docker/compose/rules/device-enrichment`. For a share with
ACLs or remapped container users, grant the mapped application user access
and verify it before startup. Repeat the checks after any correction.
Do not change ownership of existing data during this step.

The credential seed directory (`docker/compose/creds`) should show
`0:0 755` after extraction as root. A non-root extraction may leave it
owned by the extracting user. Verify that the application UID cannot
write there, including through share ACLs. If it can, stop and extract
in a fresh directory as a different administrator. Never apply the
ownership changes recursively or to the seed directory.

Compare the rendered ports with host listeners and Docker port mappings.
Changing the web ports leaves other listeners in place, including Dgraph
on loopback ports 8080 and 9080. Restrict access with the host or upstream
firewall, including NATS, syslog, OTLP and the data service. Keep bootstrap
logs private because they contain the initial password.

```sh
docker compose config --quiet
docker compose config --images
docker compose config
ss -lntu
docker ps --format '{{.Ports}}'
docker compose pull
```

If you plan to enable TURN, also run
`docker compose --profile turn pull turn-relay`.
If a pull fails, stop here. Check the named image, release tag, registry
access and host architecture. A missing or denied telemetry writer image
blocks a complete installation. Keep an existing stack running until
the new project's full pull succeeds.

### Verify startup

```sh
docker compose up -d --no-build
docker compose ps -a
docker compose logs config-updater
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18080/health/ready
```

Use the HTTP port from `.env`. Allow initialization to finish before the
readiness check. Expect HTTP 200, including after the host or VM reboots.

Check that bootstrap and migration jobs exit with status zero and long-running
services stay up. For a private first login with the sample HTTP port, run
`ssh -L 18080:localhost:18080 user@host.example.com` on your workstation and visit
<http://localhost:18080>. Use the generated root@localhost password shown by
config-updater. Verify agent connectivity in the UI and record a test inventory
item. Restart the host and confirm login, the item and agent connectivity.

On first startup, config-updater creates the agent enrollment signing key.
Include the `onboarding-signing` volume (named `serviceradar_onboarding-signing`
by default) in protected backups. Restoring a different key invalidates
outstanding enrollment tokens. Keep the private key on the server.

By default, web-ng reads the key from the read-only volume through
`SERVICERADAR_ONBOARDING_TOKEN_PRIVATE_KEY_FILE`. If you previously set
`SERVICERADAR_ONBOARDING_TOKEN_PRIVATE_KEY` in the web-ng container, it
takes precedence. Unset it completely to use the file. An empty value
disables signing.

Signing a package does not publish the internal gateway. Remote
agents also need trusted HTTPS for enrollment and a reachable mTLS gateway.

## Upgrade and recovery

1. Download and verify the new archive in a different parent directory.
   Extract it there. Read the release notes for database migration requirements.
   Copy the saved `.env` into the new project and run the storage, configuration
   and pull checks above before taking the old project down.
2. Stop the old project with `docker compose down` **without -v**. Never remove
   or prune its volumes. Take a consistent offline backup of all project volumes
   (including database, credentials, keys and NATS) and the entire old project
   directory. On a dedicated VM a powered-off full VM backup covers both when
   all data disks are included. On NAS systems include Docker's volume storage
   in addition to the project share. Verify the backup can be restored.
3. Copy the saved operator rules and logs into the prepared directories
   without replacing the directories themselves. Preserve file permissions.
   Copy any configured seed directory separately, preserving ownership and
   permissions. Keep the same project name,
   volume prefix and Docker host. Repeat the storage and startup
   checks above. Verify the existing login, inventory item and connected agent.
4. If migration or verification fails, stop the new project, restore the full
   matching offline volume backup and old directory together and start the old
   project with `docker compose up -d --no-build`. Repeat the login and data
   checks. Never start old database binaries against upgraded data files.
