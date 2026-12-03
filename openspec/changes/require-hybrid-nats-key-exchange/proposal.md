# Change: Require hybrid key exchange on a verified NATS client listener

## Why

The Rust managed NATS client explicitly uses a classical-only rustls provider. The broker can negotiate hybrid key exchange today. Requiring it after a compatibility rollout protects retained NATS traffic against a future break of classical key exchange.

## What changes

- Make the managed Rust NATS path prefer TLS 1.3 `X25519MLKEM768` using the existing AWS-LC build integration. Preserve current certificate and peer-policy checks.
- Add an opt-in strict mode for the chart's NATS client listener. Strict mode accepts TLS 1.3 with `X25519MLKEM768` only. Deployments retain existing compatibility until they enable strict mode.
- Prove actual client compatibility on a scoped farm01 canary before enabling strict mode on its shared listener.

## Impact

- New capability: `nats-transport-security`.
- Affected code: managed Rust NATS connector, its real-handshake test, and the Helm NATS client listener.
- Related: [#7196](https://github.com/carverauto/serviceradar/issues/7196); phase two covers externally issued PEM ML-DSA mTLS in a separate follow-up proposal.
