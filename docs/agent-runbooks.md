# Agent Operational Runbooks

Step-by-step operational procedures extracted from the repo-root `AGENTS.md`,
which must stay under a 40k-character context budget. `AGENTS.md` keeps the
rules and the build/test entry points; this file keeps the long command
sequences. This page is intentionally NOT part of the published Docusaurus
site under `docs/docs/` -- it is operator/agent tooling, not product
documentation.

Related runbooks in this directory:

- [Managed component certificates](managed-component-certificates.md): enrollment,
  durable rotation, signed policy distribution, and receiver-proof boundaries.

- [Isolated archive storage](archive-init-storage.md): infrastructure file
  custody and private HTTPS deployment for one init or media authority. The
  protocol contracts are the VMS docs that page links.
- [Atlas server scale acceptance](topology-bitmap-scale-acceptance.md): the
  opt-in hosted scratch-database workload for two publishers and 100 real
  WebSocket views, with database, memory and recovery measurement procedures.
  The compact acceptance run passed at commit 1887ee528e and sparse failed
  there; combined acceptance remains pending until both pass on a revised
  commit.
- [NATS JetStream sizing profiles](nats-jetstream-profile-runbook.md): the
  chart's render-time JetStream budget, moving a live install to a larger
  `nats.jetstream.profile` (PVC expansion), and reclaiming a collector-owned
  stream for EventWriter.
- [Edge record audit and security quarantine](edge-record-quarantine-runbook.md):
  the two non-authoritative edge-record streams, the security-quarantine
  inspection log, and the `nats stream get` path.
- [Edge record dead-letter](edge-record-dead-letter-runbook.md): records whose
  projection kept failing, their failure headers, the alerts, replay and purge.

## Demo Namespace Helm Refresh

Use the [demo rollout procedure](../.agents/skills/demo-local-rollout/SKILL.md)
for a signed test build. Check the cluster context, the deployed images and
the current revision of `demo/prod-release` before starting. The
[signed test build handoff](RELEASE_PUBLISHING.md#signed-test-builds-before-a-release)
describes which digests to change, the sole exception for advancing an older
effective `core.migrations.expectedVersion` guard (from an existing pin, the
deployment branch's chart default, or that branch's newest migration), running `scripts/preflight-demo-pin.py`,
and how to verify the rollout.

Keep the `values-demo.yaml` overlay and the existing chart version. The overlay
inherits defaults from `values.yaml` and carries the gateway's DNS annotation.
Argo applies the deployment branch automatically. Do not run a workstation
build, sign images locally, copy tags, run a Helm upgrade or patch the live
Application for this rollout.

### Fast path for web-ng changes

Use the [web-ng fast path](../.agents/skills/demo-local-rollout/SKILL.md#2-dispatch-the-publish-and-wait)
for changes confined to web-ng.

## Docker Compose Refresh

- Build and publish release artifacts from the current commit: `make build` then `make push_all`.
- Capture the tag for compose: `git rev-parse HEAD` and use `APP_TAG=sha-<sha>`.
- Pull fresh images: `APP_TAG=sha-<sha> docker compose pull`.
- Restart the stack: `APP_TAG=sha-<sha> docker compose up -d --force-recreate`.
- Verify: `docker compose ps` (one-shot jobs like cert-generator/config-updater exit once finished).

## Local Development with Docker CNPG

Use this quick playbook when running `mix phx.server` locally and connecting to the CNPG instance in Docker on the same machine. This is the fastest iteration loop for testing changes. It is for running the dev server only; database-backed tests use the `srql-fixtures` CNPG, never this instance (see the SRQL Fixture Integration Tests section of `AGENTS.md`).

### 1. Ensure Docker Compose is Running

Make sure CNPG is accessible on port 5455:

```bash
cd docker/compose
APP_TAG=sha-<commit> docker compose up -d cnpg
```

### 2. Copy Client Certs to a Local Directory (one-time setup)

```bash
mkdir -p .local-dev-certs
sudo cp /var/lib/docker/volumes/serviceradar_cert-data/_data/{root.pem,workstation.pem,workstation-key.pem} .local-dev-certs/
sudo chown -R $USER:$USER .local-dev-certs
```

Note: `.local-dev-certs/` is already in `.gitignore`.

### 3. Run Phoenix Locally

```bash
cd elixir/web-ng
CNPG_HOST=localhost CNPG_PORT=5455 CNPG_SSL_MODE=verify-full \
  CNPG_CERT_DIR=/home/<user>/serviceradar/.local-dev-certs \
  CNPG_TLS_SERVER_NAME=cnpg \
  mix phx.server
```

Or for local testing without network:

```bash
CNPG_HOST=localhost CNPG_PORT=5455 CNPG_SSL_MODE=verify-full \
  CNPG_CERT_DIR=$PWD/../.local-dev-certs CNPG_TLS_SERVER_NAME=cnpg \
  mix phx.server
```

### 4. Access the App

- Web UI: http://localhost:4000
- Dev Mailbox: http://localhost:4000/dev/mailbox (for testing auth emails)
- Live Dashboard: http://localhost:4000/dev/dashboard

The `/dev` pages need a signed-in administrator (`settings.rbac.manage`). Docker Compose
leaves them off; set `SERVICERADAR_DEV_ROUTES=true` in `.env` to turn them on.

### Troubleshooting

- **Port 4000 already in use**: Kill any stale beam processes with `pkill -f beam.smp`
- **binary_to_existing_atom error**: Ensure you've run `mix compile --force` after updates

## Web-NG Dashboard Visual Testing Loop

Use this when iterating on screenshot-driven dashboard or shell design work in `elixir/web-ng/`.

1. Keep the reference image in a local ignored path such as `tmp/dashboard-reference.png`. Do not commit screenshot references unless explicitly requested.
2. Build static assets after JS/CSS changes:

```bash
cd elixir/web-ng/assets
sfw npm run build:js
sfw npm run build:css
```

3. Start Phoenix locally with noisy background services disabled for visual testing when you need to exercise the real LiveView route:

```bash
cd elixir/web-ng
DATASVC_ENABLED=false SERVICE_HEARTBEAT_ENABLED=false SERVICERADAR_WEB_NG_OBAN_ENABLED=false \
  SERVICERADAR_GOD_VIEW_RUNTIME_GRAPH_AUTO_REFRESH=false \
  CNPG_HOST=localhost CNPG_PORT=5455 CNPG_USERNAME=serviceradar CNPG_PASSWORD=serviceradar \
  CNPG_DATABASE=serviceradar_web_ng_dev CNPG_SSL_MODE=disable \
  PHX_HOST=localhost SERVICERADAR_DEV_ROUTES=true mix phx.server
```

When pointing this loop at the Kubernetes `demo` CNPG instance, use the `$demo-cnpg-local-web-ng` skill instead of hand-rolled port-forwards:

```bash
.agents/skills/demo-cnpg-local-web-ng/scripts/start-local-web-ng.sh
```

The skill/script reads `demo/serviceradar-db-credentials`, tries the GitOps-managed `demo/cnpg-rw-internal-lb` VIP (`192.168.6.82:5432`), then falls back to the current CNPG primary node's NodePort paths such as `10.0.2.11:32040` and `10.0.2.11:30455`. If the `192.168.6.82` VIP fails but NodePort works, treat it as a routing/L2 issue outside web-ng/CNPG. Keep the permanent Kubernetes objects in GitOps (`gitops/k8s/demo-cnpg-internal-access/`), not as one-off live changes.

If the local CNPG requires TLS, use the standard cert-backed command from the Local Development with Docker CNPG section instead. A repeated `Unknown CA` error means the cert bundle does not match the CNPG server; refresh the local certs before relying on the LiveView route. If Phoenix or CNPG is not needed for the current visual pass, create a temporary ignored harness under `tmp/` that loads `elixir/web-ng/priv/static/assets/css/app.css` and mirrors the rendered dashboard HTML.

4. Capture browser screenshots with Playwright or Chromium against `http://localhost:4000/dashboard` after logging in. Use desktop and mobile viewports and compare against the reference:

```bash
npx playwright install chromium
npx playwright screenshot --viewport-size=1680,945 http://localhost:4000/dashboard tmp/dashboard-desktop.png
npx playwright screenshot --viewport-size=390,844 http://localhost:4000/dashboard tmp/dashboard-mobile.png
```

If using the ignored Playwright harness under `tmp/playwright-harness/`, run the repo-root spec with `NODE_PATH` so `@playwright/test` resolves from that harness:

```bash
NODE_PATH=$PWD/tmp/playwright-harness/node_modules \
  DASHBOARD_PREVIEW_EMAIL=root@localhost \
  DASHBOARD_PREVIEW_PASSWORD_FILE=tmp/demo-cnpg/dashboard-password \
  tmp/playwright-harness/node_modules/.bin/playwright test tmp/live-dashboard.spec.js --reporter=line --timeout=120000
```

For a temporary local harness, capture the file URL instead:

```bash
npx playwright screenshot --viewport-size=1680,945 file://$PWD/tmp/dashboard-visual-harness.html tmp/dashboard-desktop.png
```

5. For canvas-heavy dashboard work, verify the screenshot is not blank and that the deck.gl canvas is present. A quick smoke check is to inspect `#ops-traffic-map` in the browser and confirm the canvas dimensions are non-zero.

## Web-NG Remote Dev (CNPG)

Use this playbook to run `elixir/web-ng/` on a workstation while connecting to the existing CNPG instance running on the docker host (example: `192.168.2.134`).

### 1. Publish CNPG on the docker host

- By default, CNPG is bound to loopback only. To allow LAN access, set these in the docker host `.env` (or export them before running compose):
  - `CNPG_PUBLIC_BIND=0.0.0.0` (or a specific LAN interface IP)
  - `CNPG_PUBLIC_PORT=5455`

### 2. Ensure CNPG TLS cert supports IP-based clients (verify-full)

- If clients will connect by IP with `CNPG_SSL_MODE=verify-full`, add the host IP to the CNPG server cert SAN:
  - `CNPG_CERT_EXTRA_IPS=192.168.2.134`
  - Regenerate certs: `CNPG_CERT_EXTRA_IPS=192.168.2.134 docker compose up cert-generator`
  - Restart CNPG (and ensure bind env vars are applied): `CNPG_PUBLIC_BIND=0.0.0.0 CNPG_PUBLIC_PORT=5455 docker compose up -d --force-recreate cnpg`

### 3. Copy workstation client certs (keep out of git)

- Determine the cert volume name: `docker volume ls | rg 'cert-data'`
- Copy out these files from the volume to a private directory on your workstation:
  - `root.pem`
  - `workstation.pem`
  - `workstation-key.pem`

### 4. Run Phoenix from your workstation

```bash
cd elixir/web-ng
export CNPG_HOST=192.168.2.134
export CNPG_PORT=5455
export CNPG_DATABASE=serviceradar
export CNPG_USERNAME=serviceradar
export CNPG_PASSWORD=serviceradar
export CNPG_SSL_MODE=verify-full
export CNPG_CERT_DIR=/path/to/private/serviceradar-certs
mix phx.server
```

## Kubernetes Erlang distribution TLS

The Helm chart requires mutual TLS for Erlang distribution between Core,
Web-NG, and Agent Gateway. It mounts a read-only OTP options file for each role
and uses the existing runtime CA and role certificates. TLS 1.3 requires a
client certificate. With the chart-provided options, both peers verify the
certificate chain and an exact DNS SAN of `serviceradar-core`,
`serviceradar-web-ng`, or `serviceradar-agent-gateway`. The options file is a
literal OTP term, as OTP 29.2.1 and later require, and names
`ServiceRadar.Security.DistributionIdentity` for that identity check. A custom
options file must also be a single literal term: OTP no longer evaluates
expressions or anonymous functions in it, so it can only reference functions
as `fun Module:Function/Arity`. Because the chart's file names a module that
ships in the service images, upgrade or roll back the chart and the images
together: an image from before this change does not contain that module and
cannot join the cluster with this options file. Erlang also checks the cluster
cookie. OTP
negotiates the key exchange group, including `X25519MLKEM768` when both peers
support it. Certificate signatures follow the configured issuer.

Deployments with a managed peer certificate policy continue using the
packaged `managed_ssl_dist.config` and its signed fingerprint allowlist. The
chart reserves `CLUSTER_TLS_ENABLED`, `ENABLE_TLS_DIST`, and
`SSL_DIST_OPTFILE` for its three clustered deployments. Remove these names
from their `extraEnv` and `extraEnvValueFrom` values before upgrading.

### Helm installs and upgrades

A new install starts with TLS. The first upgrade from TCP briefly interrupts
the control plane. Schedule the interruption and run `helm upgrade` with its
hooks. Default shutdown grace periods fit Helm's default 5-minute timeout; for
non-default long shutdown graces, pass `--timeout` greater than the rendered
cutover Job's `activeDeadlineSeconds` plus scheduling margin so Helm does not
time out before handover. Use the controlled recovery procedure below for the
first transition instead of Helm's automatic rollback. The cutover hook waits
until the Core-dependent pre-upgrade hooks finish, stops the three BEAM
deployments, and waits for their old pods to terminate. Helm applies the TLS
configuration and restores the configured replica counts. NATS and CNPG stay
up. The hook skips the restart when it can confirm TLS from the workload
configuration. Schedule the interruption if TLS is configured through a
custom options path or both managed policy settings come from references.

After the upgrade, check that all three roles are Ready. Verify `inet_tls`,
all expected peers and negotiated key exchange groups, then exercise an RPC
and confirm that ingestion advances.

If the cutover hook fails before Helm applies the new templates, it attempts
to restore the previous replica counts. Inspect the hook logs and the three
Deployments before retrying. If the hook reports an insufficient shutdown
budget, it stops before scaling any deployment. Set
`core.terminationGracePeriodSeconds` to at least the largest grace period
reported by the hook, then recalculate the Helm timeout using the new Job
deadline and scheduling margin.

If Helm failed after the hook finished, inspect which templates Helm applied
and whether their pods are running. Stop all three roles and wait for every
old pod to terminate before recovering a partially applied transport change.
Restore the last known healthy revision, verify Core and NATS certificate
authorization are serving, and then retry the upgrade. For a deliberate
rollback to a plaintext revision, wait for every TLS pod to terminate before
applying the old revision. Once the roles return, check cluster membership and
ingestion.

### Git-sourced deployments

Argo renders the install manifests, so perform the first TCP-to-TLS transition
as a coordinated maintenance operation. Wait for any running sync to finish,
pause Argo reconciliation, and hold writes to the tracked deployment ref,
including stable release promotions and unrelated merges, while keeping the
deployment PR open and stopping all three roles. Wait for the old pods to
terminate, apply the rendered distribution ConfigMap and the three Pod template
changes, then restore the replica counts. Once the verified TLS workloads and
ingestion are healthy, merge the specific deployment PR. Resume Argo
reconciliation once the tracked revision matches the verified transport,
with Core available for NATS bootstrap hooks.
Recheck peer and ingestion health after reconciliation, then reopen the window
to further deployments. Use the same coordination and order for a rollback that
changes the transport.

### Docker Compose

The production Compose stack mounts the distribution options and runtime
certificates for all three clustered roles. Keep those mounts on stack
upgrades. If a required options file is missing, unreadable, or empty, the
release exits instead of starting plaintext distribution.

## Local mTLS ERTS Cluster (web-ng + agent-gateway)

Use this when validating TLS distribution locally without Docker. This keeps `web-ng` and `serviceradar_agent_gateway` joined over mTLS ERTS.

### 1. Generate local mTLS certs for distribution

```bash
mkdir -p tmp/serviceradar-certs tmp/ssl_dist tmp/logs
sudo CERT_DIR="$PWD/tmp/serviceradar-certs" bash docker/compose/generate-certs.sh
sudo chown -R "$USER:$USER" tmp/serviceradar-certs
```

### 2. Create ssl_dist config files that point at local cert paths

```bash
cp docker/compose/ssl_dist.web.conf tmp/ssl_dist/web.conf
cp docker/compose/ssl_dist.gateway.conf tmp/ssl_dist/gateway.conf
sed -i "s#/etc/serviceradar/certs#$PWD/tmp/serviceradar-certs#g" tmp/ssl_dist/*.conf
```

### 3. Copy Docker CNPG TLS certs for web-ng (if using local docker CNPG)

```bash
mkdir -p tmp/serviceradar-docker-certs
sudo cp /var/lib/docker/volumes/serviceradar_cert-data/_data/{root.pem,workstation.pem,workstation-key.pem} tmp/serviceradar-docker-certs/
sudo chown -R "$USER:$USER" tmp/serviceradar-docker-certs
```

### 4. Start agent gateway with TLS distribution (use 127.0.0.1 names)

```bash
ERL_FLAGS="-name serviceradar_agent_gateway@127.0.0.1 -setcookie serviceradar_dev_cookie -proto_dist inet_tls -ssl_dist_optfile $PWD/tmp/ssl_dist/gateway.conf" \
CLUSTER_ENABLED=true CLUSTER_STRATEGY=epmd \
CLUSTER_HOSTS=serviceradar_web_ng@127.0.0.1 \
ENABLE_TLS_DIST=true SSL_DIST_OPTFILE=$PWD/tmp/ssl_dist/gateway.conf \
SPIFFE_CERT_DIR=$PWD/tmp/serviceradar-certs \
GATEWAY_PARTITION_ID=local GATEWAY_ID=gateway-local-1 GATEWAY_DOMAIN=local GATEWAY_CAPABILITIES=icmp,tcp \
nohup mix run --no-halt > $PWD/tmp/logs/gateway-local.log 2>&1 &
```

### 5. Start web-ng with TLS distribution + CNPG

```bash
ERL_FLAGS="-name serviceradar_web_ng@127.0.0.1 -setcookie serviceradar_dev_cookie -proto_dist inet_tls -ssl_dist_optfile $PWD/tmp/ssl_dist/web.conf" \
CLUSTER_ENABLED=true CLUSTER_STRATEGY=epmd \
CLUSTER_HOSTS=serviceradar_agent_gateway@127.0.0.1 \
CLUSTER_TLS_ENABLED=true SSL_DIST_OPTFILE=$PWD/tmp/ssl_dist/web.conf \
CNPG_HOST=localhost CNPG_PORT=5455 CNPG_USERNAME=serviceradar CNPG_PASSWORD=serviceradar \
CNPG_DATABASE=serviceradar_web_ng_dev CNPG_SSL_MODE=verify-ca \
CNPG_CA_FILE=$PWD/tmp/serviceradar-docker-certs/root.pem \
CNPG_CERT_FILE=$PWD/tmp/serviceradar-docker-certs/workstation.pem \
CNPG_KEY_FILE=$PWD/tmp/serviceradar-docker-certs/workstation-key.pem \
PHX_HOST=localhost SERVICERADAR_DEV_ROUTES=true SERVICERADAR_LOCAL_MAILER=true \
nohup mix phx.server > $PWD/tmp/logs/web-ng.log 2>&1 &
```

### 6. Verify cluster membership via observer node

```bash
cat > tmp/ssl_dist/observer.conf <<EOF
[{server, [
  {certfile, "$PWD/tmp/serviceradar-certs/workstation.pem"},
  {keyfile, "$PWD/tmp/serviceradar-certs/workstation-key.pem"},
  {cacertfile, "$PWD/tmp/serviceradar-certs/root.pem"},
  {verify, verify_peer},
  {fail_if_no_peer_cert, true},
  {secure_renegotiate, true},
  {depth, 2}
]},
{client, [
  {certfile, "$PWD/tmp/serviceradar-certs/workstation.pem"},
  {keyfile, "$PWD/tmp/serviceradar-certs/workstation-key.pem"},
  {cacertfile, "$PWD/tmp/serviceradar-certs/root.pem"},
  {verify, verify_peer},
  {secure_renegotiate, true},
  {depth, 2}
]}].
EOF

ERL_FLAGS="-name observer@127.0.0.1 -setcookie serviceradar_dev_cookie -proto_dist inet_tls -ssl_dist_optfile $PWD/tmp/ssl_dist/observer.conf" \
elixir -e 'IO.inspect(:rpc.call(:\"serviceradar_agent_gateway@127.0.0.1\", Node, :list, []))'
```

Note: using `@127.0.0.1` avoids the ERTS error `System running to use fully qualified hostnames` that you get with `@localhost`.

## Docker Compose mTLS ERTS (IEx/remote)

When using the Docker Compose stack, TLS distribution is enabled via `/etc/serviceradar/ssl_dist.conf` and certs live under `/etc/serviceradar/certs`.
Use the release `remote` command from inside the containers so node names resolve on the Docker network:

```bash
docker exec -it serviceradar-web-ng-mtls /app/bin/serviceradar_web_ng remote
docker exec -it serviceradar-core-elx-mtls /app/bin/serviceradar_core_elx remote
docker exec -it serviceradar-agent-gateway-mtls /app/bin/serviceradar_agent_gateway remote
```

If you need a host-side IEx shell, run a one-off container on the same Docker network with the cert volume mounted so the TLS cert paths resolve:

```bash
CERT_VOLUME=$(docker volume ls --format '{{.Name}}' | rg 'cert-data' | head -n1)
docker run --rm -it --network serviceradar-net \
  -v "${CERT_VOLUME}:/etc/serviceradar/certs" \
  registry.carverauto.dev/serviceradar/serviceradar-web-ng:sha-<sha> \
  /app/bin/serviceradar_web_ng remote
```

If distribution fails with `bad_cert` or `hostname_check_failed` for `agent-gateway`, rerun `docker compose run --rm cert-generator` to refresh certs after updating `docker/compose/generate-certs.sh`.
If you see `hostname_check_failed` for `core-elx`, ensure the core certificate SAN list includes `DNS:core-elx` (and `core`, `serviceradar-core`) in `docker/compose/generate-certs.sh`, then rerun the cert generator.

## Edge Onboarding Testing with Docker mTLS Stack

Use this playbook to test edge onboarding functionality (e.g., sysmon checker mTLS bootstrap) against the Docker Compose mTLS stack.

### 1. Get Admin Credentials

The config-updater container generates admin credentials at startup:

```bash
cd docker/compose
docker compose logs config-updater 2>&1 | grep -E "(Username|Password)"
```

Look for output like:
```
Username: admin
Password: HaM5aHNMqLFA9gtq
```

### 2. Obtain a JWT Token

Authenticate against the Core API (port 8090) using the credentials:

```bash
curl -s -X POST http://localhost:8090/auth/login \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","password":"<PASSWORD>"}' | jq -r '.access_token' > /tmp/jwt_token.txt
```

### 3. Find Available Gateways and Agents

```bash
# List gateways
curl -s "http://localhost:8090/api/gateways" \
  -H "Authorization: Bearer $(cat /tmp/jwt_token.txt)" | jq '.[].gateway_id'

# List agents
curl -s "http://localhost:8090/api/admin/agents" \
  -H "Authorization: Bearer $(cat /tmp/jwt_token.txt)" | jq '.[].agent_id'
```

Typical output: `docker-gateway` and `docker-agent`.

### 4. Create an Edge Onboarding Package

Create a checker package for the sysmon checker:

```bash
curl -s -X POST "http://localhost:8090/api/admin/edge-packages" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $(cat /tmp/jwt_token.txt)" \
  -d '{
    "label": "Sysmon Test",
    "component_type": "checker",
    "component_id": "sysmon-test-01",
    "parent_id": "docker-agent",
    "parent_type": "agent",
    "gateway_id": "docker-gateway",
    "checker_kind": "sysmon",
    "security_mode": "mtls",
    "checker_config_json": "{\"listen_addr\":\"0.0.0.0:50083\",\"poll_interval\":30,\"filesystems\":[{\"name\":\"/\",\"type\":\"ext4\",\"monitor\":true}]}"
  }' | tee /tmp/package_response.json
```

Extract the package ID and download token:
```bash
jq -r '.package.package_id' /tmp/package_response.json
jq -r '.download_token' /tmp/package_response.json
```

### 5. Generate an Onboarding Token

Create the `edgepkg-v1:` token format (fields: `pkg`, `dl`, `api`):

```bash
PACKAGE_ID=$(jq -r '.package.package_id' /tmp/package_response.json)
DOWNLOAD_TOKEN=$(jq -r '.download_token' /tmp/package_response.json)
CORE_URL="http://localhost:8090"
TOKEN_PAYLOAD="{\"pkg\":\"$PACKAGE_ID\",\"dl\":\"$DOWNLOAD_TOKEN\",\"api\":\"$CORE_URL\"}"
echo -n "$TOKEN_PAYLOAD" | base64 -w0 | tr '+/' '-_' | tr -d '='
```

Prepend `edgepkg-v1:` to the base64 output for the final token.

### 6. Test the Sysmon Checker with mTLS Bootstrap

Ensure the certificate directory exists with proper permissions:
```bash
sudo mkdir -p /var/lib/serviceradar/checker/{certs,config}
sudo chown -R $USER:$USER /var/lib/serviceradar
```

Run the checker with the token:
```bash
export ONBOARDING_TOKEN="edgepkg-v1:<base64-token>"
./target/release/serviceradar-sysmon-checker \
    --mtls \
    --cert-dir /var/lib/serviceradar/checker/certs \
    --host http://localhost:8090
```

Successful output shows:
- "mTLS bootstrap successful"
- "Generated config at: /var/lib/serviceradar/checker/config/checker.json"
- "Certificates installed to: ..."
- "Server will listen on 0.0.0.0:50083"

### 7. Verify Generated Files

```bash
# Check certificates (key should be 0600)
ls -la /var/lib/serviceradar/checker/certs/

# View generated config
cat /var/lib/serviceradar/checker/config/checker.json | jq '.'
```

### 8. Test Restart Resilience

Restart the checker using the persisted config:
```bash
./target/release/serviceradar-sysmon-checker \
    --config /var/lib/serviceradar/checker/config/checker.json
```

### Notes

- Each package can only be downloaded once (status changes to "delivered").
- Create a new package for each test run.
- The Core API is on port 8090 (direct); browser access goes through the edge proxy on 80/443.
- Edge packages expire based on `download_token_ttl_seconds` (default: 10 minutes).

## Stuck or Missing Background Jobs

Every server that runs Oban starts four processes, in this order
(`ServiceRadar.Application.oban_children/1`):

- `ServiceRadar.Jobs.TimeLimit` stops a job at its time limit: 15 minutes unless the
  worker defines `timeout/1` or is listed in that module. The run counts as a failed
  attempt. Add a worker to the list when its run can take longer in a large
  installation. No limit can exceed `TimeLimit.longest/0`.
- `ServiceRadar.Jobs.JobHealthMonitor` raises one alert per episode when a recurring
  job misses three runs, or is stopped or loses its server three times in six hours.
- `ServiceRadar.Jobs.ServerHeartbeat` writes a heartbeat every 30 seconds. It returns
  the jobs of its own server when that stops, and rescues those of a server that was
  not seen for two minutes or came back under the same name. Servers of versions before
  the heartbeat have no row; their jobs count as lost after an hour (so a job taking
  longer than an hour on an old server running alongside a new one can run twice during
  a rolling upgrade).
- `Oban`, configured with `Oban.Plugins.Lifeline` as the last fallback. Lifeline goes by
  age and never acts before `TimeLimit.rescue_after/0`, whatever
  `OBAN_LIFELINE_RESCUE_AFTER_MS` says.

None of this needs a free queue slot. To see what is running, and on which server:

```sql
SELECT j.id, j.worker, j.queue, j.attempted_at, j.attempted_by[1] AS node, h.last_seen
FROM platform.oban_jobs j
LEFT JOIN platform.oban_server_heartbeats h ON h.node = j.attempted_by[1]
WHERE j.state = 'executing'
ORDER BY j.attempted_at;

SELECT name, last_completed_at, overdue_at, interruptions, last_interruption
FROM platform.background_job_health
WHERE overdue_alert IS NOT NULL OR interrupted_alert IS NOT NULL;
```

The `errors` of a job say why a run ended. A job that is stopped at its limit on every
attempt needs a faster query or a longer limit, not a retry.

web-ng never leads Oban, so a crontab in its configuration does nothing. Its own
recurring jobs are listed in `ServiceRadarWebNG.Jobs.CronScheduler` and schedule
themselves from their cron setting (`ServiceRadar.Jobs.CronChain`). Each enabled one
has exactly one pending job with `cron_expr` in its `meta`.

## Release Playbook

Follow [Release Publishing](RELEASE_PUBLISHING.md) for release metadata,
branch and tag publication, artifact verification, and recovery. Follow the
[release rollout skill](../.agents/skills/release-cut-and-demo-roll/SKILL.md)
for demo rollout checks.

For unpublished test images, use the
[test image rollout skill](../.agents/skills/demo-local-rollout/SKILL.md), or
its [web-ng fast path](../.agents/skills/demo-local-rollout/SKILL.md#2-dispatch-the-publish-and-wait) when
only web-ng changed.

## CNPG Database Access (Kubernetes demo-staging)

Use this section when you need to directly access the CNPG PostgreSQL database in the demo-staging Kubernetes namespace for debugging or data inspection.

### 1. Expose CNPG Service Externally

Patch the CNPG service to use NodePort for external access:

```bash
kubectl patch svc cnpg-staging-rw -n demo-staging -p '{"spec":{"type":"NodePort","ports":[{"port":5432,"nodePort":30432}]}}'
```

Or create a dedicated NodePort service:

```bash
kubectl apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: cnpg-staging-external
  namespace: demo-staging
spec:
  type: NodePort
  selector:
    cnpg.io/cluster: cnpg-staging
    cnpg.io/instanceRole: primary
  ports:
    - port: 5432
      targetPort: 5432
      nodePort: 30432
EOF
```

### 2. Get Database Credentials

```bash
# Get the serviceradar user password
kubectl get secret serviceradar-db-credentials -n demo-staging -o jsonpath='{.data.password}' | base64 -d

# Or get the postgres superuser password
kubectl get secret cnpg-staging-superuser -n demo-staging -o jsonpath='{.data.password}' | base64 -d
```

### 3. Connect via psql

```bash
# Using serviceradar user (has search_path=platform)
PGPASSWORD=$(kubectl get secret serviceradar-db-credentials -n demo-staging -o jsonpath='{.data.password}' | base64 -d) \
  psql -h <node-ip> -p 30432 -U serviceradar -d serviceradar

# Using postgres superuser
PGPASSWORD=$(kubectl get secret cnpg-staging-superuser -n demo-staging -o jsonpath='{.data.password}' | base64 -d) \
  psql -h <node-ip> -p 30432 -U postgres -d serviceradar
```

Replace `<node-ip>` with your Kubernetes node IP (e.g., `localhost` if running locally).

### 4. Alternative: kubectl exec into CNPG Pod

For quick one-off queries without exposing the service:

```bash
kubectl exec -it cnpg-staging-1 -n demo-staging -- psql -U serviceradar -d serviceradar
```

### 5. Common Queries

```sql
-- Check service_status table (uses platform schema via search_path)
SELECT COUNT(*) FROM service_status;

-- Query specific service history
SELECT timestamp, service_name, available, message
FROM service_status
WHERE service_name = 'Hello Wasm'
ORDER BY timestamp DESC
LIMIT 20;

-- Check schema search_path
SHOW search_path;
```

### Notes

- The `serviceradar` user has `search_path=platform` set, so tables in the `platform` schema are accessed without prefix.
- For production debugging, prefer `kubectl exec` over exposing the service externally.
- Remember to clean up NodePort services when done: `kubectl delete svc cnpg-staging-external -n demo-staging`

## Adding or changing a native add-on

A first-party native add-on (`addons/<name>/addon.yaml` + a Go/Rust binary) must be registered in **every** place CI enforces, or a gate fails late. When adding `<name>`:

1. **Bundle inventory** — add an entry to `build/native_addons/addon_inventory.bzl` (binary target, `manifest_entries`, `platforms`).
2. **Bazel build graph** — the binary's `BUILD.bazel` must declare every dep/src. Rust: use `all_crate_deps(...)` if it has crate-universe deps (a missing `deps` shows up as `unresolved import` only under Bazel). Go: list new `srcs` (incl. `*_linux.go`/`*_other.go` build-tag files) + `deps`. A green `go test ./...` / `cargo test` does NOT prove the Bazel build — run `bazel build //build/native_addons:<name>_bundle`.
3. **Version-bump gate** — register `<name>` in `scripts/check-native-addon-version-bumps.sh` (`addon_ids`, `manifest_path`, `path_belongs_to_addon`). Any change to the add-on's source/config/unit/bundle inventory, including shared source compiled into its binary, requires bumping `addons/<name>/addon.yaml` `version`. The script's `path_belongs_to_addon` owns the per-add-on path mapping.
   - **The gate decides "changed" by matching changed PATHS**, and the add-on's `BUILD.bazel` is one of them — so a build-only edit that cannot alter the binary still demands a bump. Keep tunables out of an add-on's `BUILD.bazel` for that reason. There are no RBE task-size hints on any add-on today: `NATIVE_ADDON_EXEC_PROPERTIES` and `//build/rbe:exec_properties.bzl` existed to survive Firecracker's ~2.5Gi default microVM, and were removed with it — `//build/rbe:BUILD` explains why a platform-wide default is worse than BuildBuddy's own per-action measurement. If a link step ever OOMs again, size that one target and keep the value outside the add-on's `BUILD.bazel`. Do not "fix" a false positive by teaching the gate to skip `BUILD.bazel` — that trades it for a false negative, a changed artifact shipping under an unchanged version, which is the whole point of the gate.
   - A few add-ons cross-check a version constant in Bazel (currently only `NETPROBE_VERSION` in `rust/netprobe/BUILD.bazel`, via `bazel_version_constant`); bump those in the same commit.
   - An add-on that consumes a separate crate-universe extension (currently the RDP connector) additionally requires `MODULE.bazel.lock` to record that extension's `Cargo.lock` and `Cargo.toml` hashes — run `bazel --batch mod deps --lockfile_mode=update` twice if the first pass rewrites the lockfile.
   - **A Rust add-on's `Cargo.toml` `[package] version` does NOT have to match, and no vendor snapshot needs refreshing for a bump.** That coupling was deliberately removed; see the `NOTE: there is deliberately no cargo_version_path()` comment in `scripts/check-native-addon-version-bumps.sh`. It was decoration — these crates are binaries nothing depends on as a library — but mirroring the version edited a manifest, which changed `Cargo.lock`, which invalidated the vendored tree's input index, whose documented fix rewrote 625 crate directories and discarded the Bazel cache for every Rust target, all to restate a version that changed no third-party crate.
4. **Manifest-validation gate** — add `//addons/<name>:addon.yaml` to BOTH the `args` and `data` lists of `validate_addon_manifests_test` in `build/native_addons/BUILD.bazel`. The `inventory_consistency_test` enforces that every add-on in `addon_inventory.bzl` is also in that test; it runs ONLY in the native-addons publish gate (not in a plain `bazel build`), so a missing entry fails the **release publish** late, not your local build.

Verify locally before pushing: `bash scripts/check-native-addon-version-bumps.sh origin/staging <commit-sha>` (with jj, git `HEAD` is the parent — pass the real commit, e.g. `jj log -r @ --no-graph -T commit_id`) AND `bazel test //build/native_addons:build_gates_test` (this is the gate the release publish runs; a plain bundle build does not).

## Adding a new `elixir/serviceradar_core` test file

Every test source selected by
[`ordinary_core_test_sources()`](../build/contracts/ci_gate/inputs.py) must have a row in
`elixir/serviceradar_core/test/INTEGRATION_SOURCE_DISPOSITIONS.tsv`, or
[`test_integration_disposition_inventory_is_exhaustive_and_concrete`](../build/contracts/ci_gate/dispositions.py)
fails.
This check runs in **`make test` / BazelCI**, but not in `mix test` or the
Elixir Quality GitHub Action. A new test file can therefore look completely green
through normal local iteration and PR checks, then fail BazelCI alone — unless the
no-mistakes `test-registration` gate (`.no-mistakes.yaml`, after `lint`) runs this
same command first and catches it before push.
`build/integration_selection_equivalence_test.exs` fails downstream of the
same gap, since the pruned/all-source test selection it compares is derived
from this same inventory.

Add a tab-separated row: `source\tmodule\tcase_kind\tmode\treason\tevidence`.
Two dispositions cover almost everything:

- **Database-free** (plain `ExUnit.Case`, no `:integration`/`:requires_app`
  tag, no `Repo`/data-layer call): set `source` to the new test's path relative
  to `elixir/serviceradar_core/`, `module` = `-`, `case_kind` = `not_selected`,
  `mode` = `load_only`, and `reason` = `not_selected`. For `evidence`, copy the
  standard audit sentence from a neighboring `not_selected` row, as shown
  below. This is the default for most simple unit tests and needs
  **no** change to `build/integration_test_dispositions.bzl`, which only
  tracks `selected` (async/serial) tests.

  Example with all six fields in order, separated by literal tabs (replace
  the example source path with your new test's path):

  ```tsv
  test/example_test.exs	-	not_selected	load_only	not_selected	Static selection audit: this ALL_TEST_SRCS source has zero :integration/:requires_app identities; formatter not run.
  ```

- **DB-backed** (`ServiceRadar.DataCase` or a real data-layer call): needs a
  real `case_kind`/`mode`/`reason` reflecting actual transaction/sandbox
  ownership (`data_case`/`async`/`transaction_owner`, or `serial` with a
  specific reason from `SERIAL_REASONS`) — read a few neighboring rows for an
  analogous test and match their reasoning style; the `evidence` column must
  describe the actual file, not just repeat the reason. Unlike the
  database-free case, a `serial` disposition **does** need a change to
  `build/integration_test_dispositions.bzl`: add the source's module count to
  `SERIAL_INTEGRATION_MODULE_COUNTS` (normally `1`), so
  `test_starlark_lane_projection_exactly_matches_the_inventory` agrees with
  the TSV. Nothing pins how many tests a file or lane runs: adding or removing
  a test case never needs a count update anywhere. This
  step is easy to miss because the earlier database-free case explicitly says
  no Starlark change is needed, and a missing entry only fails BazelCI, not
  `mix test`.

Verify on RBE before pushing:
`bazel test --config=remote //build/contracts:ci_heavy_gate_contract_test` from the repo root.
The no-mistakes `test-registration` gate runs this same command automatically.

## SRQL Fixture Integration Tests

Use the `srql-fixtures-db-tests` skill when `elixir/serviceradar_core` integration tests need
the shared CNPG/AGE fixture. The full guarded lifecycle is CI-only: it runs in the in-cluster
BuildBuddy workflows (`BazelCI Core Integration`, `BazelCI Web-NG DB`, `LargeIngestionGate`,
`WorldWorkerScale`, `IntegrationBenchmark*` in `//buildbuddy.yaml`) with typed `SERVICERADAR_ENV=ci` configuration. For a focused workstation
run, use the skill's scratch-database recipe instead. There is deliberately no orchestration
script: the caller invokes each step as its own Bazel command, in this order:

```text
bazel test  //rust/integration-db:sweep_stale_dbs
bazel run   //rust/integration-db:cleanup_generations
bazel run   //rust/integration-db:prepare_generation         -> ready | needs_migration
bazel test  //elixir/serviceradar_core:migrate_generation    only on needs_migration
bazel run   //rust/integration-db:prepare_generation         must now report ready, same digest
bazel run   //rust/integration-db:provision_generation       (or provision_generation_large_ingestion)
bazel test  <integration lanes>
bazel test  //rust/integration-db:teardown_db                always, including after a red lane
bazel run   //rust/integration-db:release_generation         always, once prepare leased
```

**Schemas come from immutable per-digest generations.** `//build/schema_template:manifest`
hashes every input that decides the schema -- migrations, the baseline pair, helpers,
construction code and configuration, dependency locks and `policy.json` -- into a SHA-256
digest. `prepare_generation` reuses `sr_tpl_<first 48 hex of the digest>` when it is ready,
or registers it as `building` and reports `needs_migration`; `migrate_generation` then replays
every migration into it and publishes it `ready`. A ready generation is never written again.
A branch that adds a migration therefore gets a new digest and its own generation, and cannot
change the schema any other branch clones. `provision_generation` clones one disposable
`sr_core_test_<run>_<lane>` database per ordinary lane from the pinned generation; there is no
fallback to the legacy template.

Capacity is bounded by `build/schema_template/policy.json` (`max_generations`,
`max_concurrent_builders`, `max_total_bytes`). Every prepare or clone renews the run's lease
for `lease_seconds`. `cleanup_generations` drops a generation only when it has been idle past
`retention_seconds` and has no live lease, no builder lock and no connections, and it never
forces a drop. The ordinary scratch sweep never touches the `sr_tpl_` namespace. JSON output
formats, the fencing protocol, capacity wait behavior, and failure recovery are in
[docs/ci-schema-templates.md](ci-schema-templates.md).

**The legacy `sr_core_template` lifecycle is retired.** Its writers
(`//elixir/serviceradar_core:migrate_template`, `//rust/integration-db:prepare_template`,
`//rust/integration-db:reset_template`), the `--//build:template_authority` setting that gated
them, and the run-base targets that fed from it (`//rust/integration-db:provision_base`,
`//elixir/serviceradar_core:migrate_run`, `//rust/integration-db:provision_db*`) are deleted;
`//build/contracts:ci_heavy_gate_contract_test` fails if any of them, or their sources, come
back. Writing a shared singleton from a branch is exactly what once left seven unmerged
migrations in it and turned every other pull request red. The test database guard rejects
`sr_core_template` in every mode. The database itself was dropped from the fixture on
2026-10-04 and removed from the protected-name lists
(`openspec/changes/archive/2026-10-04-retire-legacy-shared-template`, tasks sections 4-5). Going back to the singleton lifecycle means reverting the retirement code first to
restore the targets and their guards, then restoring the callers.

For a one-lane loop, `//rust/integration-db:provision_generation_<lane>` clones only that
lane's database from the run's pinned generation; run it after `prepare_generation` reports
`ready`, then the matching `integration_tests_<lane>` target.

Every lifecycle invocation passes `-c opt --config=ci --//build:enable_integration_tests`;
database tests add `--strategy=TestRunner=local --nocache_test_results`. Mint ONE run id for
the whole sequence and pass it to every invocation as `--//build:run_id=<id>` (8-32 chars of
`[a-z0-9]`; it has no default, because a constant fallback let two runs share one database).
The lease, the clones and the teardown are all keyed on the run database it names, so a step
with a different id is a different run. Leave `SERVICERADAR_TEST_DATABASE_URL` unset so each
lane derives its disposable database. Bazel has no cross-invocation finalizer: the workflow's
exit trap runs `teardown_db` and `release_generation`, and the stale sweep plus generation
cleanup are the backstop for a killed host.

**Where the database lanes run.** A pull request runs three BazelCI actions in parallel on
the `workflows-pr` executor pool, each with its own GitHub status; a failure in any of them
fails the pull request. `BazelCI` runs the unit `//...` sweep, builds the manual compile-only
targets, and runs benchmarks and Go race tests, with no database. `BazelCI Core Integration`
provisions every ordinary lane under its own run id and runs the core integration wave.
`BazelCI Web-NG DB` provisions only the web-ng lanes (`//build:web_ng_db_lanes.bzl`) under its
own run id and runs the sharded `//elixir/web-ng:networks_live_db_test` and
`//elixir/web-ng:topology_atlas_db_test` suites, `//elixir/web-ng:plugin_config_cli_db_test`
and `//rust/dgraph-topology:schema_lifecycle_test` in one concurrent invocation; every web-ng
target owns a different clone. Each database action first runs
`build/ci/select_integration_actions.py`, which skips its work when no changed file affects it
(a docs-, Go-, Rust- or Helm-only change usually skips both database actions). No CI check
builds or tests the native apps in the nested Bazel module `mobile/`. Any change to
`MODULE.bazel`, `buildbuddy.yaml`, `build/`, a `BUILD`/`.bzl` file, a dependency lockfile,
migrations or `rust/integration-db/`, a deleted file, or a failed query runs both database
actions.
The million-device `//rust/dgraph-topology:world_worker_test` runs in `WorldWorkerScale`:
nightly on staging at 07:30 UTC, and on demand with `ExecuteWorkflow` and
`action_names: ["WorldWorkerScale"]`. `LargeIngestionGate` runs on every staging push and
nightly at 02:00 UTC.

`RustPropertyExploration` runs the Hegel properties with 2,000,000 random cases each, nightly
at 06:40 UTC. A failing property prints a `#[hegel::reproduce_failure("...")]` line in the
test log; paste it above the failing test to replay it.
It then runs `//elixir/serviceradar_core:normalized_log_parity_serviceradar` with 30,000
generated cases (a pull request runs 300). The parity test compares rows decoded
from the collector's OTLP batches with the reference column mapping for the same
rule inputs. It prints one example of each kind of disagreement. To keep a
synthetic example, add it to the [shared fixtures](../rust/flowgger/tests/resources/normalized_log_parity.json).
The collector's [fixture test](../rust/flowgger/src/flowgger/normalized/tests.rs)
prints regenerated cases when `rule_input` or `otlp` differs. Review the differences
before updating the expected values.

Nothing waits on a scheduled job, so the `Scheduled Job Watch` GitHub workflow
(`.github/workflows/scheduled-job-watch.yml`, daily at 12:00 UTC, after the last nightly)
reads the commit status each scheduled BuildBuddy job posts on staging and sends one Discord
message naming every job that failed, errored (a timeout or a lost runner), has been pending
for more than 6 hours, or posted no status in 26 hours. The webhook is the GitHub Actions
secret `CI_FAILURE_DISCORD_WEBHOOK_URL`. If the report cannot be delivered the workflow run
fails, and GitHub reports that. To check the webhook, run the workflow by hand with
`self_test` set: `gh workflow run scheduled-job-watch.yml -f self_test=true`; a message in
the channel is the pass. The watched jobs are listed in `build/ci/scheduled_job_watch.py`,
and `//build/ci:scheduled_job_watch_test` fails when a scheduled action in `buildbuddy.yaml`
is missing from that list.

Base images and the Debian OpenSSL the BEAM loads are pinned, so rebuilding an image picks
up no security fix. The `Base Pin Watch` workflow (`.github/workflows/base-pin-watch.yml`,
daily at 12:30 UTC) sends the same Discord channel one message, each day until the pins move,
naming every `oci_ext.pull` from Harbor's `mirror/library` project whose Docker Hub tag now
points at another digest (with the `crane copy` command for the new one), every Dockerfile
whose digest-pinned Docker Hub base has moved, whose final stage is not pinned by digest, or
that uses an end-of-life Debian or Ubuntu release, a newer
trixie-security or trixie OpenSSL than the `elixir_openssl_*` pin, and a pinned OpenSSL that
has left deb.debian.org. `gh workflow run base-pin-watch.yml -f self_test=true` checks the
webhook.

**BazelCI runs the PR head's `buildbuddy.yaml` against the MERGED tree.** It merges
`origin/staging` into the branch before building, but the workflow steps come from the
branch's own `buildbuddy.yaml`. So a branch that predates a lifecycle change runs the OLD
step sequence against NEW `//rust/integration-db` code, and the symptom names neither -- for
example, a branch cut before the generation cutover still calls `provision_base` and
`provision_db` instead of the generation targets. Diff `buildbuddy.yaml` against
`origin/staging` before reading further; the fix is a rebase, not a code change.

The workflow materializes fixture credentials with `//:buildbuddy_setup_fixture_env` into a
mode-0600 file and keeps secret-bearing test actions local to the runner. Do not use
`--config=ci` on a workstation; it selects the cluster executor's cache layout and Linux RBE
platform. Never copy or print fixture or BuildBuddy credentials while diagnosing this flow.

## Hosted-Bazel dispatches (workflow fleet)

Rules for any Bazel run dispatched onto the BuildBuddy workflow fleet -- an
`ExecuteWorkflow` API dispatch against an action in `//buildbuddy.yaml`, or any
manual `bazel` invocation inside a workflow-executor pod. Recorded after
issue 4855 (2026-09-27): a hosted-Bazel invocation ran as root on a
workflow-executor pod, installed `make` with `apt-get` because the runner image
shipped none, and used `--config=ci`. Seven root-owned action-cache entries
under `/bazel-cache/disk/ac` later, every Elixir-building run on that executor
died with
`Staging prebuilt otp 28.1 failed: (Exit 34) ... Permission denied`, including a
PR's BazelCI and the staging `LargeIngestionGate`.

1. **Do not run as root.** Workflow runners execute as the `buildbuddy` user
   (uid 1001). The shared caches under `/bazel-cache` (the executor pod's
   `/bazel-caches` hostPath, bind-mounted into every runner) are written by
   uid 1001 and must stay that way. A root run leaves `root:root 0644` entries
   that uid 1001 cannot overwrite or GC.
2. **If a run genuinely must be root, do not use `--config=ci`.** That profile
   pins `--repository_cache=/bazel-cache/repo`,
   `--repo_contents_cache=/bazel-cache/repo-contents` and the executor-local
   disk cache. Override all three to a private path for the duration of the
   run, e.g. `--disk_cache=/tmp/root-disk --repository_cache=/tmp/root-repo
   --repo_contents_cache=/tmp/root-repo-contents`, or use `--config=remote`
   (workstation cache paths under `~`). Better: fix the dispatch so it does not
   need root, which is almost always "the runner image was missing a tool" --
   add the tool to `//docker/images/Dockerfile.workflow-runner` and bump the tag
   instead. That is what shipped `make` in v1.0.24.5.
3. **Recovery.** The `bazel-cache-perms` init container repairs stale ownership
   on pod start (`find /bazel-caches -xdev ! -user 1001 -exec chown -h 1001:1001 {} +`),
   so a restart of the workflow executor pod clears leftover root-owned entries;
   before that guard existed they were found and deleted by hand with
   `find /mnt/buildbuddy/bazel-caches-workflows -xdev ! -user 1001` on the node.

The same rules apply to the second workflow release (`buildbuddy-workflows-2`)
and farm01's workflow replicas: they mount their own instances of the same
shared-cache layout from `//k8s/buildbuddy/values-workflows.yaml`.

## Workstation Bazel disk usage

A workstation running `--config=remote` keeps three separate Bazel trees, and
only one of them is size-bounded:

| Tree | Path | Bound |
| --- | --- | --- |
| Disk cache | `~/.cache/serviceradar-bazel/disk` | 50G (`--experimental_disk_cache_gc_max_size`) |
| Repo contents cache | `~/.cache/serviceradar-bazel/repo-contents` | Age GC only: `--repo_contents_cache_gc_max_age=7d`. Bazel has no size cap for this cache or for the repository cache (`repo/`). |
| Output bases | Output user root (`$XDG_CACHE_HOME/bazel/_bazel_$USER` when `XDG_CACHE_HOME` is set, `~/Library/Caches/bazel/_bazel_$USER` on macOS, `~/.cache/bazel/_bazel_$USER` on Linux, or a custom `--output_user_root`) | None. One base per workspace path; `git worktree remove` leaves the matching base behind. |

After `git worktree remove`, the worktree's output base (multi-gigabyte) is
orphaned. Reclaim stale bases with the `bazel-reclaim` tool:

```
# Report only (dry-run is the default; nothing is deleted)
bazel run --config=remote //go/cmd/tools/bazel-reclaim -- --output-user-root /path/to/output-user-root

# Delete the bases the report marked stale
bazel run --config=remote //go/cmd/tools/bazel-reclaim -- --output-user-root /path/to/output-user-root --apply
```

Find the output user root as the parent directory of `bazel info --config=remote output_base`;
a custom root from `~/.bazelrc` must be passed explicitly. With no flag, the
tool scans a candidate only when that directory exists:
`$XDG_CACHE_HOME/bazel/_bazel_$USER` when `XDG_CACHE_HOME` is set,
`~/Library/Caches/bazel/_bazel_$USER`, and `~/.cache/bazel/_bazel_$USER`. A
base is stale only when the workspace path is gone, the linked worktree's
gitdir is gone, git reports "not a git repository" and that readable gitdir
has neither HEAD nor commondir, or a successful `git worktree list
--porcelain` of the backing repo omits that worktree. Git's "not a git
repository" is not enough while HEAD or commondir is still present, including
when HEAD, objects, or refs cannot be read. The registration directory's
parent must be readable, and an unreadable `gitdir` backlink keeps the base
even when Git would silently omit the worktree. An unreadable workspace or
gitdir, and any other stat or git failure, keeps the base. An unreadable or
invalid `server/server.pid.txt` also keeps the base; an absent PID file allows
the workspace checks to proceed. A live workspace or a running Bazel server
is kept, and `--apply` classifies again immediately before deletion. This
recheck does not lock out concurrent workspace or server changes. Deleting
a stale base removes that output base. A later checkout
at the same path builds a new one.

The caches under `~/.cache/serviceradar-bazel` rebuild on next use; remove
the whole directory when the age GC is not enough:

```
rm -rf ~/.cache/serviceradar-bazel
```

## Ecto migration versions

New files in `elixir/serviceradar_core/priv/repo/migrations/` take their version
from the current UTC time:

    date -u +%Y%m%d%H%M%S

That value is the numeric prefix of the filename. Taking the next number after
the newest file already on the branch collides with another open pull request:
each request's own tree is unique, both checks stay green, and the duplicate
shows up only once the second request merges. Ecto then refuses to migrate,
and schema-manifest generation fails on later pull requests.

`.github/workflows/migration-collision-guard.yml` compares the pull request
with the latest `origin/staging`. The staging tip the branch was cut from can
be hours behind, so the check fetches `origin/staging` and merges that tip
with the pull request head. It fails when two files in the merged tree share
a version, a `defmodule` name, or identical bytes, and the message names every
file. A push of `staging` compares that commit with itself: a clean tree
passes, and a duplicate that has just landed fails.

A new migration needs no chart change. The build lists the shipped migrations
in the tools image, and the chart's `wait-migrations` init container holds core
and web-ng back until the database has all of them. Leave
`core.migrations.expectedVersion` empty in `values.yaml`.
`//helm/serviceradar:wait_migrations_test` covers the check.

### Recovery when two versions already landed

Keep the file that merged first. A database may already have recorded that
version. Rename each later file to a free UTC timestamp, preserving the order
those later files had relative to each other. Leave the file body unchanged.
Leave a migration that has already been applied on its recorded version.

## Why the schema baseline cannot be replayed

Context for the `mix serviceradar.db.migrate` rule in `AGENTS.md`.

- **Bringing a database up to date: `mix serviceradar.db.migrate`, NOT `mix ecto.migrate`.**
  An empty database follows the [fresh install procedure](docs/database-bootstrap.md#fresh-install).
  `mix ecto.migrate` replays every migration in the tree, which is slow and has failed
  outright against a remote instance. Pass
  `--no-baseline` only when you deliberately want the full replay. Service startup has always
  baselined; this task is the same code path (`ServiceRadar.Repo.SchemaBootstrap`).

  **The baseline does NOT work for a database that already carries TimescaleDB hypertables or
  AGE graphs, which is every real one.** It is a `pg_dump --schema-only`, and this schema does
  not round-trip: the dump contains over 200 references into `_timescaledb_internal`
  (`_materialized_hypertable_23`, `_direct_view_23` -- names carrying the SOURCE database's
  catalog ids; the generator excludes the `_compressed_hypertable_*` tables)
  and 42 statements reproducing AGE's per-graph storage. Replaying those is not just privileged,
  it is wrong: `create_hypertable()` and `create_graph()` register objects in catalogs that plain
  DDL never touches, so the result holds graph tables `ag_catalog.ag_graph` has no row for.
  The fixture lifecycle therefore REPLAYS on an empty database
  (`elixir/serviceradar_core/test/db/migrate_generation_test.exs`) -- one slow run per new
  schema-generation digest, after which every run of that digest clones the ready generation. Do not reintroduce
  baselining there. `ServiceRadar.Cluster.StartupMigrations` still baselines a fresh deployment
  and has the same latent problem; that path is not yet fixed.

- **A baseline install must end up where a replayed install ends up: schema, seed rows and
  TimescaleDB policy state.** The covered migrations never run on a fresh install, so the
  baseline carries what they did. Regenerate it only with
  `DATABASE_URL=<replayed empty database> bazel run --config=remote //build/schema_baseline:generate` (needs
  PostgreSQL 18 `pg_dump`/`psql` on PATH, or `PG_DUMP`/`PSQL`). Besides the dump it writes
  hypertable and continuous-aggregate registration, compression settings with compression and
  retention policies, and the rows the migrations seeded, with non-immutable defaults (ids,
  epochs, timestamps) left for each install to generate. It stops when the catalog holds state it
  does not reproduce. Prepare an empty scratch database by creating its `platform` schema
  first (`CREATE SCHEMA IF NOT EXISTS platform`, so the migration ledger lands in
  `platform` instead of `public`) and running `mix serviceradar.db.migrate --no-baseline`.
  Both platform ledgers must exist, agree, and contain every migration on disk through the
  newest replayed version. Generate the SQL and metadata together.

  `//build/contracts:schema_baseline_freshness_test` counts migrations outside the snapshot
  and checks the SQL checksum. The bootstrap integration test compares both ledgers, seed
  state and TimescaleDB catalog state against an independent replay of the listed versions.
  Put seeds in migrations so the next regeneration carries them. Never seed rows in
  `SchemaBootstrap`.
  Databases created before the baseline carried this state are repaired after startup by
  `ServiceRadar.Repo.BaselineInstallRepairWorker`, which applies the current baseline's own
  policy and seed sections where state is missing.
