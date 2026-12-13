# Require hybrid TLS on NATS routes and leaf links

## Why

The NATS client listener can require post-quantum key exchange. Broker-to-broker
routes and edge-to-hub leaf links have separate TLS settings that still allow
classical-only key exchange. Those links also carry JetStream traffic.

## What Changes

- Require TLS 1.3 and `X25519MLKEM768` by default on ServiceRadar-managed
  cluster routes, inbound leaf listeners, and outbound managed leaf links.
- Provide independent, explicit route and leaf compatibility settings for
  staged upgrades and rollback. A failed handshake never changes the policy.
- Apply the policy to Helm, the configuration delivered by
  `serviceradar-cli edge install leaf`, and supported packaged hub and leaf
  configurations that open these links. The Compose service and
  `serviceradar-cli bootstrap-nats` start individual brokers without routes
  or leaf links.
- Qualify the exact hub and leaf runtime versions, then roll routes before
  leaf enforcement. Verify quorum, leaf reconnect, and JetStream delivery.

## Impact

- Affected capability is `nats-transport-security`.
- Affected paths include the Helm NATS StatefulSet, the managed leaf
  configuration generator and delivery path, and packaged topology
  reference configurations.
- A broker unable to negotiate the required group cannot join a strict
  cluster or connect to a strict leaf listener. Inventory existing peers
  before applying the new defaults to a live deployment.
