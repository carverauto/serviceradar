# Change: Manage UniFi Network keys through Credentials and Rules

## Why
Discovery currently asks for a controller key separately. The shared catalog offers only camera credentials for UniFi, leaving operators without a Network key rotation or rule workflow.

## What Changes
- Register the native UniFi Network mapper provider separately from Protect.
- Resolve matching scoped rules for configured controller endpoints through the credential broker.
- Replace job key entry with reusable credential selection and link to central management. Preserve existing bindings and legacy access during migration.

## Impact
Network discovery, mapper compilation, credential descriptors and Web-NG settings. Reuse existing storage and deletion guards.
