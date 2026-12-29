---
title: ServiceRadar CLI
---

For SPIRE compatibility and upgrade guidance, see [Migrating off SPIRE](./migrating-off-spire.md).

# ServiceRadar CLI

The `srctl` command-line tool bundles the day-to-day administrative
operations for a ServiceRadar deployment: hashing admin passwords, generating
certificates and JWT keys, managing edge onboarding packages, bootstrapping
NATS, and authenticating via device-code flow.

## Where the binary lives

The CLI ships as the **`serviceradar-cli`** package and installs the binary at
`/usr/local/bin/srctl`. In Kubernetes deployments it is available in
the ServiceRadar **tools pod**. On standalone hosts (core, gateway, agent), it
is installed alongside the service it administers.

> **Rename note:** the binary was renamed from `serviceradar-cli` to `srctl`.
> The DEB/RPM packages and tools/config-updater images also provide a
> `serviceradar-cli` compatibility symlink, which is deprecated and will be removed in a future release. Use `srctl` in new
> scripts and automation.

Examples in this page use `srctl` as the command name. The separate
[JavaScript CLI](https://github.com/carverauto/serviceradar/blob/staging/js/cli/README.md)
(`serviceradar-cli`, and `srcloud` on edge hosts) covers dashboards, plugins,
hosted-tenant edge onboarding and [Ansible maintenance](#ansible). The `capture` subcommand is not included; it
depends on the remote packet-capture session, RBAC, and audit support.

Run with no subcommand and no arguments to launch an interactive TUI; run with
`-help` for the built-in usage summary.

The standalone `serviceradar-config-updater` image runs
`srctl compose-update-config`. The command migrates legacy bootstrap secrets
from the shared certificate directory into the auth and admin directories,
including when the directories are on separate volumes. It validates the
restored admin credentials before replacing `core.json` atomically.

## `ansible`

`srctl ansible` forwards its arguments to the first `serviceradar-cli` on
`PATH`. Put the JavaScript CLI's bin directory ahead of the packaged
compatibility symlink. If the first match points back to `srctl`, the
command exits with installation instructions.
Check the path with `command -v serviceradar-cli` and inspect any symlink
before running the command.

See the [Ansible CLI walkthrough](https://github.com/carverauto/serviceradar/blob/staging/js/cli/README.md#review-and-run-ansible-maintenance)
for authentication, target previews, launches and weekly group delegations.

## Default mode: bcrypt password hashing

With no subcommand, the CLI generates a **bcrypt** hash, used for the admin
password in `core.json`. Bcrypt cost defaults to `12`.

```bash
# Hash a password passed as an argument
srctl mypassword

# Hash a password read from stdin
echo mypassword | srctl

# Launch the interactive TUI (no args, attached terminal)
srctl
```

When input is piped or an argument is supplied, the CLI runs non-interactively
and prints the hash. Feed the result into `update-config`.

## `update-config`

Writes a new admin password hash into `core.json`.

```bash
srctl update-config \
  -file /etc/serviceradar/core.json \
  -admin-hash '$2a$12$...'
```

| Flag | Description |
|------|-------------|
| `-file` | Path to the `core.json` config file. |
| `-admin-hash` | Bcrypt hash for the admin user. |

## `update-gateway`

Adds or removes service checks in `gateway.json`.

```bash
# Add a checker
srctl update-gateway -file /etc/serviceradar/gateway.json -type sysmon

# Remove a checker
srctl update-gateway -file /etc/serviceradar/gateway.json -action remove -type sysmon

# Enable all standard checkers
srctl update-gateway -file /etc/serviceradar/gateway.json -enable-all
```

| Flag | Description |
|------|-------------|
| `-file` | Path to `gateway.json`. |
| `-action` | `add` or `remove` (default `add`). |
| `-agent` | Agent name in `gateway.json` (default `local-agent`). |
| `-type` | Service type (e.g. `sysmon`, `snmp`). |
| `-name` | Service name (defaults to the service type). |
| `-details` | Service details, e.g. `IP:port` for gRPC checkers. |
| `-enable-all` | Enable all standard checkers. |

## `generate-tls`

Generates the mTLS certificate set used by ServiceRadar services.

```bash
srctl generate-tls -ip 192.168.1.10,10.0.0.5
srctl generate-tls --non-interactive          # uses 127.0.0.1
srctl generate-tls --add-ips -ip 10.0.0.5     # extend existing certs
```

| Flag | Description |
|------|-------------|
| `-ip` | Comma-separated IP addresses to include in the certificates. |
| `-cert-dir` | Output directory (default `/etc/serviceradar/certs`). |
| `-add-ips` | Add IPs to existing certificates instead of regenerating. |
| `-non-interactive` | Run unattended using `127.0.0.1`. |

## `generate-jwt-keys`

Generates an RS256 keypair for signing API JWTs and updates `core.json`.

| Flag | Description |
|------|-------------|
| `-file` | Path to `core.json` (default `/etc/serviceradar/config/core.json`). |
| `-kid` | Key ID embedded in the JWT header (auto-derived by default). |
| `-bits` | RSA key size in bits (default `2048`). |
| `-force` | Overwrite existing RS256 keys if present. |

## `enroll`

Enrolls an edge agent or collector against core using an onboarding token
(`edgepkg-v3` or `collectorpkg-v2`).

```bash
srctl enroll -token "<onboarding-token>"
```

| Flag | Description |
|------|-------------|
| `-token` | Enrollment token. |
| `-core-url` | Explicit HTTPS Core API base URL. When supplied, it overrides the URL embedded in the signed token; otherwise the embedded URL is used. |
| `-host-ip` | Override the detected host IP (agent enrollment). |
| `-config` | Agent config path (default `/etc/serviceradar/agent.json`). |
| `-config-dir` / `-config-file` | Collector destination directory and expected filename. Enrollment installs all configuration files in the bundle. |
| `-cert-dir` | Certificate directory (default `/etc/serviceradar/certs`). |
| `-creds-dir` | Collector credentials directory (default `/etc/serviceradar/creds`). |
| `-force` | Allow replacement of configuration, bundled certificates and keys, and collector NATS credentials. |
| `-ca-file` | CA bundle for verifying the core API TLS certificate. |

For native collectors, install the package first and run enrollment as root
so the `serviceradar` account owns the installed files. The log collector
package enables both inputs by default. Enrollment replaces `log-collector.toml`
with a launcher that enables only the selected input and installs its matching
`flowgger.toml` or `otel.toml`. Review and back up existing files before using
`--force` to replace package defaults.

If you specify `--config-file`, use the filename in the signed token or its
`log-collector.toml` launcher. For example, an OTEL package accepts `otel.toml`
and `log-collector.toml`. Selecting `flowgger.toml` fails before sending the
token, even with `--force`.

If the bundle omits certificates, provision `collector.pem`, `collector-key.pem`
and `ca-chain.pem` in the certificate directory first. Both `srctl` and the
update command in Settings report whether those files are present and nonempty
before the server redeems the single-use token. If a required file is missing
or empty, provision it and retry with the same token.

`srctl` also checks for local file conflicts. It installs `nats-collector.creds`
in the credentials directory and sets mode `0600` on it and any bundled private key.

For agents, see [Edge Agent Onboarding](./edge-agent-onboarding.md).

## `collector` -- gNMI pool provisioning, rendering, and enrollment

Provisions, renders, or enrolls collector bundles (including `gnmi` single-node,
`--replicas <N>`, and active-active `--ha-pair` pools against either `hub` or
`local-leaf` NATS topologies).

```bash
srctl collector create --collector-type gnmi --pool-id pool-east-01 --target-nats local-leaf --edge-site site-east --ha-pair --core-url https://serviceradar.example.com --api-key "<api-key>"
srctl collector render --collector-type gnmi --pool-id pool-hub-01 --target-nats hub --ha-pair --config-dir /etc/serviceradar --output env
srctl collector enroll --collector-type gnmi --pool-id pool-east-01 --target-nats local-leaf --edge-site site-east --core-url https://serviceradar.example.com --token "collectorpkg-v2:<token>"
```

| Subcommand | Purpose |
|------------|---------|
| `create` | Provision collector package(s) via `/api/admin/collectors` (requires `--api-key` or `--bearer`), emit `collectorpkg-v2` tokens, and optionally write `gnmi-collector.env` / `gnmi-collector.json` when `--config-dir` is specified. |
| `render` | Render `gnmi-collector.env` and `gnmi-collector.json` locally (`text`, `json`, or `env` output) without calling Core API. |
| `enroll` | Redeem a `collectorpkg-v2` `--token` and install pool configuration (or provision via `--api-key`/`--bearer` when `--token` is omitted). |

| Flag | Description |
|------|-------------|
| `--collector-type` | Collector type (`gnmi`, `gnmi-collector`, `flowgger`, `trapd`, `netflow`, `sflow`, `otel`, `falcosidekick`, `bmp`; default `gnmi`). |
| `--pool-id` | Collector pool identifier (defaults to `pool-hub-01` for `hub` or `pool-<edge-site>` for `local-leaf`). |
| `--replica-id` | Collector replica identifier (or prefix when `--replicas > 1`). |
| `--target-nats` | Target NATS topology: `hub` or `local-leaf` (default `hub`). |
| `--edge-site` | Edge site ID or slug (required when `--target-nats local-leaf`). |
| `--nats-url` | Explicit NATS server URL override. |
| `--ha-pair` | Emit an active-active 2-replica HA pair (shorthand for `--replicas 2`). |
| `--replicas` | Number of collector replicas in the pool (default `1`). |
| `--desired-bucket` | NATS KV desired-state bucket name (default `serviceradar-gnmi-desired`). |
| `--lease-bucket` | NATS KV 128-block lease bucket name (default `gnmi_block_leases`). |
| `--partition` | ServiceRadar partition identifier (default `default`). |
| `--config-dir` | Directory to write `gnmi-collector.env` / `gnmi-collector.json` bundles. |
| `--output` | Output format: `text`, `json`, or `env` (default `text`). |
| `--core-url` | Core API base URL. |
| `--api-key` / `--bearer` | API key or bearer auth for Core API calls. |
| `--token` | Collector enrollment token (`collectorpkg-v2`). |
| `--force` | Overwrite existing config, certificates, or keys. |
| `--ca-file` | CA bundle path for verifying the Core API TLS certificate. |

See [gNMI Streaming Telemetry](./gnmi.md) for deployment architecture and NATS KV lease details.

## `edge package` -- onboarding package management

The `edge package` command group manages onboarding packages issued by core.
These packages produce the tokens consumed by `enroll`.

```bash
srctl edge package create --label "site-a-gateway" --component-type gateway
srctl edge package list
srctl edge package show --id <package-id>
srctl edge package download --id <package-id> --download-token <token>
srctl edge package revoke --id <package-id>
srctl edge package token --id <package-id> --download-token <token>
srctl edge package mtls --label "macbook-01"
```

| Subcommand | Purpose |
|------------|---------|
| `create` | Issue a new onboarding package and emit the structured token. |
| `list` | List packages, with filters for status, component type, gateway, etc. |
| `show` | Display detailed information for a package. |
| `download` | Download onboarding artifacts as `tar.gz` or JSON. |
| `revoke` | Revoke an onboarding package. |
| `token` | Emit a signed `edgepkg-v3` token for an existing package. |
| `mtls` | Shorthand for `create` with `checker:sysmon-osx` and mTLS defaults. |

All `edge package` subcommands accept `--core-url`, `--api-key`/`--bearer` for
authentication, and `--output text|json`. Key flags for `create`:

| Flag | Description |
|------|-------------|
| `--label` | Display label for the package (required). |
| `--component-type` | `gateway`, `agent`, or `checker[:kind]` (default `gateway`). |
| `--component-id` | Optional component identifier override. |
| `--parent-type` / `--parent-id` | Parent component type and identifier. |
| `--gateway-id` | Gateway identifier override. |
| `--site` | Site/location note. |
| `--metadata-json` / `--metadata-file` | Metadata JSON payload. |
| `--join-ttl` / `--download-ttl` | Token TTLs (e.g. `30m`, `24h`). |
| `--checker-kind` / `--checker-config-json` | Checker kind and config (for `component-type checker`). |
| `--datasvc-endpoint` | Datasvc/KV gRPC endpoint override. |

> The hyphenated aliases `edge-package-download`, `edge-package-token`, and
> `edge-package-revoke` are equivalent to the corresponding `edge package`
> subcommands and are kept for backward compatibility.

## `nats-bootstrap`

Bootstraps NATS for a deployment: generates the operator, accounts, and creds
files used by ServiceRadar's messaging layer.

```bash
srctl nats-bootstrap --token "<platform-bootstrap-token>"
srctl nats-bootstrap --local            # offline, no core API
srctl nats-bootstrap --verify --config /etc/nats/nats.conf
```

| Flag | Description |
|------|-------------|
| `-core-url` | Core base URL. |
| `-api-key` / `-bearer` / `-token` | Authentication and platform bootstrap token. |
| `-output-dir` | Where to write NATS config files (default `/etc/nats`). |
| `-operator-name` | NATS operator name (default `serviceradar`). |
| `-import-operator-seed` | Import an existing operator seed instead of generating one. |
| `-local` | Generate the operator and accounts offline. The platform account uses canonical ServiceRadar subjects without namespace rewrites. |
| `-jetstream` / `-jetstream-dir` | Enable JetStream and set its storage directory. |
| `-tls-cert` / `-tls-key` / `-tls-ca` / `-no-tls` | TLS settings for the NATS server. |
| `-verify` / `-config` | Verify an existing NATS bootstrap against a `nats.conf`. |
| `-output` | Output format: `text` or `json`. |

## `nats-account-limits`

Re-issues the platform NATS account JWT with the JetStream quota of the loaded
sizing profile (`SERVICERADAR_NATS_MAX_FILE_STORE`), so an install bootstrapped
with the fixed default quota converges. The account key is unchanged, so
existing credentials stay valid. It does nothing when the variable is unset or
the account already carries the quota, and it reports a missing operator seed
or account instead of failing, so it never blocks NATS from starting. The
Docker Compose stack runs it as the one-shot `nats-account-limits` service.

```bash
srctl nats-account-limits --creds-dir /etc/serviceradar/creds
```

| Flag | Description |
|------|-------------|
| `-creds-dir` | Directory holding `operator.seed` and the `jwt/` account JWTs written by `nats-bootstrap` (default `/etc/serviceradar/creds`). |
| `-account` | Account whose JetStream quota follows the profile (default `platform`). |

## `admin nats`

Inspects and manages NATS state through the core API.

```bash
srctl admin nats status
srctl admin nats accounts
srctl admin nats generate-bootstrap-token
```

| Subcommand | Purpose |
|------------|---------|
| `status` | Show the current NATS bootstrap status. |
| `accounts` | List NATS accounts. |
| `generate-bootstrap-token` | Generate a platform bootstrap token for `nats-bootstrap`. |

These subcommands accept `--core-url` and `--api-key`/`--bearer` for
authentication, and support `--output json`.

## `auth` -- device-code login

Authenticates against a ServiceRadar instance with the device-code flow
(RFC 8628) and stores the issued JWT in the shared JS CLI credential store.
Existing Go administrative commands still require their explicit authentication
flags; they do not automatically read this store.

Only the first approval or denial before the code expires counts. If a
browser tab says the request is no longer pending, check the CLI for the
result.

The server consumes an approved device code before issuing a token. A second
exchange returns HTTP 400 `invalid_grant` and the CLI stops polling. Run
`auth login` again if you see this error, token issuance fails, or the CLI
loses the response. In the last case, the unused session remains under
**Settings -> CLI Sessions** until you revoke it or it expires.

On Unix, the token lives at `$XDG_CONFIG_HOME/serviceradar/credentials.json`
when `XDG_CONFIG_HOME` is set, otherwise at
`~/.config/serviceradar/credentials.json`. The file has mode `0600`; newly
created credential directories have mode `0700`. Writes refuse an existing
group- or world-writable credential directory. On Windows, the path is
`%APPDATA%\serviceradar\credentials.json`, falling back to
`serviceradar\credentials.json` under the user home when `APPDATA` is unset;
Unix permission guarantees do not apply.

```bash
# Log in (opens the verification URL in a browser)
srctl auth login --instance https://serviceradar.example.com

# Log in without opening a browser (copy the printed URL by hand)
srctl auth login --instance https://serviceradar.example.com --no-browser

# Show stored logins (tokens are never printed)
srctl auth status

# Remove a stored login
srctl auth logout --instance https://serviceradar.example.com
```

| Subcommand | Purpose |
|------------|---------|
| `login` | Run the device-code flow and store the JWT. |
| `status` | Show instance, user, and timestamps for stored logins. |
| `logout` | Remove a stored login. |
| `bcrypt-gen` | Print a bcrypt hash of `--password` (used by the Helm secret generator). |

`--instance` must be an absolute `http(s)` URL and is stored verbatim (minus
trailing slashes), so the key matches the one the JS CLI writes.

`login` accepts `--scope` (default `dashboard.publish`) and `--no-browser`.
`status` and `logout` accept an optional `--instance` filter; without it,
`logout` removes the only stored login and refuses when several are stored.
