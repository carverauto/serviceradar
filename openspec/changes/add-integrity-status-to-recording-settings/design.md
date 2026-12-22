# Design: Integrity status in Recording & Storage settings

## Context

The receipt badge asks the connector which blocks have receipts through the
coverage lookup in `add-recording-and-audit-event-streams` (design D10). That
answers "is this block covered?" but not "is Integrity working?". The connector
already keeps the facts this view needs: its readiness snapshot (state, spool,
last receipt, warnings) and its per-source journal and retry state. None of it is
reachable from web-ng.

## Goals / Non-goals

Goals:
- Show, in one view, whether receipt status is enabled in web-ng and whether the
  connector is healthy and keeping up.
- Make a stuck source visible within minutes, not when someone opens a camera.
- Point the operator to where Integrity is managed.

Non-goals:
- Configuring Integrity from web-ng. The API key is delivered to the connector as
  a Secret and must never appear in a UI response; pairing approval needs the
  management portal's security-key ceremony; retention is a contract term; the
  hosted WORM storage belongs to the service.
- Replacing alerting. The view complements the connector's alarm path.

## Decisions

### D1. One read-only tab, one lookup

The tab issues one `integrity.connector.status.v1` request when it is opened and
then refreshes while it stays visible. It also offers a Refresh action. No
trigger, including Refresh, issues more than one request per 30 seconds: Refresh
stays disabled, and says when the next check is allowed, until 30 seconds after
the previous request. The request runs asynchronously; a reply that belongs to a
superseded request is discarded. Disconnected mount performs no lookup and no database read.

### D2. Wire contract

Request: publish to the existing capabilities subject
`integrity.rpc.evidence.capabilities.v1` with reply subject
`integrity.replies.status.v1.<token>`, where the token is 18 random bytes encoded
as unpadded base64url. Body:

```json
{"schema": "integrity.connector.status.v1", "profile": "production"}
```

`profile` is the configured profile (`production` or `test`).

Reply, at most 8192 bytes:

```json
{
  "schema": "integrity.connector.status.v1",
  "profile": "production",
  "request_sha256": "<lowercase SHA-256 of the exact request bytes>",
  "state": "ready",
  "warnings": ["alarm_path_missing", "append_stalled"],
  "last_receipt_at": "2026-01-01T00:00:00Z",
  "spool": {"depth": 0, "oldest_age_secs": 0},
  "retention_months": 36,
  "manage_url": "https://portal.example.com/tenants/example/integrity",
  "sources": [
    {
      "source": "camera.recording.blocks.v1",
      "state": "stalled",
      "last_progress_at": "2026-01-01T00:00:00Z",
      "pending_since": "2026-01-01T00:00:00Z",
      "retries": 120,
      "error_class": "profile_not_enabled"
    }
  ]
}
```

- `state` is one of the connector readiness codes: `awaiting_pairing`,
  `tenant_not_approved`, `recovery_key_missing`, `standby_lock_held`,
  `degraded_spool`, `ready`, `suspended`, `quarantined`, `revoked`.
- `warnings` and `error_class` are closed enumerations. The reply carries no free
  error text, so no upstream message, path or identifier reaches the browser.
  The exhaustive v1 sets are:
  - `warnings`: `alarm_path_missing`, `recovery_key_missing`,
    `recovery_wrap_missing`, `anchoring_degraded`, `append_stalled`.
    `anchoring_degraded` carries no age.
  - `error_class`: `profile_not_enabled`, `not_enrolled`, `revoked`,
    `quarantined`, `spool_full`, `transport`, `unanswered`, `protocol`,
    `key_backend`, `invalid_source_event`, `other`.

  Any value outside its set renders as "other".
- `sources` lists at most 32 entries. A source `state` is `flowing`, `idle`,
  `stalled` or `gap`.
- `manage_url` is optional and must be an `https` URL; any other value is
  ignored. The connector supplies it, so web-ng needs no new configuration and a
  hosted tenant's link comes from the portal that enrolled it.
- `retention_months` is optional and display-only.

A reply that omits or mismatches `schema`, `profile` or `request_sha256`, exceeds
the size limit, or fails to parse makes the whole status unavailable. web-ng then
shows "Status unavailable" and makes no positive claim.

### D3. What "stalled" means

The connector reports a source as `stalled` when its oldest unfinished event has
kept failing for longer than a bounded threshold (10 minutes by default), and it
raises the `append_stalled` readiness warning at the same time, so `/readyz` and
this view agree. A source with nothing new to process is `idle`, not stalled. The
connector side is delivered with the Integrity add-on; this view only renders it.

### D4. Routes

web-ng already publishes on the capabilities subject for coverage. It needs one
new subscribe grant, `integrity.replies.status.v1.*`, and the Integrity add-on
record needs the inverse publish grant. Both are reserved from wildcard clients,
like the coverage reply routes.

### D5. States the tab must render honestly

| Condition | Tab shows |
| --- | --- |
| Receipt status not enabled in web-ng | "Receipt status is not enabled in web-ng" and a docs link; no claim about the connector |
| No reply / invalid reply | "Status unavailable" |
| `awaiting_pairing` | Pairing pending, with a manage link only if it meets D2 |
| Any source `stalled` | Stalled source, error class, stuck since |
| `test` profile | A test-environment notice; never "Secured" |

## Risks / Trade-offs

- A new route widens web-ng's NATS permissions by one reply prefix. The reply is
  read-only status and carries no recording data.
- An older connector that does not answer the status lookup leaves the tab at
  "Status unavailable". That is accurate rather than misleading.
