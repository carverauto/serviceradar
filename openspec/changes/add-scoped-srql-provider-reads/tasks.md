## 1. Translation and execution

- [ ] 1.1 Add canonical entities, closed field metadata and a versioned scoped plan in Rust. Test invalid filters, ambiguous plans, time bounds, sorting, count modes and unsupported standalone execution.
- [ ] 1.2 Add permissions and a disabled-by-default adapter contract. Test missing scope, revoked rights, disabled and unavailable providers, unsupported versions and malformed responses.
- [ ] 1.3 Route JSON and Arrow through the same scoped executor. Exercise mixed visibility, paired source filters, snapshot pagination, expiry, replay across scopes and totals with a synthetic provider.
- [ ] 1.4 Verify existing fleet, graph, CNPG and warehouse query behavior remains unchanged with and without a provider.

## 2. Discovery and MCP

- [ ] 2.1 Update catalog, builder, scoped discovery, grammar and cookbook together. Verify unsupported fields and unavailable entities cannot be selected.
- [ ] 2.2 Add the read-only typed case lookup via Mcp.SrqlBind. Test invalid IDs, empty results, separate permissions and parity with execute_srql.
- [ ] 2.3 Run focused Rust and Web-NG tests, remote Bazel contracts and strict OpenSpec validation. Document activation, revocation and rollback.
