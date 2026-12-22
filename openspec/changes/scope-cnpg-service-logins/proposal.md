# Scope service logins to the application database

## Why

Granting CONNECT to a runtime role on one database does not cancel
CONNECT inherited through PUBLIC elsewhere on a shared cluster. A new
service login can therefore open sessions outside its intended database.
Changing PUBLIC privileges could interrupt unrelated clients.

## What Changes

- Add an optional group name to the Helm-managed CNPG cluster. Restrict
  members' network logins to the configured application database while
  preserving the existing TLS and password requirements.
- Leave role creation, membership, credentials and application grants with
  the deployment administrator. Make no change by default.

## Impact

- Affected specs include cnpg. Affected code includes the ServiceRadar Helm
  chart, its tests and the operator guide.
- Existing connections require separate draining. External databases and
  connection proxies need equivalent controls verified by their owners.
