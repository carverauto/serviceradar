---
title: Edge Agent Onboarding
---

# Edge Agent Onboarding

Edge onboarding is intentionally simple:

1. Install `serviceradar-agent` on the host (RPM/DEB from the [releases page](https://github.com/carverauto/serviceradar/releases)).
2. In the UI, create an agent package.
3. Copy/paste the enroll command on the host.

That is it. The agent enrolls, receives config, and starts streaming results.

## Prereqs

- You can reach the public web UI/API origin for your deployment over HTTPS.
- The host can reach the public `agent-gateway` gRPC endpoint on TCP `50052`
  (outbound). This may be a different hostname or IP from the web UI.
- You have `sudo` on the host.
- For Helm deployments, configure the public web and agent-gateway endpoints
  before creating an onboarding package. A common deployment uses separate DNS
  names and a dedicated agent-gateway `LoadBalancer`:

  ```yaml
  webNg:
    host: serviceradar.example.com
    publicUrl: https://serviceradar.example.com
    gatewayAddress: agent-gateway.example.com:50052

  agentGateway:
    publicHostname: agent-gateway.example.com
    service:
      type: LoadBalancer
      annotations:
        external-dns.alpha.kubernetes.io/hostname: agent-gateway.example.com.
  ```

  `webNg.host` is Phoenix's public host and `webNg.publicUrl` is the bare HTTPS
  origin used by generated install commands and signed tokens. The CLI uses it
  only to download the onboarding bundle. `webNg.gatewayAddress` is the
  externally reachable `host:port` written into that bundle as `gateway_addr`;
  the installed agent uses it for its long-lived mTLS gRPC connection.

  `agentGateway.publicHostname` should match the gateway DNS name and is used
  for the public artifact endpoint on TCP `50053`. The bundle verifies the
  gateway using the hostname from `webNg.gatewayAddress`, so the certificate
  presented by the gateway must cover that name. Changing the name can require
  certificate reissuance. Do not set any of these public values to a Kubernetes
  Service name.

  The agent-gateway can instead share a Gateway API data-plane address, but
  enabling the web `HTTPRoute` alone does not expose gRPC. The parent Gateway
  must have TCP listeners for `50052` and, when enabled, `50053`; then configure
  `gatewayApi.agentGateway.enabled` and the matching `parentRefs`. See
  [Helm Deployment and Configuration](./helm-configuration.md#public-web-and-edge-agent-endpoints).

## 1. Install The Agent (RPM/DEB)

Download the latest `serviceradar-agent` package from the ServiceRadar releases page and install it on the target host:

- Releases: [github.com/carverauto/serviceradar/releases](https://github.com/carverauto/serviceradar/releases)
- Debian/Ubuntu: install the `.deb`
- RHEL/Alma/Rocky: install the `.rpm`

For the full hosted onboarding path (SSO, collectors, RBAC, and day-2 ops), see the
[Cloud Quickstart](./cloud-quickstart.md).

After install, confirm the CLI exists:

```bash
/usr/local/bin/srctl --help
```

## 2. Create An Agent Package (UI)

In the web UI:

1. Go to **Settings -> Agent Deploy** (`/settings/agents/deploy`)
2. Click **Create Agent Package** (opens edge package creation)
3. Fill in the required fields (gateway, agent ID/label, etc.)
4. Submit and copy the edgepkg token from the success modal

Under **Advanced options**, set **Partition** and optionally **Host IP**.
Both values remain in the form during validation and are saved with the package.
Leading and trailing whitespace is removed on submission. An empty or
whitespace-only partition uses `default`; an empty or whitespace-only host IP
leaves address detection to enrollment.

The enroll command looks like:

```bash
sudo /usr/local/bin/srctl enroll --core-url https://<SERVICERADAR_HOST> --token edgepkg-v3:<token>
```

## 3. Enroll The Host

On the host where you installed the agent, paste the enroll command from the UI:

```bash
sudo /usr/local/bin/srctl enroll --core-url https://<SERVICERADAR_HOST> --token edgepkg-v3:<token>
```

Notes:

- Treat the token as a secret (it grants enrollment).
- Enrollment **automates agent identity and mTLS** -- you do not generate or
  distribute certificates by hand for standard Cloud or chart-managed installs.
- Bundle/package download tokens are accepted only in explicit request headers or POST bodies, never in URL query strings.
- Enrollment requires verified HTTPS. `srctl enroll` no longer supports an insecure TLS bypass.
- Newly issued agent enrollment tokens use the signed `edgepkg-v3` format.
  Signed `edgepkg-v2` tokens remain accepted for upgrade compatibility.
- The signed token embeds the deployment's public API origin. When
  `--core-url` is supplied, the explicit CLI value overrides the embedded
  origin after the same HTTPS validation. This lets an operator recover from a
  token minted with a stale hostname; create a new package after correcting the
  deployment value.
- `--core-url` does **not** override the agent's gRPC destination. The downloaded
  bundle supplies `gateway_addr`, which comes from `webNg.gatewayAddress` in a
  Helm deployment. Correct that deployment value and issue a new package if the
  agent is dialing the web hostname on `50052` or another unreachable endpoint.
- `srctl` trims surrounding whitespace from `--config` and resolves relative
  paths from the working directory before checking or replacing files.
- Before sending the token, `srctl` probes the agent configuration directory,
  its `host-trust` subdirectory, directories containing legacy NATS credentials
  and the configured certificate directory for write access. It skips missing
  legacy credentials but stops if it cannot inspect a credential path or
  the path names a directory.
  Omitting `--cert-dir` uses the platform default. If you explicitly pass
  `--cert-dir=""`, `srctl` checks `/etc/serviceradar/certs` before download
  and any different directory selected by the package afterward.
  It checks the nearest existing parent of each missing directory. To create
  a backup, `srctl` also needs write access to the parent of the certificate
  directory (by default, `/etc/serviceradar` on Linux).
- On Unix, when running as root with a custom `--config` directory, make
  sure the directory is root-owned and neither group-writable nor
  world-writable. The configuration and `host-trust` directories cannot
  be symlinks.
- If you need to re-enroll, generate a new agent package to get a fresh token.
  Even with `--force`, `srctl` first copies any existing `component.pem`,
  `component-key.pem` and `ca-chain.pem` to a timestamped directory alongside
  the certificate directory. If the copy fails, the agent configuration and
  legacy NATS credentials stay in place. After the snapshot succeeds, `srctl`
  moves the legacy credentials and then the configuration to timestamped backups.
  The CA chain stays in place until replacement. Collector certificates and
  credentials stay in their original locations.
  Re-enrollment is also how an existing packaged Linux host publishes host-trust
  for managed installation. The layout is in
  [Managed component certificates](https://github.com/carverauto/serviceradar/blob/staging/docs/managed-component-certificates.md).

If enrollment tries to resolve `serviceradar-web-ng`, the token was minted with
an internal endpoint. Set `webNg.publicUrl` correctly and issue a new package,
or use `--core-url https://<PUBLIC_HOST>` as a temporary override.

If enrollment succeeds but the agent later times out connecting to
`<WEB_HOST>:50052`, the web URL is no longer the problem. Verify the
`gateway_addr` in `/etc/serviceradar/agent.json`, confirm it names the actual
agent-gateway L4 endpoint, and test TCP reachability to port `50052`. A web-only
Gateway normally exposes `80`/`443`, not the agent-gateway ports.

## 4. Verify

In the UI:

- Go to **Settings -> Agents**
- Confirm the agent shows **Online** and its last-seen timestamp is updating.

On the host:

- Check the agent service logs (systemd) and confirm it connects to `agent-gateway`.

## Certificate lifetime and expiry alerts

New edge leaf certificates default to 90 days, with supported requested lifetimes
of 7 through 365 days. The shared `ServiceRadar.Edge.CertificateLifetimePolicy`
validates issuance options; `allow_short_test_lifetime: true` permits positive
lifetimes below the minimum for explicit tests, without bypassing the maximum.
Gateway issuance above the default also requires an admin or system actor in `long_ttl_approved_by`.
Changing issuance options does not extend certificates already installed.

To change the default for a deployment, set `AGENT_CERT_VALIDITY_DAYS` to the same
integer from 7 to 365 on core-elx, web-ng, and the agent-gateway. With Helm, set
`certs.agentValidityDays`, which reaches all three. Each service refuses to start
when the value is not an integer in that range.

The **Create agent package** form pre-fills **Certificate validity (days)** with
the deployment default. You can enter another value from 7 to 365 for that
package; a value above the default needs an administrator. After the package is
created, the page shows when the issued certificate expires.

The gateway records the peer certificate's validity, serial, and SHA-256
fingerprint during Hello and heartbeats. A change from a previously recorded
serial or fingerprint records the time the replacement was observed. Agents
that have not reported certificate metadata can have empty certificate fields.
See [SRQL agent certificate fields](./srql-language-reference.md#agent-certificate-fields)
for queries to locate expiring agents.

The expiry monitor runs every 15 minutes by default (core application setting
`ServiceRadar.Infrastructure.AgentCertExpiryMonitor`, `reschedule_seconds`).
It evaluates non-superseded agents with a recorded expiration:

- More than 7 days and at most 14 days remaining: warning.
- At most 7 days remaining, including already expired: critical.
- More than 14 days remaining after replacement: active expiry alerts resolve.
- Superseded agent identities: active expiry alerts resolve.

### Automatic leaf certificate renewal

Renewal-capable agents connected to a renewal-capable gateway renew over the
existing mTLS connection without a process restart. Renewal starts at two-thirds
of the current leaf lifetime plus random delay of up to 5% of that lifetime,
capped at six hours. A certificate already past that target is renewed as soon
as the agent connects. Failed attempts retry after 1, 2, 5, and 15 minutes, then
hourly; near expiry the delay is shortened to stay inside the remaining lifetime.

The agent generates a new key, persists the returned certificate, hot-reloads
its TLS credentials, and reconnects with Hello. Keep `component-bundle.pem` in
the certificate directory: this private-key-bearing recovery file has mode
`0600` and lets startup repair an incomplete certificate/key replacement.
Renewal rotates the leaf certificate, not the deployment CA.

The predecessor remains usable until the successor completes Hello, so a lost
renewal response does not immediately strand the agent. Retirement currently
uses the gateway's in-memory registry; it is lost on gateway restart and is not
shared across replicas. Durable cluster-wide revocation remains pending.

Expired or revoked certificates cannot renew. Upgrade older agents before
expiry; if renewal is no longer possible, generate a fresh onboarding package
and re-enroll. Local expiry diagnostics report
`local mTLS client certificate expired (notAfter=..., serial=...); re-enroll required`.
Renewal failures are logged; dedicated renewal-failure alerts remain pending.
Gateway certificate rejections log
`Edge mTLS peer certificate rejected` with a normalized reason such as
`certificate_expired`, `unknown_ca`, or `bad_cert`, and peer subject, issuer,
serial, and expiration when available.

## Next: Turn On Collection

Onboarding just gets the agent connected. The next step is enabling the collection features you want (all via the UI).

### Host Metrics (Sysmon)

Sysmon profiles control host metrics collection from enrolled agents.

1. Go to **Settings -> Host Health** (`/settings/sysmon`)
2. Create a baseline profile (example: "Default Host Metrics")
3. Set **Target Query** to apply broadly, for example:
   - `in:devices` (apply to all devices)
   - `in:devices tags.role:server` (only servers)
4. Save

Agents fetch updated profiles via `GetConfig` and start publishing host metrics.

See: [Sysmon Profiles](./sysmon-profiles.md)

### Visibility Profiles (passive fingerprint / capture)

Visibility profiles control what enrolled host agents capture and fingerprint.
They are not sweep profiles: sweeps scan CIDRs; visibility profiles watch
traffic already crossing an allowlisted NIC.

1. Assign the **netprobe** add-on to the host agent
   (**Settings -> Agents -> Add-ons**). See [Host Network Visibility](./netprobe.md).
2. Go to **Settings -> Network Services -> Visibility Profiles**
   (`/settings/networks/visibility-profiles`)
3. Create a profile: name, capture interface (exact kernel NIC name), SRQL
   target (blank means `in:devices`), and only the fingerprint / DPI
   capabilities you need. Attributed flows come from the netprobe assignment,
   not from this profile.
4. Enable the profile after targeting is narrow enough.

See: [Visibility Profiles](./visibility-profiles.md)

### Network Sweeps (Availability + Discovery Seeds)

Sweep groups schedule scans against device inventories and static targets.

1. Go to **Settings -> Networks**
2. Create a **Scanner Profile** (ports, timeouts, concurrency)
3. Create a **Sweep Group** and choose:
   - target criteria (inventory match)
   - static targets (CIDRs / IPs / ranges)
   - schedule
4. Enable the group

See: [Network Sweeps](./network-sweeps.md)

### SNMP Polling

SNMP profiles configure embedded agent SNMP polling.

1. Go to **Settings -> SNMP Profiles**
2. Create a profile and set a **Target Query** (SRQL) to select devices
3. Add targets/credentials and enable polling

See: [SNMP Ingest Guide](./snmp.md)

### gNMI Streaming Collector Pools (`local-leaf` / `hub`)

Unlike embedded SNMP polling, high-frequency gNMI streaming runs in the
dedicated `serviceradar-gnmi-collector` daemon enrolled into a `hub` or site
`local-leaf` pool (single collector or HA pair):

1. Create a collector package (or 2-replica HA pair) for `gnmi`
   (`ManagedComponent` type `gnmi-collector`, `CollectorPackage` `:gnmi`) via
   `srctl collector create` (use `--target-nats hub` without `--edge-site` for
   central hub pools):

   ```bash
   srctl collector create \
     --collector-type gnmi \
     --pool-id "pool-east-01" \
     --target-nats local-leaf \
     --edge-site "site-east" \
     --ha-pair \
     --core-url https://<SERVICERADAR_HOST> \
     --api-key "<api-key>"
   ```

2. Enroll each replica host with `srctl enroll --core-url https://<SERVICERADAR_HOST> --token "collectorpkg-v2:<token>"`
   (or `srctl collector enroll --collector-type gnmi --pool-id "pool-east-01" --target-nats local-leaf --edge-site "site-east" --core-url https://<SERVICERADAR_HOST> --token "collectorpkg-v2:<token>"`
   to also write `gnmi-collector.env` and `gnmi-collector.json`).
   Collectors on a `local-leaf` site read desired targets from a local
   JetStream mirror of `KV_serviceradar-gnmi-desired`, coordinate 128-block
   leases locally in `KV_gnmi_block_leases`, and redeem device credentials into
   RAM only via `serviceradar.control.gnmi.credentials.redeem`.
3. Configure credentials and a gNMI profile under **Settings -> Networks ->
   gNMI** (`/settings/networks/gnmi`).

See: [gNMI Streaming Telemetry](./gnmi.md) and [ServiceRadar CLI](./cli-reference.md)

### Discovery / Mapper

Discovery runs inside `serviceradar-agent` and is configured from the UI.

1. Go to **Settings -> Networks -> Discovery**
2. Create/enable discovery jobs
3. Verify interfaces and topology are flowing into inventory and the graph

See: [Discovery Guide](./discovery.md)

### Notification Delivery From This Site (Edge Route)

An enrolled agent can also be the thing that **delivers** a notification, for a
destination that is only reachable from inside this network - an internal
ticketing system, an on-premises chat server, an SMS gateway on a private
segment. That is the `edge_agent` execution route on a notification channel.

1. Import and approve a Wasm plugin package whose manifest declares a
   `notifications:` block and requests the `notify:v1` capability.
2. Assign that package to this agent. The assignment's narrowed capability set
   must still include `notify:v1`; the agent checks it, so denying it on either
   the approval or the assignment stops delivery.
3. Create a notification provider bound to the package and one declared notifier
   key, then a channel on the `edge_agent` route naming this agent.

Three things to know before you route a page through an edge agent:

- **The edge route is for unreachable destinations only.** Everything reachable
  from the platform should stay on the control plane, which is the default.
- **The command path is at-most-once with no store-and-forward.** If the agent
  has no live control session when a notification is dispatched, the command is
  refused and nothing re-drains it on reconnect. An escalation policy whose only
  reachable channel is an edge agent therefore **cannot deliver the page that
  says this site went dark** - the platform detects the outage, and the agent it
  would have paged through went dark with it. Always give an edge-routed channel
  a control-plane fallback.
- **Slack and Discord incoming webhooks cannot run on the edge route**, because
  their webhook URL carries the secret in the path and no credential-injection
  mode rewrites a path. Use the bot-token mode for those destinations; it works
  on either route.

See: [Notification Plugins (Wasm)](./notification-plugin-authoring.md) and
[Notifications](./notifications.md#execution-route-control-plane-vs-edge-agent)

## Native collector enrollment

Both online (`--token`) and extracted (`--collector-bundle`) collector
enrollment paths check destinations before reading the bundle. `srctl` probes
each existing configuration, credential and certificate directory with a
temporary file. For a missing directory, it probes the nearest existing parent.

On packaged Unix installations, running `srctl` as root also checks that
`serviceradar` can traverse each path, including intermediate symlink targets.
The check accounts for supplementary groups. For missing directories,
`srctl` tests group access with a temporary directory. It assigns the service
group and mode `0750` to newly created directories only.

If the bundle omits certificates, provision `collector.pem`, `collector-key.pem`
and `ca-chain.pem` first. All three must be nonempty and readable by `srctl`
and the collector service account. They can stay on a read-only mount even
when you use `--force` to replace configuration. If the bundle includes
certificates, the directory must be writable.

With `--token`, `srctl` checks local destinations before sending the token.
If the host certificates are complete but the directory is read-only,
`srctl` asks Core to refuse replacement even with `--force`. You can correct
a local preflight failure or a certificate conflict reported by Core and
retry with the same token.

Both paths resolve relative `--config-dir`, `--cert-dir` and `--creds-dir` values
from the working directory where you run `srctl`. The installed configuration
and launcher use absolute paths for the selected input, certificates, key,
CA chain and credentials. Even with `--force`, a file blocking a destination
directory or a directory occupying a target filename stops online enrollment
before `srctl` sends the token.

`srctl` installs the bundle's `creds/nats.creds` as `nats-collector.creds` in
the credentials directory, leaving the agent's credentials untouched.
The collector credentials and any bundled private key have mode `0600`.

After reading the bundle and applying directory overrides, `srctl` validates
the rewritten settings and launcher before publishing any files, checking that
the case-sensitive setting below points to the exact absolute path of
`nats-collector.creds`. Because bundle contents are checked after download,
an invalid bundle can consume a single-use `--token` (offline
`--collector-bundle` installation does not redeem a token).

| File | Required setting |
|------|------------------|
| `flow-collector.json` or `trapd.json` | Top-level `nats_creds_file` |
| `flowgger.toml` | `nats_creds_file` under `[output]` |
| `otel.toml` | `creds_file` under `[nats]` |
| `log-collector.toml` | `creds_file` under `[rules.nats]` unless the OTEL launcher omits rules |

Each JSON file must have a single top-level `nats_creds_file` setting.
If a setting still selects the shared `nats.creds`, generate a new collector
package.

For log collectors, `srctl` installs `log-collector.toml` and the selected
input file (`flowgger.toml` or `otel.toml`). The launcher must enable the
selected input and explicitly disable the other because both default to
enabled. The selected input's `config_file` must match the installed absolute
path after rewriting.
Omitting it selects the default path under `/etc/serviceradar`.
