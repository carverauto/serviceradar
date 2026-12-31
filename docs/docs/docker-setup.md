---
title: Docker Setup
---

For SPIRE compatibility and upgrade guidance, see [Migrating off SPIRE](./migrating-off-spire.md).

# Docker Setup

Use Docker Compose to run the full ServiceRadar platform stack (core-elx, agent-gateway, web-ng, NATS JetStream, CNPG, Dgraph) with mTLS enabled by default.

Dgraph is the topology graph store. Compose runs it with ACL on and TLS off,
bound to loopback, then runs the one-shot `dgraph-migrate` container, which
applies the topology schema and exits. All topology reads and writes use Dgraph.
The Compose service sets a soft Go runtime memory target and bounds the Alpha
posting-list cache with eviction on update. The defaults are in the `dgraph`
service environment in `docker-compose.yml`.
See [Network Topology](./network-topology.md).

## Apple Silicon with Rosetta 2

When running the `linux/amd64` OTP 29 images on Apple Silicon macOS under
Rosetta 2, add this line to `.env` before starting Compose, or export the
same setting in your shell.

```dotenv
ELIXIR_ERL_OPTIONS="+fnu +JMsingle true"
```

`+JMsingle true` selects single-mapped BEAM JIT code so preloaded NIFs such
as `prim_tty` can initialize under Rosetta 2.

## Quick Start

For Synology Package Center, follow the [Synology quickstart](./quickstart.md#synology-nas-evaluation)
to verify the SPK and sign in with the password you choose in the wizard.
Package Center manages the project. Skip the Compose commands below on that NAS.

For a release archive, follow the [self-hosted Compose guide](https://github.com/carverauto/serviceradar/blob/staging/docker/compose/self-hosted.md)
or the included `README.md` for installation and upgrades. The commands below
use a source checkout.

```bash
git clone https://github.com/carverauto/serviceradar.git
cd serviceradar

# Pin a published release tag or published sha tag.
# Unset APP_TAG defaults to the moving `latest` tag, which is not reproducible.
export APP_TAG=<published-release-tag>

docker compose pull
docker compose up -d

# Get your admin password
docker compose logs config-updater | grep "Password:"
```

With the default ports, open http://localhost and log in with `root@localhost`
and the password from the logs. Caddy serves the API at `/api` on the same
host and port. If you changed the HTTP port, use the host port shown by
`docker compose port caddy 80`.

MCP at `/mcp` is off by default. Enable it with
`SERVICERADAR_MCP_ENABLED=true` and see [MCP Integration](./mcp-integration.md)
for Helm, Compose, and Codex / Claude Code / Grok client setup.

Compose starts the Rust `telemetry-writer` service and enables
`TELEMETRY_WRITER_ENABLED=true` on `core-elx` by default to persist telemetry
from JetStream. Set `TELEMETRY_WRITER_ENABLED=false` in `.env` to disable the
Core supervisor and shared JetStream coordination together. The Rust service
still starts with Compose and requires Core coordination to process telemetry.

## Common Commands

The official Bazel-built Core, Agent Gateway, Web-NG, and NVR images run on
shell-free Debian 13 as UID `10001`. Invoke the release executable directly
for BEAM diagnostics:

```bash
docker compose exec core-elx /app/bin/serviceradar_core_elx remote
```

For Kubernetes diagnostics that require a shell, use the [Tools Pod](./tools.md).

```bash
# View service status
docker compose ps

# Follow logs
docker compose logs -f

# Restart core-elx
docker compose restart core-elx

# Stop the stack
docker compose down
```

## Update an Existing Stack

The following `APP_TAG` instructions apply only to source checkouts.

```bash
# Pin a published release or published sha tag.
export APP_TAG=<published-release-tag>

# Pull and restart
docker compose pull
docker compose up -d --force-recreate
```

If you already have a CNPG data volume from a previous install, note that the
stack now stores database credentials in the `cnpg-credentials` volume to avoid
shipping static passwords. Legacy pre-security Compose volumes are recovered
automatically using the old defaults on first restart.

Docker Compose now auto-migrates an existing PG16 CNPG data volume to PG18
during startup. For existing installs, the normal path remains:

```bash
docker compose pull
docker compose up -d
```

Fresh installs and already-migrated PG18 volumes automatically no-op in the
migration step. Fresh CNPG data volumes initialize with `UTF8` encoding and the
`C.UTF-8` locale. Existing PG18 data volumes keep their encoding and locale.

Keep the default `nats-creds` and `nats-data` volumes together during upgrades.
Replacing the NATS account keys can make existing JetStream data inaccessible.
Do not run `docker compose down -v` to reset credentials on an existing deployment.
It removes the project's named volumes, including JetStream and CNPG data.

Older checkouts wrote runtime credentials into `./docker/compose/creds`, which
Compose now uses as a seed directory. Back up that directory before retrying a
failed bootstrap. If you are keeping JetStream data, restore the complete
original credentials before retrying. For a fresh installation, move stale,
incomplete seed files aside so Compose does not copy them into an empty volume.

JetStream storage is sized by `SERVICERADAR_NATS_PROFILE` (`small`, `medium` or
`large`, default `small`) in `.env`; see the JetStream sizing profile section of
`README-Docker.md` for what it sets and the disk it needs.

If the old install used non-default credentials without a persisted
`cnpg-credentials` volume, or if you want to run the migration explicitly, the
standalone helper is still available:

```bash
./docker/compose/migrate-cnpg-pg16-to-pg18.sh
```

If you use custom credentials or lost a newer `cnpg-credentials` volume, seed
the credentials once before restarting:

```bash
docker compose run --rm \
  -e CNPG_SUPERUSER=<postgres-or-legacy-superuser> \
  -e CNPG_PASSWORD=<app-password> \
  -e CNPG_SUPERUSER_PASSWORD=<postgres-password> \
  db-credentials
```

## Certificates and TLS

The stack auto-generates mTLS certificates on first boot. Certificates live in the `cert-data` volume and are mounted into each service as needed.
Docker Compose uses the built-in certificate generator.

Web-NG connects to NATS with its web certificate and the `platform.creds` JWT
credential. The NATS resolver setup copies only that credential into the
dedicated `nats-platform-creds` volume, which Web-NG mounts read-only.

If you need to verify cert generation:

```bash
docker compose logs cert-generator
docker compose logs cert-permissions-fixer
```

## Client Addresses

Caddy forwards every request to web-ng, so by default web-ng sees Caddy's address
for everybody. Audit events then name Caddy, and all clients share the
[sign-in limits](./api-reference.md#sign-in-and-token-requests) of one address: a
stranger who can reach the page can keep other people from signing in. Set this
before you open the stack to a network you do not trust.

Read the subnet of the Compose network:

```bash
docker inspect serviceradar-caddy-mtls \
  --format '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{end}}' \
  | xargs docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}'
```

Put it in `.env` and run `docker compose up -d web-ng`:

```dotenv
SERVICERADAR_TRUST_X_FORWARDED_FOR=true
SERVICERADAR_TRUSTED_PROXY_CIDRS=<subnet>
```

Then sign in with a wrong password from another machine. The event under
**Settings -> Audit -> Events** must show the address of that machine. If it still
shows an address of the Compose network, Docker itself hides client addresses, as
Docker Desktop does, and these settings cannot help.

## Runtime Volumes

Docker Compose mounts the agent's mutable runtime directory from the `agent-data` named volume at `/var/lib/serviceradar`.
This keeps agent cache files and managed release payloads out of the container writable layer.
Checker config remains in the separate `agent-checkers` volume mounted at `/var/lib/serviceradar/checkers`.

## Device Enrichment Rule Overrides

Core loads built-in enrichment rules from `priv/device_enrichment/rules/*.yaml` and optional filesystem overrides from `/var/lib/serviceradar/rules/device-enrichment/*.yaml`.

Docker Compose mounts this path from your host by default:

- Host: `./docker/compose/rules/device-enrichment`
- Container: `/var/lib/serviceradar/rules/device-enrichment` (read-only)

Use it to override built-in rule IDs or add new rules:

```bash
# Optional: point at a different host directory
export DEVICE_ENRICHMENT_RULES_DIR_HOST=/path/to/device-enrichment-rules

# Restart core after editing rule files
docker compose up -d --force-recreate core-elx
docker compose logs core-elx | rg "Device enrichment rules loaded"
```

UI management:

- Open **Settings → Network → Device Enrichment**.
- Create/edit/delete typed rules (no raw YAML required).
- The UI writes files to the mounted rules directory.
- Restart/reload `core-elx` after edits so runtime rule cache refreshes.

Rollback to built-in behavior:

```bash
# Disable host overrides by pointing at an empty directory
mkdir -p /tmp/serviceradar-empty-rules
export DEVICE_ENRICHMENT_RULES_DIR_HOST=/tmp/serviceradar-empty-rules
docker compose up -d --force-recreate core-elx
```

## MTR History Retention

For a fresh Docker Compose database, set `MTR_RETENTION_DAYS` before the first
startup to seed the MTR trace and hop retention policies. The supported range is
1 to 395 days; the default is 30.

```bash
export MTR_RETENTION_DAYS=90
docker compose up -d
```

After bootstrap, use **Settings -> Networks -> MTR** to change the persisted
retention policy. This updates both `mtr_traces` and `mtr_hops` immediately.

## Optional NetFlow and IP Enrichment Jobs

Docker Compose disables the heavyweight NetFlow/IP enrichment maintenance
schedulers by default. This keeps a fresh single-node stack responsive for
diagnostics, MTR, device management, and normal UI use when no flow collection is
configured.

Enable these only when the Docker host has enough Postgres headroom and you are
actually collecting flows:

```bash
export IP_ENRICHMENT_SCHEDULER_ENABLED=true
export GEOLITE_MMDB_SCHEDULER_ENABLED=true
export IPINFO_MMDB_SCHEDULER_ENABLED=true
export NETFLOW_ENRICHMENT_DATASET_SCHEDULER_ENABLED=true
export NETFLOW_SECURITY_SCHEDULER_ENABLED=true
export NETFLOW_CACHE_SCHEDULER_ENABLED=true
docker compose up -d --force-recreate core-elx
```

## Optional TURN Relay

Browsers outside the Docker host can play cameras over WebRTC through the optional
`turn` profile. See [WebRTC TURN Relay](./webrtc-turn-relay.md#docker-compose).

## Troubleshooting

- **Web UI not reachable**: Ensure Caddy is running (`docker compose ps`) and check its logs (`docker compose logs caddy`).
- **Core API not reachable**: Verify `core-elx` is healthy and listening on port 8090 (`docker compose logs core-elx`).
- **Database issues**: Confirm CNPG is healthy (`docker compose logs cnpg`).
- **Agent not enrolling**: Check `docker compose logs agent` for a successful connection to `agent-gateway.serviceradar:50052` and verify the gateway logs show `Agent enrolled` (`docker compose logs agent-gateway`).
