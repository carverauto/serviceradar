## 1. Configure the policy

- [x] 1.1 Add independent strict defaults and compatibility values for Helm cluster routes and inbound leaf TLS.
- [x] 1.2 Carry the hub's leaf policy to the generated managed edge configuration and cover the CLI bootstrap and supported packaged configurations that render these links.
- [x] 1.3 Document version prerequisites, the peer-first upgrade order, and how to restore each compatibility setting.

## 2. Qualify the topology

- [ ] 2.1 Run shipped-version route and leaf handshakes with synthetic certificates. Prove strict mode rejects classical-only peers and preserves identity checks and scoped JetStream delivery.
- [ ] 2.2 Verify a mixed-version rolling route upgrade, quorum and delivery, and reconnect using the CLI-installed edge configuration and cert rotation.
- [ ] 2.3 Run the relevant remote Bazel checks and submit through no-mistakes.

## 3. Roll out

- [ ] 3.1 Inventory every expected route and leaf peer in the test clusters, including disconnected leaves.
- [ ] 3.2 Enable route enforcement in the first test cluster and verify quorum and fresh delivery. Enable leaf enforcement after the installed leaves qualify and verify reconnect and delivery.
- [ ] 3.3 Promote the verified configuration to the second test cluster and confirm routes, leaf sessions, and fresh delivery.
