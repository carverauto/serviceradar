## Decision

Use an optional cnpg.databaseRestrictedGroup with a single, dedicated
NOLOGIN group. A stable group allows login rotation without a chart update.
Keep it free of object grants. Adding membership restricts connections,
so dropping membership from a live login would widen its access.

Use the effective chart database name, including its existing default.
When enabled, accept only simple ASCII identifiers matching
`^[A-Za-z_][A-Za-z0-9_-]{0,62}$` for the database and group. Quote the
database in the HBA field so even "all" means a literal database. Use
the PostgreSQL +group selector. Do not accept raw HBA fragments.

Within the chart rules keep the non-TLS rejection first. Precede the
general TLS rule with a TLS rule for the target database and group using
the same authentication options as the general rule, then reject that
group for all remaining databases. PostgreSQL uses the first matching
record. Check the effective order after reconciliation, including any
rules inserted by the operator.

## Activation and rollback

1. Create an empty, dedicated NOLOGIN group. Apply the chart setting and
   verify the loaded rules on each instance before enabling any login.
2. Provision a test login in the group. Test the target and a second
   database with PUBLIC CONNECT over verified TLS using fresh sessions.
   Confirm a nonmember still works. Test each enabled connection path.
   A pooler that substitutes a different backend user needs an independent
   restriction. Keep unverified paths unavailable to these logins.
3. Enable service logins only with group membership already in place.
   Inspect existing sessions and drain them when restricting an existing
   identity. Keep membership through credential rotation.
4. Before deleting the group, removing membership or rolling back the
   setting, disable affected logins, drain sessions and verify the
   replacement policy or remove the logins.

This control governs database selection for ordinary network clients.
It does not grant table access or cover local sockets or privileged
operator identities. Revoking PUBLIC CONNECT cluster-wide would require
reconstructing the access needs of every other client.

See [PostgreSQL client authentication](https://www.postgresql.org/docs/current/auth-pg-hba-conf.html).
