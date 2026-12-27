# Change: Review and launch exact Ansible targets from the CLI

## Why
Operators need the same human authorization and AWX evidence when patching from a terminal as from the browser.

## What Changes
Add prepare, upgrade, launch, list and show. Resolve canonical device IDs from device or agent SRQL, explicit lists or device groups including descendants. Confirm a preview digest before dispatch.

## Impact
Extends the CLI and authenticated admin API. Uses existing groups, AWX bindings and launch permissions.
