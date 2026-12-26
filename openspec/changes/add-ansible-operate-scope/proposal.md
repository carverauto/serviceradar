# Change: Opt in to Ansible operations from CLI sign-in

## Why
Default CLI grants cannot launch playbooks. An OAuth client cannot act as the human operator required by the launch API.

## What Changes
Allow an administrator to opt into the explicit ansible.operate grant for existing CLI sign-in. Confine it to exact Ansible operation, selection, SRQL and weekly delegation routes. Preserve all per-route authorization.

## Impact
Changes the web bearer allowlist and device default selection. No schema, role, fallback grant or default policy changes. Group lookup and weekly endpoints are delivered by the separate CLI targeting and delegation changes.
