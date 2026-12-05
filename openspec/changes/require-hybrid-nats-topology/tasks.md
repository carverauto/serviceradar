## 1. Configure the policy

- [x] 1.1 Add independent strict defaults and compatibility values for Helm cluster routes and inbound leaf TLS.
- [x] 1.2 Carry the hub's leaf policy to the generated managed edge configuration and cover supported packaged configurations that render these links.
- [x] 1.3 Document version prerequisites, the peer-first upgrade order, and how to restore each compatibility setting.

## 2. Qualify the topology

- [x] 2.1 Qualify strict and compatible route and leaf handshakes with shipped NATS 2.14.0, synthetic certificates, and replicated JetStream delivery. Verify the generated managed leaf configuration through certificate rotation and the routes through a mixed 2.12.8 and 2.14.0 rollout.
- [ ] 2.2 Verify reconnect and delivery with the actual CLI-installed peers and configured authentication paths before enabling enforcement on a live leaf listener.
- [ ] 2.3 Run the relevant remote Bazel checks and submit through no-mistakes.

## 3. Roll out

- [ ] 3.1 Inventory every expected route and leaf peer in the test clusters, including disconnected leaves.
- [ ] 3.2 Enable route enforcement in the first test cluster and verify quorum and fresh delivery. Enable leaf enforcement after the installed leaves qualify and verify reconnect and delivery.
- [ ] 3.3 Promote the verified configuration to the second test cluster and confirm routes, leaf sessions, and fresh delivery.
