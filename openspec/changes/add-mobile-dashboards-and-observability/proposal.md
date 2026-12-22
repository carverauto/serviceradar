# Change: Dashboards, devices, alerts and observability in the mobile apps

## Why

The first thing an operator needs from a phone is to see what is wrong and look
into it: open the right dashboard, find a device, read its state, search logs
and handle an alert. All of this data is available through SRQL or JSON:API.

## What Changes

- **Home:** open alerts, device health and the user's chosen home dashboard.
- **Dashboards:** browse the hierarchical catalog from PR #7594 with folders,
  breadcrumbs, search, templates and variables; render authored dashboards with
  native charts in a phone layout.
- **Devices:** search and filter, device detail with availability, interfaces,
  metrics, related alerts, logs and cameras.
- **Observe:** logs, events, traces, metrics and flows, with time range, filters
  and an SRQL editor with catalog-driven completion.
- **Alerts:** list, detail, acknowledge, snooze and resolve.
- SRQL is extended only where a screen shows a gap. Each gap is recorded and
  fixed in SRQL, not worked around in an app.

## Impact

- Affected specs: new `mobile-observability`.
- Affected code: `mobile/`, the `mobile` scope allowlist, `Alert` JSON:API (a
  snooze route, which exists as an action but has no route today).
- Depends on: `add-mobile-oauth-and-api`, `add-mobile-app-foundation`, PR #7594.
