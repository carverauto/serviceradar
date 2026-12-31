# Migrating Edge NATS Leaf Hosts to the `nats-leaf` Native Add-on

This runbook covers migrating an existing Linux edge host from the legacy
standalone `serviceradar-nats` OS package (`serviceradar-nats.service`) to the
agent-managed `nats-leaf` native add-on (`serviceradar-addon-nats-leaf`).

The standalone `serviceradar-nats` `.deb`/`.rpm` package is retired from
published release artifacts (`RELEASE_PACKAGES = ["agent", "cli"]`). New edge
sites should deploy `nats-leaf` directly as a native add-on without installing
`serviceradar-nats`.

All hostnames, addresses, site slugs, and IDs in this runbook are synthetic
examples (`edge-site-01`, `192.0.2.10`, `nats-hub.example.internal:7422`).

## Architecture and Security Notes

- **No bootstrap cycle:** `serviceradar-agent` fetches, configures, health-checks,
  upgrades, and rolls back `nats-leaf` over its outbound mTLS gRPC
  `ControlStream` to `serviceradar-agent-gateway`. It does not depend on local
  NATS, so recovery works even while local NATS is stopped or crashed.
- **Persistent JetStream state:** JetStream data lives at
  `/var/lib/serviceradar/addons/nats-leaf/jetstream` (declared in `state_dirs`),
  outside the versioned add-on bundle directory. Upgrades, reconfigures,
  rollbacks, and uninstalls preserve this directory.
- **Infrastructure credentials only:** Leaf mTLS keys, certificates, and
  optional `.creds` are delivered over mTLS `ControlStream` and materialized
  atomically into mode-`0600` files inside a private mode-`0700` runtime
  directory. They are removed on graceful shutdown and are never stored in
  `platform.network_credential_secrets` or `platform.network_credential_rules`.
- **Fail-closed startup checks:** The `serviceradar-nats-leaf-addon` launcher
  refuses to start if:
  - client port `4222` or monitor port `8222` is already bound (emitting
    `port conflict on ... listener ... (stop legacy serviceradar-nats.service or choose another port)`),
  - `store_dir` resolves via symlink outside `/var/lib/serviceradar/addons/nats-leaf`, or
  - `store_dir` permissions are more permissive than `0750`.
- **Explicit storage bounds:** `addons/nats-leaf/config.schema.json` requires
  finite positive `jetstream_max_memory` and `jetstream_max_file` limits.

## Prerequisites

- Host `edge-site-01` (`192.0.2.10`) runs `serviceradar-agent` `>= 1.2.0` and
  shows **Online** in **Settings > Agents**.
- The target `nats-leaf` native add-on package (`linux/amd64` or
  `linux/arm64`) is imported and approved in **Settings > Agents > Add-ons**.
- You have `sudo` access on the edge host and `settings.edge.manage` permission
  in ServiceRadar (UI or API).
- You know the site's `edge_site_id` (for example
  `00000000-0000-4000-8000-000000000001`), `jetstream_domain` (`edge_site_01`),
  `server_name` (`nats-edge-site-01`), upstream leaf URL
  (`tls://nats-hub.example.internal:7422`), and desired finite JetStream limits.

## Pre-flight Checks

Run these checks before stopping the legacy service.

### 1. Check control-plane reachability and agent status

Confirm the base agent is running and connected to `agent-gateway` independently
of local NATS:

```bash
sudo systemctl status serviceradar-agent.service --no-pager
sudo journalctl -u serviceradar-agent.service -n 50 --no-pager
```

If you use `srctl` or host tooling as part of a migration checklist, verify the
same host preconditions below before assigning the `nats-leaf` add-on. (The
`nats-leaf` launcher enforces the same port and `store_dir` checks on startup.)

### 2. Inspect port usage (`4222` and `8222`)

Record which processes currently bind the client and monitoring ports:

```bash
sudo ss -ltnp '( sport = :4222 or sport = :8222 )'
```

Before migration, `nats-server` from `serviceradar-nats.service` normally holds
`4222` (and optionally `8222`). If an unexpected process holds either port,
stop or reconfigure it before migrating.

### 3. Check disk capacity and JetStream store size

Confirm the filesystem holding `/var/lib/serviceradar/addons/nats-leaf/jetstream`
has enough free space for both the copied store and the planned
`jetstream_max_file` ceiling (plus rollback backup headroom):

```bash
sudo du -sh /var/lib/nats/jetstream
df -h /var/lib/nats /var/lib/serviceradar
```

Verify that `/var/lib/serviceradar/addons/nats-leaf` is not a symlink if it
already exists:

```bash
ls -ld /var/lib/serviceradar /var/lib/serviceradar/addons /var/lib/serviceradar/addons/nats-leaf 2>/dev/null || true
```

## Migration Procedure

### Step 1: Create a timestamped backup

Create a consistent backup directory before stopping the legacy service:

```bash
export TS="$(date -u +%Y%m%dT%H%M%SZ)"
export BACKUP_DIR="/var/backups/serviceradar-nats-migration-${TS}"
sudo install -d -m 0700 -o root -g root "${BACKUP_DIR}"
sudo cp -a /etc/nats/nats-server.conf "${BACKUP_DIR}/nats-server.conf"
sudo cp -a /etc/serviceradar/jetstream-sizes.env "${BACKUP_DIR}/jetstream-sizes.env" 2>/dev/null || true
```

### Step 2: Stop and disable `serviceradar-nats.service`

Stopping `serviceradar-nats.service` flushes JetStream state, prevents concurrent
writes during the copy, and releases ports `4222` and `8222`:

```bash
sudo systemctl stop serviceradar-nats.service
sudo systemctl disable serviceradar-nats.service
sudo systemctl is-active serviceradar-nats.service || true
```

Confirm both ports are free (expect header line only, no listeners):

```bash
sudo ss -ltnp '( sport = :4222 or sport = :8222 )'
```

Now snapshot the stopped JetStream store into the backup directory so you have
an immutable rollback copy:

```bash
sudo cp -a /var/lib/nats/jetstream "${BACKUP_DIR}/jetstream"
```

### Step 3: Copy JetStream data to the add-on `store_dir`

Skip this step if you do not need to preserve existing local streams or KV
buckets (for example on a fresh host).

Create the persistent add-on state directory with mode `0750` owned by
`serviceradar:serviceradar`, copy the stopped store contents, and preserve
`/var/lib/nats/jetstream` untouched for rollback:

```bash
export LEGACY_STORE="/var/lib/nats/jetstream"
export ADDON_ROOT="/var/lib/serviceradar/addons/nats-leaf"
export ADDON_STORE="${ADDON_ROOT}/jetstream"

sudo install -d -m 0750 -o serviceradar -g serviceradar "${ADDON_ROOT}" "${ADDON_STORE}"
sudo cp -a "${LEGACY_STORE}/." "${ADDON_STORE}/"
sudo chown -R serviceradar:serviceradar "${ADDON_STORE}"
sudo find "${ADDON_STORE}" -type d -exec chmod 0750 {} +
```

On SELinux-enforcing systems (such as Oracle Linux 9 or RHEL 9), restore file
labels:

```bash
if command -v restorecon >/dev/null 2>&1; then
  sudo restorecon -R "${ADDON_ROOT}"
fi
```

Verify file count and SHA-256 parity between source and destination before
starting the add-on:

```bash
sudo sh -c 'cd "$1" && find . -type f | sort | wc -l' _ "${LEGACY_STORE}"
sudo sh -c 'cd "$1" && find . -type f | sort | wc -l' _ "${ADDON_STORE}"

sudo sh -c 'cd "$1" && find . -type f | sort | xargs -r sha256sum' _ "${LEGACY_STORE}" > /tmp/legacy-js.sha256
sudo sh -c 'cd "$1" && find . -type f | sort | xargs -r sha256sum' _ "${ADDON_STORE}" > /tmp/addon-js.sha256
diff -u /tmp/legacy-js.sha256 /tmp/addon-js.sha256
rm -f /tmp/legacy-js.sha256 /tmp/addon-js.sha256
```

Do not proceed if `diff` prints any differences.

Also confirm there are no symlinks inside `${ADDON_ROOT}` and that permissions
on `${ADDON_STORE}` are `0750` (not group-writable or world-accessible):

```bash
sudo find "${ADDON_ROOT}" -type l
stat -c '%a %U:%G %n' "${ADDON_ROOT}" "${ADDON_STORE}"
```

Expect zero symlink results and `750 serviceradar:serviceradar`.

### Step 4: Assign the `nats-leaf` native add-on

Assign an approved `nats-leaf` package to the host agent through **Settings >
Agents > Add-ons** (or via the authenticated native add-on HTTP API backed by
`addon_package_controller.ex` and `addon_fleet_controller.ex`). Do not use a
LiveView-only flow or hand-edit files under the agent staging tree.

Set `edge_site_id` on the assignment and supply valid configuration matching
`addons/nats-leaf/config.schema.json`. Example synthetic configuration payload:

```json
{
  "server_name": "nats-edge-site-01",
  "jetstream_domain": "edge_site_01",
  "local_listen": "127.0.0.1:4222",
  "monitor_listen": "127.0.0.1:8222",
  "store_dir": "/var/lib/serviceradar/addons/nats-leaf/jetstream",
  "upstream_url": "tls://nats-hub.example.internal:7422",
  "jetstream_max_memory": "512MiB",
  "jetstream_max_file": "10G",
  "lame_duck_duration": "30s",
  "lame_duck_grace_period": "5s"
}
```

### Step 5: Verify health, storage, and upstream link

#### 1. Check the edge-site HTTP API and UI

Query the edge-site API with a token holding `settings.edge.manage`:

```bash
curl -sf \
  -H "Authorization: Bearer ${SERVICERADAR_API_TOKEN}" \
  "https://serviceradar.example.internal/api/admin/edge-sites/00000000-0000-4000-8000-000000000001" \
  | jq .
```

Confirm the projected `nats-leaf` status fields:

- `jetstream_ready`: `true`
- `upstream_connected`: `true` (when WAN connectivity to the hub is up)
- `store_dir`: `"/var/lib/serviceradar/addons/nats-leaf/jetstream"`
- `file_store_bytes`, `memory_store_bytes`, and `store_dir_bytes`: populated

#### Expected behavior during a WAN partition

If the host loses WAN connectivity to `tls://nats-hub.example.internal:7422`
while local JetStream `/healthz?js-enabled-only=true` returns HTTP `200`, the
add-on intentionally keeps reporting local health as `running` with
`upstream_connected: false`. The UI displays:

```text
Running (Upstream Disconnected)
```

This separation prevents a transient WAN outage from triggering a local rollout
rollback loop that would interrupt collector buffering.

#### 2. Check loopback monitoring endpoints on the host

```bash
curl -sf "http://127.0.0.1:8222/healthz?js-enabled-only=true"
curl -sf "http://127.0.0.1:8222/leafz" | jq '{leafnodes, leafs}'
curl -sf "http://127.0.0.1:8222/varz" | jq '{server_name, jetstream: .jetstream.stats}'
```

Confirm the expected listeners belong to the add-on's child `nats-server`:

```bash
sudo ss -ltnp '( sport = :4222 or sport = :8222 )'
```

#### 3. Confirm mirrors, lease buckets, and collector reconnection

Verify sibling edge collectors (`gnmi-collector`, `flow-collector`,
`bmp-collector`, `trapd`, `log-collector`) reconnect to `tls://127.0.0.1:4222`
and that existing JetStream state (`KV_serviceradar-gnmi-desired`,
`KV_gnmi_block_leases`, and buffered streams such as `events` and `flows`) is
present under `/var/lib/serviceradar/addons/nats-leaf/jetstream`.

You can also query observed add-on health via SRQL:

```text
in:addon_statuses addon_id:nats-leaf sort:reported_at:desc limit:20
```

### Step 6: Remove the legacy OS package (after soak sign-off)

Keep `/var/lib/nats/jetstream` and `${BACKUP_DIR}` until the migrated host has
soaked and operators sign off. Then remove the retired OS package:

On Debian/Ubuntu:

```bash
sudo apt remove serviceradar-nats
```

On RHEL/Oracle Linux/Alma/Rocky:

```bash
sudo dnf remove serviceradar-nats
```

Only after confirming no rollback is needed, remove the legacy store copy and
backup directory:

```bash
sudo rm -rf /var/lib/nats/jetstream "${BACKUP_DIR}"
```

## Rollback Procedure

If migration verification fails and you need to return to legacy
`serviceradar-nats.service`:

1. Disable or remove the `nats-leaf` native add-on assignment for the agent in
   **Settings > Agents > Add-ons** (or via the native add-on HTTP API). The
   launcher performs a graceful lame-duck drain (`lame_duck_duration` plus
   `lame_duck_grace_period`), cleans its private runtime directory, leaves
   `/var/lib/serviceradar/addons/nats-leaf/jetstream` intact, and releases ports
   `4222` and `8222`.
2. Confirm ports `4222` and `8222` are free:

   ```bash
   sudo ss -ltnp '( sport = :4222 or sport = :8222 )'
   ```

3. If you want to carry forward messages buffered while the add-on ran, copy
   them back from `/var/lib/serviceradar/addons/nats-leaf/jetstream` into
   `/var/lib/nats/jetstream` (otherwise the untouched pre-migration
   `/var/lib/nats/jetstream` is already in place; if it was altered, restore
   from `${BACKUP_DIR}/jetstream`):

   ```bash
   sudo chown -R nats:serviceradar /var/lib/nats/jetstream
   sudo find /var/lib/nats/jetstream -type d -exec chmod 0750 {} +
   if command -v restorecon >/dev/null 2>&1; then
     sudo restorecon -R /var/lib/nats
   fi
   ```

4. Restore `/etc/nats/nats-server.conf` from `${BACKUP_DIR}/nats-server.conf`
   only if it was modified, then re-enable and start `serviceradar-nats.service`:

   ```bash
   sudo systemctl enable --now serviceradar-nats.service
   sudo systemctl status serviceradar-nats.service --no-pager
   ```

5. Verify `serviceradar-nats.service` is serving collectors and connected to the
   hub before closing the rollback.

## Troubleshooting

| Symptom | Cause | Action |
| --- | --- | --- |
| `port conflict on client listener 127.0.0.1:4222` or `monitor listener 127.0.0.1:8222` | Legacy `serviceradar-nats.service` or another process still holds the port. | Stop and disable the conflicting service (`ss -ltnp`), then retry. |
| `invalid store_dir: ... is outside allowed state root` or `must not contain symlinks` | `store_dir` is outside `/var/lib/serviceradar/addons/nats-leaf` or traverses a symlink. | Use `/var/lib/serviceradar/addons/nats-leaf/jetstream` as a real directory (no symlinks). |
| `invalid store_dir: ... permissions ... are too permissive` | Directory mode allows group write or world access. | Run `sudo chmod 0750 /var/lib/serviceradar/addons/nats-leaf/jetstream` and verify `serviceradar:serviceradar` ownership. |
| Candidate config rejected (`nats-server -t` failure) | Invalid config payload pushed via `Configure()`. | Previous running config remains active. Fix the invalid field in the add-on assignment and re-push. |
| UI shows `Running (Upstream Disconnected)` | Local JetStream is healthy, but upstream hub leaf link is down. | Check WAN reachability and firewall rules to `tls://nats-hub.example.internal:7422`, upstream TLS certs, and `/leafz`. Do not roll back a healthy local leaf during a WAN outage. |
| Local `nats-leaf` is crashed or stopped | Bad config, resource limit, or binary failure. | Fix the assignment or roll back via Edge Ops / native add-on API. `serviceradar-agent` keeps its `ControlStream` up without local NATS. |
