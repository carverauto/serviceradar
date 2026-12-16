## 1. Chart and operations

- [x] 1.1 Add the optional group to effective CNPG values. Validate identifiers and render ordered database rules under both certificate modes.
- [x] 1.2 Document group ownership, staged activation, pooler limitations, rotation, draining and rollback.

## 2. Verification

- [x] 2.1 Test unchanged defaults, disabled CNPG, both authentication modes, a custom database, literal keyword names, invalid types and invalid identifiers.
- [x] 2.2 Use disposable PostgreSQL with synthetic identities to verify member success on the target, rejection on a second database with PUBLIC CONNECT, nonmember behavior, rejection without TLS and client certificate enforcement when configured.
- [ ] 2.3 Verify effective rules after operator reconciliation, including replicas and each enabled connection path before service activation.
