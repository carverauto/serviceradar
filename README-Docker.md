# ServiceRadar Docker Quick Start

This guide gets you started with ServiceRadar using Docker Compose in under 5 minutes.

## Prerequisites

- Docker Engine 20.10+ with Docker Compose 2.0+
- 8GB+ RAM
- 50GB+ disk space

## OS-Specific Setup

### AlmaLinux 9 / RHEL 9 / Rocky Linux 9

```bash
# Install Docker
sudo dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin

# Enable and start Docker
sudo systemctl enable --now docker

# Add your user to the docker group
sudo usermod -aG docker $USER
newgrp docker

# Install Git (if needed)
sudo dnf install -y git
```

### Ubuntu / Debian

```bash
# Install Docker
curl -fsSL https://get.docker.com | sudo sh

# Add your user to the docker group
sudo usermod -aG docker $USER
newgrp docker
```

### macOS

Install [Docker Desktop](https://www.docker.com/products/docker-desktop/) and ensure it's running.

For Apple Silicon Macs running the `linux/amd64` OTP 29 images under Rosetta 2,
see the [Compose JIT setting](docs/docs/docker-setup.md#apple-silicon-with-rosetta-2).

## Quick Start

1. **Clone and navigate**:
   ```bash
   git clone https://github.com/carverauto/serviceradar.git
   cd serviceradar
   ```

2. **Create environment file**:
   ```bash
   cp .env-sample .env
   ```

3. **Pull the images**:
   ```bash
   docker compose pull
   ```

4. **Start ServiceRadar**:
   ```bash
   docker compose up -d
   ```

By default, Compose pulls `latest` tags. Set `APP_TAG` when you need a pinned release or commit.
To default to the dev compose overlay (no `-f`), set `COMPOSE_FILE=docker-compose.yml:docker-compose.dev.yml` in `.env`.

5. **Get your admin password**:
   ```bash
   docker compose logs config-updater | grep "Password:"
   ```

6. **Access ServiceRadar**:
   - Web Interface: https://localhost (Caddy on port 443, self-signed)
   - HTTP fallback: http://localhost (Caddy on port 80)
   - API via Caddy: https://localhost/api/
   - Email: `root@localhost`
   - Password: (from step 5)

## JetStream sizing profile

NATS JetStream storage is sized by a profile: `small` (the default, 30G),
`medium` (100G) or `large` (500G). Set `SERVICERADAR_NATS_PROFILE` in `.env`
to pick one. The profile file, `docker/compose/profiles/<profile>.env`, sets
NATS `max_file_store` and the size of every stream, KV bucket and object store,
and is loaded by NATS and every service that creates one. `max_file_store` is a
reservation ceiling, so the Docker host needs at least that much free disk for
the `nats-data` volume. To change one size, set its variable in that service's
`environment` (for example in a `docker-compose.override.yml`); keep the total
within 85% of `max_file_store`, the budget
`//go/pkg/nats/jetstreambudget:jetstreambudget_test` enforces for the shipped
profiles.

The NATS bootstrap issues `log-collector.creds` and `trapd.creds` in the
platform account. Use those scoped identities for the respective receivers.
The log collector reads the Zen rule bucket and publishes OTLP syslog
batches to `logs.normalized.syslog`. The trap receiver publishes compressed
OTLP to `traps.snmp.v1.default.*`. On an existing Compose volume that predates
these files, `nats-creds-init` runs `serviceradar-cli nats-collector-creds`
using `operator.seed` (or `NATS_OPERATOR_SEED`) to register a signing key on
the existing platform account JWT and issue only the missing collector
credentials; the platform account public key, existing credentials, and
JetStream data remain untouched. If supplying external seed files without
`operator.seed` or `NATS_OPERATOR_SEED`, include all scoped collector
credentials for the same account; initialization refuses incomplete volumes to
protect existing JetStream storage.

The platform NATS account's JetStream quota follows the same
`max_file_store`: `nats-creds-init` issues it on a fresh stack, and the
one-shot `nats-account-limits` service re-issues an existing account JWT (same
account key, so credentials stay valid) before NATS starts.

## Optional profiles: StarRocks warehouse and NetFlow collector

The default stack does **not** start StarRocks or the NetFlow collector.
For telemetry storage routing, see [Data Pipeline](docs/docs/data-pipeline.md).
Optional profiles:

```bash
# Every StarRocks command below needs STARROCKS_ROOT_PASSWORD in .env first;
# see "StarRocks root password".

# Warehouse only, no flow collector. All telemetry, logs and events included,
# is stored in and read from the warehouse; nothing is written to both stores.
STARROCKS_ENABLED=true docker compose --profile starrocks up -d

# Warehouse + NetFlow/sFlow collector. NetFlow requires the warehouse.
STARROCKS_ENABLED=true docker compose --profile starrocks --profile flows up -d
```

`flow-collector` stays off unless you pass `--profile flows` or
`--profile network-ingest`. NetFlow requires the warehouse: flows are stored
only in StarRocks and never on CNPG. Without `STARROCKS_ENABLED=true`,
EventWriter acknowledges flow batches without storing them and logs once that
StarRocks is required. For warehouse read defaults, delivery guarantees and
upgrade limitations, see
[NetFlow: Flow storage and delivery](docs/docs/netflow.md#flow-storage-and-delivery).

There is no separate schema container: core creates and upgrades the
warehouse schema itself at startup, sizing replication to the single backend
Compose runs, and retries with backoff until the warehouse accepts it.

The warehouse runs StarRocks 3.5.21. Moving an existing warehouse to a newer
StarRocks takes three hops (3.5.21 -> 4.0.17 -> 4.1.8 -> 4.2.1), each with a fresh data
volume: this image keeps its StarRocks binaries inside the `starrocks-data`
volume, so changing the image tag alone leaves the old version running. Follow
[the Compose upgrade procedure](docs/starrocks-upgrade.md#docker-compose-allin1).

For WebRTC camera viewing from outside the Docker host, set
`TURN_EXTERNAL_HOSTNAME` in `.env` and add `--profile turn`; see
[WebRTC TURN Relay](docs/docs/webrtc-turn-relay.md#docker-compose).

### StarRocks root password

The warehouse's Frontend `root` account is never left passwordless.
`--profile starrocks` needs `STARROCKS_ROOT_PASSWORD` in `.env`; without it the
`serviceradar-starrocks` container logs
`STARROCKS_ROOT_PASSWORD is not set; refusing to start StarRocks with a
passwordless root account` and exits. Generate the value once:

```bash
openssl rand -hex 32
```

and paste it after `STARROCKS_ROOT_PASSWORD=` in `.env` (letters, digits and
`. _ ~ + = / -` only). Keep `.env` private (`chmod 600 .env`).

On start the container sets that password if `root` still has none, and
otherwise checks that it already matches. core and web-ng receive the same
variable as `SERVICERADAR_STARROCKS_PASSWORD`. The image's own start-up script
logs in as `root` with `MYSQL_PWD` to register its backend on every start, so
the container exports the variable as `MYSQL_PWD` too. The very first start --
or the first after adding a password to a warehouse that ran without one --
can restart the container once while the password is being set; that is
expected. Adding a password to an existing passwordless warehouse is only
setting the variable and running the `up` command above again: the data volume
is kept.

The ports 8030, 9030 and 8040 are published on `127.0.0.1` only. Set
`STARROCKS_PUBLIC_BIND` to publish them on another interface; the stack does
not need that, since every client reaches the warehouse over the Compose
network.

To change the password later, change the live password FIRST, then the
variable, then recreate every container that uses it together. The running
container still holds the old password, so it can log in:

```bash
# 1. New value into a private file, never onto a command line.
( umask 077; openssl rand -hex 32 > starrocks-root-password.new )
# 2. Set it on the Frontend (SQL on stdin; printf is a shell builtin).
#    The container's STARROCKS_ROOT_PASSWORD still holds the old value.
printf "SET PASSWORD = PASSWORD('%s');\n" "$(cat starrocks-root-password.new)" \
  | docker exec -i serviceradar-starrocks sh -c \
      'MYSQL_PWD="$STARROCKS_ROOT_PASSWORD" exec mysql -h 127.0.0.1 -P 9030 -u root'
# 3. Put the same value in .env as STARROCKS_ROOT_PASSWORD, then:
docker compose --profile starrocks up -d --force-recreate starrocks core-elx web-ng
rm starrocks-root-password.new
```

If `.env` and the live password ever disagree, the starrocks container logs
`StarRocks root password differs from STARROCKS_ROOT_PASSWORD` and the image
then shuts down with `Password error, stop retrying!`. Put the live value back
in `.env`; do not delete the data volume.

StarRocks telemetry retention is set per dataset. The warehouse tables are
partitioned by day, so each `STARROCKS_RETENTION_DAYS_*` value is the number of
daily partitions kept; anything older is dropped.
Every dataset defaults to 365 days: `STARROCKS_RETENTION_DAYS_FLOWS`,
`STARROCKS_RETENTION_DAYS_METRICS`, `STARROCKS_RETENTION_DAYS_LOGS`,
`STARROCKS_RETENTION_DAYS_EVENTS`, `STARROCKS_RETENTION_DAYS_MTR` (MTR traces
and hops together), `STARROCKS_RETENTION_DAYS_OTEL` (OTel metric samples and
points together), `STARROCKS_RETENTION_DAYS_TRACES` (OTel spans and trace
summaries together) and `STARROCKS_RETENTION_DAYS_BMP` (BMP routing events).
`STARROCKS_RETENTION_DAYS_ATTRIBUTION` (process attribution observations, the
flow correlator's join input) defaults to 30 days, and the warehouse always
keeps at least two of its daily partitions.
These values are seeds: the first time core starts with the warehouse enabled
it stores each dataset's retention in the database, and from then on the value
saved in Settings -> System -> Data retention wins. Changing an environment
value afterwards does not change the stored setting; change it on that page,
which applies it to the warehouse without a restart and shows whether the
warehouse took it.
Warehouse loads are sized by `STARROCKS_STREAM_LOAD_MAX_AGE_MS` (flush a
batch after this long, default 10000, i.e. 10s), `STARROCKS_STREAM_LOAD_MAX_ROWS` (50000)
and `STARROCKS_STREAM_LOAD_MAX_BYTES` (33554432) per load, and
`STARROCKS_STREAM_LOAD_MAX_IN_FLIGHT` (4) loads at once. Each Stream Load is a
warehouse transaction, so fewer, larger loads are cheaper than many small ones.
The stored retention values are re-applied at every core start: core retries with backoff until the warehouse
accepts them, so a slow Frontend does not leave the tables on their DDL
default. With the warehouse enabled, MTR traces and hops, OTel metric samples
and points, OTel spans and trace summaries, and BMP routing events are stored
only there, so `STARROCKS_RETENTION_DAYS_MTR`, `STARROCKS_RETENTION_DAYS_OTEL`,
`STARROCKS_RETENTION_DAYS_TRACES` and `STARROCKS_RETENTION_DAYS_BMP` are the
retentions that apply; the value saved in Settings -> Networks -> MTR governs
the CNPG MTR tables only.

Hourly charts are served from the `*_hourly` materialized views only while
those views have kept up with the tables they aggregate; otherwise the query
reads the raw warehouse tables, never CNPG.
`STARROCKS_ROLLUP_STALE_AFTER_SECONDS` (default 7200) is how far a view may
trail its own source before readers stop trusting it, measured in whole hours
because both marks sit on the view's hourly grain -- the default tolerates two
hours behind, `3600` one, and `0` none.
`STARROCKS_ROLLUP_CACHE_TTL_SECONDS` (default 60) is how long that verdict may
be reused before probing again; it is a round-trip saving, and `0` makes every
query probe.

## Update an Existing Stack

1. Optional: choose a target image tag (Compose defaults to `latest`):
   - Latest release: `APP_TAG=v1.0.77`
   - Specific commit: `APP_TAG=sha-<git-sha>`

2. Pull + restart with the new tag:
   ```bash
   export APP_TAG=v1.0.77
   docker compose pull
   docker compose up -d --force-recreate
   ```

## Startup Sequence

The stack automatically handles certificate generation and configuration:

1. **cert-generator** - Creates all mTLS certificates (one-shot)
2. **cnpg** - PostgreSQL with mTLS + password auth
3. **cert-permissions-fixer** - Sets proper certificate ownership (one-shot)
4. **config-updater** - Writes the bootstrap admin password (one-shot)
5. **nats** - Message broker with mTLS
6. **datasvc** - Internal coordination service (planned to be phased out)
7. **dgraph-acl, dgraph** - Topology graph: ACL secret (one-shot), then Dgraph
8. **dgraph-migrate** - Applies the Dgraph topology schema (one-shot)
9. **core-elx, agent-gateway, web-ng** - Control plane services
10. **agent** - Edge agent (collectors + embedded engines + Wasm plugins)

Zen log normalization and the EventWriter ingestion consumers run inside
core-elx; they are not separate containers.

## Test Your Setup

Run the included test script:
```bash
./test-docker-setup.sh
```

## CNPG mTLS Notes

The CNPG container enforces mTLS + password for all TCP connections. Client certs
are generated by `cert-generator` and stored in the `cert-data` volume.

Docker Compose now auto-migrates an existing local PG16 `cnpg-data` volume to
PG18 during startup. For existing installs, the normal operator path is:

```bash
git pull
docker compose pull
docker compose up -d
```

Fresh installs and already-migrated PG18 volumes automatically no-op in the
migration step and continue startup normally.

The standalone migration helper remains available for explicit/manual recovery:

```bash
./docker/compose/migrate-cnpg-pg16-to-pg18.sh
```

If the old install used non-default credentials without a persisted
`cnpg-credentials` volume, provide them when running the standalone migration:

```bash
CNPG_SUPERUSER=<source-superuser> \
CNPG_SUPERUSER_PASSWORD=<source-superuser-password> \
CNPG_PASSWORD=<app-password> \
./docker/compose/migrate-cnpg-pg16-to-pg18.sh
```

For existing installations, we now store CNPG credentials in the
`cnpg-credentials` volume to avoid shipping static passwords. If you already
have a data volume from the pre-security Docker Compose stack, the bootstrap
container will automatically recover the legacy defaults on first restart.

If you previously used the secure credential volume and lost it, or if you use
custom passwords, seed the credentials once so services can reconnect:

```bash
docker compose run --rm \
  -e CNPG_SUPERUSER=<postgres-or-legacy-superuser> \
  -e CNPG_PASSWORD=<app-password> \
  -e CNPG_SUPERUSER_PASSWORD=<postgres-password> \
  db-credentials
```

Example psql connection (from host):
```bash
APP_PASSWORD=$(docker compose exec -T cnpg cat /etc/serviceradar/cnpg/serviceradar-password)
PGSSLMODE=verify-full \
PGSSLROOTCERT=/path/to/root.pem \
PGSSLCERT=/path/to/workstation.pem \
PGSSLKEY=/path/to/workstation-key.pem \
PGPASSWORD="${APP_PASSWORD}" \
psql -h localhost -p 5455 -U serviceradar -d serviceradar
```

## Device Enrichment Rule Overrides

`core-elx` supports filesystem override rules at `/var/lib/serviceradar/rules/device-enrichment`.
By default Compose binds `./docker/compose/rules/device-enrichment` into that path (read-only).

```bash
# Optional: use a custom host directory for overrides
export DEVICE_ENRICHMENT_RULES_DIR_HOST=/path/to/rules
docker compose up -d --force-recreate core-elx
docker compose logs core-elx | grep "Device enrichment rules loaded"
```

## What's Next?

- **Configure devices**: See [Device Configuration Guide](docs/docs/device-configuration.md)
- **Full documentation**: See [Docker Setup Guide](docs/docs/docker-setup.md)
- **Security**: See [TLS Security Guide](docs/docs/tls-security.md) - Change your admin password after first login

## Build Images Locally (Bazel)

ServiceRadar container images are built with Bazel. Load the agent image into your local Docker daemon before starting Compose:

```bash
bazel run //docker/images:agent_image_amd64_tar
```

To publish the agent image (and the rest of the stack) to Harbor using the same Bazel targets:

```bash
# Push just the agent image
bazel run //docker/images:agent_image_amd64_push

# Or push every image in one go
bazel run //docker/images:push_all
```

## Common Commands

```bash
# View all service status
docker compose ps

# View logs for all services
docker compose logs

# View logs for specific service
docker compose logs core-elx

# Follow logs in real-time
docker compose logs -f

# Stop all services
docker compose down

# Restart a service
docker compose restart core-elx

# Update to a specific version
export APP_TAG=v1.0.77
docker compose pull
docker compose up -d --force-recreate
```

## Troubleshooting

If services fail to start:

1. **Check logs**: `docker compose logs [service-name]`
2. **Verify resources**: Ensure Docker has enough memory/CPU
3. **Check ports**: Ensure ports 80, 8090, 514, 162 are available
4. **Reset**: `docker compose down && docker volume prune && docker compose up -d`

### AlmaLinux 9 / RHEL 9 Specific Issues

**SELinux blocking containers**:
```bash
# Allow containers to manage cgroups
sudo setsebool -P container_manage_cgroup on

# Or temporarily disable SELinux (not recommended for production)
sudo setenforce 0
```

**Firewall blocking ports**:
```bash
sudo firewall-cmd --add-port=80/tcp --permanent    # Web UI (Caddy)
sudo firewall-cmd --add-port=443/tcp --permanent   # Web UI HTTPS (optional)
sudo firewall-cmd --add-port=8090/tcp --permanent  # Core API (direct)
sudo firewall-cmd --reload
```

**Certificate permission issues**:
```bash
# Check cert-permissions-fixer ran successfully
docker compose logs cert-permissions-fixer
```

## Security Notice

On first startup, ServiceRadar generates:
- Random admin password
- API keys and JWT secrets
- mTLS certificates for all services

**Save your admin password**. The password is stored in the `admin-creds` volume,
separate from the shared cert volume, at `/etc/serviceradar/admin/admin-password`:
```bash
docker compose exec -T web-ng /app/bin/serviceradar_web_ng eval \
  'IO.write(File.read!("/etc/serviceradar/admin/admin-password"))'
```

## Support

- [Complete Documentation](docs/docs/)
- [Report Issues](https://github.com/carverauto/serviceradar/issues)
- [Project Repository](https://github.com/carverauto/serviceradar)
