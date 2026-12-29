# Manage Host Health profiles through the API and both CLIs

## Why

A connected host can send no CPU, memory or disk readings when no Sysmon
profile targets its device. Host Health settings currently require a browser.
Operators deploying [self-hosted packages](https://github.com/carverauto/serviceradar/issues/590)
need a repeatable way to configure one native host without enabling every agent.

## What Changes

- Share the existing Host Health profile resource, policies, target validation
  and configuration invalidation across the settings UI and JSON API.
- Add list, show, create, patch, delete and read-only target preview under
  `/api/admin/sysmon-profiles`. Use the existing profile fields and actor.
- Offer the same operations as `sysmon profile` in `serviceradar-cli` and
  `srctl`. Allow a separate, opt-in `sysmon.manage` CLI grant.

## Impact

No schema, telemetry, collection default, agent override or enrollment changes.
The API requires an updated server. Existing credentials and CLI grants retain
their previous access.
