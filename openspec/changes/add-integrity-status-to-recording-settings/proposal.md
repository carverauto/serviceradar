# Change: Integrity status in Recording & Storage settings

## Why

Integrity is the optional hosted service that issues signed receipts for recorded
blocks. Today the only Integrity UI in web-ng is the receipt badge on a camera's
recordings page, so an operator learns that Integrity has stopped working only by
opening a camera and noticing that recent blocks have no receipt.

That failure has already happened. A connector retried one event its tenant did
not accept for several days. Every camera block queued behind that event went
without a receipt, yet the connector's own readiness probe reported `ready`
throughout: its periodic heartbeats kept earning receipts, and a stuck source
was not a readiness warning. Nothing in ServiceRadar showed the stall.

Operators need one place that answers "is Integrity on, is it healthy, and is it
keeping up with my recordings?" without reading pod logs, and that points them to
where Integrity is managed.

## What Changes

- Add a read-only **Integrity** tab to `/settings/recording`, gated by the
  existing `settings.recording.view` permission. It shows:
  - whether receipt status is enabled in web-ng, and whether the connector runs the `test` or
    `production` profile;
  - the connector state (for example awaiting pairing, ready, suspended or
    revoked) and any warnings;
  - per-source progress, so a source that has stopped advancing is shown as
    stalled with an error class and how long it has been stuck;
  - the time of the last receipt, the spool backlog and the contracted retention;
  - a link to where the subscription, API key, pairing and retention are managed.
- Define a bounded, versioned status lookup, `integrity.connector.status.v1`,
  answered by the Integrity connector on the existing evidence capabilities
  subject, and grant web-ng the matching reply subject.
- The tab never accepts or displays an API key, a pairing code, signing keys,
  retention choices or hosted storage settings. Those stay with the Integrity
  service and its management portal.

## Impact

- Affected specs: `camera-recording` (new requirements on the Recording &
  Storage view).
- Affected code: `elixir/web-ng` (status lookup client and the settings tab),
  `helm/serviceradar` NATS permissions for web-ng and the add-on record
  (`_nats_static_users.tpl`, `_nats_addon_records.tpl`), and the matching Go
  NATS permission tables in `go/pkg/cli`.
- Depends on the connector answering the status lookup and reporting stalled
  sources, which is delivered with the Integrity add-on outside this repository.
  Until a connector answers, the tab reports "status unavailable" and makes no
  health claim.
- Related: `add-recording-and-audit-event-streams` (receipt coverage lookup and
  its routes), `add-nvr-operator-settings` (the Recording & Storage view).
