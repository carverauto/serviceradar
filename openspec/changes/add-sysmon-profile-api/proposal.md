# Manage Host Health profiles through the API and both CLIs

## Why

A connected host can send no CPU, memory or disk readings when no Sysmon
profile targets its device. Host Health settings currently require a browser.
Operators deploying [self-hosted packages](https://github.com/carverauto/serviceradar/issues/590)
need a repeatable way to configure one native host without enabling every agent.

## What Changes

- Share the Host Health profile resource, policies, configuration invalidation,
  compiler-parity target preview and enforceable `devices`-only target
  validation across the settings UI and JSON API.
- Reject target selectors whose restrictions the Sysmon compiler cannot enforce
  (including wrong-entity queries, time-filtered or time-only selectors,
  unsupported filters and empty previews) across preview, creation, selector
  updates and enabling profiles, while preserving explicit `in:devices` solely
  for deliberate fleet targeting.
- Add list, show, create, patch, delete and read-only target preview under
  `/api/admin/sysmon-profiles`. Use the existing profile fields and actor.
- Offer the same operations as `sysmon profile` in `serviceradar-cli` and
  `srctl`. Allow a separate, opt-in `sysmon.manage` CLI grant.

## Impact

No schema, telemetry, collection default, agent override or enrollment changes.
The API requires an updated server. Stricter `devices`-only target validation
applies across both the API and settings UI for previews, new profiles,
selector changes and enabling profiles; existing credentials and CLI grants
retain their previous access.
