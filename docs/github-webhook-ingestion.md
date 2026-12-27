# GitHub webhook ingestion

## Connect a repository

1. Grant `settings.webhooks.view` for read-only configuration access or
   `settings.webhooks.manage` to view and change endpoints. Grant
   `settings.webhooks.deliveries.view` separately for sanitized receipts.
   These permissions default to administrators. Creating an endpoint,
   rotating its key or releasing the old binding also requires
   `settings.credentials.manage`. Agent placement additionally requires
   `settings.plugins.manage`.
2. In Settings > System > Security > Credentials and Rules, create an
   internally encrypted GitHub webhook signing credential.
   Use an independently generated random secret for each
   endpoint. Enter the same secret in GitHub. No GitHub access token is needed.
3. Open Settings > Network Services > Services > Inbound webhooks
   (`/settings/integrations/webhooks`). Select New GitHub endpoint and choose
   the credential. Select Central or an assigned receiver. The external origin is
   optional for central ingress, for example `https://hooks.example.com`.
   Set the repository scope, for example `example/widget`. Empty scope lists
   accept all signed sources. If both organization and repository lists are
   present the request must match both.
4. For GitHub Alerts, subscribe to `deployment_status` and `workflow_run`.
   You can also collect `push`, `release` and `pull_request` for Events.
   Set body and rate limits and enable the receiver. Copy the payload URL.
   Only expose HTTPS POST to the generated path. Keep Settings private.
5. In the GitHub repository webhook settings, enter that URL, set the content
   type to `application/json`, configure the signing secret and leave SSL
   verification enabled. Select the same events. Reload the endpoint page
   and check the signed ping timestamp. This requires only configuration
   access. A ping verifies the route without creating an Event.
6. Check a deployment or workflow delivery in Events. The log name is
   `github.deployment_status` or `github.workflow_run`, with
   repository, outcome and endpoint fields under `unmapped.log_attributes`.
   The detail link can take a moment to resolve while EventWriter persists it.

A terminal deployment or workflow delivery without a valid provider timestamp
is still stored, with `source_time` set to `received` and current set to false,
so it never opens or resolves an incident.

The same operations are available to API clients under
`/api/admin/webhook-endpoints` with the same permissions and audit records:
list, create, show, update, delete, `rotate` (body `credential_id`),
`finish-rotation` and `deliveries`. Responses include credential references
and the last verified ping, never signing material. Choose the receiver and
external origin at creation. PATCH preserves omitted settings and cannot move
an endpoint to another receiver or change its origin.
For `organizations`, `repositories` and `cidrs`, send an array of strings or
text separated by commas or whitespace. Omitting a field keeps its restriction.
An empty array or blank text removes that restriction. The API rejects `null`.
Use canonical CIDRs such as `192.0.2.0/24` or `2001:db8::/32`. Prefix lengths
must be 1-32 for IPv4 or 1-128 for IPv6, without signs or leading zeros.
Omit zone identifiers. Use IPv4 directly because central and agent receivers
match IPv4-mapped IPv6 addresses differently.

To find recent failed deployments in Events, use
`in:events source:github event_type:deployment_status outcome:failure time:last_24h`.
See the [Events filter reference](docs/srql-language-reference.md#events)
for repository, endpoint and workflow filters.

A central receiver returns 202 after JetStream acknowledges publication,
200 for a verified ping or an already accepted delivery, and 204 for a
filtered delivery. The hub deduplicates accepted deliveries by endpoint and
GitHub delivery ID for eight days from acceptance. A delivery whose
publication was not confirmed keeps its identity and first event time for 30
days, so a redelivery publishes the same event. The receiver answers within
eight seconds, including database lock waits, and returns 503 when that budget
runs out so GitHub can redeliver. Check Recent deliveries
for the last 25 receipts at the hub. For an accepted delivery, `received_at`
shows when the hub accepted it. Events uses the provider timestamp when
available and otherwise the first recorded attempt. Use View event to find
an older event after a retry. An agent receiver acknowledges local storage
as described below.

For central ingress, use HTTPS directly or terminate TLS at a trusted proxy.
For an HTTP upstream, set `SERVICERADAR_TRUST_X_FORWARDED_FOR=true` on web-ng
and list only trusted proxy networks in `SERVICERADAR_TRUSTED_PROXY_CIDRS`.
The proxy must overwrite `X-Forwarded-Proto` with `https` and
`X-Forwarded-For` with the originating address. Restrict direct access to
the backend.

## Enable GitHub Alerts

Install GitHub Alerts in the Solution Packs catalog with
`catalog.packs.install`. Review the two paused rules in Rules. Enable desired
rules with `observability.rules.update`. They cover all GitHub receivers with
distinct groups per endpoint. Repeated failures in one group keep the same
incident open until a newer success; the 30 day cooldown is only the gap after
which a new failure starts a new incident.
An older terminal result stays visible in Events with current set to false.
EventWriter re-checks that ordering when it evaluates a redelivered batch, so a
late older result cannot open or resolve an incident. Each rule in Rules links
to the webhook subscription it needs.
The pack can be removed independently of webhook endpoints.

## Notification setup

Installing the pack or enabling its rules never sends notifications. Routing
is configured separately in Settings > Notifications and needs its own
permissions, independent of webhook and rule permissions:

1. On Channels (`notifications.channels.manage`), select an existing channel or
   create one, then use Send test (`notifications.test.send`) to confirm it
   delivers.
2. On Routes and Escalation (`notifications.routes.manage`), select or create
   an escalation policy whose step notifies that channel.
3. Add a route using that policy with the matcher `alert.title` matches
   `^GitHub (deployment|workflow) failed$`. To route the two rules
   differently, add one route per title with `equals` instead. Routes are
   evaluated in priority order, so place it before broader routes.
4. After the next failure, check the Delivery Log
   (`notifications.deliveries.view`) for a delivery to the channel. A newer
   success in the same group resolves the incident.

## Agent placement

Install the signed webhook native add-on, approve it with the record-relay:v1
capability and assign it to the intended Linux agent. Only such assignments
can be selected, and revoking the package or disabling the assignment stops
route delivery and relayed records. Set the loopback port (default 9847). Select that
assignment when creating the webhook and supply the external HTTPS origin.
Only the local TLS proxy should reach the loopback listener. It must overwrite
X-Forwarded-Proto with https and X-Real-IP with the originating address. Keep
the path and signed request bytes intact. Source CIDR restrictions apply to
that address. GitHub must be able to reach the proxy.

The agent injects expiring scoped signing material at configuration time.
The listener refuses expired leases. An agent 202 means the minimized record
was written to the local spool. The hub displays it after relay. If Events
publication is temporarily unavailable after relay, EventWriter retries with
backoff while the [record stream](docs/data-pipeline.md#native-add-on-record-relay)
retains the delivery. Invalid or revoked records are rejected.

The add-on spool holds up to 1024 records or 8 MiB in total, with a limit of
256 KiB per record.
During an outage, check add-on health and allow the relay to drain before
disabling the endpoint or removing the assignment. Revoked placements cannot
publish pending deliveries into Events.

Settings and the API show the last reported health and queued record count
for the whole assignment. A healthy receiver can have a backlog while it
drains. A revoked assignment has no current health or backlog report.
A pending revision means the hub has yet to see confirmation for
the current set of enabled endpoints. Check the report time during outages.
The counter includes configuration acknowledgements and excludes records
already accepted by the agent relay.

### Dedicated HTTPS ingress example

For an agent behind a local NGINX proxy, replace the example path with the
exact path from Settings. Install a trusted certificate for the public name.
This example assumes the proxy is the first hop from the sender.

```nginx
server {
    listen 443 ssl;
    server_name hooks.example.com;
    ssl_certificate /etc/nginx/tls/fullchain.pem;
    ssl_certificate_key /etc/nginx/tls/privkey.pem;

    location = /api/webhooks/v1/00000000-0000-4000-8000-000000000001 {
        limit_except POST { deny all; }
        client_max_body_size 4m;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto https;
        proxy_pass http://127.0.0.1:9847;
    }
    location / { return 404; }
}
```

For central ingress use the web-ng upstream and trust only the proxy's
address in web-ng. Keep the same exact-path restriction.

## Troubleshooting and rollback

- For a signature rejection, check the exact secret, including leading and
  trailing whitespace, and whether a proxy changed the body. Requests that
  fail authentication do not create receipts.
- For 413 or 429, check body size or request rate. Central ingress also limits
  each source IP to 600 requests per minute across endpoints by default.
  For 503, check the credential lease, spool capacity and JetStream availability.
  GitHub does not automatically
  resend failed webhooks. Use Redeliver in GitHub after fixing the problem.
- To rotate, create a second credential, select it and rotate. Update GitHub
  within 15 minutes and verify a new ping. Release the old binding after the
  change. The old credential stops verifying automatically after the overlap.
- To roll back, pause the rules and stop delivery in GitHub. Drain any edge
  backlog, disable or delete the endpoint, then remove the listener and ingress
  route. Deleting an endpoint also deletes its receipt history. Historical
  Events follow normal retention.

[GitHub delivery guidance](https://docs.github.com/en/webhooks/using-webhooks/best-practices-for-using-webhooks)
and [failed deliveries](https://docs.github.com/en/webhooks/using-webhooks/handling-failed-webhook-deliveries)
describe provider behavior.
